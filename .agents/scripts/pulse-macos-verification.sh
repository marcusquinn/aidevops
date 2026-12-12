#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# Trusted native verification runs independently of the pulse dispatch
# concurrency budget while respecting the shared REST-core worker reserve.

_PULSE_MACOS_DIR="${BASH_SOURCE[0]%/*}"
if ! declare -F _file_mtime_epoch >/dev/null 2>&1 && [[ -f "${_PULSE_MACOS_DIR}/portable-stat.sh" ]]; then
	# shellcheck source=./portable-stat.sh
	source "${_PULSE_MACOS_DIR}/portable-stat.sh" || true
fi

_pulse_macos_worker_reserve_allows() {
	[[ "${AIDEVOPS_IGNORE_WORKER_RESERVE:-0}" == "1" ]] && return 0
	(
		if ! declare -F pulse_rest_core_priority_snapshot >/dev/null 2>&1 && [[ -f "${_PULSE_MACOS_DIR}/pulse-rate-limit-circuit-breaker.sh" ]]; then
			# shellcheck source=./pulse-rate-limit-circuit-breaker.sh
			source "${_PULSE_MACOS_DIR}/pulse-rate-limit-circuit-breaker.sh" || true
		fi
		if ! declare -F gh_budget_worker_reserve_allows >/dev/null 2>&1 && [[ -f "${_PULSE_MACOS_DIR}/shared-gh-budget-policy.sh" ]]; then
			# shellcheck source=./shared-gh-budget-policy.sh
			source "${_PULSE_MACOS_DIR}/shared-gh-budget-policy.sh" || true
		fi
		if declare -F gh_budget_worker_reserve_allows >/dev/null 2>&1; then
			gh_budget_worker_reserve_allows || exit 1
		fi
		exit 0
	) || {
		printf '[pulse-macos-verification] Deferring macOS verification scan: REST-core worker reserve active\n' >&2
		return 1
	}
	return 0
}

_preflight_start_macos_verification() {
	# No auth, configuration or GitHub reads on other platforms.
	[[ "$(uname -s)" == Darwin ]] || return 0
	local helper="${_PULSE_MACOS_DIR}/pulse-macos-verification.sh"
	local log_file="${HOME}/.aidevops/logs/pulse-macos-verification.log"
	mkdir -p "${log_file%/*}" || return 1
	_preflight_launch_async_cleanup "$helper" "$log_file" macos-verification run
	return 0
}

_pulse_macos_failure_comment() {
	local repo="$1" pr="$2" head="$3" attempt="$4"
	local marker="<!-- aidevops:macos-verification:${head} -->" comments="" body=""
	comments=$(gh api --paginate "repos/$repo/issues/$pr/comments?per_page=100" --jq '.[].body') || return 1
	[[ "$comments" != *"$marker"* ]] || return 0
	body="$attempt/comment.md"
	{
		printf '%s\n\nNative macOS verification failed at %s; needs-macos-verification is retained.\n' "$marker" "$head"
		printf 'The final suite diagnostic and last 40 output lines follow (exit/timeout details included).\n\n```text\n'
		# Bound public output; remove terminal controls and home-directory spellings.
		tail -n 40 "$attempt/output.log" | python3 -c '
import os, re, sys
text = sys.stdin.read().replace(os.environ["HOME"], "~").replace("`", "\x27")
sys.stdout.write(re.sub(r"[^\x20-\x7e\n\t]", "", text))'
		printf '\n```\n'
	} >"$body"
	bash "$_PULSE_MACOS_DIR/gh-write-helper.sh" pr comment "$pr" --repo "$repo" --body-file "$body" --allow-approval-stale || return 1
	return 0
}

_pulse_macos_cleanup() {
	local rc="$?"
	if [[ -n "${SCRATCH_WORKTREE_PATH:-}" ]]; then
		scratch_worktree_remove "$SCRATCH_WORKTREE_PATH" pulse-macos-verification.sh || true
	fi
	if [[ -n "${_pulse_macos_attempt:-}" && ! -f "$_pulse_macos_attempt/outcome" ]]; then
		printf 'Native verification interrupted (exit %s); suite did not complete.\n' "$rc" >>"$_pulse_macos_attempt/output.log"
		printf 'failed\n' >"$_pulse_macos_attempt/outcome"
	fi
	return 0
}

_pulse_macos_verify() {
	local repo="$1" path="$2" pr="$3" head="$4" base="$5" attempt="$6"
	local worktree_base="${AIDEVOPS_WORKTREE_BASE_DIR:-$HOME/Git/_worktrees}" rc=0
	# Bind controlled creation to this bounded verifier, not an inherited pulse
	# owner. This selects the sanctioned registry creation path on canonical repos.
	local AIDEVOPS_LIFECYCLE_RUNTIME_PID="$$"
	local AIDEVOPS_LIFECYCLE_SESSION_ID="pulse-macos:$repo:$pr:$head:$$"
	local AIDEVOPS_WORKTREE_CREATE_TASK="Native macOS verification $repo#$pr at $head"
	# The scratch helper owns creation provenance, locking and non-force removal.
	# shellcheck source=scratch-worktree-helper.sh
	source "$_PULSE_MACOS_DIR/scratch-worktree-helper.sh" || return 1
	_pulse_macos_attempt="$attempt"
	trap _pulse_macos_cleanup EXIT
	trap 'exit 124' TERM INT HUP
	{
		# Never trust origin to identify this repository, nor a mutable head branch.
		scratch_worktree_fetch "$path" "$worktree_base" "macos-verify-fetch-$pr" \
			"pulse-macos-verification.sh" --no-tags --no-write-fetch-head \
			"https://github.com/$repo.git" "refs/pull/$pr/head" "$base" &&
			git -C "$path" cat-file -e "$head^{commit}" &&
			scratch_worktree_add "$path" "$worktree_base" "macos-verify-$pr" "$head" &&
			(
				cd "$SCRATCH_WORKTREE_PATH" || exit 1
				[[ "$(git rev-parse HEAD)" == "$head" ]] || exit 1
				bash .agents/scripts/macos-local-checks.sh verify-pr "$pr" "$repo"
			)
	} >"$attempt/output.log" 2>&1 || rc=$?
	if [[ "$rc" == 0 ]]; then
		printf 'success\n' >"$attempt/outcome"
	else
		printf 'Native verification failed (exit %s); see the last suite diagnostic above.\n' "$rc" >>"$attempt/output.log"
		printf 'failed\n' >"$attempt/outcome"
		_pulse_macos_failure_comment "$repo" "$pr" "$head" "$attempt" || true
	fi
	return 0
}

_pulse_macos_checks_pass() {
	local repo="$1" pr="$2" head="$3" checks="" branch="" rules=""
	# Query the immutable commit, not the PR's mutable current-head check list.
	# isRequired uses this PR's branch protection/ruleset context. Pin both
	# the head and protection metadata across pages; never trust a prefix.
	# shellcheck disable=SC2016 # GraphQL variables are bound by gh, not Bash.
	checks=$(gh api graphql --paginate --slurp -f owner="${repo%/*}" -f name="${repo#*/}" -F pr="$pr" -f head="$head" -f query='
		query($owner:String!, $name:String!, $pr:Int!, $head:GitObjectID!, $endCursor:String) {
		  repository(owner:$owner, name:$name) {
		    pullRequest(number:$pr) { headRefOid baseRefName baseRef { branchProtectionRule {
		      requiresStatusChecks requiredStatusChecks { context app { databaseId } }
		    } } }
		    object(oid:$head) { ... on Commit {
		    oid statusCheckRollup { contexts(first:100, after:$endCursor) {
		      totalCount nodes { __typename ... on Node { id }
		        ... on CheckRun { name isRequired(pullRequestNumber:$pr) status conclusion checkSuite { app { databaseId } } }
		        ... on StatusContext { context isRequired(pullRequestNumber:$pr) state creator { __typename login ... on Bot { databaseId } } }
		      } pageInfo { hasNextPage endCursor }
		    } }
		  } } }
		}') || return 1
	checks=$(_pulse_macos_complete_rollup "$head" <<<"$checks") || return 1
	branch=$(jq -er --arg head "$head" '.data.repository.pullRequest |
		select(.headRefOid == $head and .baseRef != null) | .baseRefName | select(type == "string" and length > 0) | @uri' <<<"$checks") || return 1
	# Enumerate requirements too: absent required contexts are not in the rollup.
	# This endpoint returns active rules, including inherited organization rules.
	rules=$(gh api --paginate --slurp "repos/$repo/rules/branches/$branch") || return 1
	# aidevops:trust-boundary — legacy StatusContext has no checkSuite. Only
	# map the GitHub Actions app to its immutable Bot ID (as in review-bot-gate);
	# never infer app identity from the status name or actor login alone.
	jq -e --arg head "$head" --argjson pages "$rules" '
		def passed: (.__typename == "CheckRun" and .status == "COMPLETED" and .conclusion == "SUCCESS") or
			(.__typename == "StatusContext" and .state == "SUCCESS");
		def actions_status: .__typename == "StatusContext" and .isRequired == true and
			.creator.__typename == "Bot" and .creator.databaseId == 41898282 and .creator.login == "github-actions";
		($pages | add) as $rules |
		select(($rules | type) == "array" and all($rules[]; .type != "workflows")) |
		.data.repository as $repo |
		$repo.object.statusCheckRollup.contexts.nodes as $nodes |
		([$repo.pullRequest.baseRef.branchProtectionRule.requiredStatusChecks[]? |
			{context, app: .app.databaseId}] +
		 [$rules[] | select(.type == "required_status_checks") | .parameters.required_status_checks[] |
			{context, app: .integration_id}]) as $required |
		all($nodes[]; .isRequired == false or (.isRequired == true and passed)) and
		all($required[]; . as $requirement | any($nodes[];
			(.name // .context) == $requirement.context and passed and
			($requirement.app == null or $requirement.app == -1 or
			 .checkSuite.app.databaseId == $requirement.app or
			 ($requirement.app == 15368 and actions_status))))' <<<"$checks" >/dev/null || return 1
	return 0
}

_pulse_macos_complete_rollup() {
	local head="$1"
	jq -ce --arg head "$head" '
		arrays | select(length > 0 and all(.[]; .errors == null)) |
		.[0].data.repository.pullRequest as $pr |
		select($pr.headRefOid == $head and all(.[];
			.data.repository | .pullRequest == $pr and .object.oid == $head)) |
		map(.data.repository.object.statusCheckRollup.contexts) as $pages |
		select($pages[-1].pageInfo.hasNextPage == false and
			all($pages[:-1][]; .pageInfo.hasNextPage == true) and
			all($pages[]; (.nodes | type) == "array" and .totalCount == $pages[0].totalCount)) |
		[$pages[].nodes[]] as $nodes |
		select(($nodes | length) == $pages[0].totalCount and
			([$nodes[].id | strings | select(length > 0)] | length) == ($nodes | length) and
			($nodes | unique_by(.id) | length) == ($nodes | length)) |
		.[-1] | .data.repository.object.statusCheckRollup.contexts.nodes = $nodes
	' || return 1
	return 0
}

_pulse_macos_sha256_prefix() {
	if command -v sha256sum >/dev/null 2>&1; then
		sha256sum | awk '{print substr($1, 1, 24)}'
	elif command -v shasum >/dev/null 2>&1; then
		shasum -a 256 | awk '{print substr($1, 1, 24)}'
	else
		cksum | awk '{printf "%s-%s\n", $1, $2}'
	fi
	return 0
}

_pulse_macos_auth_fingerprint() {
	local gh_bin="" config_dir="" hosts_file="" hosts_digest=""
	gh_bin=$(command -v gh 2>/dev/null || true)
	config_dir="${GH_CONFIG_DIR:-${XDG_CONFIG_HOME:-${HOME}/.config}/gh}"
	hosts_file="${config_dir}/hosts.yml"
	# Fail closed (skip caching) when hosts.yml is a symlink or unreadable so
	# link-target rotations cannot leave a stale cached login.
	if [[ -L "$hosts_file" || (-e "$hosts_file" && (! -f "$hosts_file" || ! -r "$hosts_file")) ]]; then
		return 1
	fi
	if [[ -f "$hosts_file" ]]; then
		hosts_digest=$(_pulse_macos_sha256_prefix <"$hosts_file" 2>/dev/null) || return 1
		[[ -n "$hosts_digest" ]] || return 1
	fi
	printf 'v2\ntoken=%s\ngithub_token=%s\nent_token=%s\ngithub_ent_token=%s\nhost=%s\nconfig_dir=%s\ngh=%s\nhosts=%s\n' \
		"${GH_TOKEN:-}" "${GITHUB_TOKEN:-}" "${GH_ENTERPRISE_TOKEN:-}" "${GITHUB_ENTERPRISE_TOKEN:-}" \
		"${GH_HOST:-}" "$config_dir" "$gh_bin" "$hosts_digest" | _pulse_macos_sha256_prefix
	return 0
}

_pulse_macos_resolve_login() {
	local state="$1"
	local ttl="${AIDEVOPS_PULSE_MACOS_LOGIN_TTL_SECONDS:-300}"
	[[ "$ttl" =~ ^[0-9]+$ ]] || ttl=300
	local fp="" fp_after="" cache_file=""
	local now=0 mtime=0 cached="" login="" tmp_file=""
	if [[ "$ttl" -gt 0 && -n "$state" && "$(type -t gh 2>/dev/null || true)" != "function" ]] && declare -F _file_mtime_epoch >/dev/null 2>&1; then
		fp=$(_pulse_macos_auth_fingerprint) || fp=""
		if [[ -n "$fp" ]]; then
			cache_file="${state}/login-${fp}"
			if [[ -f "$cache_file" && ! -L "$cache_file" ]]; then
				now=$(date -u '+%s')
				mtime=$(_file_mtime_epoch "$cache_file" 2>/dev/null || printf '0')
				[[ "$mtime" =~ ^[0-9]+$ ]] || mtime=0
				if [[ "$mtime" -gt 0 && $((now - mtime)) -ge 0 && $((now - mtime)) -lt "$ttl" ]]; then
					IFS= read -r cached <"$cache_file" 2>/dev/null || cached=""
					if [[ "$cached" =~ ^[A-Za-z0-9]$ || "$cached" =~ ^[A-Za-z0-9][A-Za-z0-9-]{0,37}[A-Za-z0-9]$ ]]; then
						printf '%s\n' "$cached"
						return 0
					fi
				fi
			fi
		fi
	fi
	login=$(gh api user --jq .login) || return 1
	if [[ -n "$cache_file" && "$ttl" -gt 0 ]] &&
		[[ "$login" =~ ^[A-Za-z0-9]$ || "$login" =~ ^[A-Za-z0-9][A-Za-z0-9-]{0,37}[A-Za-z0-9]$ ]]; then
		# Re-verify auth fingerprint post-lookup so concurrent hosts.yml
		# rotation during gh api user cannot persist a mismatched login.
		fp_after=$(_pulse_macos_auth_fingerprint) || fp_after=""
		if [[ -n "$fp_after" && "$fp_after" == "$fp" ]] && mkdir -p "$state" 2>/dev/null; then
			tmp_file=$(mktemp "${state}/.login.XXXXXX" 2>/dev/null || true)
			if [[ -n "$tmp_file" ]]; then
				chmod 600 "$tmp_file" 2>/dev/null || true
				if printf '%s\n' "$login" >"$tmp_file" 2>/dev/null; then
					mv -f "$tmp_file" "$cache_file" 2>/dev/null || rm -f "$tmp_file" 2>/dev/null || true
				else
					rm -f "$tmp_file" 2>/dev/null || true
				fi
			fi
		fi
	fi
	printf '%s\n' "$login"
	return 0
}

_pulse_macos_candidates() {
	local repo="$1" path="$2" state="$3" pr_numbers="" pr="" row="" head="" base="" author="" fork=""
	local permission="" current="" attempt=""
	local empty_ttl="${AIDEVOPS_PULSE_MACOS_EMPTY_TTL_SECONDS:-900}"
	[[ "$empty_ttl" =~ ^[0-9]+$ ]] || empty_ttl=900
	local empty_dir="${state}/empty-scan"
	local empty_stamp="${empty_dir}/${repo//\//_}.stamp"
	if [[ "$empty_ttl" -gt 0 && -f "$empty_stamp" && ! -L "$empty_stamp" ]] && declare -F _file_mtime_epoch >/dev/null 2>&1; then
		local stamp_mtime=0 now_epoch=0
		stamp_mtime=$(_file_mtime_epoch "$empty_stamp" 2>/dev/null || printf '0')
		now_epoch=$(date -u '+%s')
		if [[ "$stamp_mtime" =~ ^[0-9]+$ && "$stamp_mtime" -gt 0 && $((now_epoch - stamp_mtime)) -ge 0 && $((now_epoch - stamp_mtime)) -lt "$empty_ttl" ]]; then
			return 0
		fi
	fi
	# Query only open issues/PRs carrying needs-macos-verification so idle repos
	# answer in one empty page instead of paginating every open pull request.
	pr_numbers=$(gh api --paginate "repos/$repo/issues?state=open&labels=needs-macos-verification&per_page=100" --jq '
		.[] | select(.pull_request != null and .draft != true) | .number') || return 1
	if [[ -z "$pr_numbers" ]]; then
		if [[ "$empty_ttl" -gt 0 ]]; then
			mkdir -p "$empty_dir" 2>/dev/null || true
			touch "$empty_stamp" 2>/dev/null || true
		fi
		return 0
	fi
	rm -f "$empty_stamp" 2>/dev/null || true
	while IFS= read -r pr; do
		[[ "$pr" =~ ^[1-9][0-9]*$ ]] || continue
		row=$(gh api "repos/$repo/pulls/$pr" --jq '
			select(.state == "open" and .draft == false and any(.labels[]; .name == "needs-macos-verification")) |
			[.head.sha, .base.sha, .user.login, (.head.repo.full_name != .base.repo.full_name)] | @tsv') || continue
		[[ -n "$row" ]] || continue
		IFS=$'\t' read -r head base author fork <<<"$row"
		[[ "$head" =~ ^[a-f0-9]{40}$ && "$base" =~ ^[a-f0-9]{40}$ ]] || continue
		if [[ "$fork" != false ]]; then
			printf 'macos-verify skipped: fork (%s#%s)\n' "$repo" "$pr"
			continue
		fi
		# aidevops:trust-boundary -- PR code executes on the maintainer host.
		permission=$(gh api "repos/$repo/collaborators/$author/permission" --jq .permission 2>/dev/null) || permission=""
		case "$permission" in
		write | maintain | admin) ;;
		*) printf 'macos-verify skipped: untrusted-author (%s#%s)\n' "$repo" "$pr"; continue ;;
		esac
		attempt="$state/$repo/$pr/$head"
		if [[ -d "$attempt" ]]; then
			# The global lock proves a prior in-progress attempt is now interrupted.
			if [[ ! -f "$attempt/outcome" ]]; then
				printf 'Native verification interrupted before a terminal suite result.\n' >>"$attempt/output.log"
				printf 'failed\n' >"$attempt/outcome"
			fi
			if [[ -f "$attempt/outcome" ]] && [[ "$(<"$attempt/outcome")" == failed ]]; then
				_pulse_macos_failure_comment "$repo" "$pr" "$head" "$attempt" || true
			fi
			continue
		fi
		_pulse_macos_checks_pass "$repo" "$pr" "$head" || continue
		# Retain the freshness check as well as the immutable check snapshot.
		current=$(gh api "repos/$repo/pulls/$pr" --jq 'select(.state == "open" and .draft == false) | .head.sha') || continue
		[[ "$current" == "$head" ]] || continue
		mkdir -p "${attempt%/*}" || return 1
		mkdir "$attempt" || continue
		_pulse_macos_verify "$repo" "$path" "$pr" "$head" "$base" "$attempt"
		return 10 # One attempted head across all registered repositories per cycle.
	done <<<"$pr_numbers"
	return 0
}

_pulse_macos_cycle() {
	local state="$1"
	local config="${AIDEVOPS_REPOS_CONFIG:-${REPOS_JSON:-$HOME/.config/aidevops/repos.json}}"
	local login="" repo="" path="" maintainer="" entries="" rc=0
	# shellcheck source=macos-local-checks.sh
	source "$_PULSE_MACOS_DIR/macos-local-checks.sh" || return 1
	[[ "$(macos_checks_host)" == Darwin ]] || return 0
	_pulse_macos_worker_reserve_allows || return 0
	# Match macos_checks_route's unique registration and login validation exactly.
	entries=$(jq -er '.initialized_repos | group_by(.slug)[] | select(length == 1) | .[0] |
		select(.pulse == true and .maintenance != false and .local_only != true) |
		(.macos_maintainer // .maintainer) as $maintainer |
		select($maintainer | type == "string" and test("^[A-Za-z0-9][A-Za-z0-9-]{0,38}$")) |
		[.slug, .path, $maintainer] | @tsv' "$config") || return 0
	# Resolve active credentials, including GH_TOKEN, rather than assuming the OS user.
	login=$(_pulse_macos_resolve_login "$state") || return 1
	while IFS=$'\t' read -r repo path maintainer; do
		_pulse_macos_worker_reserve_allows || return 0
		[[ "$(printf '%s' "$login" | tr '[:upper:]' '[:lower:]')" == "$(printf '%s' "$maintainer" | tr '[:upper:]' '[:lower:]')" ]] || continue
		[[ "$repo" =~ ^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9_.-]+$ && "${repo#*/}" != . && "${repo#*/}" != .. && -d "$path" ]] || continue
		_pulse_macos_candidates "$repo" "$path" "$state" || rc=$?
		[[ "$rc" != 10 ]] || return 0
	done <<<"$entries"
	return 0
}

_pulse_macos_run() {
	[[ "$(uname -s)" == Darwin ]] || return 0
	_pulse_macos_worker_reserve_allows || return 0
	local budget="${AIDEVOPS_PULSE_MACOS_VERIFICATION_BUDGET_SECONDS:-1200}"
	local state="$HOME/.aidevops/.agent-workspace/state/macos-verification" rc=0
	[[ "$budget" =~ ^[1-9][0-9]*$ ]] || return 1
	umask 077
	mkdir -p "$state" || return 1
	# shellcheck source=shared-constants.sh
	# Pass `run` so a Bash 3.2 re-exec keeps the entrypoint command.
	source "$_PULSE_MACOS_DIR/shared-constants.sh" run || return 1
	local -a timer=(timeout_sec "$budget")
	# Coreutils otherwise waits forever if a suite ignores TERM. The stock
	# macOS timeout_sec fallback already escalates to KILL for the whole group.
	if command -v timeout >/dev/null 2>&1; then
		timer=(timeout --kill-after=5 "$budget")
	elif command -v gtimeout >/dev/null 2>&1; then
		timer=(gtimeout --kill-after=5 "$budget")
	fi
	# Portable advisory lock: parent Perl holds it until the bounded cycle exits.
	# A timeout kills the process group; the next cycle can acquire the same lock.
	# shellcheck disable=SC2016 # Perl, not Bash, expands these variables.
	"${timer[@]}" perl -MFcntl=:flock -e '
		open my $lock, ">>", shift @ARGV or exit 1;
		flock($lock, LOCK_EX | LOCK_NB) or exit 0;
		system @ARGV; exit($? == -1 ? 1 : ($? & 127 ? 1 : $? >> 8));
	' "$state/cycle.lock" bash "${BASH_SOURCE[0]}" cycle "$state" || rc=$?
	return "$rc"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
	case "${1:-}" in
	run) _pulse_macos_run ;;
	cycle) _pulse_macos_cycle "${2:?state required}" ;;
	*) printf 'Usage: pulse-macos-verification.sh run\n' >&2; exit 1 ;;
	esac
fi
