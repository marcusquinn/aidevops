#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# shellcheck disable=SC2034
# =============================================================================
# Worktree Clean Library — Remote refresh and PR/merge proof caches
# =============================================================================
# Sub-library of worktree-clean-lib.sh (file-size-debt split, GH#41654).
# Source worktree-clean-lib.sh, not this file directly.
#
# Part of aidevops framework: https://aidevops.sh

[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

# Include guard
[[ -n "${_WORKTREE_CLEAN_LIB_PROOF_LOADED:-}" ]] && return 0
_WORKTREE_CLEAN_LIB_PROOF_LOADED=1
_WT_CLEAN_PROOF_TRUE="true"
_WT_CLEAN_REASON_GH_UNAVAILABLE="unknown:gh-unavailable"
_WT_CLEAN_REASON_REPO_SLUG_UNAVAILABLE="unknown:repo-slug-unavailable"

# Run one native Git remote-refresh command under the GH#18979 10-second cap,
# so a hung remote cannot stall the pulse cleanup cycle. Output is discarded:
# callers of _clean_fetch_remotes capture its stdout as their result.
# Without timeout_sec (shared-constants.sh) nothing runs: fail closed.
# Args: $1=native git path, $2..=git arguments
# Returns: the git exit code; 124 on timeout; 1 when no bounded runner exists
_clean_remote_git_bounded() {
	local real_git="$1"
	shift
	declare -F timeout_sec >/dev/null 2>&1 || return 1
	GIT_TERMINAL_PROMPT=0 timeout_sec 10 "$real_git" "$@" >/dev/null 2>&1
	return $?
}

# Refresh remote branch existence for remote-deleted detection.
# Prints a report: line 1 is "true" when remote state is unknown for the whole
# repository (native Git unavailable, or no remote could be pruned), otherwise
# "false"; each further line names one remote whose prune failed. Prints
# warnings for failed remotes. Returns 0 always.
# Args: $1=default branch (optional; its remote-tracking ref is refreshed)
# Usage: report=$(_clean_fetch_remotes "$default_branch"); _clean_apply_fetch_report "$report"
#
# GH#39990: one permanently failing mirror used to make the whole repository
# "unknown", disabling remote-deleted cleanup there indefinitely. A failed
# remote keeps its stale tracking refs (conservative: branches look present),
# so only branches whose upstream is that remote lose the classification; see
# _clean_branch_upstream_remote_refreshed.
#
# GH#39980: `git remote prune` reads only the remote's ref advertisement. The
# former `git fetch --prune <remote>` downloaded the objects of every new head
# (worker branches and the issue-archive orphan branch) under the 10s cap. On
# a large repository it was killed mid-transfer on most passes, and each kill
# left a multi-MB objects/pack/tmp_pack_* file that the next pass downloaded
# again. Remote-deleted detection needs only ref existence; a targeted fetch of
# the default branch keeps remote-tracking containment proof current.
_clean_fetch_remotes() {
	local default_branch="${1:-}"
	local state_unknown=false
	local remote
	local real_git=""
	local refresh_rc=0
	local failed_remotes=""
	local refreshed_count=0
	# GH#37342: the pulse PATH leads with the canonical Git shim, which refuses
	# `fetch` in a canonical checkout, so every pass reported remote state as
	# unknown. Refreshing remote-tracking refs is framework maintenance: use the
	# audited native-Git resolver, and fail closed when it is unavailable.
	if declare -F _worktree_cleanup_real_git >/dev/null 2>&1; then
		real_git=$(_worktree_cleanup_real_git) || real_git=""
	fi
	for remote in $(git remote 2>/dev/null); do
		if [[ -z "$real_git" ]]; then
			echo -e "${YELLOW}Warning: native Git unavailable; cannot refresh $remote; skipping remote-deleted cleanup checks${NC}" >&2
			state_unknown=true
			continue
		fi
		refresh_rc=0
		_clean_remote_git_bounded "$real_git" remote prune "$remote" || refresh_rc=$?
		if [[ "$refresh_rc" -ne 0 ]]; then
			echo -e "${YELLOW}Warning: failed to refresh $remote (rc=${refresh_rc})${NC}" >&2
			failed_remotes="${failed_remotes}${failed_remotes:+$'\n'}${remote}"
			continue
		fi
		refreshed_count=$((refreshed_count + 1))
		[[ -n "$default_branch" ]] || continue
		git show-ref --verify --quiet "refs/remotes/${remote}/${default_branch}" 2>/dev/null || continue
		refresh_rc=0
		_clean_remote_git_bounded "$real_git" fetch --quiet --no-tags --no-write-fetch-head "$remote" \
			"+refs/heads/${default_branch}:refs/remotes/${remote}/${default_branch}" || refresh_rc=$?
		if [[ "$refresh_rc" -ne 0 ]]; then
			# Non-fatal: a stale default ref only withholds containment proof.
			echo -e "${YELLOW}Warning: failed to refresh ${remote}/${default_branch} (rc=${refresh_rc}); containment proof uses the existing ref${NC}" >&2
		fi
	done
	if [[ -n "$failed_remotes" ]]; then
		if [[ "$refreshed_count" -eq 0 ]]; then
			state_unknown=true
			echo -e "${YELLOW}Warning: no remote could be refreshed; skipping remote-deleted cleanup checks${NC}" >&2
		else
			echo -e "${YELLOW}Warning: remote-deleted cleanup skips branches whose upstream is: ${failed_remotes//$'\n'/, } (other remotes refreshed)${NC}" >&2
		fi
	fi
	printf '%s\n' "$state_unknown"
	[[ "$state_unknown" == "$_WT_CLEAN_BOOL_TRUE" || -z "$failed_remotes" ]] || printf '%s\n' "$failed_remotes"
	return 0
}

# Apply a _clean_fetch_remotes report in the caller's shell. Sets
# _WT_CLEAN_REMOTE_STATE_UNKNOWN ("true"/"false"; anything unparsable fails
# closed to "true") and _WT_CLEAN_FAILED_REMOTES (newline-separated names).
# Args: $1=report text
_clean_apply_fetch_report() {
	local report="${1:-}"
	local state="${report%%$'\n'*}"
	_WT_CLEAN_FAILED_REMOTES=""
	case "$state" in
	true | false) ;;
	*) state=true ;;
	esac
	if [[ "$state" == "$_WT_CLEAN_BOOL_FALSE" && "$report" == *$'\n'* ]]; then
		_WT_CLEAN_FAILED_REMOTES="${report#*$'\n'}"
	fi
	_WT_CLEAN_REMOTE_STATE_UNKNOWN="$state"
	return 0
}

# GH#39990: remote-deleted proof requires that the branch's upstream remote
# refreshed this pass. A branch without an upstream relies on tracking refs,
# and a failed remote's refs are not pruned, so absence there still came from
# a refreshed remote. A local upstream (".") is not remote evidence: only the
# ready branch cache separates its tracking-ref evidence from the config, so
# the uncached path fails closed. A config read error fails closed.
# Args: $1=branch name
# Returns: 0 when remote-deleted evidence is trustworthy, 1 otherwise
_clean_branch_upstream_remote_refreshed() {
	local wt_branch="$1"
	local upstream_remote=""
	local config_rc=0
	upstream_remote=$(git config --get "branch.${wt_branch}.remote" 2>/dev/null) || config_rc=$?
	if [[ "$config_rc" -eq 1 ]]; then
		return 0
	fi
	[[ "$config_rc" -eq 0 && -n "$upstream_remote" ]] || return 1
	if [[ "$upstream_remote" == "." ]]; then
		[[ "${_WT_CLEAN_REMOTE_BRANCH_CACHE_READY:-}" == "$_WT_CLEAN_BOOL_TRUE" ]] || return 1
		return 0
	fi
	[[ -n "${_WT_CLEAN_FAILED_REMOTES:-}" ]] || return 0
	_clean_branch_list_contains_exact "$upstream_remote" "$_WT_CLEAN_FAILED_REMOTES" && return 1
	return 0
}

# Build newline-delimited lists of merged and open PR branch names via gh CLI.
# Outputs two lines: merged_branches and open_branches (each may be empty).
# Caller splits on a delimiter. Returns 0 always.
# Usage: _clean_build_pr_lists; merged_pr_branches=...; open_pr_branches=...
_clean_repo_slug() {
	local remote_url=""
	remote_url=$(git remote get-url origin 2>/dev/null || true)
	[[ -z "$remote_url" ]] && return 1
	remote_url="${remote_url%.git}"
	remote_url="${remote_url%/}"
	# Accept only github.com origins: scp-style, ssh://, and http(s):// with
	# optional userinfo (never printed). Anything else has no GitHub proof.
	local slug=""
	case "$remote_url" in
	git@github.com:*) slug="${remote_url#git@github.com:}" ;;
	ssh://git@github.com/*) slug="${remote_url#ssh://git@github.com/}" ;;
	http://* | https://*)
		local rest="${remote_url#*://}"
		local authority="${rest%%[/?#]*}"
		local repo_path="${rest#"$authority"}"
		[[ "$repo_path" == /* ]] || return 1
		[[ "${authority##*@}" == "github.com" ]] || return 1
		slug="${repo_path#/}"
		;;
	*) return 1 ;;
	esac
	[[ "$slug" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || return 1
	printf '%s\n' "$slug"
	return 0
}

_clean_gh_graphql() {
	command -v gh >/dev/null 2>&1 || return 1
	gh api graphql "$@"
	return $?
}

_clean_list_worktree_branches() {
	local default_br="$1"
	local porcelain=""
	local line=""
	local branch=""
	local count=0

	if [[ "${_WT_CLEAN_CAPACITY_MODE:-false}" == true ]]; then
		# Prefetch only this rotating batch, not every historical branch before
		# the first removal. This leaves the bounded pass time to make progress.
		porcelain=$(_clean_removal_inventory) || return 1
	else
		porcelain=$(git worktree list --porcelain 2>/dev/null) || return 1
	fi
	while IFS= read -r line; do
		if [[ "$line" =~ ^branch\ refs/heads/(.+)$ ]]; then
			branch="${BASH_REMATCH[1]}"
			[[ "$branch" != "$default_br" ]] || continue
			printf '%s\n' "$branch"
			count=$((count + 1))
			if [[ "${_WT_CLEAN_CAPACITY_MODE:-false}" == true && "$count" -ge 20 ]]; then break; fi
		fi
	done <<<"$porcelain"
	return 0
}

_clean_query_exact_merged_pr_batch() {
	local owner="$1"
	local repo_name="$2"
	shift 2
	[[ $# -gt 0 ]] || return 0

	local query_vars="\$owner:String!,\$name:String!"
	local query_fields=""
	local query=""
	local response=""
	local reported_cost=""
	local branch=""
	local index=0
	local -a graphql_args=(-f "owner=$owner" -f "name=$repo_name")

	for branch in "$@"; do
		query_vars="${query_vars},\$h${index}:String!"
		query_fields="${query_fields} q${index}:pullRequests(first:1,states:MERGED,headRefName:\$h${index}){nodes{headRefName}}"
		graphql_args+=(-f "h${index}=$branch")
		index=$((index + 1))
	done
	query="query(${query_vars}){repository(owner:\$owner,name:\$name){${query_fields}} rateLimit{cost}}"

	response=$(AIDEVOPS_GH_GRAPHQL_COST_FROM_RESPONSE=1 \
		AIDEVOPS_GH_ROUTE_DECISION="worktree-clean-merged-pr-batch-exact-cost" \
		_clean_gh_graphql -f "query=$query" "${graphql_args[@]}") || return 1
	reported_cost=$(printf '%s' "$response" | jq -r '.data.rateLimit.cost // empty' 2>/dev/null) || return 1
	[[ "$reported_cost" =~ ^[1-9][0-9]*$ ]] || return 1
	printf '%s' "$response" | jq -r '(.data.repository // {}) | .[] | .nodes[]? | .headRefName'
	return $?
}

# Prefetch exact merged-PR proof for every registered worktree branch. A single
# GraphQL request can resolve many branch heads, avoiding one network round-trip
# per worktree when the repository has more merged PRs than the summary list.
_clean_build_exact_merged_pr_branches() {
	local default_br="$1"
	local repo_slug=""
	local owner=""
	local repo_name=""
	local branches=""
	local branch=""
	local batch_size="${AIDEVOPS_WORKTREE_PR_BATCH_SIZE:-100}"
	local -a batch=()

	[[ "$batch_size" =~ ^[0-9]+$ ]] && [[ "$batch_size" -ge 1 ]] && [[ "$batch_size" -le 100 ]] || batch_size=100
	repo_slug=$(_clean_repo_slug 2>/dev/null || true)
	[[ "$repo_slug" == */* ]] || return 1
	owner="${repo_slug%%/*}"
	repo_name="${repo_slug#*/}"
	branches=$(_clean_list_worktree_branches "$default_br") || return 1
	[[ -n "$branches" ]] || return 0

	while IFS= read -r branch; do
		[[ -n "$branch" ]] || continue
		batch+=("$branch")
		if [[ "${#batch[@]}" -ge "$batch_size" ]]; then
			_clean_query_exact_merged_pr_batch "$owner" "$repo_name" "${batch[@]}" || return 1
			batch=()
		fi
	done <<<"$branches"
	if [[ "${#batch[@]}" -gt 0 ]]; then
		_clean_query_exact_merged_pr_batch "$owner" "$repo_name" "${batch[@]}" || return 1
	fi
	return 0
}

_clean_prepare_git_branch_caches() {
	local default_br="$1"
	local merged_branches=""
	local upstream_lines=""
	local remote_branches=""
	local branch=""
	local remote_name=""
	local pushed_branches=""
	local upstream_status=0
	local remote_status=0

	_WT_CLEAN_LOCAL_MERGED_BRANCHES=""
	_WT_CLEAN_LOCAL_MERGED_CACHE_READY=false
	_WT_CLEAN_PUSHED_BRANCHES=""
	_WT_CLEAN_REMOTE_BRANCHES=""
	_WT_CLEAN_REMOTE_BRANCH_CACHE_READY=false
	_WT_CLEAN_REMOTE_DEFAULT_REF=""

	if merged_branches=$(git branch --format='%(refname:short)' --merged "$default_br" 2>/dev/null); then
		_WT_CLEAN_LOCAL_MERGED_BRANCHES="$merged_branches"
		_WT_CLEAN_LOCAL_MERGED_CACHE_READY=true
	fi
	_WT_CLEAN_REMOTE_DEFAULT_REF=$(_clean_remote_default_ref "$default_br" 2>/dev/null || true)

	upstream_lines=$(git for-each-ref --format='%(refname:short)%09%(upstream:remotename)' refs/heads/ 2>/dev/null) || upstream_status=$?
	remote_branches=$(git for-each-ref --format='%(refname:lstrip=3)' refs/remotes/ 2>/dev/null) || remote_status=$?
	if [[ "$upstream_status" -eq 0 && "$remote_status" -eq 0 ]]; then
		while IFS=$'\t' read -r branch remote_name; do
			[[ -n "$branch" && -n "$remote_name" ]] || continue
			# GH#39990: a local upstream (".") is not push evidence; a tracking
			# ref with the branch name below still counts.
			[[ "$remote_name" != "." ]] || continue
			pushed_branches="${pushed_branches}${pushed_branches:+$'\n'}${branch}"
		done <<<"$upstream_lines"
		if [[ -n "$remote_branches" ]]; then
			pushed_branches="${pushed_branches}${pushed_branches:+$'\n'}${remote_branches}"
		fi
		_WT_CLEAN_PUSHED_BRANCHES="$pushed_branches"
		_WT_CLEAN_REMOTE_BRANCHES="$remote_branches"
		_WT_CLEAN_REMOTE_BRANCH_CACHE_READY=true
	fi
	return 0
}

# Refresh only the remote-existence cache after a prune fetch. The pushed-branch
# cache keeps its pre-fetch evidence. Returns 1 when the refresh fails.
_clean_refresh_remote_branch_cache() {
	[[ "$_WT_CLEAN_REMOTE_BRANCH_CACHE_READY" == "$_WT_CLEAN_PROOF_TRUE" ]] || return 0
	if ! _WT_CLEAN_REMOTE_BRANCHES=$(git for-each-ref --format='%(refname:lstrip=3)' refs/remotes/ 2>/dev/null); then
		return 1
	fi
	return 0
}

_clean_remote_default_ref() {
	local default_br="$1"
	local remote_ref=""

	[[ -n "$default_br" ]] || return 1
	if git show-ref --verify --quiet "refs/remotes/origin/${default_br}" 2>/dev/null; then
		printf 'origin/%s\n' "$default_br"
		return 0
	fi
	while IFS= read -r remote_ref; do
		[[ -n "$remote_ref" ]] || continue
		case "$remote_ref" in
		*/HEAD) continue ;;
		esac
		printf '%s\n' "$remote_ref"
		return 0
	done < <(git for-each-ref --format='%(refname:short)' "refs/remotes/*/${default_br}" 2>/dev/null)
	return 1
}

_clean_branch_is_locally_merged() {
	local wt_branch="$1"
	local default_br="$2"
	local merged_branches=""

	if [[ "$_WT_CLEAN_LOCAL_MERGED_CACHE_READY" == "$_WT_CLEAN_PROOF_TRUE" ]]; then
		_clean_branch_list_contains_exact "$wt_branch" "$_WT_CLEAN_LOCAL_MERGED_BRANCHES"
		return $?
	fi
	merged_branches=$(git branch --format='%(refname:short)' --merged "$default_br" 2>/dev/null) || return 1
	_clean_branch_list_contains_exact "$wt_branch" "$merged_branches"
	return $?
}

_clean_branch_is_remote_default_contained() {
	local wt_branch="$1"
	local default_br="$2"
	local remote_default_ref="${_WT_CLEAN_REMOTE_DEFAULT_REF:-}"
	local counts=""
	local _left_count=""
	local right_count=""

	[[ -n "$wt_branch" && -n "$default_br" ]] || return 1
	if [[ -z "$remote_default_ref" ]]; then
		remote_default_ref=$(_clean_remote_default_ref "$default_br" 2>/dev/null || true)
	fi
	[[ -n "$remote_default_ref" ]] || return 1
	counts=$(git rev-list --left-right --count "${remote_default_ref}...refs/heads/${wt_branch}" 2>/dev/null) || return 1
	IFS=$'\t ' read -r _left_count right_count <<<"$counts"
	[[ "$right_count" =~ ^[0-9]+$ ]] || return 1
	[[ "$right_count" -eq 0 ]] || return 1
	return 0
}

_clean_branch_was_pushed_cached() {
	local wt_branch="$1"
	if [[ "$_WT_CLEAN_REMOTE_BRANCH_CACHE_READY" == "$_WT_CLEAN_PROOF_TRUE" ]]; then
		_clean_branch_list_contains_exact "$wt_branch" "$_WT_CLEAN_PUSHED_BRANCHES"
		return $?
	fi
	branch_was_pushed "$wt_branch"
	return $?
}

_clean_branch_exists_on_remote_cached() {
	local wt_branch="$1"
	if [[ "$_WT_CLEAN_REMOTE_BRANCH_CACHE_READY" == "$_WT_CLEAN_PROOF_TRUE" ]]; then
		_clean_branch_list_contains_exact "$wt_branch" "$_WT_CLEAN_REMOTE_BRANCHES"
		return $?
	fi
	_branch_exists_on_any_remote "$wt_branch"
	return $?
}

_WT_CLEAN_PR_PROOF_UNKNOWN_REASONS=${_WT_CLEAN_PR_PROOF_UNKNOWN_REASONS:-}

_clean_pr_proof_unknown_add() {
	local reason="$1"
	[[ -z "$reason" ]] && return 0
	case $'\n'"$_WT_CLEAN_PR_PROOF_UNKNOWN_REASONS"$'\n' in
	*$'\n'"$reason"$'\n'*) ;;
	*) _WT_CLEAN_PR_PROOF_UNKNOWN_REASONS="${_WT_CLEAN_PR_PROOF_UNKNOWN_REASONS}${reason}"$'\n' ;;
	esac
	return 0
}

_clean_pr_proof_unknown_context() {
	local reasons="$_WT_CLEAN_PR_PROOF_UNKNOWN_REASONS"
	[[ -n "$reasons" ]] || return 1
	reasons="${reasons//$'\n'/,}"
	reasons="${reasons%,}"
	printf '%s' "$reasons"
	return 0
}

_clean_build_merged_pr_branches() {
	local repo_slug=""
	repo_slug=$(_clean_repo_slug 2>/dev/null || true)
	if command -v gh &>/dev/null; then
		if [[ -n "$repo_slug" ]]; then
			if ! gh_pr_list --repo "$repo_slug" --state merged --limit 200 --json headRefName --jq '.[].headRefName' 2>/dev/null; then
				_clean_pr_proof_unknown_add "unknown:merged-pr-list-unavailable"
				return 1
			fi
		else
			_clean_pr_proof_unknown_add "$_WT_CLEAN_REASON_REPO_SLUG_UNAVAILABLE"
			return 1
		fi
	else
		_clean_pr_proof_unknown_add "$_WT_CLEAN_REASON_GH_UNAVAILABLE"
		return 1
	fi
	return 0
}

_clean_build_open_pr_branches() {
	local repo_slug=""
	repo_slug=$(_clean_repo_slug 2>/dev/null || true)
	if command -v gh &>/dev/null; then
		if [[ -n "$repo_slug" ]]; then
			if ! gh_pr_list --repo "$repo_slug" --state open --limit 200 --json headRefName --jq '.[].headRefName' 2>/dev/null; then
				_clean_pr_proof_unknown_add "unknown:open-pr-list-unavailable"
				return 1
			fi
		else
			_clean_pr_proof_unknown_add "$_WT_CLEAN_REASON_REPO_SLUG_UNAVAILABLE"
			return 1
		fi
	else
		_clean_pr_proof_unknown_add "$_WT_CLEAN_REASON_GH_UNAVAILABLE"
		return 1
	fi
	return 0
}

# Build newline-delimited list of CLOSED (abandoned, not merged) PR branch names.
# These are PRs that were closed without merging — the work is abandoned and the
# worktree is safe to remove. The remote branch may still exist if auto-delete
# only fires on merge.
_clean_build_closed_pr_branches() {
	local repo_slug=""
	repo_slug=$(_clean_repo_slug 2>/dev/null || true)
	if command -v gh &>/dev/null; then
		if [[ -n "$repo_slug" ]]; then
			if ! gh_pr_list --repo "$repo_slug" --state closed --limit 200 --json headRefName,mergedAt --jq '[.[] | select(.mergedAt == null)] | .[].headRefName' 2>/dev/null; then
				_clean_pr_proof_unknown_add "unknown:closed-pr-list-unavailable"
				return 1
			fi
		else
			_clean_pr_proof_unknown_add "$_WT_CLEAN_REASON_REPO_SLUG_UNAVAILABLE"
			return 1
		fi
	else
		_clean_pr_proof_unknown_add "$_WT_CLEAN_REASON_GH_UNAVAILABLE"
		return 1
	fi
	return 0
}

_clean_branch_has_exact_merged_pr() {
	local wt_branch="$1"
	local merged_prs="${2:-}"
	local merged_count

	[[ -z "$wt_branch" ]] && return 1
	if _clean_branch_list_contains_exact "$wt_branch" "$merged_prs"; then
		return 0
	fi
	if [[ "$_WT_CLEAN_EXACT_PR_PREFETCH_COMPLETE" == "$_WT_CLEAN_PROOF_TRUE" ]]; then
		return 1
	fi
	if ! command -v gh_pr_list &>/dev/null; then
		return 1
	fi
	local repo_slug=""
	repo_slug=$(_clean_repo_slug 2>/dev/null || true)
	if [[ -n "$repo_slug" ]]; then
		if ! merged_count=$(gh_pr_list --repo "$repo_slug" --head "$wt_branch" --state merged --limit 1 --json number --jq 'length' 2>/dev/null); then
			_clean_pr_proof_unknown_add "unknown:exact-merged-pr-unavailable"
			return 1
		fi
	else
		_clean_pr_proof_unknown_add "$_WT_CLEAN_REASON_REPO_SLUG_UNAVAILABLE"
		return 1
	fi
	if [[ "$merged_count" =~ ^[1-9][0-9]*$ ]]; then
		return 0
	fi
	return 1
}

_clean_branch_list_contains_exact() {
	local wt_branch="$1"
	local branch_list="${2:-}"

	[[ -n "$wt_branch" && -n "$branch_list" ]] || return 1
	[[ $'\n'"$branch_list"$'\n' == *$'\n'"$wt_branch"$'\n'* ]] || return 1
	return 0
}

_clean_branch_has_terminal_pr_proof() {
	local wt_branch="$1"
	local merged_prs="${2:-}"
	local closed_prs="${3:-}"

	[[ -n "$wt_branch" ]] || return 1
	_clean_branch_list_contains_exact "$wt_branch" "$merged_prs" && return 0
	_clean_branch_list_contains_exact "$wt_branch" "$closed_prs" && return 0
	_clean_branch_has_exact_merged_pr "$wt_branch" "$merged_prs" && return 0
	return 1
}

_clean_merge_type_has_terminal_pr_proof() {
	local merge_type="$1"
	case "$merge_type" in
	"$_WT_CLEAN_TYPE_SQUASH_MERGED_PR" | "$_WT_CLEAN_TYPE_CLOSED_PR" | "$_WT_CLEAN_TYPE_CLOSED_ISSUE_ARCHIVE")
		return 0
		;;
	esac
	return 1
}

