#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# pulse-merge-author-checks.sh — PR Author Permission Helpers
# =============================================================================
# Author permission check helpers extracted from pulse-merge.sh (GH#21426)
# to bring the parent file below the 2000-line file-size-debt threshold.
#
# Covers three focused helpers:
#   - _is_collaborator_author      -- tests admin/maintain/write permission
#   - _is_owner_or_member_author   -- stricter: admin/maintain only (t2411)
#   - _check_interactive_pr_gates  -- draft + throughput preference gate (t2411)
#
# Usage: source "${SCRIPT_DIR}/pulse-merge-author-checks.sh"
#        (sourced by pulse-merge.sh immediately after shared-phase-filing.sh)
#
# Dependencies:
#   - gh CLI (GitHub API calls)
#   - jq (optional; for repos.json per-repo preferences)
#   - config_get (optional; provided by config-helper.sh in pulse-wrapper.sh)
#   - LOGFILE variable (set by pulse-merge.sh module defaults or orchestrator)
#
# Part of aidevops framework: https://aidevops.sh

# Apply strict mode only when executed directly (not when sourced)
[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

# Include guard
[[ -n "${_PULSE_MERGE_AUTHOR_CHECKS_LOADED:-}" ]] && return 0
_PULSE_MERGE_AUTHOR_CHECKS_LOADED=1

# Guard LOGFILE in case this sub-library is sourced standalone outside the
# pulse-merge.sh orchestrator bootstrap.
: "${LOGFILE:=${HOME}/.aidevops/logs/pulse.log}"
: "${REPOS_JSON:=${HOME}/.config/aidevops/repos.json}"
_INTERACTIVE_PR_BOOL_FALSE=false

if ! declare -F _gh_collaborator_permission_lookup >/dev/null 2>&1; then
	_PULSE_MERGE_AUTHOR_CHECKS_DIR="${BASH_SOURCE[0]%/*}"
	if [[ -f "${_PULSE_MERGE_AUTHOR_CHECKS_DIR}/github-app-auth-helper.sh" ]]; then
		# shellcheck source=./github-app-auth-helper.sh
		source "${_PULSE_MERGE_AUTHOR_CHECKS_DIR}/github-app-auth-helper.sh"
	fi
	if [[ -f "${_PULSE_MERGE_AUTHOR_CHECKS_DIR}/shared-gh-wrappers-rest-fallback.sh" ]]; then
		# shellcheck source=./shared-gh-wrappers-rest-fallback.sh
		source "${_PULSE_MERGE_AUTHOR_CHECKS_DIR}/shared-gh-wrappers-rest-fallback.sh"
	fi
	if [[ -f "${_PULSE_MERGE_AUTHOR_CHECKS_DIR}/shared-gh-collaborator-permission.sh" ]]; then
		# shellcheck source=./shared-gh-collaborator-permission.sh
		source "${_PULSE_MERGE_AUTHOR_CHECKS_DIR}/shared-gh-collaborator-permission.sh"
	fi
	unset _PULSE_MERGE_AUTHOR_CHECKS_DIR
fi

_PULSE_AUTHOR_PERMISSION_UNKNOWN="unknown"
_PULSE_AUTHOR_PERMISSION_LOOKUP_STATE="$_PULSE_AUTHOR_PERMISSION_UNKNOWN"
_PULSE_AUTHOR_PERMISSION_HTTP="$_PULSE_AUTHOR_PERMISSION_UNKNOWN"
_PULSE_AUTHOR_PERMISSION_VALUE="$_PULSE_AUTHOR_PERMISSION_UNKNOWN"
_PULSE_AUTHOR_PERMISSION_REASON="$_PULSE_AUTHOR_PERMISSION_UNKNOWN"

#######################################
# Record collaborator-permission lookup state for merge callers.
# Args: $1=state, $2=http-status, $3=permission-value(optional),
#       $4=failure/verdict reason(optional)
# Returns: 0 always.
#######################################
_pulse_author_permission_state_set() {
	local state="$1"
	local http_status="$2"
	local permission_value="${3:-$_PULSE_AUTHOR_PERMISSION_UNKNOWN}"
	local reason="${4:-$_PULSE_AUTHOR_PERMISSION_UNKNOWN}"
	_PULSE_AUTHOR_PERMISSION_REASON="$reason"
	_PULSE_AUTHOR_PERMISSION_LOOKUP_STATE="$state"
	_PULSE_AUTHOR_PERMISSION_HTTP="$http_status"
	_PULSE_AUTHOR_PERMISSION_VALUE="$permission_value"
	return 0
}

_pulse_author_permission_cache_key() {
	local repo_slug="$1"
	local author="$2"
	local safe_key=""
	safe_key=$(printf '%s|%s' "$repo_slug" "$author" | tr -c '[:alnum:]._-' '_')
	[[ -n "$safe_key" ]] || safe_key="empty"
	printf '%s' "$safe_key"
	return 0
}

#######################################
# Look up a PR author's repository permission via App-aware REST when available.
# #aidevops:trust-boundary — collaborator/maintainer trust checks must not
# collapse API lookup failures into confirmed non-collaborator results.
# Args: $1=author login, $2=repo slug, $3=optional output variable
# Output: permission level on lookup success.
# Returns: 0=lookup success, 2=lookup failure.
#######################################
_pulse_author_permission_lookup_uncached() {
	local author="$1"
	local repo_slug="$2"
	local out_var="${3:-}"
	local pulse_perm_value=""
	_pulse_author_permission_state_set "$_PULSE_AUTHOR_PERMISSION_UNKNOWN" "$_PULSE_AUTHOR_PERMISSION_UNKNOWN"
	if declare -F _gh_collaborator_permission_lookup >/dev/null 2>&1; then
		_gh_collaborator_permission_lookup "$repo_slug" "$author" pulse_perm_value
		local rc=$?
		local perm_reason="${AIDEVOPS_GH_COLLAB_PERMISSION_REASON:-$_PULSE_AUTHOR_PERMISSION_UNKNOWN}"
		if [[ "$rc" -ne 0 ]]; then
			_pulse_author_permission_state_set "failed" "${AIDEVOPS_GH_COLLAB_PERMISSION_HTTP:-$_PULSE_AUTHOR_PERMISSION_UNKNOWN}" "$_PULSE_AUTHOR_PERMISSION_UNKNOWN" "$perm_reason"
			return 2
		fi
		_pulse_author_permission_state_set "ok" "${AIDEVOPS_GH_COLLAB_PERMISSION_HTTP:-$_PULSE_AUTHOR_PERMISSION_UNKNOWN}" "$pulse_perm_value" "$perm_reason"
		if [[ -n "$out_var" ]]; then
			printf -v "$out_var" '%s' "$pulse_perm_value"
		else
			printf '%s\n' "$pulse_perm_value"
		fi
		return 0
	fi

	pulse_perm_value=$(gh api "/repos/${repo_slug}/collaborators/${author}/permission" \
		--jq '.permission // ""' 2>/dev/null) || {
		_pulse_author_permission_state_set "failed" "$_PULSE_AUTHOR_PERMISSION_UNKNOWN"
		return 2
	}
	_pulse_author_permission_state_set "ok" "$_PULSE_AUTHOR_PERMISSION_UNKNOWN" "$pulse_perm_value"
	if [[ -n "$out_var" ]]; then
		printf -v "$out_var" '%s' "$pulse_perm_value"
	else
		printf '%s\n' "$pulse_perm_value"
	fi
	return 0
}

_pulse_author_permission_lookup() {
	local author="$1"
	local repo_slug="$2"
	local out_var="${3:-}"
	local cache_dir="${AIDEVOPS_PULSE_AUTHOR_PERMISSION_CACHE_DIR:-}"
	local cache_file="" cache_key=""
	local cache_rc="" cache_state="" cache_http="" cache_value="" cache_reason=""
	local lookup_rc=0 lookup_value=""

	# #aidevops:trust-boundary — App identities are not user collaborators.
	# Classify both GraphQL and REST bot logins before cache/API access so a
	# malformed app/<name> REST route cannot strand Dependabot reconciliation.
	# This grants no trust: provenance and current-head approval gates still apply.
	case "$author" in
	app/* | *'[bot]')
		lookup_value="none"
		_pulse_author_permission_state_set "ok" "$_PULSE_AUTHOR_PERMISSION_UNKNOWN" "$lookup_value" "bot-author"
		if [[ -n "$out_var" ]]; then
			printf -v "$out_var" '%s' "$lookup_value"
		else
			printf '%s\n' "$lookup_value"
		fi
		return 0
		;;
	esac

	if [[ -n "$cache_dir" && -d "$cache_dir" ]]; then
		cache_key=$(_pulse_author_permission_cache_key "$repo_slug" "$author")
		cache_file="${cache_dir}/${cache_key}"
		if [[ -f "$cache_file" ]]; then
			{
				IFS= read -r cache_rc || cache_rc=""
				IFS= read -r cache_state || cache_state="$_PULSE_AUTHOR_PERMISSION_UNKNOWN"
				IFS= read -r cache_http || cache_http="$_PULSE_AUTHOR_PERMISSION_UNKNOWN"
				IFS= read -r cache_value || cache_value="$_PULSE_AUTHOR_PERMISSION_UNKNOWN"
				IFS= read -r cache_reason || cache_reason="$_PULSE_AUTHOR_PERMISSION_UNKNOWN"
			} <"$cache_file"
			[[ "$cache_rc" =~ ^[0-9]+$ ]] || cache_rc=2
			if [[ "$cache_rc" -eq 0 ]]; then
				_pulse_author_permission_state_set "$cache_state" "$cache_http" "$cache_value" "$cache_reason"
				if [[ -n "$out_var" ]]; then
					printf -v "$out_var" '%s' "$cache_value"
				else
					printf '%s\n' "$cache_value"
				fi
				return 0
			fi
			# Failed verdict: allow exactly one fresh retry per pass (bounds
			# API calls to 2 per author). The marker is created before the
			# retry so a second failure is served from cache afterwards.
			if [[ -e "${cache_file}.retried" ]] || ! : >"${cache_file}.retried" 2>/dev/null; then
				_pulse_author_permission_state_set "$cache_state" "$cache_http" "$cache_value" "$cache_reason"
				return 2
			fi
		fi
	fi

	_pulse_author_permission_lookup_uncached "$author" "$repo_slug" lookup_value
	lookup_rc=$?
	if [[ -n "$cache_file" ]]; then
		printf '%s\n%s\n%s\n%s\n%s\n' "$lookup_rc" "$_PULSE_AUTHOR_PERMISSION_LOOKUP_STATE" "$_PULSE_AUTHOR_PERMISSION_HTTP" "$_PULSE_AUTHOR_PERMISSION_VALUE" "$_PULSE_AUTHOR_PERMISSION_REASON" >"$cache_file"
	fi
	if [[ "$lookup_rc" -eq 0 ]]; then
		if [[ -n "$out_var" ]]; then
			printf -v "$out_var" '%s' "$lookup_value"
		else
			printf '%s\n' "$lookup_value"
		fi
		return 0
	fi
	return 2
}

#######################################
# Check if a PR author is a collaborator (admin/maintain/write).
# Args: $1=author login, $2=repo slug
# Returns: 0=collaborator, 1=not collaborator, 2=permission lookup failure
#######################################
_is_collaborator_author() {
	local author="$1"
	local repo_slug="$2"
	local perm=""
	_pulse_author_permission_lookup "$author" "$repo_slug" perm || return 2
	case "$perm" in
	admin | maintain | write) return 0 ;;
	esac
	return 1
}

#######################################
# Check if a PR author is an OWNER or org MEMBER (admin or maintain level).
# Stricter than _is_collaborator_author — does NOT accept write-only
# collaborators (outside contributors). Used by the origin:interactive
# auto-merge gate (t2411).
# Args: $1=author login, $2=repo slug
# Returns: 0=owner or member, 1=collaborator/not collaborator, 2=lookup failure
#######################################
_is_owner_or_member_author() {
	local author="$1"
	local repo_slug="$2"
	local perm=""
	_pulse_author_permission_lookup "$author" "$repo_slug" perm || return 2
	case "$perm" in
	admin | maintain) return 0 ;;
	esac
	return 1
}

#######################################
# Check whether a user/config boolean value is truthy.
# Args: $1=value
# Returns: 0=true, 1=false
#######################################
_interactive_pr_bool_enabled() {
	local value="$1"
	local lower
	lower=$(printf '%s' "$value" | tr '[:upper:]' '[:lower:]')
	case "$lower" in
	1 | true | yes | on) return 0 ;;
	esac
	return 1
}

#######################################
# Read the per-repo interactive PR auto-merge preference from repos.json.
# Args: $1=repo slug
# Output: true/false/empty
# Returns: 0 always (missing jq/file/key is treated as unset)
#######################################
_interactive_pr_repo_auto_merge_setting() {
	local repo_slug="$1"
	local repos_json="${REPOS_JSON:-${HOME}/.config/aidevops/repos.json}"
	local value=""

	if [[ ! -f "$repos_json" ]] || ! command -v jq >/dev/null 2>&1; then
		printf '%s\n' ""
		return 0
	fi
	value=$(jq -r --arg slug "$repo_slug" '
		first(.initialized_repos[]? | select(.slug == $slug) | .interactive_pr_auto_merge | select(. != null and . != "") | tostring) // empty
	' "$repos_json" 2>/dev/null) || value=""
	printf '%s\n' "$value"
	return 0
}

#######################################
# Read the global interactive PR auto-merge preference.
# Output: true/false
# Returns: 0 always (missing config helper defaults to false)
#######################################
_interactive_pr_global_auto_merge_setting() {
	local value="$_INTERACTIVE_PR_BOOL_FALSE"
	if type config_get >/dev/null 2>&1; then
		value=$(config_get "orchestration.interactive_pr_auto_merge" "$_INTERACTIVE_PR_BOOL_FALSE") || value="$_INTERACTIVE_PR_BOOL_FALSE"
	fi
	printf '%s\n' "$value"
	return 0
}

#######################################
# GH#42648/GH#43332: honor AIDEVOPS_WORKER_BRIEFED_AUTO_MERGE=0 (env or safe
# credentials.sh read) for origin:worker-takeover PRs across every caller.
# Args: $1=pr_number, $2=repo_slug
# Returns: 0=disabled, 1=enabled
#######################################
_interactive_pr_worker_takeover_disabled() {
	local pr_number="$1" repo_slug="$2"
	local flag_value="${AIDEVOPS_WORKER_BRIEFED_AUTO_MERGE:-}"
	if declare -F _worker_briefed_auto_merge_disabled >/dev/null 2>&1; then
		_worker_briefed_auto_merge_disabled "$pr_number" "$repo_slug"
		return $?
	fi
	if [[ -z "$flag_value" ]]; then
		local resolver_dir="${_PULSE_MERGE_DIR:-${SCRIPT_DIR:-${BASH_SOURCE[0]%/*}}}"
		if ! declare -F _aidevops_credential_file_value >/dev/null 2>&1 &&
			[[ -r "${resolver_dir}/secret-resolver.sh" ]]; then
			# shellcheck source=./secret-resolver.sh
			source "${resolver_dir}/secret-resolver.sh"
		fi
		if declare -F _aidevops_credential_file_value >/dev/null 2>&1; then
			flag_value=$(_aidevops_credential_file_value "AIDEVOPS_WORKER_BRIEFED_AUTO_MERGE" 2>/dev/null) || flag_value=""
		fi
	fi
	if [[ "${flag_value:-1}" == "0" ]]; then
		echo "[pulse-wrapper] Merge pass: skipping PR #${pr_number} in ${repo_slug} — AIDEVOPS_WORKER_BRIEFED_AUTO_MERGE=0 disables origin:worker-takeover auto-merge (GH#42648)" >>"$LOGFILE"
		return 0
	fi
	return 1
}

#######################################
# #aidevops:trust-boundary GH#43916: prove an origin:worker-takeover PR carries
# a live <!-- pulse-interactive-handover --> comment authored by a write-authorized
# collaborator. Labels alone never grant merge authority; API errors fail closed.
# Args: $1=pr_number, $2=repo_slug
# Returns: 0=verified handover comment present, 1=unverified or lookup failure
#######################################
_interactive_pr_takeover_handover_verified() {
	local pr_number="$1" repo_slug="$2"
	local comments_json="" authors="" author=""
	local marker="<!-- pulse-interactive-handover -->"
	[[ "$pr_number" =~ ^[1-9][0-9]*$ && -n "$repo_slug" ]] || return 1
	comments_json=$(gh api --paginate --slurp "repos/${repo_slug}/issues/${pr_number}/comments?per_page=100" 2>/dev/null) || return 1
	authors=$(printf '%s' "$comments_json" | jq -r --arg marker "$marker" '
		[arrays | flatten[] | objects
			| select(((.body // "") | strings | startswith($marker)))
			| (.user.login // "") | strings | select(length > 0)] | unique | .[]
	' 2>/dev/null) || return 1
	[[ -n "$authors" ]] || return 1
	while IFS= read -r author; do
		[[ -n "$author" ]] || continue
		if _is_collaborator_author "$author" "$repo_slug"; then
			return 0
		fi
	done <<<"$authors"
	return 1
}

#######################################
# #aidevops:trust-boundary GH#43916: confirm every native closing issue linked
# to a handed-over PR (body or sidebar, same-repo or cross-repo) has not been
# reclaimed interactively (status:claimed, lockdown no-auto-dispatch, or local
# claim stamp) and carries no blocking hold/opt-out label. A completed
# continuation worker's status:in-review + runner assignee remains eligible.
# Args: $1=pr_number, $2=repo_slug
# Returns: 0=clear, 1=reclaimed, held, closed, malformed, or lookup failure
#######################################
_interactive_pr_takeover_linked_issue_clear() {
	local pr_number="$1" repo_slug="$2"
	local refs_json="" refs_lines="" ref_repo="" ref_num="" stamp_path="" issue_meta=""
	refs_json=$(gh pr view "$pr_number" --repo "$repo_slug" --json closingIssuesReferences 2>/dev/null) || return 1
	refs_lines=$(printf '%s' "$refs_json" | jq -r '
		if (type != "object") or ((.closingIssuesReferences | type) != "array") then
			error("malformed_closing_refs")
		else
			.closingIssuesReferences
			| map(
				(.number | if (type == "number" and . == floor and . >= 1) then tostring else error("bad_number") end) as $n
				| ((.repository.owner.login? // "") + "/" + (.repository.name? // "")) as $r
				| if ($r | test("^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$")) then "\($r)\t\($n)" else error("missing_repo") end
			)
			| unique | .[]
		end
	' 2>/dev/null) || return 1
	[[ -n "$refs_lines" ]] || return 0
	while IFS=$'\t' read -r ref_repo ref_num; do
		[[ -n "$ref_repo" && "$ref_num" =~ ^[1-9][0-9]*$ ]] || return 1
		stamp_path="${CLAIM_STAMP_DIR:-$HOME/.aidevops/.agent-workspace/interactive-claims}/${ref_repo//\//-}-${ref_num}.json"
		[[ ! -f "$stamp_path" ]] || return 1
		issue_meta=$(gh api "repos/${ref_repo}/issues/${ref_num}" 2>/dev/null) || return 1
		printf '%s' "$issue_meta" | jq -e '
			type == "object" and
			.state == "open" and
			(.labels | type == "array") and
			(.labels | any((.name? // .) | strings | . == "status:claimed" or . == "no-takeover" or . == "no-auto-dispatch" or . == "hold-for-review" or . == "needs-maintainer-review") | not)
		' >/dev/null 2>&1 || return 1
	done <<<"$refs_lines"
	return 0
}

#######################################
# Check whether a comma-delimited label list contains an exact label name.
# Args: $1=labels_str, $2=label_name
# Returns: 0=present, 1=absent
#######################################
_interactive_pr_has_label() {
	local labels_str="$1" needle="$2"
	local wrapped=",${labels_str},"
	[[ "$wrapped" == *",${needle},"* ]]
}

#######################################
# #aidevops:trust-boundary GH#43916: allow a handed-over origin:interactive PR
# (origin:worker-takeover) through the default GH#23238 manual-merge gate once
# its continuation worker marks it ready, preserving every opt-out, kill switch,
# live handover provenance, and interactive-reclaim boundary.
# Args: $1=pr_number, $2=repo_slug, $3=labels_str
# Returns: 0=verified takeover allowed, 1=blocked
#######################################
_interactive_pr_verified_takeover_allowed() {
	local pr_number="$1" repo_slug="$2" labels_str="$3"
	local blocked_label=""
	_interactive_pr_has_label "$labels_str" "origin:worker-takeover" || return 1
	for blocked_label in no-takeover hold-for-review needs-maintainer-review external-contributor needs-review-fixes; do
		if _interactive_pr_has_label "$labels_str" "$blocked_label"; then
			return 1
		fi
	done
	[[ "${AIDEVOPS_INTERACTIVE_PR_HANDOVER_MODE:-enforce}" == "enforce" ]] || return 1
	if _interactive_pr_worker_takeover_disabled "$pr_number" "$repo_slug"; then
		return 1
	fi
	_interactive_pr_takeover_handover_verified "$pr_number" "$repo_slug" || return 1
	_interactive_pr_takeover_linked_issue_clear "$pr_number" "$repo_slug" || return 1
	echo "[pulse-wrapper] Merge pass: PR #${pr_number} in ${repo_slug} — verified origin:worker-takeover handover allows automated merge throughput (GH#43916)" >>"$LOGFILE"
	return 0
}

#######################################
# Check whether an origin:interactive PR is opted into merge throughput.
# Args: $1=pr_number, $2=repo_slug, $3=labels_str
# Returns: 0=allowed, 1=manual merge required
#######################################
_interactive_pr_auto_merge_allowed() {
	local pr_number="$1"
	local repo_slug="$2"
	local labels_str="$3"

	if _interactive_pr_has_label "$labels_str" "allow-auto-merge"; then
		echo "[pulse-wrapper] Merge pass: PR #${pr_number} in ${repo_slug} — allow-auto-merge label opts origin:interactive PR into automated merge throughput (GH#23238)" >>"$LOGFILE"
		return 0
	fi

	if [[ -n "${AIDEVOPS_INTERACTIVE_PR_AUTO_MERGE+x}" && -n "${AIDEVOPS_INTERACTIVE_PR_AUTO_MERGE:-}" ]]; then
		local env_value="${AIDEVOPS_INTERACTIVE_PR_AUTO_MERGE:-}"
		if _interactive_pr_bool_enabled "$env_value"; then
			echo "[pulse-wrapper] Merge pass: PR #${pr_number} in ${repo_slug} — AIDEVOPS_INTERACTIVE_PR_AUTO_MERGE opts origin:interactive PRs into automated merge throughput (GH#23238)" >>"$LOGFILE"
			return 0
		fi
		echo "[pulse-wrapper] Merge pass: skipping PR #${pr_number} in ${repo_slug} — AIDEVOPS_INTERACTIVE_PR_AUTO_MERGE=${env_value} requires manual merge for origin:interactive PRs (GH#23238)" >>"$LOGFILE"
		return 1
	fi

	local repo_value
	repo_value=$(_interactive_pr_repo_auto_merge_setting "$repo_slug")
	if [[ -n "$repo_value" ]]; then
		if _interactive_pr_bool_enabled "$repo_value"; then
			echo "[pulse-wrapper] Merge pass: PR #${pr_number} in ${repo_slug} — repos.json interactive_pr_auto_merge=true opts this repo into automated merge throughput (GH#23238)" >>"$LOGFILE"
			return 0
		fi
		echo "[pulse-wrapper] Merge pass: skipping PR #${pr_number} in ${repo_slug} — repos.json interactive_pr_auto_merge=${repo_value} requires manual merge for origin:interactive PRs (GH#23238)" >>"$LOGFILE"
		return 1
	fi

	local global_value
	global_value=$(_interactive_pr_global_auto_merge_setting)
	if _interactive_pr_bool_enabled "$global_value"; then
		echo "[pulse-wrapper] Merge pass: PR #${pr_number} in ${repo_slug} — orchestration.interactive_pr_auto_merge=true opts origin:interactive PRs into automated merge throughput (GH#23238)" >>"$LOGFILE"
		return 0
	fi

	if _interactive_pr_has_label "$labels_str" "origin:worker-takeover"; then
		if declare -F _interactive_pr_verified_takeover_allowed >/dev/null 2>&1 \
			&& _interactive_pr_verified_takeover_allowed "$pr_number" "$repo_slug" "$labels_str"; then
			return 0
		fi
		echo "[pulse-wrapper] Merge pass: skipping PR #${pr_number} in ${repo_slug} — origin:worker-takeover handover could not be verified or is blocked by policy (GH#43916)" >>"$LOGFILE"
		return 1
	fi

	if declare -F _interactive_pr_is_stale >/dev/null 2>&1 \
		&& _interactive_pr_is_stale "$pr_number" "$repo_slug"; then
		echo "[pulse-wrapper] Merge pass: PR #${pr_number} in ${repo_slug} — stale origin:interactive PR has no active claim; allowing automated merge throughput (GH#23425)" >>"$LOGFILE"
		return 0
	fi
	# CI repair runs after this policy gate. Give orphan PRs a work target here
	# too, then re-run ordinary issue/claim gates; tracking alone grants nothing.
	if declare -F _recover_interactive_pr_work_issue >/dev/null 2>&1 \
		&& _recover_interactive_pr_work_issue "$pr_number" "$repo_slug" >/dev/null \
		&& _interactive_pr_is_stale "$pr_number" "$repo_slug"; then
		return 0
	fi

	echo "[pulse-wrapper] Merge pass: skipping PR #${pr_number} in ${repo_slug} — origin:interactive PR requires manual merge by current preference (add allow-auto-merge, set repos.json interactive_pr_auto_merge=true, or set orchestration.interactive_pr_auto_merge=true) (GH#23238)" >>"$LOGFILE"
	return 1
}

# Refusal diagnostics are scheduling hints only, never handover authority.
# Persist per PR/gate so command substitutions and later passes share the limit.
_interactive_draft_handover_refused() {
	local pr_number="$1" repo_slug="$2" gate="$3"
	local state_file="" previous=0 now=0 temporary=""
	local ttl="${AIDEVOPS_MERGE_VERDICT_TTL_S:-1800}"
	if [[ "$pr_number" =~ ^[0-9]+$ && "$repo_slug" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ && "$gate" =~ ^[a-z0-9_-]+$ ]]; then
		state_file="${AIDEVOPS_MERGE_VERDICT_DIR:-${HOME}/.aidevops/.agent-workspace/state/merge-verdicts}/${repo_slug}/${pr_number}.handover-${gate}"
		now=$(date +%s)
		[[ "$ttl" =~ ^[0-9]+$ ]] || ttl=1800
		if [[ -f "$state_file" ]]; then
			read -r previous <"$state_file" || previous=0
		fi
		[[ "$previous" =~ ^[0-9]+$ ]] || previous=0
		if [[ "$previous" -gt 0 && "$now" -ge "$previous" && $((now - previous)) -lt "$ttl" ]]; then
			return 1
		fi
		if mkdir -p "${state_file%/*}" && temporary=$(mktemp "${state_file}.XXXXXX"); then
			printf '%s\n' "$now" >"$temporary"
			mv -f "$temporary" "$state_file" || rm -f "$temporary"
		fi
	fi
	printf '[pulse-wrapper] interactive-draft-handover: PR #%s refused: %s (repo %s)\n' "$pr_number" "$gate" "$repo_slug" >>"$LOGFILE"
	return 1
}

#######################################
# GH#39908: release the pulse tracking issue of a handed-over draft for the
# continuation worker. _recover_interactive_pr_work_issue creates it as bare
# status:blocked until linkage is verified; nothing else ever transitioned it,
# so the draft and its issue stayed parked. Only the issue this PR closes, with
# this PR's tracking marker, a collaborator author, no assignee, status:blocked
# as its only status, no hold label and no coordination history (a worker's
# own block is never undone here) becomes status:available + auto-dispatch.
# set_issue_status drops the blocked-owned needs-* companion.
#aidevops:trust-boundary — the marker, closing link and collaborator author
# are each verified live; labels on the PR alone grant nothing.
# Args: $1=pr_number, $2=repo_slug
# Returns: 0 released, 1 not applicable or failed
#######################################
_interactive_handover_release_tracking_issue() {
	local pr_number="$1"
	local repo_slug="$2"
	local issue="" issue_meta="" author="" comments=""
	local marker="<!-- pulse-interactive-tracking:${pr_number} -->"
	declare -F _extract_linked_issue >/dev/null 2>&1 || return 1
	declare -F set_issue_status >/dev/null 2>&1 || return 1
	issue=$(_extract_linked_issue "$pr_number" "$repo_slug") || return 1
	[[ "$issue" =~ ^[1-9][0-9]*$ ]] || return 1
	issue_meta=$(gh api "repos/${repo_slug}/issues/${issue}" 2>/dev/null) || return 1
	printf '%s' "$issue_meta" | jq -e --arg marker "$marker" '
		[.labels[]? | (.name? // .) | strings] as $names |
		.pull_request == null and .state == "open" and ((.body // "") | contains($marker)) and
		((.assignees // []) | length) == 0 and
		([$names[] | select(startswith("status:"))] == ["status:blocked"]) and
		([$names[] | select(test("^(hold-for-review|no-auto-dispatch|no-takeover|needs-maintainer-review|parent-task|persistent)$"))] | length) == 0
	' >/dev/null 2>&1 || return 1
	author=$(printf '%s' "$issue_meta" | jq -r '.user.login // empty')
	[[ -n "$author" ]] && _is_collaborator_author "$author" "$repo_slug" || return 1
	# Count coordination lines per page; any page with history refuses.
	comments=$(gh api --paginate "repos/${repo_slug}/issues/${issue}/comments?per_page=100" \
		--jq '[.[] | (.body // "") | split("\n")[] |
			select(test("^(DISPATCH_CLAIM |DISPATCH_LEASE |CLAIM_RELEASED |Dispatching worker|Interactive session claimed|Terminal blocker:)"))] | length' \
		2>/dev/null) || return 1
	[[ "$comments" =~ ^[0-9[:space:]]+$ && ! "$comments" =~ [1-9] ]] || return 1
	set_issue_status "$issue" "$repo_slug" available --add-label auto-dispatch >/dev/null || return 1
	echo "[pulse-wrapper] interactive-draft-handover: released tracking issue #${issue} for PR #${pr_number} in ${repo_slug} to status:available + auto-dispatch (GH#39908)" >>"$LOGFILE"
	return 0
}

#######################################
# GH#39158: Hand a stale origin:interactive DRAFT PR to the worker pipeline.
# Mirrors the non-draft stale path (GH#23425): orphan drafts get a tracking
# issue via _recover_interactive_pr_work_issue, then _interactive_pr_is_stale
# decides, then _interactive_pr_trigger_handover (idempotent) applies
# origin:worker-takeover. The PR stays draft and is never merged here.
# GH#39908: a confirmed (or earlier) handover also releases the pulse
# tracking issue, so dispatch dedup reports the draft as WORKER_DRAFT_CHECKPOINT
# and pr-checkpoint-continuation-helper.sh dispatch-stalled admits it once on
# the handover evidence; that continuation worker decides readiness.
# hold-for-review / no-takeover and fresh drafts are left untouched.
# Args: $1=pr_number, $2=repo_slug, $3=labels_str
# Returns: 0 if handover confirmed, 1 otherwise
#######################################
_interactive_draft_pr_try_handover() {
	local pr_number="$1"
	local repo_slug="$2"
	local labels_str="$3"

	# Opted out: nothing to do. Already handed over: only finish the release.
	local wrapped=","
	wrapped+="${labels_str},"
	case "$wrapped" in
	*,hold-for-review,*) _interactive_draft_handover_refused "$pr_number" "$repo_slug" hold-for-review; return 1 ;;
	*,no-takeover,*) _interactive_draft_handover_refused "$pr_number" "$repo_slug" no-takeover; return 1 ;;
	*,origin:worker-takeover,*)
		_interactive_handover_release_tracking_issue "$pr_number" "$repo_slug" || true
		return 1
		;;
	esac
	declare -F _interactive_pr_is_stale >/dev/null 2>&1 || { _interactive_draft_handover_refused "$pr_number" "$repo_slug" stale-helper-unavailable; return 1; }
	declare -F _interactive_pr_trigger_handover >/dev/null 2>&1 || { _interactive_draft_handover_refused "$pr_number" "$repo_slug" handover-helper-unavailable; return 1; }

	if ! _interactive_pr_is_stale "$pr_number" "$repo_slug"; then
		# Orphan drafts (no closing issue link) need a tracking issue first.
		declare -F _recover_interactive_pr_work_issue >/dev/null 2>&1 || { _interactive_draft_handover_refused "$pr_number" "$repo_slug" recovery-helper-unavailable; return 1; }
		# Recovery emits its own precise refusal; do not mask it with a second gate.
		_recover_interactive_pr_work_issue "$pr_number" "$repo_slug" >/dev/null || return 1
		_interactive_pr_is_stale "$pr_number" "$repo_slug" || { _interactive_draft_handover_refused "$pr_number" "$repo_slug" "${_INTERACTIVE_PR_STALE_REFUSAL:-linked-issue-staleness-or-claim}"; return 1; }
	fi

	_interactive_pr_trigger_handover "$pr_number" "$repo_slug" "stale interactive draft PR (GH#39158)" || { _interactive_draft_handover_refused "$pr_number" "$repo_slug" takeover-not-confirmed; return 1; }
	_interactive_handover_release_tracking_issue "$pr_number" "$repo_slug" || true
	return 0
}

#######################################
# Check origin:interactive-specific gates (t2411): draft status, the
# hold-for-review opt-out label, and the default manual-merge policy. Called
# from _check_pr_merge_gates when the PR carries origin:interactive. These
# checks apply regardless of author role — OWNER, MEMBER, and COLLABORATOR
# interactive PRs are all held for human merge unless explicitly opted into
# automation.
#
# Args: $1=pr_number, $2=repo_slug, $3=labels_str, $4=is_draft
# Returns: 0=gates pass (continue to review bot gate), 1=blocked (skip PR)
#######################################
_check_interactive_pr_gates() {
	local pr_number="$1"
	local repo_slug="$2"
	local labels_str="$3"
	local is_draft="$4"

	if [[ "$is_draft" == "true" ]]; then
		# GH#39158: a stale draft (no live claim, idle past the handover window)
		# is handed to the worker pipeline; the worker decides readiness.
		_interactive_draft_pr_try_handover "$pr_number" "$repo_slug" "$labels_str" || true
		echo "[pulse-wrapper] Merge pass: skipping PR #${pr_number} in ${repo_slug} — origin:interactive draft PR not eligible for auto-merge (t2411)" >>"$LOGFILE"
		return 1
	fi
	if _interactive_pr_has_label "$labels_str" "hold-for-review"; then
		echo "[pulse-wrapper] Merge pass: skipping PR #${pr_number} in ${repo_slug} — origin:interactive PR has hold-for-review opt-out label (t2411)" >>"$LOGFILE"
		return 1
	fi
	if ! _interactive_pr_auto_merge_allowed "$pr_number" "$repo_slug" "$labels_str"; then
		return 1
	fi
	return 0
}
