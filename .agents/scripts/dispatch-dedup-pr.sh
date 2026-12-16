#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# dispatch-dedup-pr.sh — PR evidence dedup checks for dispatch deduplication (GH#18916)
#
# Extracted from dispatch-dedup-helper.sh (GH#18916) to reduce that file below
# the 2000-line simplification gate.
#
# Sourced by dispatch-dedup-helper.sh. Do NOT invoke directly.
#
# Exports:
#   has_open_pr <issue> <slug> [issue-title]
#     Check whether an issue already has open or merged PR evidence.
#     Exit 0 = PR evidence exists or lookup is uncertain (do NOT dispatch).
#     Exit 1 = complete lookup with no evidence.

# GH#38124: worker draft checkpoints use the continuation linkage predicate.
_DDPR_LIB_DIR="${BASH_SOURCE[0]%/*}"
[[ "$_DDPR_LIB_DIR" == "${BASH_SOURCE[0]}" ]] && _DDPR_LIB_DIR="."
# shellcheck source=pr-checkpoint-target-lib.sh
source "${_DDPR_LIB_DIR}/pr-checkpoint-target-lib.sh"
# GH#43085: shared per-attempt comment-thread snapshot.
# shellcheck source=dispatch-comment-thread.sh
source "${_DDPR_LIB_DIR}/dispatch-comment-thread.sh"
unset _DDPR_LIB_DIR
_DDPR_UNLINKED_PREFIX="WORKER_DRAFT_CHECKPOINT_UNLINKED:"
# t19293: deliberately not a WORKER_DRAFT_CHECKPOINT: prefix, so every
# continuation and attention consumer still treats the held draft as protected.
_DDPR_SELF_HELD_PREFIX="WORKER_DRAFT_SELF_HELD:"

_ddpr_gh_read() {
	local rc=0
	if declare -F _gh_with_timeout >/dev/null 2>&1; then
		_gh_with_timeout read "$@" || rc=$?
	else
		"$@" || rc=$?
	fi
	return "$rc"
}

_DDPR_LOOKUP_RC_RESPONSE_INVALID=13
_DDPR_LOOKUP_RC_COMMIT_PERMISSION=77
# Distinct from cache miss (1): keychain locked, so no gh read may run (GH#37232).
_DDPR_CACHE_RC_KEYCHAIN_UNAVAILABLE=3
_DDPR_LOOKUP_RC_KEYCHAIN_UNAVAILABLE=78
_DDPR_LOOKUP_RESULT_UNCERTAIN="PR_LOOKUP_RESULT=uncertain"
_DDPR_LOOKUP_SCOPE_TASK_ID_TITLE="task_id_title"
_DDPR_LOOKUP_SCOPE_OPEN_COMMITS="open_commits"

# The cache contains no response bodies, PR metadata, credentials or raw errors.
# A capability-context revision permits an operator-triggered guarded recheck;
# it never changes credentials or grants access. Token changes are also detected
# locally, without an API probe or persisting the token itself.
_ddpr_commit_denial_cache() {
	local action="$1"
	local repo_slug="$2"
	local cache_dir="${AIDEVOPS_DDPR_PERMISSION_CACHE_DIR:-${HOME}/.aidevops/.agent-workspace/work/dispatch-pr-permissions}"
	local token="${GH_TOKEN:-${GITHUB_TOKEN:-}}" key="" file="" denied_at="" now=""
	if [[ -z "$token" ]]; then
		# GH#37232: skip the keychain read when it would open a GUI dialog.
		local _ddpr_dir
		_ddpr_dir="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
		if [[ -r "${_ddpr_dir}/background-keychain-helper.sh" ]]; then
			# shellcheck source=./background-keychain-helper.sh
			source "${_ddpr_dir}/background-keychain-helper.sh"
			background_keychain_gh_ready "dispatch-dedup-pr" || return "$_DDPR_CACHE_RC_KEYCHAIN_UNAVAILABLE"
		fi
		token=$(gh auth token 2>/dev/null) || token=""
	fi
	key=$(printf '%s\n' "$repo_slug" "${GH_HOST:-github.com}" "${GH_CONFIG_DIR:-}" \
		"${AIDEVOPS_DDPR_CAPABILITY_CONTEXT:-}" "$token" | shasum -a 256) || return 1
	key="${key%% *}"
	[[ "$key" =~ ^[a-f0-9]{64}$ ]] || return 1
	file="${cache_dir}/${key}.json"
	now=$(date +%s) || return 1
	if [[ "$action" == "check" ]]; then
		[[ -f "$file" ]] || return 1
		denied_at=$(jq -er '.denied_at | numbers' "$file" 2>/dev/null) || return 1
		[[ "$denied_at" =~ ^[0-9]+$ ]] || return 1
		[[ "$now" -ge "$denied_at" && $((now - denied_at)) -lt 900 ]] || return 1
		return 0
	fi
	[[ "$action" == "record" ]] || return 1
	# Serialize check-and-record, then alert only after the claim is durable.
	# flock is provided by Python on both Linux and macOS; no stale mkdir lock.
	local claim_rc=0
	python3 -c '
import fcntl
import json
import os
from pathlib import Path
import sys
import tempfile

path = Path(sys.argv[1])
now = int(sys.argv[2])
os.umask(0o077)
path.parent.mkdir(parents=True, exist_ok=True)
with open(str(path) + ".lock", "a") as guard:
    fcntl.flock(guard, fcntl.LOCK_EX)
    try:
        denied_at = json.loads(path.read_text())["denied_at"]
        if isinstance(denied_at, int) and 0 <= now - denied_at < 900:
            sys.exit(2)
    except (OSError, ValueError, KeyError, TypeError):
        pass
    fd, temporary = tempfile.mkstemp(prefix=".denial-", dir=path.parent)
    try:
        with os.fdopen(fd, "w") as stream:
            json.dump(dict(reason="commit_permission_denied", scope="open_commits",
                           owner="human", denied_at=now, recheck_after=now + 900), stream)
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)
' "$file" "$now" || claim_rc=$?
	if [[ "$claim_rc" -eq 0 ]]; then
		printf 'PULSE_ALERT: commit_permission_denied for %s; if this repo uses a per-repo Pulse GitHub App, grant it contents: read (verify: github_auth_runtime.py check %s). Dispatch is blocked until fixed.\n' \
			"$repo_slug" "$repo_slug" >&2
	fi
	[[ "$claim_rc" -eq 0 || "$claim_rc" -eq 2 ]] || return 1
	return 0
}

# gh can return nonzero together with partial GraphQL data. Inspect the JSON
# before dropping failed stdout, including errors on subsequent commit pages.
_ddpr_commit_read_attempt() {
	local repo_slug="$1"
	shift
	local response="" rc=0
	response=$(_ddpr_gh_read "$@" 2>/dev/null) || rc=$?
	if printf '%s' "$response" | jq -e '
		any(.errors[]?; .type == "FORBIDDEN" and
			(.path | type == "array") and .path[0] == "repository" and
			(.path[1] == "pullRequests" or .path[1] == "pullRequest") and
			any(.path[]; . == "commits"))' >/dev/null 2>&1; then
		_ddpr_commit_denial_cache record "$repo_slug" || true
		return "$_DDPR_LOOKUP_RC_COMMIT_PERMISSION"
	fi
	[[ "$rc" -eq 0 ]] || return "$rc"
	printf '%s' "$response"
	return 0
}

_ddpr_bounded_gh_read() {
	local max_attempts="${AIDEVOPS_DDPR_LOOKUP_ATTEMPTS:-2}"
	local retry_delay="${AIDEVOPS_DDPR_LOOKUP_RETRY_DELAY:-1}"
	local attempt=1
	local rc=1
	local reader="_ddpr_gh_read"
	local command_name="${1:-}"
	if [[ "$command_name" == "_ddpr_commit_read_attempt" ]]; then
		reader="$command_name"
		shift
	fi

	[[ "$max_attempts" =~ ^[1-9][0-9]*$ ]] || max_attempts=2
	[[ "$max_attempts" -le 2 ]] || max_attempts=2
	[[ "$retry_delay" =~ ^[0-9]+$ ]] || retry_delay=1
	[[ "$retry_delay" -le 5 ]] || retry_delay=1

	while [[ "$attempt" -le "$max_attempts" ]]; do
		if "$reader" "$@"; then
			return 0
		else
			rc=$?
		fi
		# Exit 75 is a local budget/cooldown refusal. Retrying it would add
		# pressure without obtaining new evidence.
		[[ "$rc" -eq 75 || "$rc" -eq "$_DDPR_LOOKUP_RC_COMMIT_PERMISSION" || "$rc" -eq "$_DDPR_LOOKUP_RC_KEYCHAIN_UNAVAILABLE" ]] && return "$rc"
		if [[ "$attempt" -lt "$max_attempts" && "$retry_delay" -gt 0 ]]; then
			sleep "$retry_delay"
		fi
		attempt=$((attempt + 1))
	done
	return "$rc"
}

_ddpr_lookup_failure_reason() {
	local rc="$1"
	case "$rc" in
	"$_DDPR_LOOKUP_RC_COMMIT_PERMISSION") printf 'commit_permission_denied' ;;
	"$_DDPR_LOOKUP_RC_KEYCHAIN_UNAVAILABLE") printf 'keychain_unavailable' ;;
	75) printf 'local_budget_or_cooldown' ;;
	124) printf 'timeout' ;;
	"$_DDPR_LOOKUP_RC_RESPONSE_INVALID") printf 'response_validation_failed' ;;
	*) printf 'api_request_failed' ;;
	esac
	return 0
}

_ddpr_emit_lookup_uncertain() {
	local scope="$1"
	local issue_number="$2"
	local repo_slug="$3"
	local rc="$4"
	local reason=""
	reason=$(_ddpr_lookup_failure_reason "$rc")
	printf 'PR_LOOKUP_UNCERTAIN: %s lookup failed for issue #%s in %s (reason=%s); dispatch is blocked\n' \
		"$scope" "$issue_number" "$repo_slug" "$reason"
	printf '%s reason=%s scope=%s\n' "$_DDPR_LOOKUP_RESULT_UNCERTAIN" "$reason" "$scope"
	return 0
}

_ddpr_read_json_array() {
	local response=""
	local rc=0
	response=$(_ddpr_bounded_gh_read "$@") || rc=$?
	[[ "$rc" -eq 0 ]] || return "$rc"
	printf '%s' "$response" | jq -ce 'select(type == "array")' 2>/dev/null || return "$_DDPR_LOOKUP_RC_RESPONSE_INVALID"
	return 0
}

#######################################
# Print the latest `reopened` event time for an issue (GH#33071).
#
# Args: $1 = issue number, $2 = repo slug
# Outputs: ISO-8601 UTC timestamp, or nothing when the issue was never reopened
# Returns: 0 on a completed lookup; the lookup rc otherwise
#######################################
_ddpr_latest_reopen_at() {
	local issue_number="$1"
	local repo_slug="$2"
	local events=""
	local rc=0
	events=$(_ddpr_bounded_gh_read gh api --paginate \
		"repos/${repo_slug}/issues/${issue_number}/events?per_page=100" \
		--jq '.[] | select(.event == "reopened") | .created_at' 2>/dev/null) || rc=$?
	[[ "$rc" -eq 0 ]] || return "$rc"
	printf '%s\n' "$events" | { grep -E '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z$' || true; } | sort | tail -n 1
	return 0
}

#######################################
# From merged PRs that close an issue, pick the first one that still proves
# the current issue lifecycle is solved (GH#33071). A PR merged before the
# issue's latest reopen describes an earlier lifecycle and is ignored; a PR
# with no mergedAt is kept (fail toward blocking).
#
# Args: $1 = issue number, $2 = repo slug, $3 = JSON array of {number, mergedAt}
# Outputs: first blocking PR number, or nothing when every match predates reopen
# Returns: 0 on a completed decision; the reopen lookup rc otherwise
#######################################
_ddpr_first_merge_after_reopen() {
	local issue_number="$1"
	local repo_slug="$2"
	local matches_json="$3"
	local reopen_at=""
	local rc=0
	printf '%s' "$matches_json" | jq -e 'type == "array" and length > 0' >/dev/null 2>&1 ||
		return "$_DDPR_LOOKUP_RC_RESPONSE_INVALID"
	reopen_at=$(_ddpr_latest_reopen_at "$issue_number" "$repo_slug") || rc=$?
	[[ "$rc" -eq 0 ]] || return "$rc"
	printf '%s' "$matches_json" | jq -r --arg reopen "$reopen_at" '
		[.[] | select($reopen == "" or ((.mergedAt // "") == "") or (.mergedAt >= $reopen))]
		| .[0].number // empty' 2>/dev/null || return "$_DDPR_LOOKUP_RC_RESPONSE_INVALID"
	return 0
}

#######################################
# Read the current issue body from the canonical dispatch metadata bundle.
#
# Args: none
# Outputs: issue body when ISSUE_META_JSON is available
# Returns: 0 always
#######################################
_ddpr_issue_body_from_meta() {
	local issue_body=""
	if [[ -n "${ISSUE_META_JSON:-}" ]]; then
		issue_body=$(printf '%s' "$ISSUE_META_JSON" | jq -r '.body // empty' 2>/dev/null) || issue_body=""
	fi
	printf '%s' "$issue_body"
	return 0
}

#######################################
# Extract the related issue ref from the canonical consolidated-spec marker.
#
# Operational consolidation-task bodies inline instructions, parent threads,
# and historical references that may contain words such as "superseded" or
# "consolidated". Only a marker at the start of a line establishes the
# current issue's supersession relationship.
#
# Args: $1 = issue body
# Outputs: one issue number per line
# Returns: 0 always
#######################################
_ddpr_superseded_issue_refs() {
	local issue_body="$1"
	local line="" ref=""
	local marker_regex='^_Supersedes #([0-9]+) (—|-) this issue is the consolidated spec\._$'
	while IFS= read -r line; do
		line="${line%$'\r'}"
		if [[ "$line" =~ $marker_regex ]]; then
			ref="${BASH_REMATCH[1]:-}"
			printf '%s\n' "$ref"
		fi
	done <<<"$issue_body"
	return 0
}

#######################################
# Check whether a consolidated successor adds any scope of its own.
#
# Superseded-source PRs can prove complete successor coverage only when the
# body consists exclusively of canonical supersedes markers and generated
# aidevops provenance/signature metadata. Any other text may describe new or
# remaining work, so component PRs must not suppress dispatch.
#
# Args: $1 = issue body
# Returns: 0 when all substantive scope is inherited, 1 otherwise
#######################################
_ddpr_successor_scope_is_fully_inherited() {
	local issue_body="$1"
	local line="" in_signature=0
	local marker_regex='^_Supersedes #([0-9]+) (—|-) this issue is the consolidated spec\._$'
	local origin_regex='^<!--[[:space:]]+aidevops:origin:(interactive|worker)[[:space:]]+-->$'
	local footer_regex='^\[aidevops\.sh\]\(https://aidevops\.sh\)[[:space:]]'

	while IFS= read -r line; do
		line="${line%$'\r'}"
		[[ -z "${line//[[:space:]]/}" ]] && continue

		if [[ "$in_signature" -eq 1 ]]; then
			[[ "$line" == "---" ]] && continue
			[[ "$line" =~ $footer_regex ]] && continue
			return 1
		fi

		[[ "$line" =~ $marker_regex ]] && continue
		[[ "$line" =~ $origin_regex ]] && continue
		if [[ "$line" == "<!-- aidevops:sig -->" ]]; then
			in_signature=1
			continue
		fi
		return 1
	done <<<"$issue_body"
	return 0
}

#######################################
# Check whether dispatch metadata identifies an operational consolidation task.
#
# Args: none
# Returns: 0 for consolidation-task metadata, 1 otherwise
#######################################
_ddpr_is_consolidation_task() {
	[[ -n "${ISSUE_META_JSON:-}" ]] || return 1
	if printf '%s' "$ISSUE_META_JSON" | jq -e '
		[.labels[]? | if type == "object" then (.name // "") else . end]
		| any(. == "consolidation-task")
	' >/dev/null 2>&1; then
		return 0
	fi
	return 1
}

_DDPR_JSON_ARRAY_TYPE="array"
_DDPR_JSON_BOOLEAN_TYPE='boolean'
_DDPR_JSON_NUMBER_TYPE='number'
_DDPR_JSON_STRING_TYPE='string'

_ddpr_closing_keyword_pattern() {
	local issue_number="$1"
	printf '%s' "(close[sd]?|fix(e[sd])?|resolve[sd]?)[[:space:]]+([a-zA-Z0-9._-]+/[a-zA-Z0-9._-]+)?#${issue_number}([^[:alnum:]_]|$)"
	return 0
}

# One bounded rich read, shared by all three open-PR checks (GH#38163).
# More than 20 open PRs stays live: never widen the body/sibling search bound.
# Args: repository
_ddpr_fetch_open_snapshot() {
	local repo_slug="$1"
	# shellcheck disable=SC2016
	AIDEVOPS_GH_GRAPHQL_COST_FROM_RESPONSE=1 \
		AIDEVOPS_GH_ROUTE_DECISION="dispatch-dedup-snapshot-exact-cost" \
		_ddpr_bounded_gh_read _ddpr_commit_read_attempt "$repo_slug" gh api graphql \
		-f owner="${repo_slug%%/*}" -f name="${repo_slug#*/}" -f query='
		query($owner: String!, $name: String!) {
			repository(owner: $owner, name: $name) {
				pullRequests(first: 20, states: [OPEN], orderBy: {field: CREATED_AT, direction: DESC}) {
					pageInfo { hasNextPage }
					nodes {
						number title body isDraft createdAt headRefOid updatedAt
						reviewDecision mergeStateStatus mergeable changedFiles
						isCrossRepository headRefName author { login }
						closingIssuesReferences(first: 100) {
							nodes { number repository { name owner { login } } }
							pageInfo { hasNextPage }
						}
						files(first: 100) { nodes { path } pageInfo { hasNextPage } }
						labels(first: 100) { nodes { name } pageInfo { hasNextPage } }
						commits(first: 100) {
							nodes { commit { messageHeadline } }
							pageInfo { hasNextPage }
						}
					}
				}
			}
			rateLimit { cost }
		}' 2>/dev/null
	return $?
}

# Atomically replace the per-repository private derivative. Best effort:
# failure only loses reuse for later candidates.
# Args: cache directory, cache file, JSON entry
_ddpr_publish_open_snapshot_entry() {
	local cache_dir="$1" cache_file="$2" entry="$3" temporary=""
	mkdir -p "$cache_dir" 2>/dev/null || return 1
	temporary=$(
		umask 077
		mktemp "${cache_dir}/.snapshot.XXXXXX"
	) || return 1
	if ! printf '%s' "$entry" >"$temporary" || ! mv -f "$temporary" "$cache_file"; then
		rm -f "$temporary"
		return 1
	fi
	return 0
}

# Bounded, path-free snapshot handoff diagnostic (GH#42832). Only emitted under
# the Pulse layer-4 handoff (variable set, possibly empty), whose stderr goes to
# the pulse log; other callers' combined output is unchanged.
# Args: repository
_ddpr_report_open_snapshot_route() {
	local repo_slug="$1" route="live" class=""
	[[ -n "${AIDEVOPS_DDPR_OPEN_SNAPSHOT_FILE+x}" ]] || return 0
	[[ "$repo_slug" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || return 0
	[[ -n "${_DDPR_OPEN_SNAPSHOT_JSON:-}" ]] && route="snapshot"
	case "${_DDPR_OPEN_SNAPSHOT_REASON:-}" in
	cache_hit) class="reuse" ;;
	fetched) class="required" ;;
	no_snapshot | snapshot_ineligible | partial | changed | rejected_cached) class="legitimate_fallback" ;;
	fetch_failed | response_invalid) class="transient_fallback" ;;
	concurrent_miss | publish_failed | local_failure | cache_invalid) class="avoidable" ;;
	*) return 0 ;;
	esac
	printf 'DDPR_OPEN_SNAPSHOT route=%s reason=%s class=%s repo=%s\n' \
		"$route" "${_DDPR_OPEN_SNAPSHOT_REASON:-local_failure}" "$class" "$repo_slug" >&2
	return 0
}

# Enrich the canonical cycle snapshot once, not once per candidate.
# The canonical reader has already checked repository, projection, auth scope
# and invalidation generation. Never use partial/old snapshots as negative
# evidence. The private derivative is keyed by the entire envelope, so a new
# generation, invalidation, auth scope or PR fingerprint cannot reuse it.
# Sets _DDPR_OPEN_SNAPSHOT_REASON to a bounded route reason (GH#42832).
# Args: repository, private output directory
_ddpr_prepare_open_snapshot() {
	local repo_slug="$1" output_dir="$2"
	local snapshot="${AIDEVOPS_DDPR_OPEN_SNAPSHOT_FILE:-}"
	local key="" cache_dir="" cache_file="" response="" rich="" cache_hit=0
	_DDPR_OPEN_SNAPSHOT_JSON=""
	_DDPR_OPEN_SNAPSHOT_REASON="no_snapshot"
	[[ "$repo_slug" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || return 1
	[[ -f "$snapshot" && ! -L "$snapshot" ]] || return 1
	_DDPR_OPEN_SNAPSHOT_REASON="snapshot_ineligible"
	jq -se --arg repo "$repo_slug" --arg st "$_DDPR_JSON_STRING_TYPE" \
		--arg nt "$_DDPR_JSON_NUMBER_TYPE" --arg at "$_DDPR_JSON_ARRAY_TYPE" '
		select(length == 1) | .[0] |
		.repository == $repo and .collection == "prs" and .complete == true and
		all(.generation, .auth_scope, .projection; type == $st and length > 0) and
		(.items | type) == $at and (.items | length) <= 20 and
		all(.items[]; (.number | type) == $nt and
			all(.headRefOid, .updatedAt; type == $st and length > 0)) and
		((now - (.timestamp | fromdateiso8601)) >= 0) and
		((now - (.timestamp | fromdateiso8601)) < 900)
	' "$snapshot" >/dev/null 2>&1 || return 1
	_DDPR_OPEN_SNAPSHOT_REASON="local_failure"
	key=$(shasum -a 256 "$snapshot") || return 1
	key="${key%% *}"
	[[ "$key" =~ ^[a-f0-9]{64}$ ]] || return 1
	cache_dir="${AIDEVOPS_TEMP_DIR:-${HOME}/.aidevops/.agent-workspace/tmp}/dispatch-pr-snapshots"
	# One replaceable entry per repository; do not accumulate one body-rich
	# artifact per pulse cycle. The embedded key fences concurrent generations.
	cache_file="${cache_dir}/${repo_slug//\//--}.json"
	if [[ -f "$cache_file" && ! -L "$cache_file" ]]; then
		response=$(jq -scer --arg key "$key" '
			select(length == 1) | .[0] | select(._ddpr_snapshot_key == $key) |
			if ._ddpr_rejected == true then "rejected" else . end
		' "$cache_file" 2>/dev/null) || response=""
		if [[ "$response" == "rejected" ]]; then
			_DDPR_OPEN_SNAPSHOT_REASON="rejected_cached"
			return 1
		fi
	fi
	if [[ -n "$response" ]]; then
		cache_hit=1
	else
		# The lightweight prefetch projection lacks body, commits and merge/draft
		# classification. Fetch these together once for this exact snapshot. If
		# any nested page is incomplete, the original paginated live readers win.
		_DDPR_OPEN_SNAPSHOT_REASON="fetch_failed"
		response=$(_ddpr_fetch_open_snapshot "$repo_slug") || return 1
	fi
	# Only explicit pagination or a fingerprint mismatch in a successful
	# response warrants skipping enrichment. Never memoize validator errors.
	_DDPR_OPEN_SNAPSHOT_REASON="response_invalid"
	[[ "$cache_hit" == 0 ]] || _DDPR_OPEN_SNAPSHOT_REASON="cache_invalid"
	rich=$(_ddpr_validate_open_snapshot_response "$response" "$snapshot") || return 1
	case "$rich" in
	partial | changed)
		[[ "$cache_hit" == 0 ]] || return 1
		_DDPR_OPEN_SNAPSHOT_REASON="$rich"
		# This private marker can only route to live checks. Its only
		# variable field is the verified hex digest of the entire handoff.
		_ddpr_publish_open_snapshot_entry "$cache_dir" "$cache_file" \
			"{\"_ddpr_snapshot_key\":\"$key\",\"_ddpr_rejected\":true}" ||
			_DDPR_OPEN_SNAPSHOT_REASON="publish_failed"
		return 1
		;;
	\[*\]) ;;
	*) return 1 ;;
	esac
	_DDPR_OPEN_SNAPSHOT_REASON="cache_hit"
	[[ "$cache_hit" == 1 ]] || _ddpr_publish_open_snapshot_response "$key" "$cache_dir" "$cache_file" "$response"
	# Keep large evidence off argv/environment; six forked checks share this
	# attempt-local file. Existing per-check instrumentation remains unchanged.
	if ! printf '%s' "$rich" >"${output_dir}/open-snapshot.json"; then
		_DDPR_OPEN_SNAPSHOT_REASON="local_failure"
		return 1
	fi
	_DDPR_OPEN_SNAPSHOT_JSON="${output_dir}/open-snapshot.json"
	return 0
}

# Publish a validated rich response for sibling candidates (fetch path only).
# Sets _DDPR_OPEN_SNAPSHOT_REASON to fetched, concurrent_miss or publish_failed.
# Args: snapshot key, cache directory, cache file, response
_ddpr_publish_open_snapshot_response() {
	local key="$1" cache_dir="$2" cache_file="$3" response="$4" entry=""
	_DDPR_OPEN_SNAPSHOT_REASON="fetched"
	# A concurrent candidate published this generation while we fetched.
	if [[ -f "$cache_file" && ! -L "$cache_file" ]] &&
		jq -e --arg key "$key" '._ddpr_snapshot_key == $key and (has("_ddpr_rejected") | not)' \
			"$cache_file" >/dev/null 2>&1; then
		_DDPR_OPEN_SNAPSHOT_REASON="concurrent_miss"
		return 0
	fi
	# Atomic, private, best-effort publication. Failure only loses reuse;
	# the current invocation still has complete validated evidence.
	if ! entry=$(printf '%s' "$response" | jq -c --arg key "$key" '._ddpr_snapshot_key = $key' 2>/dev/null) ||
		! _ddpr_publish_open_snapshot_entry "$cache_dir" "$cache_file" "$entry"; then
		_DDPR_OPEN_SNAPSHOT_REASON="publish_failed"
	fi
	return 0
}

# Validate a rich response against the canonical envelope. Valid JSON alone
# is not proof of complete evidence (including a damaged empty array).
# Args: response, canonical snapshot file
# Outputs: gh-pr-list-compatible rich array, or partial/changed on a
# well-formed but unusable result. Invalid responses produce no evidence.
_ddpr_validate_open_snapshot_response() {
	local response="$1" snapshot="$2"
	printf '%s' "$response" | jq -scer --slurpfile snapshot "$snapshot" \
		--arg bt "$_DDPR_JSON_BOOLEAN_TYPE" --arg st "$_DDPR_JSON_STRING_TYPE" \
		--arg nt "$_DDPR_JSON_NUMBER_TYPE" --arg at "$_DDPR_JSON_ARRAY_TYPE" '
			select(length == 1 and ($snapshot | length) == 1) | .[0] |
			(now - ($snapshot[0].timestamp | fromdateiso8601)) as $age |
			select($age >= 0 and $age < 900) |
			select(.errors == null or .errors == []) |
			select(.data.rateLimit.cost | type == $nt and . > 0 and floor == .) |
			.data.repository.pullRequests |
			select((.pageInfo.hasNextPage | type) == $bt and (.nodes | type) == $at) |
			.pageInfo.hasNextPage as $more |
			.nodes |
			select(all(.[];
				(.number | type) == $nt and (.title | type) == $st and
				all(.headRefOid, .updatedAt; type == $st and length > 0) and
				(.body | type) == $st and (.isDraft | type) == $bt and
				(.isCrossRepository | type) == $bt and (.headRefName | type) == $st and
				(.changedFiles | type) == $nt and (.createdAt | type) == $st and
				(.files.nodes | type) == $at and (.files.pageInfo.hasNextPage | type) == $bt and
				(.labels.nodes | type) == $at and (.labels.pageInfo.hasNextPage | type) == $bt and
				(.closingIssuesReferences.nodes | type) == $at and
				(.closingIssuesReferences.pageInfo.hasNextPage | type) == $bt and
				(.commits.nodes | type) == $at and (.commits.pageInfo.hasNextPage | type) == $bt and
				all(.commits.nodes[]; (.commit.messageHeadline | type) == $st))) |
			if $more or any(.[]; .labels.pageInfo.hasNextPage or
				.closingIssuesReferences.pageInfo.hasNextPage or .commits.pageInfo.hasNextPage)
			then "partial"
			# Reject membership/head changes since prefetch rather than combining
			# two generations. updatedAt also fences body/label/draft changes.
			elif (map({number, headRefOid, updatedAt}) | sort_by(.number)) !=
				($snapshot[0].items | map({number, headRefOid, updatedAt}) | sort_by(.number))
			then "changed"
			else map(.filesTruncated = .files.pageInfo.hasNextPage |
				.files = .files.nodes | .labels = .labels.nodes |
				.closingIssuesReferences = .closingIssuesReferences.nodes |
				.commits = [.commits.nodes[].commit | {messageHeadline}])
			end
		' 2>/dev/null
	return $?
}

#######################################
# Fetch open sibling PR candidates with response-owned GraphQL quota cost.
#
# Native `gh pr list` hides the multi-point GraphQL cost for this rich field
# shape. Keep the existing 20-result search bound, but request rateLimit.cost in
# the same response so exact-cost observations do not rely on cumulative deltas.
#
# A PR with more than 100 changed files returns a partial file page. That is
# reported as `filesTruncated` instead of failing the lookup: the file list only
# exempts planning-only PRs, and a truncated PR is never exempt, so the partial
# page can only keep a sibling owning. Failing the whole response instead made
# every issue that search matches to one large open PR undispatchable. Partial
# labels still fail the lookup because they classify protected drafts.
#
# Args: $1 = issue number, $2 = repo slug
# Outputs: gh-pr-list-compatible JSON array (plus filesTruncated per PR)
# Returns: 0 for a complete response, 1 for API or validation failure
#######################################
_ddpr_graphql_open_siblings() {
	local issue_number="$1"
	local repo_slug="$2"
	local search_query="repo:${repo_slug} is:pr is:open #${issue_number}"
	local response=""
	local pr_json=""

	if [[ -n "${_DDPR_OPEN_SNAPSHOT_JSON:-}" ]]; then
		jq -c '.' "$_DDPR_OPEN_SNAPSHOT_JSON"
		return $?
	fi

	# shellcheck disable=SC2016
	response=$(AIDEVOPS_GH_GRAPHQL_COST_FROM_RESPONSE=1 \
		AIDEVOPS_GH_ROUTE_DECISION="dispatch-dedup-open-siblings-exact-cost" \
		_ddpr_bounded_gh_read gh api graphql -F queryString="$search_query" -f query='
		query($queryString: String!) {
			search(type: ISSUE, query: $queryString, first: 20) {
				nodes {
					__typename
					... on PullRequest {
						number title body isDraft reviewDecision
						mergeStateStatus mergeable changedFiles createdAt
						isCrossRepository headRefName author { login }
						closingIssuesReferences(first: 10) {
							nodes { number repository { name owner { login } } }
						}
						files(first: 100) {
							nodes { path }
							pageInfo { hasNextPage }
						}
						labels(first: 100) {
							nodes { name }
							pageInfo { hasNextPage }
						}
					}
				}
			}
			rateLimit { cost }
		}
	' 2>/dev/null) || return $?

	pr_json=$(printf '%s' "$response" | jq -ce \
		--arg array_type "$_DDPR_JSON_ARRAY_TYPE" \
		--arg boolean_type "$_DDPR_JSON_BOOLEAN_TYPE" \
		--arg number_type "$_DDPR_JSON_NUMBER_TYPE" \
		--arg string_type "$_DDPR_JSON_STRING_TYPE" '
		select(((.errors // []) | type) == $array_type)
		| select(((.errors // []) | length) == 0)
		| select((.data.rateLimit.cost | type) == $number_type)
		| select(.data.rateLimit.cost > 0 and (.data.rateLimit.cost | floor) == .data.rateLimit.cost)
		| .data.search.nodes
		| select(type == $array_type)
		| select(all(.[];
			.__typename == "PullRequest" and
			(.number | type) == $number_type and
			(.isDraft | type) == $boolean_type and
			(.isCrossRepository | type) == $boolean_type and
			(.headRefName | type) == $string_type and
			((.closingIssuesReferences.nodes // []) | type) == $array_type and
			((.files.nodes // []) | type) == $array_type and
			(.files.pageInfo.hasNextPage | type) == $boolean_type and
			((.labels.nodes // []) | type) == $array_type and
			.labels.pageInfo.hasNextPage == false
		))
		| map({
			number,
			title,
			body,
			isDraft,
			reviewDecision,
			mergeStateStatus,
			mergeable,
			changedFiles,
			isCrossRepository,
			headRefName,
			createdAt: (.createdAt // ""),
			author: {login: (.author.login? // "")},
			closingIssuesReferences: (.closingIssuesReferences.nodes // []),
			files: (.files.nodes // []),
			filesTruncated: .files.pageInfo.hasNextPage,
			labels: (.labels.nodes // [])
		})
	' 2>/dev/null) || return "$_DDPR_LOOKUP_RC_RESPONSE_INVALID"
	printf '%s' "$pr_json"
	return 0
}

#######################################
# Fetch one additional bounded page of commits for an open PR.
#
# Args: $1 = repo slug, $2 = PR number, $3 = cursor
# Outputs: {commits,hasNextPage,endCursor}
#######################################
_ddpr_graphql_open_commit_page() {
	local repo_slug="$1"
	local pr_number="$2"
	local cursor="$3"
	local owner="${repo_slug%%/*}"
	local repo="${repo_slug#*/}"
	local response=""
	# shellcheck disable=SC2016
	response=$(AIDEVOPS_GH_GRAPHQL_COST_FROM_RESPONSE=1 \
		AIDEVOPS_GH_ROUTE_DECISION="dispatch-dedup-open-commit-page-exact-cost" \
		_ddpr_bounded_gh_read _ddpr_commit_read_attempt "$repo_slug" gh api graphql -f owner="$owner" -f name="$repo" \
		-F number="$pr_number" -f cursor="$cursor" -f query='
		query($owner: String!, $name: String!, $number: Int!, $cursor: String!) {
			repository(owner: $owner, name: $name) {
				pullRequest(number: $number) {
					commits(first: 100, after: $cursor) {
						nodes { commit { messageHeadline } }
						pageInfo { hasNextPage endCursor }
					}
				}
			}
			rateLimit { cost }
		}
	' 2>/dev/null) || return $?
	printf '%s' "$response" | jq -ce \
		--arg array_type "$_DDPR_JSON_ARRAY_TYPE" \
		--arg boolean_type "$_DDPR_JSON_BOOLEAN_TYPE" \
		--arg number_type "$_DDPR_JSON_NUMBER_TYPE" \
		--arg string_type "$_DDPR_JSON_STRING_TYPE" '
		select(((.errors // []) | length) == 0)
		| select((.data.rateLimit.cost | type) == $number_type and .data.rateLimit.cost > 0)
		| .data.repository.pullRequest.commits
		| select((.nodes | type) == $array_type)
		| select((.pageInfo.hasNextPage | type) == $boolean_type)
		| select((.pageInfo.endCursor == null) or ((.pageInfo.endCursor | type) == $string_type))
		| select(all(.nodes[]; (.commit.messageHeadline | type) == $string_type))
		| {commits: [.nodes[].commit | {messageHeadline}],
			hasNextPage: .pageInfo.hasNextPage, endCursor: .pageInfo.endCursor}' 2>/dev/null
	return $?
}

# Match the live reader: slice the ten newest open PRs before excluding drafts.
_ddpr_snapshot_open_commits() {
	jq -c '.[:10]' "$_DDPR_OPEN_SNAPSHOT_JSON"
	return $?
}

#######################################
# Fetch the ten newest open PR commit headlines with response-owned quota cost.
#
# Args: $1 = repo slug
# Outputs: gh-pr-list-compatible JSON array
# Returns: 0 for a complete response, 1 for API or validation failure
#######################################
_ddpr_graphql_open_commits() {
	local repo_slug="$1"
	if [[ -n "${_DDPR_OPEN_SNAPSHOT_JSON:-}" ]]; then
		_ddpr_snapshot_open_commits
		return $?
	fi
	local owner="${repo_slug%%/*}"
	local repo="${repo_slug#*/}"
	local response=""
	local pr_json="" pr_number="" cursor="" page_json=""
	local page_count=0 max_pages="${AIDEVOPS_DEDUP_COMMIT_MAX_PAGES:-10}"
	[[ "$max_pages" =~ ^[1-9][0-9]*$ && "$max_pages" -le 20 ]] || max_pages=10
	[[ -n "$owner" && -n "$repo" && "$repo_slug" == */* && "$repo" != */* ]] || return 1
	local cache_rc=0
	_ddpr_commit_denial_cache check "$repo_slug" || cache_rc=$?
	if [[ "$cache_rc" -eq "$_DDPR_CACHE_RC_KEYCHAIN_UNAVAILABLE" ]]; then
		return "$_DDPR_LOOKUP_RC_KEYCHAIN_UNAVAILABLE"
	fi
	if [[ "$cache_rc" -eq 0 ]]; then
		return "$_DDPR_LOOKUP_RC_COMMIT_PERMISSION"
	fi

	# shellcheck disable=SC2016
	response=$(AIDEVOPS_GH_GRAPHQL_COST_FROM_RESPONSE=1 \
		AIDEVOPS_GH_ROUTE_DECISION="dispatch-dedup-open-commits-exact-cost" \
		_ddpr_bounded_gh_read _ddpr_commit_read_attempt "$repo_slug" gh api graphql -f owner="$owner" -f name="$repo" -f query='
		query($owner: String!, $name: String!) {
			repository(owner: $owner, name: $name) {
				pullRequests(
					first: 10,
					states: [OPEN],
					orderBy: {field: CREATED_AT, direction: DESC}
				) {
					nodes {
						number title isDraft headRefName changedFiles files(first: 10) { nodes { path } pageInfo { hasNextPage } }
						commits(first: 100) {
							nodes { commit { messageHeadline } }
							pageInfo { hasNextPage endCursor }
						}
					}
				}
			}
			rateLimit { cost }
		}
	' 2>/dev/null) || return $?

	pr_json=$(printf '%s' "$response" | jq -ce \
		--arg array_type "$_DDPR_JSON_ARRAY_TYPE" \
		--arg boolean_type "$_DDPR_JSON_BOOLEAN_TYPE" \
		--arg number_type "$_DDPR_JSON_NUMBER_TYPE" \
		--arg string_type "$_DDPR_JSON_STRING_TYPE" '
		select(((.errors // []) | type) == $array_type)
		| select(((.errors // []) | length) == 0)
		| select((.data.rateLimit.cost | type) == $number_type)
		| select(.data.rateLimit.cost > 0 and (.data.rateLimit.cost | floor) == .data.rateLimit.cost)
		| .data.repository.pullRequests.nodes
		| select(type == $array_type)
		| select(all(.[];
			(.number | type) == $number_type and
			(.isDraft | type) == $boolean_type and
			(.commits.nodes | type) == $array_type and
			(.commits.pageInfo.hasNextPage | type) == $boolean_type and
			((.commits.pageInfo.endCursor == null) or ((.commits.pageInfo.endCursor | type) == $string_type)) and
			all(.commits.nodes[]; (.commit.messageHeadline | type) == $string_type)
		))
		| map({
			number, title, isDraft, headRefName: (.headRefName // ""), changedFiles: (.changedFiles // 0),
			# Optional planning-exclusion evidence; absent or partial means "not exempt".
			files: [(.files.nodes // [])[] | {path}], filesTruncated: (.files.pageInfo.hasNextPage != false),
			commits: [.commits.nodes[].commit | {messageHeadline}],
			hasNextPage: .commits.pageInfo.hasNextPage,
			endCursor: .commits.pageInfo.endCursor
		})
	' 2>/dev/null) || return "$_DDPR_LOOKUP_RC_RESPONSE_INVALID"

	while pr_number=$(printf '%s' "$pr_json" | jq -r '[.[] | select(.hasNextPage == true)][0].number // empty' 2>/dev/null) &&
		[[ -n "$pr_number" ]]; do
		page_count=1
		while [[ "$page_count" -lt "$max_pages" ]]; do
			cursor=$(printf '%s' "$pr_json" | jq -r --argjson number "$pr_number" '.[] | select(.number == $number) | .endCursor // empty' 2>/dev/null) || return "$_DDPR_LOOKUP_RC_RESPONSE_INVALID"
			[[ -n "$cursor" ]] || return "$_DDPR_LOOKUP_RC_RESPONSE_INVALID"
			page_json=$(_ddpr_graphql_open_commit_page "$repo_slug" "$pr_number" "$cursor") || return $?
			pr_json=$(printf '%s' "$pr_json" | jq -ce --argjson number "$pr_number" --argjson page "$page_json" '
				map(if .number == $number then
					.commits += $page.commits
					| .hasNextPage = $page.hasNextPage
					| .endCursor = $page.endCursor
				else . end)' 2>/dev/null) || return "$_DDPR_LOOKUP_RC_RESPONSE_INVALID"
			page_count=$((page_count + 1))
			if [[ $(printf '%s' "$page_json" | jq -r '.hasNextPage') == false ]]; then
				break
			fi
		done
		if printf '%s' "$pr_json" | jq -e --argjson number "$pr_number" '.[] | select(.number == $number) | .hasNextPage == true' >/dev/null 2>&1; then
			return "$_DDPR_LOOKUP_RC_RESPONSE_INVALID"
		fi
	done
	pr_json=$(printf '%s' "$pr_json" | jq -ce 'map(del(.hasNextPage, .endCursor))' 2>/dev/null) || return "$_DDPR_LOOKUP_RC_RESPONSE_INVALID"
	printf '%s' "$pr_json"
	return 0
}

#######################################
# GH#41084: attempt windows proven by trusted, unedited dispatch coordination.
#
#aidevops:trust-boundary — only OWNER/MEMBER/COLLABORATOR comments whose body
# was never edited count. Each DISPATCH_CLAIM/DISPATCH_LEASE lease_token yields
# {login, start, end}: start is the earliest comment time, end the terminal
# lease time or, without one, the latest expires_at. Unparseable times, a
# missing expiry and ambiguous shapes yield no window (fail closed).
#
# Args: $1 = issue number, $2 = repo slug
# Output: JSON array of {login,start,end} epoch windows
# Returns: 0 on success; the lookup rc otherwise
#######################################
_ddpr_attempt_windows() {
	local issue_number="$1"
	local repo_slug="$2"
	local pages="" rc=0
	# GH#43085: inside a dispatch attempt, reuse its shared comment snapshot.
	if dispatch_comment_thread_active "$repo_slug" "$issue_number"; then
		pages=$(dispatch_comment_thread_fetch "$repo_slug" "$issue_number" 2>/dev/null) || rc=$?
	else
		pages=$(_ddpr_bounded_gh_read gh api --paginate --slurp \
			"repos/${repo_slug}/issues/${issue_number}/comments?per_page=100" 2>/dev/null) || rc=$?
	fi
	[[ "$rc" -eq 0 ]] || return "$rc"
	# Minimizing finished-attempt comments bumps updated_at without a body edit;
	# only an explicit lastEditedAt:null clears that, other edits keep the fence.
	pages=$(_pr_checkpoint_normalise_hidden_unedited "$pages") || return "$_DDPR_LOOKUP_RC_RESPONSE_INVALID"
	printf '%s' "$pages" | jq -ce '
		def field($n): first(capture("(^|[[:space:]])" + $n + "=(?<v>[^[:space:]]+)") | .v) // "";
		def epoch: try (sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601) catch null;
		[.[] | if type == "array" then .[] else . end | objects
			| select(((.author_association // "") | test("^(OWNER|MEMBER|COLLABORATOR)$")) and
				((.updated_at // .created_at) == .created_at) and ((.user.login // "") != "")) as $c
			| ($c.body // "" | split("\n")[]
				| select(startswith("DISPATCH_CLAIM nonce=") or startswith("DISPATCH_LEASE phase="))) as $line
			| ($line | field("lease_token")) as $token
			| ($c.created_at | epoch) as $at
			| select($token != "" and $at != null)
			| {login: $c.user.login, token: $token, at: $at,
				terminal: ($line | startswith("DISPATCH_LEASE phase=terminal ")),
				expires: ((($line | field("expires_at")) | tonumber? // 0))}]
		| group_by([.login, .token])
		| map({login: .[0].login, start: (map(.at) | min),
			end: (([.[] | select(.terminal) | .at] | min) // (map(.expires) | max))})
		| map(select(.end >= .start))' 2>/dev/null || return "$_DDPR_LOOKUP_RC_RESPONSE_INVALID"
	return 0
}

#######################################
# Classify reference-matched open drafts for has_open_pr Check 0.
#
#aidevops:trust-boundary — GH#38124: an unprotected same-repository worker
# draft without closing references is this issue's WORKER_DRAFT_CHECKPOINT only
# when the continuation predicate (checkpoint_draft_links) accepts it, so dedup
# never blocks an issue that continuation will reject. A rejected draft is
# context, not ownership: it no longer blocks ordinary dispatch, because a fresh
# worker costs less than a permanent stall and the fuse/terminal actions retire
# the orphaned draft. Closing-reference drafts keep the worker route; protected,
# cross-repository and non-worker drafts keep the plain durable block.
# t19293 (GH#39919): a linked worker draft whose only protection is
# hold-for-review is `held`: still a plain block, but layer 4 may ask the
# re-arm route whether a trusted receipt answered the runner's own hold.
#
# GH#41084: a same-repository draft with no origin:* label is treated as worker
# owned only when `windows` (_ddpr_attempt_windows) proves it: PR author is the
# runner that posted a trusted unedited lease for this issue, createdAt falls in
# that attempt window, and the head ref carries this issue's dispatch identity.
# Anything else stays `protected`.
#
# Args: $1 = issue number, $2 = sibling JSON, $3 = title pattern, $4 = body pattern,
#       $5 = optional attempt windows JSON (default [])
# Output: `unlinked|PR|reason` rows, then at most one `block|PR|worker|held|protected`
#######################################
_ddpr_classify_sibling_drafts() {
	local issue_number="$1"
	local pr_json="$2"
	local title_pattern="$3"
	local body_pattern="$4"
	local windows="${5:-[]}"
	printf '%s' "$pr_json" | jq -r \
		--argjson issue "$issue_number" \
		--argjson windows "$windows" \
		--arg title_pattern "$title_pattern" \
		--arg body_pattern "$body_pattern" \
		--arg seed_marker "<!-- aidevops:seed-pr issue=${issue_number} -->" \
		--arg unlinked "unlinked" \
		--arg hold "$_PCTL_HOLD_LABEL" \
		"${_PR_CHECKPOINT_FOR_LINK_JQ_DEFS}"'
		def names: [.labels[]?.name];
		#aidevops:trust-boundary — GH#41084: provenance comes from trusted lease
		# comments (author, unedited, window) matched to PR author, creation time
		# and the dispatch head ref; never from the PR body or title.
		def attempt_proven:
			(.isDraft == true) and (.isCrossRepository == false) and
			(names | any(startswith("origin:")) | not) and
			((.author.login? // "") as $author |
				((.createdAt // "") | try (sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601) catch null) as $created |
				# The dispatch branch embeds its UTC start time and issue; it must belong
				# to this issue and begin shortly before or inside the proven window.
				(([(.headRefName // "") | capture("^feature/auto-(?<d>[0-9]{8})-(?<t>[0-9]{6})-gh(?<n>[1-9][0-9]*)(?:-r[0-9]+)?$")] | first) as $br |
					if $br == null or ($br.n | tonumber) != $issue then null
					else (($br.d[0:4] + "-" + $br.d[4:6] + "-" + $br.d[6:8] + "T" +
						$br.t[0:2] + ":" + $br.t[2:4] + ":" + $br.t[4:6] + "Z") | try fromdateiso8601 catch null) end) as $branch_at |
				$author != "" and $created != null and $branch_at != null and
				any($windows[]; .login == $author and $created >= .start and $created <= .end and
					$branch_at >= (.start - 600) and $branch_at <= .end));
		# GH#39908: a pulse-handed-over interactive draft (origin:worker-takeover)
		# is a worker checkpoint, matching checkpoint_protected.
		def dedup_protected: checkpoint_interactive_handed_over as $handed_over | names | any(
			(. == "origin:interactive" and ($handed_over | not)) or . == "hold-for-review" or
			. == "no-auto-dispatch" or . == "needs-maintainer-review"
		);
		def worker_owned: names | any(. == "origin:worker" or . == "origin:worker-takeover");
		def worker_checkpoint:
			worker_owned and (dedup_protected | not) and (checkpoint_protected | not) and
			.isCrossRepository == false;
		def linked_worker_checkpoint:
			worker_checkpoint and (((.closingIssuesReferences // []) | length) > 0 or checkpoint_draft_links($issue));
		# Only the hold is set aside; every other label still decides the kind.
		def self_held_checkpoint:
			(names | any(. == $hold)) and
			(.labels |= map(select(.name != $hold)) | linked_worker_checkpoint);
		def seed_for_issue: (names | any(. == "seed-pr")) and ((.body // "") | contains($seed_marker));
		# A proven dispatch identity for another target makes this issue related.
		def unlinked_reason:
			checkpoint_reference_issues as $refs | checkpoint_dispatch_identity as $identity |
			if ($refs | length) == 0 then "unrecognised_reference"
			elif (any($refs[]; . == $issue) | not) or ($identity != null and any($refs[]; . == $identity))
			then "related_reference"
			else "ambiguous" end;
		[
			.[] | select(
				(.isDraft == true) and (seed_for_issue | not) and
				(((.title // "") | test($title_pattern; "i")) or ((.body // "") | test($body_pattern; "i")))
			) |
			(if attempt_proven then .labels = ((.labels // []) + [{name: "origin:worker"}]) else . end) |
			if worker_checkpoint then
				if linked_worker_checkpoint then
					{number, kind: "worker"}
				else {number, kind: $unlinked, reason: unlinked_reason} end
			elif self_held_checkpoint then {number, kind: "held"}
			else {number, kind: "protected"} end
		] |
		(.[] | select(.kind == $unlinked) | "\(.kind)|\(.number)|\(.reason)"),
		(map(select(.kind != $unlinked)) | .[0] | select(. != null) | "block|\(.number)|\(.kind)")
	' 2>/dev/null || return 1
	return 0
}

#######################################
# has_open_pr Check 0: healthy open sibling PRs for this issue.
#
# Redispatch should not create another worker when an existing sibling PR for
# the same issue is already approved or mergeable. This catches PRs that are
# ready for the merge path but do not use a closing keyword in the body (for
# example parent/phase work using `For #NNN`), and ready orphan-recovery PRs
# whose checks are still pending (_ddpr_match_ready_sibling). Drafts are durable checkpoints:
# worker drafts must be continued/escalated, while interactive/held/NMR drafts
# must remain untouched. Both kinds block competing ordinary dispatch; a worker
# draft the continuation predicate rejects does not (_ddpr_classify_sibling_drafts).
#
# Args: $1 = issue number, $2 = repo slug
# Returns: exit 0 if a healthy sibling PR matches, exit 1 if none
#######################################
_has_open_pr_check_healthy_sibling() {
	local issue_number="$1"
	local repo_slug="$2"

	local pr_json match_pr draft_pr draft_pr_number draft_pr_kind
	local lookup_rc=0
	pr_json=$(_ddpr_graphql_open_siblings "$issue_number" "$repo_slug") || lookup_rc=$?
	if [[ "$lookup_rc" -ne 0 ]]; then
		_ddpr_emit_lookup_uncertain "open_siblings" "$issue_number" "$repo_slug" "$lookup_rc"
		return 0
	fi

	local title_ref_pattern body_ref_pattern healthy_state_pattern blocked_state_pattern
	# Bare issue mentions in prose are context, not ownership of a sibling PR.
	# GH#41395: that includes a bare GH#N citation in a body (for example a
	# protected draft noting "known TypeError (GH#N)"); a body reference needs a
	# linking keyword, optionally with an owner/repo or GH prefix. Titles keep
	# bare GH#N/#N ownership because PR titles lead with them.
	title_ref_pattern="([^[:alnum:]_]|^)((close[sd]?|fix(e[sd])?|resolve[sd]?|for|refs?):?[[:space:]]+([a-zA-Z0-9._-]+/[a-zA-Z0-9._-]+)?#${issue_number}|GH#${issue_number}|#${issue_number})([^[:alnum:]_]|$)"
	body_ref_pattern="([^[:alnum:]_]|^)(close[sd]?|fix(e[sd])?|resolve[sd]?|for|refs?):?[[:space:]]+([a-zA-Z0-9._-]+/[a-zA-Z0-9._-]+|GH)?#${issue_number}([^[:alnum:]_]|$)"
	healthy_state_pattern="^(CLEAN|HAS_HOOKS|UNSTABLE|BEHIND)$"
	blocked_state_pattern="^(DIRTY|BLOCKED|CONFLICTING)$"

	# GH#34233: a seed draft (label seed-pr + exact marker for this issue) holds
	# companion files the worker starts from; it is not an implementation
	# checkpoint. Applying the label already requires triage access; the worker
	# launch path re-checks author trust and same-repository heads.
	local draft_rows="" draft_row="" unlinked_reason=""
	local attempt_windows="[]"
	if printf '%s' "$pr_json" | jq -e 'any(.[]; .isDraft == true and .isCrossRepository == false and
		((.labels // []) | map(.name) | any(startswith("origin:")) | not))' >/dev/null 2>&1; then
		attempt_windows=$(_ddpr_attempt_windows "$issue_number" "$repo_slug") || attempt_windows="[]"
	fi
	draft_rows=$(_ddpr_classify_sibling_drafts "$issue_number" "$pr_json" \
		"$title_ref_pattern" "$body_ref_pattern" "$attempt_windows") || draft_rows=""
	draft_pr=""
	while IFS= read -r draft_row; do
		case "$draft_row" in
		unlinked\|*)
			draft_row="${draft_row#unlinked|}"
			unlinked_reason="${draft_row#*|}"
			printf '%s issue=#%s pr=#%s reason=%s; draft does not block ordinary dispatch\n' \
				"$_DDPR_UNLINKED_PREFIX" "$issue_number" "${draft_row%%|*}" "$unlinked_reason" >&2
			;;
		block\|*) draft_pr="${draft_row#block|}" ;;
		esac
	done <<<"$draft_rows"
	if [[ -n "$draft_pr" ]]; then
		draft_pr_number="${draft_pr%%|*}"
		draft_pr_kind="${draft_pr#*|}"
		if [[ "$draft_pr_kind" == "worker" ]]; then
			printf 'WORKER_DRAFT_CHECKPOINT: draft PR #%s is a durable checkpoint for issue #%s; ordinary redispatch is blocked\n' \
				"$draft_pr_number" "$issue_number"
			return 0
		fi
		if [[ "$draft_pr_kind" == "held" ]]; then
			printf '%s draft PR #%s is a durable checkpoint for issue #%s; ordinary redispatch is blocked\n' \
				"$_DDPR_SELF_HELD_PREFIX" "$draft_pr_number" "$issue_number"
			return 0
		fi
		printf 'draft PR #%s is a durable checkpoint for issue #%s; ordinary redispatch is blocked\n' \
			"$draft_pr_number" "$issue_number"
		return 0
	fi

	match_pr=$(_ddpr_match_ready_sibling "$issue_number" "$pr_json" "$title_ref_pattern" \
		"$body_ref_pattern" "$healthy_state_pattern" "$blocked_state_pattern") || match_pr=""

	case "$match_pr" in
	*\|recovery)
		printf 'open recovery PR #%s holds unmerged worker progress for issue #%s; redispatch waits for it to land\n' \
			"${match_pr%%|*}" "$issue_number"
		return 0
		;;
	?*)
		printf 'open PR #%s is approved or mergeable for issue #%s\n' "${match_pr%%|*}" "$issue_number"
		return 0
		;;
	esac
	return 1
}

#######################################
# Select the ready (non-draft) sibling PR that owns this issue for Check 0.
#
# A healthy sibling is approved or mergeable. An orphan-recovery PR
# (_attempt_orphan_recovery_pr: label origin:worker-takeover, recovery marker,
# standalone non-closing `For #N`) also owns the issue while checks or review
# are pending (mergeStateStatus BLOCKED): it carries the worker's unmerged
# progress, and a redispatched worker would restart from the base without it
# (GH#39760). Check 1's title match misses it once more than ten newer PRs are
# open. A conflicted recovery PR cannot land, so it releases the issue.
#
# Args: $1 issue number, $2 sibling JSON, $3 title pattern, $4 body pattern,
#       $5 healthy merge-state pattern, $6 blocked merge-state pattern
# Stdout: "<number>|healthy", "<number>|recovery", or empty
#######################################
_ddpr_match_ready_sibling() {
	local issue_number="$1"
	local pr_json="$2"
	local title_ref_pattern="$3"
	local body_ref_pattern="$4"
	local healthy_state_pattern="$5"
	local blocked_state_pattern="$6"
	printf '%s' "$pr_json" | jq -r \
		--arg issue "$issue_number" \
		--arg title_pattern "$title_ref_pattern" \
		--arg body_pattern "$body_ref_pattern" \
		--arg healthy_pattern "$healthy_state_pattern" \
		--arg blocked_pattern "$blocked_state_pattern" \
		'def complete_planning_only_scope:
			(.changedFiles // 0) as $changed |
			([.files[]?.path] | length) as $returned |
			((.filesTruncated // false) | not) and
			($changed > 0) and ($returned == $changed) and
			([.files[]?.path] | all(.[]; test("^(TODO\\.md$|todo/)")));
		# GH#41083: GitHub reports zero changed files and an empty file list, so
		# the PR carries nothing the base lacks (content merged elsewhere). It is
		# not work evidence; the merge pass retires it. A missing or non-numeric
		# count never qualifies, so partial metadata keeps the PR owning.
		def empty_diff:
			((.changedFiles | type) == "number") and (.changedFiles == 0) and
			(((.files // []) | length) == 0) and ((.filesTruncated // false) | not);
		def healthy_sibling:
			(((.mergeStateStatus // "") | test($blocked_pattern) | not)) and
			(
				((.reviewDecision // "") == "APPROVED") or
				((.mergeStateStatus // "") | test($healthy_pattern)) or
				((.mergeable // "") == "MERGEABLE")
			);
		def recovery_checkpoint:
			((.isCrossRepository // false) | not) and
			([(.labels // [])[] | (.name? // .)] | index("origin:worker-takeover")) != null and
			((.body // "") | contains("<!-- aidevops:orphan-recovery ")) and
			((.body // "") | test("(^|\\n)For #" + $issue + "[ \\t]*(\\r?\\n|$)")) and
			((((.mergeStateStatus // "") == "DIRTY") or ((.mergeable // "") == "CONFLICTING")) | not);
		[
			.[] | select(
				(.isDraft // false | not) and
				((.reviewDecision // "") != "CHANGES_REQUESTED") and
				(((.title // "") | test($title_pattern; "i")) or ((.body // "") | test($body_pattern; "i"))) and
				(complete_planning_only_scope | not) and
				(empty_diff | not)
			)
			| if healthy_sibling then "\(.number)|healthy"
			elif recovery_checkpoint then "\(.number)|recovery"
			else empty end
		] | (map(select(endswith("|healthy"))) + map(select(endswith("|recovery")))) | .[0] // empty' 2>/dev/null
	return $?
}

#######################################
# has_open_pr Check 1: Open PRs with commits referencing this issue.
#
# The source of truth for "this PR solves this issue" is the commit messages,
# not the PR body. PR bodies are written at creation time (often from templates)
# and may mention issues for context without solving them. Commit messages are
# attached to actual code changes.
#
# GitHub auto-close works from commit messages on merge to default branch, so
# moving closing keywords from PR body to commits changes nothing for auto-close
# but eliminates false-positive dedup blocks.
#
# Args: $1 = issue number, $2 = repo slug
# Returns: exit 0 if an open PR matches (prints reason), exit 1 if no match
#######################################
_has_open_pr_check_open_commits() {
	local issue_number="$1"
	local repo_slug="$2"

	local open_pr_json open_pr_count
	local lookup_rc=0
	open_pr_json=$(_ddpr_graphql_open_commits "$repo_slug") || lookup_rc=$?
	if [[ "$lookup_rc" -ne 0 ]]; then
		_ddpr_emit_lookup_uncertain "$_DDPR_LOOKUP_SCOPE_OPEN_COMMITS" "$issue_number" "$repo_slug" "$lookup_rc"
		return 0
	fi
	open_pr_count=$(printf '%s' "$open_pr_json" | jq 'length' 2>/dev/null) || open_pr_count=0
	[[ "$open_pr_count" =~ ^[0-9]+$ ]] || open_pr_count=0
	[[ "$open_pr_count" -eq 0 ]] && return 1

	# Match: closing keyword + #NNN in commit messages, or GH#NNN/#NNN in PR title.
	# A planning-publication PR (planning-publisher.sh: `planning/` head that only
	# adds the TODO entry and brief, titled "<task-id>: plan: ... (GH#NNN)")
	# references the issue it registers but never implements it; counting it
	# blocked dispatch of every interactively created issue until the TODO PR
	# merged (GH#38217). Exemption needs the complete file list, never the title:
	# absent, partial or code-touching file evidence keeps the PR as evidence.
	local close_pattern=""
	close_pattern=$(_ddpr_closing_keyword_pattern "$issue_number")
	local title_pattern="(GH#${issue_number}|#${issue_number})([^[:alnum:]_]|$)"

	local match_pr
	match_pr=$(printf '%s' "$open_pr_json" | jq -r --arg cp "$close_pattern" --arg tp "$title_pattern" \
		'def planning_publication:
			((.headRefName // "") | startswith("planning/")) and
			((.files | type) == "array") and (.filesTruncated == false) and
			((.changedFiles // 0) > 0) and (([.files[]?.path] | length) == .changedFiles) and
			([.files[]?.path] | all(.[]; type == "string" and test("^(TODO\\.md$|todo/)")));
		# GH#41083: zero changed files with a complete (empty) file list means the
		# content already reached the base; the PR is not work evidence.
		def empty_diff:
			((.changedFiles | type) == "number") and (.changedFiles == 0) and
			(((.files // []) | length) == 0) and ((.filesTruncated // false) | not);
		[.[] | select(((.isDraft // false) | not) and (planning_publication | not) and (empty_diff | not) and (
			((.title // "") | test($tp)) or
			any((.commits // [])[]?; ((.messageHeadline // "") | test($cp; "i")))
		))
		] | .[0].number // empty' 2>/dev/null) || match_pr=""
	if [[ -n "$match_pr" ]]; then
		printf 'open PR #%s has commits targeting issue #%s\n' "$match_pr" "$issue_number"
		return 0
	fi
	return 1
}

#######################################
# has_open_pr Check 1b: OPEN PRs with closing-keyword in body (t2085).
#
# Mirrors Check 2 but scans --state open. Catches the standard framework
# convention where `full-loop-helper.sh commit-and-pr` writes
# `Resolves #NNN` into the PR body — Check 1's commit-subject matcher
# does NOT see this because the framework convention does not put
# closing keywords in commit subjects.
#
# Without this check, every routine implementation PR was invisible to
# `has_open_pr`, which left Layer 4 dedup blind to in-flight work and
# caused the marcusquinn-vs-alex-solovyev cross-runner duplicate-dispatch
# race observed on issue #18779 → PR #18906 (a duplicate worker was
# dispatched after PR #18906 was already open and waiting for review).
#
# Fetches up to 20 candidate PRs in a single call and filters locally
# with jq regex to avoid two failure modes from the prior --limit 1
# approach: (a) a false-positive first result causing the real match to
# be missed, and (b) unnecessary extra calls per keyword. The simpler
# "#NNN in:body" query lets GitHub's full-text search find candidates;
# the closing-keyword regex post-filter eliminates false positives such
# as version strings ("v3.5.670" matching issue #670).
# GH#19140 (review-followup on PR #18915).
#
# Args: $1 = issue number, $2 = repo slug
# Returns: exit 0 if an open PR closes this issue (prints reason), exit 1 if none
#######################################
_has_open_pr_check_open_body_keyword() {
	local issue_number="$1"
	local repo_slug="$2"

	local pr_json match_pr
	local lookup_rc=0
	# Fetch up to 20 open PRs mentioning the issue in the body; body is
	# included in this single request to avoid separate gh pr view calls.
	if [[ -n "${_DDPR_OPEN_SNAPSHOT_JSON:-}" ]]; then
		pr_json=$(jq -c '.' "$_DDPR_OPEN_SNAPSHOT_JSON") || lookup_rc=$_DDPR_LOOKUP_RC_RESPONSE_INVALID
	else
		pr_json=$(_ddpr_read_json_array gh pr list --repo "$repo_slug" --state open \
			--search "#${issue_number} in:body" --limit 20 \
			--json number,body,isDraft 2>/dev/null) || lookup_rc=$?
	fi
	if [[ "$lookup_rc" -ne 0 ]]; then
		_ddpr_emit_lookup_uncertain "open_body" "$issue_number" "$repo_slug" "$lookup_rc"
		return 0
	fi

	# Match: closing keyword + optional whitespace + #NNN or owner/repo#NNN
	# followed by a non-word char or end-of-string (GH#18641 semantics).
	local close_pattern
	close_pattern=$(_ddpr_closing_keyword_pattern "$issue_number")

	match_pr=$(printf '%s' "$pr_json" | jq -r --arg pattern "$close_pattern" \
		'[.[] | select((.isDraft // false | not) and (.body // "" | test($pattern; "i")))] | .[0].number // empty' \
		2>/dev/null) || {
		_ddpr_emit_lookup_uncertain "open_body" "$issue_number" "$repo_slug" "$_DDPR_LOOKUP_RC_RESPONSE_INVALID"
		return 0
	}

	if [[ -n "$match_pr" ]]; then
		printf 'open PR #%s closes issue #%s via keyword in body\n' "$match_pr" "$issue_number"
		return 0
	fi
	return 1
}

#######################################
# has_open_pr Check 2: Merged PRs with closing-keyword in body.
#
# Fetches up to 20 candidate PRs in a single call and filters locally
# with jq regex, matching the same approach as Check 1b (GH#19140).
# Avoids the --limit 1 correctness bug where a false-positive first
# result from GitHub full-text search would mask the real matching PR.
# The "#NNN in:body" query finds candidates; the closing-keyword regex
# post-filter eliminates false positives (e.g. version strings like
# "v3.5.670" matching issue #670).
#
# Args: $1 = issue number, $2 = repo slug
# Returns: exit 0 if a merged PR closes this issue (prints reason), exit 1 if none
#######################################
_has_open_pr_check_merged_keywords() {
	local issue_number="$1"
	local repo_slug="$2"

	local pr_json match_pr
	local lookup_rc=0
	# Fetch up to 20 merged PRs mentioning the issue in the body; body is
	# included in this single request to avoid separate gh pr view calls.
	pr_json=$(_ddpr_read_json_array gh pr list --repo "$repo_slug" --state merged \
		--search "#${issue_number} in:body" --limit 20 \
		--json number,body,mergedAt 2>/dev/null) || lookup_rc=$?
	if [[ "$lookup_rc" -ne 0 ]]; then
		_ddpr_emit_lookup_uncertain "merged_body" "$issue_number" "$repo_slug" "$lookup_rc"
		return 0
	fi

	# Match: closing keyword + optional whitespace + #NNN or owner/repo#NNN
	# followed by a non-word char or end-of-string (GH#18641 semantics).
	local close_pattern matches_json
	close_pattern=$(_ddpr_closing_keyword_pattern "$issue_number")

	matches_json=$(printf '%s' "$pr_json" | jq -c --arg pattern "$close_pattern" \
		'[.[] | select(.body // "" | test($pattern; "i")) | {number, mergedAt}]' \
		2>/dev/null) || {
		_ddpr_emit_lookup_uncertain "merged_body" "$issue_number" "$repo_slug" "$_DDPR_LOOKUP_RC_RESPONSE_INVALID"
		return 0
	}
	[[ "$matches_json" != "[]" ]] || return 1

	# GH#33071: a merge before the issue's latest reopen belongs to an earlier
	# lifecycle (for example a file-size-debt issue reopened by the large-file
	# gate) and must not block the reopened work forever.
	match_pr=$(_ddpr_first_merge_after_reopen "$issue_number" "$repo_slug" "$matches_json") || lookup_rc=$?
	if [[ "$lookup_rc" -ne 0 ]]; then
		_ddpr_emit_lookup_uncertain "merged_body_reopen" "$issue_number" "$repo_slug" "$lookup_rc"
		return 0
	fi

	if [[ -n "$match_pr" ]]; then
		printf 'merged PR #%s references issue #%s via keyword\n' "$match_pr" "$issue_number"
		return 0
	fi
	printf 'REOPENED_AFTER_MERGE: merged closing PRs for issue #%s predate its latest reopen — allowing dispatch\n' \
		"$issue_number" >&2
	return 1
}

#######################################
# has_open_pr Check 3: Task-ID title match on merged PRs.
#
# GH#18041 (t1957): When a merged PR matches by task ID, verify it actually
# targets the same issue. A task ID collision (counter reset, fabricated ID)
# produces a merged PR for a *different* issue — blocking dispatch forever.
#
# GH#18641 (planning-only awareness): The framework convention uses
# `For #NNN` / `Ref #NNN` in planning-only PR bodies (briefs, TODO entries,
# research docs) so the brief PR does NOT auto-close the real implementation
# issue. The previous bare `#NNN` body-reference check treated those as
# dispatch blockers, creating a deadlock: every brief PR permanently
# blocked dispatch on its own follow-up implementation issue.
#
# Semantic: a merged PR whose title matches the task ID blocks dispatch ONLY
# if the body contains a closing-keyword reference to the specific issue
# number (the same pattern used by Check 2 and by GitHub's own auto-close
# logic). Planning references (`For #`, `Ref #`) and unrelated-issue
# collisions both fall through to "allow dispatch".
#
# Args: $1 = issue number, $2 = repo slug, $3 = issue title
# Returns: exit 0 if a merged PR closes this issue (prints reason), exit 1 otherwise
#######################################
_has_open_pr_check_task_id_title() {
	local issue_number="$1"
	local repo_slug="$2"
	local issue_title="$3"

	local task_id
	task_id=$(printf '%s' "$issue_title" | grep -oE 't[0-9]+(\.[0-9]+)*' | sed -n '1p' || true)
	[[ -z "$task_id" ]] && return 1

	local query pr_json pr_count pr_number
	local lookup_rc=0
	query="${task_id} in:title"
	# Fetch number+body in one request to avoid a separate gh pr view call (GH#19124)
	pr_json=$(_ddpr_read_json_array gh pr list --repo "$repo_slug" --state merged --search "$query" --limit 1 --json number,body,mergedAt 2>/dev/null) || lookup_rc=$?
	if [[ "$lookup_rc" -ne 0 ]]; then
		_ddpr_emit_lookup_uncertain "$_DDPR_LOOKUP_SCOPE_TASK_ID_TITLE" "$issue_number" "$repo_slug" "$lookup_rc"
		return 0
	fi
	pr_count=$(printf '%s' "$pr_json" | jq 'length' 2>/dev/null) || {
		_ddpr_emit_lookup_uncertain "$_DDPR_LOOKUP_SCOPE_TASK_ID_TITLE" "$issue_number" "$repo_slug" "$_DDPR_LOOKUP_RC_RESPONSE_INVALID"
		return 0
	}
	if [[ ! "$pr_count" =~ ^[0-9]+$ ]]; then
		_ddpr_emit_lookup_uncertain "$_DDPR_LOOKUP_SCOPE_TASK_ID_TITLE" "$issue_number" "$repo_slug" "$_DDPR_LOOKUP_RC_RESPONSE_INVALID"
		return 0
	fi
	[[ "$pr_count" -eq 0 ]] && return 1

	pr_number=$(printf '%s' "$pr_json" | jq -r '.[0].number // empty' 2>/dev/null)
	if [[ -z "$pr_number" ]]; then
		printf 'merged PR found by task id %s in title\n' "$task_id"
		return 0
	fi

	# Use the body already fetched in the initial gh pr list request and verify
	# it contains a closing-keyword reference to OUR specific issue number.
	# This mirrors the pattern in Check 2 and is the single source of truth for
	# "this PR closed this issue": if GitHub would auto-close it, we block;
	# otherwise we allow dispatch.
	local merged_pr_body
	merged_pr_body=$(printf '%s' "$pr_json" | jq -r '.[0].body // empty' 2>/dev/null)
	local close_pattern_check3=""
	close_pattern_check3=$(_ddpr_closing_keyword_pattern "$issue_number")
	if grep -iqE "$close_pattern_check3" <<<"$merged_pr_body"; then
		# GH#33071: same reopen-lifecycle rule as Check 2.
		local blocking_pr=""
		blocking_pr=$(_ddpr_first_merge_after_reopen "$issue_number" "$repo_slug" \
			"$(printf '%s' "$pr_json" | jq -c '[.[0] | {number, mergedAt}]' 2>/dev/null)") || lookup_rc=$?
		if [[ "$lookup_rc" -ne 0 ]]; then
			_ddpr_emit_lookup_uncertain "$_DDPR_LOOKUP_SCOPE_TASK_ID_TITLE" "$issue_number" "$repo_slug" "$lookup_rc"
			return 0
		fi
		if [[ -n "$blocking_pr" ]]; then
			printf 'merged PR #%s found by task id %s in title\n' "$pr_number" "$task_id"
			return 0
		fi
		printf 'REOPENED_AFTER_MERGE: merged PR #%s (task id %s) predates the latest reopen of issue #%s — allowing dispatch\n' \
			"$pr_number" "$task_id" "$issue_number" >&2
		return 1
	fi

	# The merged PR has the same task ID but does NOT close issue
	# #${issue_number} via a closing keyword. Two valid cases fall
	# through here: (a) task-ID collision (different issue), and
	# (b) planning-only brief (For #NNN / Ref #NNN body reference).
	# Both cases allow dispatch — the real implementation is not done.
	printf 'NO_CLOSE_REF: merged PR #%s has task id %s but does not close issue #%s via closing keyword — allowing dispatch\n' \
		"$pr_number" "$task_id" "$issue_number" >&2
	return 1
}

#######################################
# has_open_pr Check 4: merged implementation PR for superseded/consolidated issue.
#
# Consolidated worker specs can supersede an older issue after implementation
# already landed against that older issue using `For #NNN` (parent/phase style),
# leaving the new consolidated issue open and dispatchable. When the current
# issue body explicitly says it supersedes/consolidates another issue, treat a
# merged, non-planning PR referencing every related issue as dispatch-blocking
# evidence, but only when the successor has no substantive scope beyond those
# canonical markers. This is intentionally a dispatch dedup signal only; issue
# closers must still run their own verification before closing anything.
#
# Args: $1 = issue number, $2 = repo slug
# Returns: exit 0 if merged related-issue PR evidence exists, exit 1 otherwise
#######################################
_has_open_pr_check_superseded_issue_pr() {
	local issue_number="$1"
	local repo_slug="$2"
	local issue_body=""
	# Operational children describe how to create a consolidated spec and inline
	# arbitrary historical text; they are not consolidated specs themselves.
	_ddpr_is_consolidation_task && return 1
	issue_body=$(_ddpr_issue_body_from_meta)
	[[ -n "$issue_body" ]] || return 1
	_ddpr_successor_scope_is_fully_inherited "$issue_body" || return 1

	local related_refs=""
	related_refs=$(_ddpr_superseded_issue_refs "$issue_body" | sort -un)
	[[ -n "$related_refs" ]] || return 1

	local related_issue="" pr_json="" match_pr=""
	local first_issue="" first_pr="" coverage="" coverage_count=0
	local lookup_rc=0
	while IFS= read -r related_issue; do
		[[ "$related_issue" =~ ^[0-9]+$ ]] || continue
		[[ "$related_issue" != "$issue_number" ]] || return 1

		lookup_rc=0
		match_pr=""
		pr_json=$(_ddpr_read_json_array gh pr list --repo "$repo_slug" --state merged \
			--search "#${related_issue}" --limit 20 \
			--json number,title,body,author 2>/dev/null) || lookup_rc=$?
		if [[ "$lookup_rc" -ne 0 ]]; then
			_ddpr_emit_lookup_uncertain "superseded_issue" "$issue_number" "$repo_slug" "$lookup_rc"
			return 0
		fi

		local ref_pattern="(^|[^0-9])#${related_issue}([^0-9]|$)|GH#${related_issue}([^0-9]|$)"
		local planning_pattern="planning-only|pure planning|brief-only|brief for|files the brief|no code changes"
		local bump_title_pattern="^(chore(\\([^)]*\\))?:[[:space:]]+)?bump[[:space:]]+(.+[[:space:]]+from[[:space:]]+.+[[:space:]]+to[[:space:]]+.+|the[[:space:]]+.+[[:space:]]+group([[:space:]]+.*)?)$"
		match_pr=$(printf '%s' "$pr_json" | jq -r \
			--arg ref_pattern "$ref_pattern" \
			--arg planning_pattern "$planning_pattern" \
			--arg bump_title_pattern "$bump_title_pattern" '
			[
				.[] |
				(.title // "") as $title |
				(.body // "") as $body |
				(.author.login // "") as $author |
				select(
					(($title | test($ref_pattern; "i")) or ($body | test($ref_pattern; "i"))) and
					((($title + "\n" + $body) | test($planning_pattern; "i")) | not) and
					((
						(($author | ascii_downcase) | IN("dependabot[bot]", "app/dependabot", "renovate[bot]", "app/renovate")) and
						($title | test($bump_title_pattern; "i"))
					) | not))
			] | .[0].number // empty' 2>/dev/null) || {
			_ddpr_emit_lookup_uncertain "superseded_issue" "$issue_number" "$repo_slug" "$_DDPR_LOOKUP_RC_RESPONSE_INVALID"
			return 0
		}

		# One uncovered component means the successor is still dispatchable.
		[[ -n "$match_pr" ]] || return 1
		coverage_count=$((coverage_count + 1))
		[[ -n "$first_issue" ]] || first_issue="$related_issue"
		[[ -n "$first_pr" ]] || first_pr="$match_pr"
		coverage="${coverage}${coverage:+, }PR #${match_pr} for #${related_issue}"
	done <<<"$related_refs"

	[[ "$coverage_count" -gt 0 ]] || return 1
	if [[ "$coverage_count" -eq 1 ]]; then
		printf 'merged PR #%s references superseded issue #%s for consolidated issue #%s\n' \
			"$first_pr" "$first_issue" "$issue_number"
	else
		printf 'merged PR coverage (%s) satisfies all superseded issues for consolidated issue #%s\n' \
			"$coverage" "$issue_number"
	fi
	return 0
}

#######################################
# Check whether an issue already has merged PR evidence.
#
# IMPORTANT: This function returns exit 0 for BOTH open and merged PRs
# that reference the issue. This is correct for dispatch dedup (any PR
# blocks re-dispatch), but callers that close issues MUST independently
# verify mergedAt before acting — an open PR means work in progress,
# not work complete. See GH#17871 for the bug this caused.
#
# Args:
#   $1 = issue number
#   $2 = repo slug (owner/repo)
#   $3 = issue title (optional; used for task-id fallback)
# Returns:
#   exit 0 if PR evidence exists or any lookup is uncertain (do NOT dispatch)
#   exit 1 if every lookup completed and no PR evidence exists (safe to dispatch)
# Outputs:
#   evidence reason, or sanitized PR_LOOKUP_RESULT=uncertain diagnostics
# CALLERS: For issue closing, verify mergedAt after this returns 0.
#######################################
# Map the denial-cache check to a lookup rc: 1 = no denial (proceed),
# keychain-unavailable or commit-permission rc = uncertain.
_ddpr_denial_lookup_rc() {
	local repo_slug="$1"
	local cache_rc=0
	_ddpr_commit_denial_cache check "$repo_slug" || cache_rc=$?
	if [[ "$cache_rc" -eq "$_DDPR_CACHE_RC_KEYCHAIN_UNAVAILABLE" ]]; then
		return "$_DDPR_LOOKUP_RC_KEYCHAIN_UNAVAILABLE"
	fi
	if [[ "$cache_rc" -eq 0 ]]; then
		return "$_DDPR_LOOKUP_RC_COMMIT_PERMISSION"
	fi
	return 1
}

#######################################
# GH#38101: per-check sub-stage timing for has_open_pr. Records only when the
# dispatcher hands over its stage context (AIDEVOPS_DISPATCH_STAGE_ISSUE and
# AIDEVOPS_DISPATCH_STAGE_REPO); every other caller runs untimed and unchanged.
# Returns: 0 when dispatch-stage-instrument.sh sub-stage recording is available
#######################################
_ddpr_load_stage_instrument() {
	[[ "${AIDEVOPS_DISPATCH_STAGE_ISSUE:-}" =~ ^[0-9]+$ && -n "${AIDEVOPS_DISPATCH_STAGE_REPO:-}" ]] || return 1
	declare -F _ds_substage_run >/dev/null 2>&1 && return 0
	local ddpr_lib_dir="${BASH_SOURCE[0]%/*}"
	[[ "$ddpr_lib_dir" != "${BASH_SOURCE[0]}" ]] || ddpr_lib_dir="."
	[[ -f "${ddpr_lib_dir}/dispatch-stage-instrument.sh" ]] || return 1
	# shellcheck source=./dispatch-stage-instrument.sh
	source "${ddpr_lib_dir}/dispatch-stage-instrument.sh" || return 1
	declare -F _ds_substage_run >/dev/null 2>&1 || return 1
	return 0
}

#######################################
# Run one has_open_pr check, timed as dedup.layer4.<name> when enabled.
# Output and exit status pass through unchanged. Locals use a _ddpr_tc_
# prefix so checks reading caller-scoped variables see no shadowing.
# Args: check name, timing flag (1 = record), function and arguments
#######################################
_ddpr_timed_check() {
	local _ddpr_tc_name="$1"
	local _ddpr_tc_timed="$2"
	shift 2
	local _ddpr_tc_rc=0
	if [[ "$_ddpr_tc_timed" == "1" ]]; then
		_ds_substage_run "dedup.layer4.${_ddpr_tc_name}" "$@" || _ddpr_tc_rc=$?
		return "$_ddpr_tc_rc"
	fi
	"$@" || _ddpr_tc_rc=$?
	return "$_ddpr_tc_rc"
}

#######################################
# Run one check and write its output to a file only when it succeeds.
# Launched in the background by _has_open_pr_run_checks.
# Args: output file, check name, timing flag, function and arguments
#######################################
_ddpr_spawn_check() {
	local _ddpr_sc_out="$1" _ddpr_sc_name="$2" _ddpr_sc_timed="$3"
	shift 3
	local _result=""
	# Stderr stays private to the temp dir; has_open_pr replays only known
	# diagnostic prefixes, never raw gh error text (GH#38124).
	_result=$(_ddpr_timed_check "$_ddpr_sc_name" "$_ddpr_sc_timed" "$@" 2>"${_ddpr_sc_out}.err") &&
		printf '%s' "$_result" >"$_ddpr_sc_out" || true
	return 0
}

# Replay only check-0 unlinked-draft diagnostics to the caller's stderr.
# Args: $1 = has_open_pr temp dir
_ddpr_replay_diagnostics() {
	local _ddpr_rd_file="${1}/check0.out.err" _ddpr_rd_line=""
	[[ -f "$_ddpr_rd_file" ]] || return 0
	while IFS= read -r _ddpr_rd_line; do
		if [[ "$_ddpr_rd_line" == "${_DDPR_UNLINKED_PREFIX}"* ]]; then
			printf '%s\n' "$_ddpr_rd_line" >&2
		fi
	done <"$_ddpr_rd_file"
	return 0
}

#######################################
# Launch the six has_open_pr checks in parallel and wait for all of them.
# Each successful check writes its output to <dir>/check*.out. GH#38101:
# under a dispatch context each check and the whole block are timed
# sub-stages, so the dominant layer-4 cost is measurable.
# Args: output dir, issue number, repo slug, issue title
#######################################
_has_open_pr_run_checks() {
	local _ddpr_rc_dir="$1" _ddpr_rc_issue="$2" _ddpr_rc_repo="$3" _ddpr_rc_title="$4"
	local _ddpr_rc_timed=0 _ddpr_rc_t0="" _ddpr_rc_pid=""
	local -a _ddpr_rc_pids=()
	if _ddpr_load_stage_instrument; then
		_ddpr_rc_timed=1
		_ddpr_rc_t0=$(_ds_substage_start)
	fi
	_ddpr_spawn_check "${_ddpr_rc_dir}/check0.out" healthy_sibling "$_ddpr_rc_timed" \
		_has_open_pr_check_healthy_sibling "$_ddpr_rc_issue" "$_ddpr_rc_repo" &
	_ddpr_rc_pids+=("$!")
	_ddpr_spawn_check "${_ddpr_rc_dir}/check1.out" open_commits "$_ddpr_rc_timed" \
		_has_open_pr_check_open_commits "$_ddpr_rc_issue" "$_ddpr_rc_repo" &
	_ddpr_rc_pids+=("$!")
	_ddpr_spawn_check "${_ddpr_rc_dir}/check1b.out" open_body_keyword "$_ddpr_rc_timed" \
		_has_open_pr_check_open_body_keyword "$_ddpr_rc_issue" "$_ddpr_rc_repo" &
	_ddpr_rc_pids+=("$!")
	_ddpr_spawn_check "${_ddpr_rc_dir}/check2.out" merged_keywords "$_ddpr_rc_timed" \
		_has_open_pr_check_merged_keywords "$_ddpr_rc_issue" "$_ddpr_rc_repo" &
	_ddpr_rc_pids+=("$!")
	_ddpr_spawn_check "${_ddpr_rc_dir}/check3.out" task_id_title "$_ddpr_rc_timed" \
		_has_open_pr_check_task_id_title "$_ddpr_rc_issue" "$_ddpr_rc_repo" "$_ddpr_rc_title" &
	_ddpr_rc_pids+=("$!")
	_ddpr_spawn_check "${_ddpr_rc_dir}/check4.out" superseded_issue_pr "$_ddpr_rc_timed" \
		_has_open_pr_check_superseded_issue_pr "$_ddpr_rc_issue" "$_ddpr_rc_repo" &
	_ddpr_rc_pids+=("$!")
	for _ddpr_rc_pid in "${_ddpr_rc_pids[@]}"; do
		wait "$_ddpr_rc_pid" 2>/dev/null || true
	done
	[[ "$_ddpr_rc_timed" != "1" ]] || _ds_substage_record dedup.layer4.parallel_checks "$_ddpr_rc_t0"
	return 0
}

has_open_pr() {
	local issue_number="$1"
	local repo_slug="$2"
	local issue_title="${3:-}"

	if [[ ! "$issue_number" =~ ^[0-9]+$ ]] || [[ -z "$repo_slug" ]]; then
		return 1
	fi

	# A repository-wide evidence denial applies to every candidate, not just the
	# issue that discovered it. Do not repeat any admission scan during cooldown.
	local denial_rc=0
	_ddpr_denial_lookup_rc "$repo_slug" || denial_rc=$?
	if [[ "$denial_rc" -ne 1 ]]; then
		_ddpr_emit_lookup_uncertain "$_DDPR_LOOKUP_SCOPE_OPEN_COMMITS" "$issue_number" "$repo_slug" "$denial_rc"
		return 0
	fi

	# t3043: parallel checks reduce lookup latency; positive evidence still
	# blocks the candidate regardless of other completed reads.
	local _pr_tmpdir
	_pr_tmpdir=$(mktemp -d 2>/dev/null) || _pr_tmpdir="/tmp/pr-dedup-$$"
	mkdir -p "$_pr_tmpdir" 2>/dev/null || true
	local _DDPR_OPEN_SNAPSHOT_JSON="" _DDPR_OPEN_SNAPSHOT_REASON=""
	_ddpr_prepare_open_snapshot "$repo_slug" "$_pr_tmpdir" || true
	_ddpr_report_open_snapshot_route "$repo_slug"
	_has_open_pr_run_checks "$_pr_tmpdir" "$issue_number" "$repo_slug" "$issue_title"
	_ddpr_replay_diagnostics "$_pr_tmpdir"

	# Uncertainty takes precedence over positive evidence. A partial API view is
	# not sufficient to classify the block as an active claim or known PR.
	local _check_file _check_output
	for _check_file in "${_pr_tmpdir}/check0.out" "${_pr_tmpdir}/check1.out" "${_pr_tmpdir}/check1b.out" \
		"${_pr_tmpdir}/check2.out" "${_pr_tmpdir}/check3.out" "${_pr_tmpdir}/check4.out"; do
		if [[ -f "$_check_file" ]]; then
			_check_output=$(<"$_check_file") || _check_output=""
			if [[ "$_check_output" == *"$_DDPR_LOOKUP_RESULT_UNCERTAIN"* ]]; then
				printf '%s\n' "$_check_output"
				rm -rf "$_pr_tmpdir" 2>/dev/null || true
				return 0
			fi
		fi
	done

	# No lookup was uncertain; any remaining non-empty result is known PR
	# evidence and keeps the existing dispatch-block contract.
	for _check_file in "${_pr_tmpdir}/check0.out" "${_pr_tmpdir}/check1.out" "${_pr_tmpdir}/check1b.out" \
		"${_pr_tmpdir}/check2.out" "${_pr_tmpdir}/check3.out" "${_pr_tmpdir}/check4.out"; do
		if [[ -f "$_check_file" ]]; then
			_check_output=$(<"$_check_file") || _check_output=""
			if [[ -n "$_check_output" ]]; then
				printf '%s\n' "$_check_output"
				rm -rf "$_pr_tmpdir" 2>/dev/null || true
				return 0
			fi
		fi
	done

	rm -rf "$_pr_tmpdir" 2>/dev/null || true
	return 1
}
