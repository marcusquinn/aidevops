#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn

# Sourced by release provenance. No mutable branch reads or writes: callers
# capture a canonical head once and pass immutable range endpoints here.

# Transport retry budget shared with release-provenance-helper.sh (GH#35434).
# GitHub intermittently answers commits/{sha}/pulls with an empty-body HTTP 500
# that gh reports only as a JSON decode error. Snapshots read once per commit,
# so a 3-attempt budget failed most multi-commit captures. Plain assignments:
# this file is sourced by several helpers and must tolerate double sourcing.
_RELEASE_GH_READ_DEFAULT_ATTEMPTS=8
_RELEASE_GH_READ_ATTEMPTS_CAP=12
_RELEASE_GH_READ_DEFAULT_UNIT=2
_RELEASE_GH_READ_UNIT_CAP=30

# Prints the validated attempt budget (RELEASE_SNAPSHOT_MAX_ATTEMPTS, 1..cap).
_release_gh_read_attempts() {
	local value="${RELEASE_SNAPSHOT_MAX_ATTEMPTS:-}"
	if [[ "$value" =~ ^[0-9]{1,3}$ ]] && ((10#$value >= 1 && 10#$value <= _RELEASE_GH_READ_ATTEMPTS_CAP)); then
		printf '%s\n' "$((10#$value))"
		return 0
	fi
	printf '%s\n' "$_RELEASE_GH_READ_DEFAULT_ATTEMPTS"
	return 0
}

# Sleeps attempt * RELEASE_SNAPSHOT_RETRY_UNIT seconds (unit 0..cap, default 2).
_release_gh_read_backoff() {
	local attempt="$1"
	local unit="${RELEASE_SNAPSHOT_RETRY_UNIT:-}"
	if [[ ! "$unit" =~ ^[0-9]{1,3}$ ]] || ((10#$unit > _RELEASE_GH_READ_UNIT_CAP)); then
		unit="$_RELEASE_GH_READ_DEFAULT_UNIT"
	fi
	sleep $((attempt * 10#$unit))
	return 0
}

# gh-transport local admission deferral (GH#41543): the request was never sent
# (attempted=false), so waiting out the advertised retry_at and re-reading is
# safe. Returns 0 only when the marker and attempted=false are both present.
_release_gh_read_is_deferral() {
	local error_text="$1"
	[[ "$error_text" == *"error_kind=github-api-read-deferred"* && "$error_text" == *"attempted=false"* ]] || return 1
	return 0
}

# Waits for a local-admission deferral to clear. Bound (seconds) comes from
# RELEASE_SNAPSHOT_DEFER_BOUND (default 300, cap 900); the per-read deferral cap
# from RELEASE_SNAPSHOT_DEFER_MAX (default 3, cap 10). Jitter seconds come from
# RELEASE_SNAPSHOT_DEFER_JITTER (default 1, cap 10). Sets
# _RELEASE_GH_READ_DEFER_REASON on failure. Returns 0 after waiting, 1 otherwise.
# Usage: _release_gh_read_defer_wait <stderr-text> <deferrals-so-far>
_release_gh_read_defer_wait() {
	local error_text="$1"
	local used="$2"
	local bound="${RELEASE_SNAPSHOT_DEFER_BOUND:-300}"
	local cap="${RELEASE_SNAPSHOT_DEFER_MAX:-3}"
	local jitter="${RELEASE_SNAPSHOT_DEFER_JITTER:-1}"
	local retry_at=""
	local now=""
	local wait_secs=0
	[[ "$bound" =~ ^[0-9]{1,3}$ ]] && ((10#$bound <= 900)) || bound=300
	[[ "$cap" =~ ^[0-9]{1,2}$ ]] && ((10#$cap <= 10)) || cap=3
	[[ "$jitter" =~ ^[0-9]{1,2}$ ]] && ((10#$jitter <= 10)) || jitter=1
	_RELEASE_GH_READ_DEFER_REASON=""
	if [[ "$error_text" =~ retry_at=([0-9]+)([.][0-9]+)? ]]; then
		retry_at="${BASH_REMATCH[1]}"
		[[ -z "${BASH_REMATCH[2]}" ]] || retry_at=$((10#$retry_at + 1))
	else
		_RELEASE_GH_READ_DEFER_REASON="no retry_at advertised"
		return 1
	fi
	if ((used >= 10#$cap)); then
		_RELEASE_GH_READ_DEFER_REASON="deferral cap ${cap} reached, retry_at=${retry_at}"
		return 1
	fi
	now=$(date +%s)
	wait_secs=$((10#$retry_at - now))
	((wait_secs >= 0)) || wait_secs=0
	if ((wait_secs > 10#$bound)); then
		_RELEASE_GH_READ_DEFER_REASON="retry_at=${retry_at} is ${wait_secs}s away, beyond ${bound}s bound"
		return 1
	fi
	sleep $((wait_secs + 10#$jitter))
	return 0
}

# Keep transport diagnostics useful without forwarding multiline output, terminal
# controls, credential-bearing URLs, tokens or private paths into release logs.
# Redact before truncating so a token at the boundary cannot leak a prefix.
_release_gh_read_diagnostic() {
	local error_text="$1"
	local first_line="${error_text%%$'\n'*}"
	local summary=""
	summary=$(printf '%s' "$first_line" | jq -Rs '
		gsub("\u001b\\[[0-?]*[ -/]*[@-~]"; "")
		| gsub("[[:cntrl:]]"; " ")
		| gsub("(?i)https?://[^[:space:]]+"; "[redacted-url]")
		| gsub("/(Users|home|private|tmp|var)/[^[:space:]]+"; "[redacted-path]")
		| gsub("(gh[pousr]_[A-Za-z0-9_]+|github_pat_[A-Za-z0-9_]+)"; "[redacted-token]")
		| sub("(?i)(authorization|bearer|token|password|secret|api[_-]?key)[[:space:]]*[:= ].*"; "[redacted-credential]")
		| if length == 0 then "no stderr diagnostic" else . end
		| if length > 240 then .[:237] + "..." else . end
	' -r) || summary="diagnostic unavailable"
	printf '%s' "$summary"
	return 0
}

# Match known transient network errors from gh's Go HTTP client, never arbitrary
# nonzero exits. Keep the category static so retry logs cannot leak request URLs.
_release_gh_read_network_failure() {
	local error_text="$1"
	local normalized=""
	normalized=$(printf '%s' "$error_text" | LC_ALL=C tr '[:upper:]' '[:lower:]')
	if [[ "$normalized" =~ http[[:space:]]4[0-9][0-9] ||
		"$normalized" =~ (x509:|certificate|permission\ denied|authentication|not\ logged) ]]; then
		return 1
	fi
	if [[ "$normalized" =~ (connection\ reset\ by\ peer|connection\ refused|connection\ timed\ out|i/o\ timeout|tls\ handshake\ timeout|context\ deadline\ exceeded|client\.timeout\ exceeded|temporary\ failure\ in\ name\ resolution|no\ such\ host|network\ is\ unreachable|unexpected\ eof|error\ connecting\ to) ||
		"$normalized" =~ (^|[[:space:]:])eof([[:space:]]|$) ]]; then
		return 0
	fi
	return 1
}

# Read-only GitHub read with bounded retry of transport failures only (empty
# body, HTTP 5xx, network errors, truncated/invalid JSON). Auth, 404 and permission failures and
# wrong response shapes fail on the first attempt. Fail closed after the
# _release_gh_read_attempts budget.
# Usage: _release_snapshot_gh_read <purpose> <jq-shape-test> -- gh-args...
_release_snapshot_gh_read() {
	local purpose="$1"
	local shape="$2"
	shift 3
	local attempt=1
	local max_attempts=""
	local response=""
	local status=0
	local error_file=""
	local error_text=""
	local cause=""
	local deferrals=0
	max_attempts=$(_release_gh_read_attempts)
	error_file=$(mktemp) || return 1
	while [[ "$attempt" -le "$max_attempts" ]]; do
		status=0
		response=$(gh "$@" 2>"$error_file") || status=$?
		error_text=$(<"$error_file")
		if [[ "$status" -eq 0 && "$response" =~ [^[:space:]] ]]; then
			if jq -e "$shape" <<<"$response" >/dev/null 2>&1; then
				rm -f "$error_file"
				printf '%s\n' "$response"
				return 0
			elif jq -e . <<<"$response" >/dev/null 2>&1; then
				rm -f "$error_file"
				printf 'release-snapshot: %s: unexpected response shape\n' "$purpose" >&2
				return 1
			fi
			cause="invalid JSON response"
		elif _release_gh_read_is_deferral "$error_text"; then
			if _release_gh_read_defer_wait "$error_text" "$deferrals"; then
				deferrals=$((deferrals + 1))
				printf 'release-snapshot: %s: local admission deferral; retrying after wait (%s)\n' "$purpose" "$deferrals" >&2
				continue
			fi
			rm -f "$error_file"
			printf 'release-snapshot: %s: GitHub read deferred (exit %s, attempt %s; %s); retry after the reset: %s\n' "$purpose" "$status" "$attempt" "$_RELEASE_GH_READ_DEFER_REASON" "$(_release_gh_read_diagnostic "$error_text")" >&2
			return 1
		elif [[ "$error_text" =~ HTTP[[:space:]]5[0-9][0-9] ]]; then
			cause="HTTP 5xx"
		elif [[ "$error_text" =~ (unexpected\ end\ of\ JSON\ input|invalid\ character) ]]; then
			cause="JSON decode error"
		elif [[ "$status" -ne 0 ]] && _release_gh_read_network_failure "$error_text"; then
			cause="network transport error"
		elif [[ "$status" -eq 0 && -z "$error_text" ]]; then
			cause="empty response"
		else
			rm -f "$error_file"
			printf 'release-snapshot: %s: GitHub read failed (exit %s, attempt %s; not retryable): %s\n' "$purpose" "$status" "$attempt" "$(_release_gh_read_diagnostic "$error_text")" >&2
			return 1
		fi
		[[ "$attempt" -ge "$max_attempts" ]] && break
		printf 'release-snapshot: %s: %s; retrying after attempt %s/%s\n' "$purpose" "$cause" "$attempt" "$max_attempts" >&2
		_release_gh_read_backoff "$attempt"
		attempt=$((attempt + 1))
	done
	rm -f "$error_file"
	printf 'release-snapshot: %s: %s after %s attempts\n' "$purpose" "$cause" "$max_attempts" >&2
	return 1
}

# GH#38932: GitHub can permanently omit a squash merge's commit-to-PR
# association (REST commits/{sha}/pulls and GraphQL associatedPullRequests both
# empty hours later), which blocked every snapshot release containing it.
# The subject's PR number is only a hint: a hinted PR is accepted solely when
# its own GitHub record names this exact commit as its merge commit on the
# release branch. A direct push cannot borrow a PR this way, because that PR
# records a different merge commit. Read failures and two distinct verified
# hints fail closed. Prints {pr,merge}.
# Args: $1=repo $2=branch $3=commit
_release_snapshot_hinted_record() {
	local repo="$1"
	local branch="$2"
	local commit="$3"
	local subject=""
	local hints=""
	local hint=""
	local pr_json=""
	local found=""
	subject=$(git log -1 --format=%s "$commit") || return 1
	hints=$(_release_snapshot_subject_hints "$repo" "$subject") || return 1
	while IFS= read -r hint; do
		[[ "$hint" =~ ^[1-9][0-9]{0,9}$ ]] || continue
		[[ "$hint" != "$found" ]] || continue
		pr_json=$(_release_snapshot_gh_read "hinted source PR #${hint} in ${repo}" 'type == "object"' -- \
			pr view "$hint" --repo "$repo" --json state,mergedAt,mergeCommit,baseRefName) || return 1
		#aidevops:trust-boundary
		jq -e --arg sha "$commit" --arg branch "$branch" '
			.state == "MERGED" and .mergedAt != null and .baseRefName == $branch
			and .mergeCommit.oid == $sha' <<<"$pr_json" >/dev/null || continue
		[[ -z "$found" ]] || return 1
		found="$hint"
	done <<<"$hints"
	[[ -n "$found" ]] || return 1
	jq -cn --argjson pr "$found" --arg merge "$commit" '{pr:$pr,merge:$merge}'
	return $?
}

# Prints unique candidate PR numbers for a commit subject, one per line: the
# GitHub-style `(#N)`/`Merge pull request #N` hints, plus the closing PRs of
# each `GH#N` task reference when no direct hint exists (GH#40379). Full-loop squash subjects
# carry only `GH#<issue>:`, so without this a dropped association was never
# recoverable. Candidates remain hints; the caller verifies each PR's own
# merge commit. GH#N may name an issue or a PR; a read failure fails closed.
# Args: $1=repo $2=subject
_release_snapshot_subject_hints() {
	local repo="$1"
	local subject="$2"
	local candidates=""
	local reference=""
	local node_json=""
	# shellcheck disable=SC2016 # GraphQL variables are expanded by GitHub.
	local query='query($owner:String!,$name:String!,$number:Int!){repository(owner:$owner,name:$name){issueOrPullRequest(number:$number){__typename ... on PullRequest{number} ... on Issue{closedByPullRequestsReferences(first:100,includeClosedPrs:true){pageInfo{hasNextPage} nodes{number repository{nameWithOwner}}}}}}}'
	candidates=$(printf '%s\n' "$subject" | grep -oE '\(#[0-9]+\)|Merge pull request #[0-9]+' | grep -oE '[0-9]+' || true)
	# A direct PR hint is sufficient; resolve GH# references only without one so
	# an unrelated GraphQL failure cannot block an otherwise verifiable record.
	if [[ -n "$candidates" ]]; then
		printf '%s\n' "$candidates" | sort -u
		return 0
	fi
	while IFS= read -r reference; do
		[[ "$reference" =~ ^[1-9][0-9]{0,9}$ ]] || continue
		node_json=$(_release_snapshot_gh_read "task reference GH#${reference} in ${repo}" \
			'.data.repository.issueOrPullRequest.__typename | IN("Issue", "PullRequest")' -- \
			api graphql -f query="$query" -f owner="${repo%%/*}" -f name="${repo#*/}" -F number="$reference") || return 1
		# An incomplete closing-PR list could omit the merged PR; fail closed.
		jq -e '.data.repository.issueOrPullRequest.closedByPullRequestsReferences.pageInfo.hasNextPage != true' \
			<<<"$node_json" >/dev/null || return 1
		# A PR from another repository cannot own a merge commit here; skip it
		# rather than letting its unrelated number fail the local PR read.
		candidates+=$'\n'$(jq -r --arg repo "$repo" '.data.repository.issueOrPullRequest
			| if .__typename == "PullRequest" then .number
			else (.closedByPullRequestsReferences.nodes // [])[]
				| select(((.repository.nameWithOwner // "") | ascii_downcase) == ($repo | ascii_downcase))
				| .number end' <<<"$node_json") || return 1
	done < <(printf '%s\n' "$subject" | grep -oE 'GH#[0-9]+' | grep -oE '[0-9]+' | sort -u || true)
	printf '%s\n' "$candidates" | grep -E '^[1-9][0-9]{0,9}$' | sort -u || true
	return 0
}

# Verified commit -> merged-PR records are immutable once the PR is merged, so
# they are memoised per repo/branch in the git common dir (shared by worktrees
# and retries). Only fully verified positive records are stored; every read is
# re-checked against local ancestry, so a rewritten history cannot reuse one.
# RELEASE_SNAPSHOT_CACHE=0 disables it; RELEASE_SNAPSHOT_CACHE_DIR overrides it.
# Args: $1=repo $2=branch. Prints the cache file path, or nothing when disabled.
_release_snapshot_cache_file() {
	local repo="$1"
	local branch="$2"
	local dir="${RELEASE_SNAPSHOT_CACHE_DIR:-}"
	local key=""
	[[ "${RELEASE_SNAPSHOT_CACHE:-1}" != 0 ]] || return 0
	if [[ -z "$dir" ]]; then
		dir=$(git rev-parse --git-common-dir 2>/dev/null) || return 0
		dir="${dir}/aidevops-release-snapshot-cache"
	fi
	# Digest of the exact repo and branch: distinct inputs (release/x vs release_x) never share a file.
	key=$(printf '%s\n%s\n' "$repo" "$branch" | git hash-object --stdin) || return 0
	[[ "$key" =~ ^[0-9a-f]{40,64}$ ]] || return 0
	mkdir -p "$dir" 2>/dev/null || return 0
	printf '%s/%s.tsv\n' "$dir" "$key"
	return 0
}

# Prints the cached {pr,merge} record for a commit, or returns 1 on a miss.
# Args: $1=cache file $2=commit
_release_snapshot_cache_get() {
	local file="$1"
	local commit="$2"
	local line=""
	local pr=""
	local merge=""
	[[ -n "$file" && -f "$file" ]] || return 1
	line=$(grep -F -m1 -- "${commit} " "$file" 2>/dev/null) || return 1
	read -r _ pr merge <<<"$line"
	[[ "$pr" =~ ^[1-9][0-9]{0,9}$ && "$merge" =~ ^[0-9a-f]{40}$ ]] || return 1
	jq -cn --argjson pr "$pr" --arg merge "$merge" '{pr:$pr,merge:$merge}'
	return $?
}

# Args: $1=cache file $2=commit $3=record JSON. Best effort; never fails.
_release_snapshot_cache_put() {
	local file="$1"
	local commit="$2"
	local record="$3"
	local pr=""
	local merge=""
	[[ -n "$file" ]] || return 0
	pr=$(jq -er '.pr' <<<"$record") || return 0
	merge=$(jq -er '.merge' <<<"$record") || return 0
	printf '%s %s %s\n' "$commit" "$pr" "$merge" >>"$file" 2>/dev/null || true
	return 0
}

# Resolves one commit to its merged-PR {pr,merge} record via GitHub.
# For commits on the default branch GitHub returns the introducing PR.
# A rebase merge introduces several commits with one final merge tip;
# the caller verifies that tip independently and binds every introduced commit to it.
# Args: $1=repo $2=branch $3=commit
_release_snapshot_resolve_record() {
	local repo="$1"
	local branch="$2"
	local commit="$3"
	local records=""
	local matched=""
	local matched_count=""
	records=$(_release_snapshot_gh_read "pull requests for commit ${commit} in ${repo}" 'type == "array"' -- \
		api --paginate --slurp "repos/${repo}/commits/${commit}/pulls?per_page=100") || return 1
	#aidevops:trust-boundary
	matched=$(jq -ce --arg repo "$repo" --arg branch "$branch" '
		flatten | [.[] | select(.merged_at != null and .state == "closed"
			and .base.repo.full_name == $repo and .base.ref == $branch
			and (.merge_commit_sha | type) == "string")]
		| map({pr:.number,merge:.merge_commit_sha})
	' <<<"$records") || return 1
	matched_count=$(jq -r 'length' <<<"$matched") || return 1
	case "$matched_count" in
	1)
		jq -ce '.[0]
			| select((.pr | type) == "number" and .pr > 0 and (.pr | floor) == .pr)' <<<"$matched"
		return $?
		;;
	0)
		_release_snapshot_hinted_record "$repo" "$branch" "$commit" || {
			printf 'release-snapshot: commit %s has no merged PR association and no verified subject PR hint\n' "$commit" >&2
			return 1
		}
		return 0
		;;
	*)
		printf 'release-snapshot: commit %s is associated with %s merged PRs; ambiguous\n' "$commit" "$matched_count" >&2
		return 1
		;;
	esac
}

release_snapshot_sources() {
	local cache_file=""
	local cached=0
	local repo="$1"
	local branch="$2"
	local base="$3"
	local snapshot="$4"
	local commits=""
	local commit=""
	local record=""
	local merge_sha=""
	local pr_number=""
	local pr_json=""
	local sources='[]'
	[[ "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || return 1
	[[ "$base" =~ ^[0-9a-f]{40}$ && "$snapshot" =~ ^[0-9a-f]{40}$ ]] || return 1
	git merge-base --is-ancestor "$base" "$snapshot" || return 1
	commits=$(git rev-list --first-parent --reverse "${base}..${snapshot}") || return 1
	[[ -n "$commits" ]] || return 1
	cache_file=$(_release_snapshot_cache_file "$repo" "$branch")
	while IFS= read -r commit; do
		cached=0
		if record=$(_release_snapshot_cache_get "$cache_file" "$commit"); then
			cached=1
		else
			record=""
		fi
		if ((cached == 0)); then
			record=$(_release_snapshot_resolve_record "$repo" "$branch" "$commit") || return 1
		fi
		merge_sha=$(jq -er '.merge | select(test("^[0-9a-f]{40}$"))' <<<"$record") || return 1
		pr_number=$(jq -er '.pr' <<<"$record") || return 1
		git merge-base --is-ancestor "$commit" "$merge_sha" || return 1
		git merge-base --is-ancestor "$merge_sha" "$snapshot" || return 1
		if git merge-base --is-ancestor "$merge_sha" "$base"; then
			return 1
		fi
		if ((cached == 0)); then
			pr_json=$(_release_snapshot_gh_read "source PR #${pr_number} in ${repo}" 'type == "object"' -- \
				pr view "$pr_number" --repo "$repo" --json state,mergedAt,mergeCommit,baseRefName) || return 1
			jq -e --arg sha "$merge_sha" --arg branch "$branch" '
				.state == "MERGED" and .mergedAt != null and .baseRefName == $branch
				and .mergeCommit.oid == $sha' <<<"$pr_json" >/dev/null || return 1
			_release_snapshot_cache_put "$cache_file" "$commit" "$record"
		fi
		sources=$(jq -ce --argjson record "$record" '
			if any(.[]; .pr == $record.pr and .merge != $record.merge) then error("conflicting snapshot PR")
			elif any(.[]; . == $record) then . else . + [$record] end
		' <<<"$sources") || return 1
	done <<<"$commits"
	jq -c 'sort_by(.pr)' <<<"$sources"
	return $?
}
