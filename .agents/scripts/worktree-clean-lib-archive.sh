#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# shellcheck disable=SC2034
# =============================================================================
# Worktree Clean Library — Merge-proof resolution, archiving and capacity
# =============================================================================
# Sub-library of worktree-clean-lib.sh (file-size-debt split, GH#41654).
# Source worktree-clean-lib.sh, not this file directly.
#
# Part of aidevops framework: https://aidevops.sh

[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

# Include guard
[[ -n "${_WORKTREE_CLEAN_LIB_ARCHIVE_LOADED:-}" ]] && return 0
_WORKTREE_CLEAN_LIB_ARCHIVE_LOADED=1

_WT_CLEAN_PROTECTED_PATHS="${_WT_CLEAN_PROTECTED_PATHS:-}"
_WT_CLEAN_LAST_MERGE_TYPE="${_WT_CLEAN_LAST_MERGE_TYPE:-}"
_WT_CLEAN_LAST_AUDIT_CONTEXT="${_WT_CLEAN_LAST_AUDIT_CONTEXT:-}"
_WT_CLEAN_LOCAL_MERGED_BRANCHES="${_WT_CLEAN_LOCAL_MERGED_BRANCHES:-}"
_WT_CLEAN_LOCAL_MERGED_CACHE_READY="${_WT_CLEAN_LOCAL_MERGED_CACHE_READY:-false}"
_WT_CLEAN_PUSHED_BRANCHES="${_WT_CLEAN_PUSHED_BRANCHES:-}"
_WT_CLEAN_REMOTE_BRANCHES="${_WT_CLEAN_REMOTE_BRANCHES:-}"
_WT_CLEAN_REMOTE_BRANCH_CACHE_READY="${_WT_CLEAN_REMOTE_BRANCH_CACHE_READY:-false}"
_WT_CLEAN_REMOTE_DEFAULT_REF="${_WT_CLEAN_REMOTE_DEFAULT_REF:-}"
_WT_CLEAN_REMOTE_STATE_UNKNOWN="${_WT_CLEAN_REMOTE_STATE_UNKNOWN:-true}"
_WT_CLEAN_FAILED_REMOTES="${_WT_CLEAN_FAILED_REMOTES:-}"
_WT_CLEAN_EXACT_PR_PREFETCH_COMPLETE="${_WT_CLEAN_EXACT_PR_PREFETCH_COMPLETE:-false}"
_WT_CLEAN_TYPE_SQUASH_MERGED_PR="squash-merged PR"
_WT_CLEAN_TYPE_CLOSED_PR="closed PR"
_WT_CLEAN_TYPE_REMOTE_TRACKING_MERGED="merged remote-tracking default"
_WT_CLEAN_PROOF_GH_MERGED_PR="github-merged-pr"
_WT_CLEAN_PROOF_GH_MERGED_PR_STATE="github-merged-pr-state"
_WT_CLEAN_PROOF_REMOTE_TRACKING_DEFAULT="remote-tracking-default-is-ancestor"
_WT_CLEAN_PROOF_REMOTE_TRACKING_RESULT="merged-remote-tracking-default"
_WT_CLEAN_PROOF_NOT_ANCESTOR="not-ancestor"
_WT_CLEAN_REASON_BRANCH_MERGED="branch-merged"
_WT_CLEAN_REASON_PR_PROOF_UNKNOWN="unknown:pr-proof-unavailable"
_WT_CLEAN_REASON_PROTECTED_PASS="protected-pass-skip"
_WT_CLEAN_REASON_CLOSED_ISSUE_ARCHIVE="closed-issue-branch-preserved"
_WT_CLEAN_TYPE_CLOSED_ISSUE_ARCHIVE="closed issue branch archive"
_WT_CLEAN_MODE_SKIPPED="skipped"
_WT_CLEAN_MODE_BRANCH_PRESERVED="branch-preserved"
_WT_CLEAN_MODE_PERMANENT="permanent"
_WT_CLEAN_MODE_RECOVERABLE="recoverable-trash"
_WT_CLEAN_MODE_PARTIAL="partial-cleanup"
_WT_CLEAN_MODE_TRASH="trash"
# Worktree bases whose .reclaim-trash needs one reaper launch at pass end (GH#41717).
_WT_CLEAN_TRASH_BASES=""
_WT_CLEAN_COMPLETED_EVENT="AIDEVOPS_WORKTREE_REMOVAL_COMPLETED=1"
_WT_CLEAN_BOOL_TRUE=true
_WT_CLEAN_BOOL_FALSE=false
_WT_CLEAN_OUTCOME_SKIPPED="skipped"
_WT_CLEAN_OUTCOME_FAILED="failed"
_WT_CLEAN_OUTCOME_REMOVED="removed"
_WT_CLEAN_LAST_REMOVAL_OUTCOME="$_WT_CLEAN_OUTCOME_SKIPPED"
_WT_CLEAN_ARCHIVE_OPERATION_ID="worktree-cleanup"
_WT_CLEAN_LAST_ARCHIVE_ID=""
_WT_CLEAN_LAST_PRESERVE_BRANCH="${_WT_CLEAN_LAST_PRESERVE_BRANCH:-$_WT_CLEAN_BOOL_FALSE}"
_WT_CLEAN_LAST_LEASE_REFUSAL=""

_clean_protected_mark() {
	local wt_path="$1"
	[[ -z "$wt_path" ]] && return 0
	case $'\n'"$_WT_CLEAN_PROTECTED_PATHS"$'\n' in
	*$'\n'"$wt_path"$'\n'*) ;;
	*) _WT_CLEAN_PROTECTED_PATHS="${_WT_CLEAN_PROTECTED_PATHS}${wt_path}"$'\n' ;;
	esac
	return 0
}

_clean_protected_contains() {
	local wt_path="$1"
	[[ -z "$wt_path" ]] && return 1
	case $'\n'"$_WT_CLEAN_PROTECTED_PATHS"$'\n' in
	*$'\n'"$wt_path"$'\n'*) return 0 ;;
	esac
	return 1
}

_clean_branch_head() {
	local wt_branch="$1"
	git rev-parse --verify "refs/heads/${wt_branch}" 2>/dev/null
	return $?
}

_clean_branch_merge_proof_context() {
	local wt_branch="$1"
	local default_br="$2"
	local head_sha="${3:-unknown}"
	local proof_result="${4:-unknown}"
	local proof_method="${5:-merge-base-is-ancestor}"
	printf 'target_branch=%s merge_proof=%s merge_proof_result=%s head=%s branch=%s owner_guard=clear protected_status=clear' \
		"$default_br" "$proof_method" "$proof_result" "$head_sha" "$wt_branch"
	return 0
}

_clean_issue_from_branch() {
	local wt_branch="$1"
	if [[ "$wt_branch" =~ gh[-]?([0-9]+) ]]; then
		printf '%s\n' "${BASH_REMATCH[1]}"
		return 0
	fi
	if [[ "$wt_branch" =~ (^|/)fix/([0-9]{3,})([-/]|$) ]]; then
		printf '%s\n' "${BASH_REMATCH[2]}"
		return 0
	fi
	if [[ "$wt_branch" =~ (^|[-/])t([0-9]+)([-/]|$) ]]; then
		printf '%s\n' "${BASH_REMATCH[2]}"
		return 0
	fi
	return 1
}

_clean_issue_is_closed() {
	local issue_number="$1"
	local repo_slug="$2"
	local issue_state

	[[ "$issue_number" =~ ^[0-9]+$ ]] || return 1
	[[ -n "$repo_slug" ]] || return 1
	issue_state=$(gh issue view "$issue_number" --repo "$repo_slug" --json state --jq '.state // empty' 2>/dev/null) || return 1
	[[ "$issue_state" == "CLOSED" ]] || return 1
	return 0
}

# Preserve dirty state with the non-mutating dirty-worktree backup helper.
# GH#34572: a stable operation ID makes the backup ID content-addressed
# (`<worktree>-<branch>-worktree-cleanup-<fingerprint>`), so a worktree that
# survives a refused removal reuses its verified backup on later cleanup runs
# instead of adding another archive. Backups live under
# refs/aidevops/dirty-worktree-backups/, never in the human `git stash list`,
# and removal uses transactional cleaning followed by non-forced native Git.
# A refused clean worktree is restored; a late writer's dirty worktree is
# left untouched with its original state retained in the open backup.
_clean_dirty_backup_helper() {
	printf '%s\n' "${_WT_CLEAN_DIRTY_BACKUP_HELPER:-${SCRIPT_DIR}/dirty-worktree-backup-helper.sh}"
	return 0
}

_clean_archive_dirty_worktree() {
	local wt_path="$1"
	local wt_branch="$2"
	local backup_helper=""
	local real_git=""
	local backup_output=""
	local backup_id=""
	local backup_dir=""
	_WT_CLEAN_LAST_ARCHIVE_ID=""
	if ! worktree_has_changes "$wt_path"; then
		return 0
	fi
	backup_helper=$(_clean_dirty_backup_helper)
	[[ -f "$backup_helper" ]] || return 1
	real_git=$(_worktree_cleanup_real_git) || return 1
	backup_output=$(AIDEVOPS_REAL_GIT_BIN="$real_git" bash "$backup_helper" backup \
		--repo "$wt_path" \
		--reason "aidevops worktree cleanup archive: ${wt_branch:-detached}" \
		--operation-id "$_WT_CLEAN_ARCHIVE_OPERATION_ID" --machine 2>/dev/null) || return 1
	if [[ "$backup_output" != *"|"* ]]; then
		# The worktree became clean after the dirty check; there is nothing to
		# preserve, and the final match step re-checks it before removal.
		return 0
	fi
	IFS='|' read -r backup_id backup_dir <<<"${backup_output##*$'\n'}"
	[[ -n "$backup_id" && -d "$backup_dir" ]] || return 1
	_WT_CLEAN_LAST_ARCHIVE_ID="$backup_id"
	return 0
}

# Final content check before transactional cleaning: the worktree must still
# byte-match the backup (or still be clean when no backup was needed).
_clean_archive_still_matches() {
	local wt_path="$1"
	local backup_helper=""
	local real_git=""
	if [[ -z "$_WT_CLEAN_LAST_ARCHIVE_ID" ]]; then
		worktree_has_changes "$wt_path" && return 1
		return 0
	fi
	backup_helper=$(_clean_dirty_backup_helper)
	real_git=$(_worktree_cleanup_real_git) || return 1
	AIDEVOPS_REAL_GIT_BIN="$real_git" bash "$backup_helper" matches \
		--repo "$wt_path" --backup "$_WT_CLEAN_LAST_ARCHIVE_ID" >/dev/null 2>&1 || return 1
	return 0
}

# Refuse before archiving when native Git would refuse removal anyway, so a
# persistently locked or unreadable worktree is never re-archived per pass.
_clean_worktree_git_state_is_clear() {
	local wt_path="$1"
	local audit_context="$2"
	local wt_path_real=""
	local git_state=""
	wt_path_real=$(cd "$wt_path" 2>/dev/null && pwd -P) || wt_path_real="$wt_path"
	git_state=$(_worktree_git_lock_state "$wt_path" "$wt_path_real") ||
		git_state="$_WT_GIT_STATE_UNREADABLE"
	if [[ "$git_state" != "$_WT_GIT_STATE_CLEAR" ]]; then
		_worktree_log_git_refusal "$wt_path" "$_WTAR_WH_CALLER" "$git_state" "$audit_context"
		return 1
	fi
	return 0
}

_clean_remove_preserving_branch() {
	local wt_path="$1"
	local wt_branch="$2"
	local audit_context="$3"
	local backup_helper=""
	local real_git=""

	# GH#34572: check native Git removability before archiving. The caller has
	# already passed the removal guard; it is re-checked after the archive
	# because archiving takes time, then content is re-matched last.
	_clean_worktree_git_state_is_clear "$wt_path" "$audit_context" || return 1
	_clean_archive_dirty_worktree "$wt_path" "$wt_branch" || return 1
	if [[ -n "$_WT_CLEAN_LAST_ARCHIVE_ID" ]]; then
		audit_context="${audit_context} dirty_backup=${_WT_CLEAN_LAST_ARCHIVE_ID}"
	fi
	worktree_removal_guard "$wt_path" "$_WTAR_WH_CALLER" \
		"$_WT_CLEAN_REASON_CLOSED_ISSUE_ARCHIVE" || return 1
	_clean_archive_still_matches "$wt_path" || return 1
	if [[ -n "$_WT_CLEAN_LAST_ARCHIVE_ID" ]]; then
		backup_helper=$(_clean_dirty_backup_helper)
		real_git=$(_worktree_cleanup_real_git) || return 1
		AIDEVOPS_REAL_GIT_BIN="$real_git" bash "$backup_helper" clean \
			--repo "$wt_path" --backup "$_WT_CLEAN_LAST_ARCHIVE_ID" \
			--confirm CLEAN_VERIFIED_DIRTY_WORKTREE_BACKUP >/dev/null 2>&1 || return 1
	fi
	# Never force: a tracked/untracked write after cleaning must veto removal.
	if ! _worktree_remove_with_native_git "$wt_path" "$_WTAR_WH_CALLER" "$audit_context" "false"; then
		if [[ -n "$_WT_CLEAN_LAST_ARCHIVE_ID" && -d "$wt_path" ]]; then
			# restore refuses dirty state, so it cannot overwrite the late edit.
			# In that case the original dirty state remains in the open backup.
			AIDEVOPS_REAL_GIT_BIN="$real_git" bash "$backup_helper" restore \
				--repo "$wt_path" --backup "$_WT_CLEAN_LAST_ARCHIVE_ID" \
				--confirm RESTORE_DIRTY_WORKTREE_BACKUP >/dev/null 2>&1 || return 1
		fi
		return 1
	fi
	return 0
}

_clean_closed_issue_archive_allowed() {
	local wt_path="$1"
	local wt_branch="$2"
	local default_br="$3"
	local open_prs="$4"
	local issue_number
	local repo_slug

	_clean_branch_list_contains_exact "$wt_branch" "$open_prs" && return 1
	local current_dir=""
	current_dir=$(pwd -P 2>/dev/null || true)
	case "$current_dir" in
	"$wt_path" | "$wt_path"/*) return 1 ;;
	esac
	_branch_has_active_interactive_claim "$wt_path" "$wt_branch" && return 1
	is_worktree_owned_by_others "$wt_path" && return 1
	issue_number=$(_clean_issue_from_branch "$wt_branch" 2>/dev/null) || return 1
	repo_slug=$(_clean_repo_slug 2>/dev/null || true)
	_clean_issue_is_closed "$issue_number" "$repo_slug" || return 1
	printf '%s\n' "$issue_number"
	return 0
}

_clean_skip_unknown_pr_proof() {
	local wt_path="$1"
	local wt_branch="$2"
	local default_br="$3"
	local head_sha="$4"
	local unknown_context
	local audit_context

	unknown_context=$(_clean_pr_proof_unknown_context) || return 1
	audit_context=$(_clean_branch_merge_proof_context "$wt_branch" "$default_br" "$head_sha" "$_WT_CLEAN_REASON_PR_PROOF_UNKNOWN" "github-pr-state")
	log_worktree_removal_event "$_WTAR_SKIPPED" "$_WTAR_WH_CALLER" "$wt_path" "$_WT_CLEAN_REASON_PR_PROOF_UNKNOWN" "$_WT_CLEAN_MODE_SKIPPED" "${audit_context} unknown_reasons=${unknown_context}"
	return 0
}

_clean_branch_requires_ancestor_proof() {
	local merge_type="$1"

	case "$merge_type" in
	"$_WT_CLEAN_TYPE_SQUASH_MERGED_PR" | "$_WT_CLEAN_TYPE_CLOSED_PR")
		# GitHub squash merges intentionally create a new target-branch commit,
		# and abandoned closed PRs are not expected to reach the default branch.
		# In both cases, GitHub PR state is the proof source rather than ancestry.
		return 1
		;;
	esac
	return 0
}

_clean_branch_head_is_ancestor() {
	local wt_branch="$1"
	local default_br="$2"
	local head_sha
	head_sha=$(_clean_branch_head "$wt_branch") || return 1
	git merge-base --is-ancestor "$head_sha" "$default_br" 2>/dev/null
	return $?
}

_clean_resolve_merge_proof() {
	local wt_branch="$1"
	local default_br="$2"
	local merge_type="$3"
	local merged_prs="$4"

	if ! _clean_branch_requires_ancestor_proof "$merge_type"; then
		printf '%s\t%s\n' "$merge_type" "$_WT_CLEAN_PROOF_GH_MERGED_PR"
		return 0
	fi
	if [[ "$merge_type" == "$_WT_CLEAN_TYPE_REMOTE_TRACKING_MERGED" ]]; then
		_clean_resolve_remote_tracking_proof "$wt_branch" "$default_br" "$merge_type"
		return $?
	fi
	if _clean_branch_head_is_ancestor "$wt_branch" "$default_br"; then
		printf '%s\t%s\n' "$merge_type" "ancestor"
		return 0
	fi
	if _clean_branch_has_exact_merged_pr "$wt_branch" "$merged_prs"; then
		printf '%s\t%s\n' "$_WT_CLEAN_TYPE_SQUASH_MERGED_PR" "$_WT_CLEAN_PROOF_GH_MERGED_PR"
		return 0
	fi

	printf '%s\t%s\n' "$merge_type" "$_WT_CLEAN_PROOF_NOT_ANCESTOR"
	return 1
}

_clean_resolve_remote_tracking_proof() {
	local wt_branch="$1"
	local default_br="$2"
	local merge_type="$3"

	if _clean_branch_is_remote_default_contained "$wt_branch" "$default_br"; then
		printf '%s\t%s\n' "$merge_type" "$_WT_CLEAN_PROOF_REMOTE_TRACKING_RESULT"
		return 0
	fi
	printf '%s\t%s\n' "$merge_type" "$_WT_CLEAN_PROOF_NOT_ANCESTOR"
	return 1
}

_clean_select_merge_type() {
	local wt_path="$1"
	local wt_branch="$2"
	local default_br="$3"
	local remote_unknown="$4"
	local merged_prs="$5"
	local closed_prs="$6"

	if _clean_branch_is_locally_merged "$wt_branch" "$default_br" &&
		! branch_has_zero_commits_ahead "$wt_branch" "$default_br"; then
		printf '%s\n' "merged"
		return 0
	fi
	# Remote-tracking default proof is used specifically when the local default
	# branch is stale. Keep it stricter than legacy --force-merged cleanup: dirty
	# worktrees are preserved because remote containment alone says nothing about
	# uncommitted local WIP.
	if _clean_branch_is_remote_default_contained "$wt_branch" "$default_br" &&
		! worktree_has_changes "$wt_path"; then
		printf '%s\n' "$_WT_CLEAN_TYPE_REMOTE_TRACKING_MERGED"
		return 0
	fi
	if _clean_branch_has_exact_merged_pr "$wt_branch" "$merged_prs"; then
		printf '%s\n' "$_WT_CLEAN_TYPE_SQUASH_MERGED_PR"
		return 0
	fi
	if _clean_branch_list_contains_exact "$wt_branch" "$closed_prs"; then
		printf '%s\n' "$_WT_CLEAN_TYPE_CLOSED_PR"
		return 0
	fi
	if [[ "$remote_unknown" == "false" ]] && _clean_branch_was_pushed_cached "$wt_branch" &&
		! _clean_branch_exists_on_remote_cached "$wt_branch" &&
		_clean_branch_upstream_remote_refreshed "$wt_branch"; then
		printf '%s\n' "remote deleted"
		return 0
	fi
	return 1
}

# Do not let an old merged PR authorize deletion of new commits on a reused
# branch. The pressure path requires the exact PR head or default containment.
_clean_capacity_merged_head_matches() {
	local wt_branch="$1" repo_slug="$2" head_sha="" merged_head=""
	head_sha=$(_clean_branch_head "$wt_branch") || return 1
	merged_head=$(gh_pr_list --repo "$repo_slug" --head "$wt_branch" --state merged --limit 1 --json headRefOid --jq '.[0].headRefOid // empty' 2>/dev/null) || return 1
	[[ -n "$merged_head" && "$merged_head" == "$head_sha" ]] || return 1
	return 0
}

# Capacity recovery is narrower than routine/manual cleanup: no abandoned
# dirty WIP, closed-issue archival, or remote-deleted-only inference.
_clean_capacity_candidate_allowed() {
	local wt_path="$1" wt_branch="$2" default_br="$3" merged_prs="$4" open_prs="$5"
	[[ "${_WT_CLEAN_CAPACITY_MODE:-false}" == true ]] || return 0
	[[ -z "${_WT_CLEAN_PR_PROOF_UNKNOWN_REASONS:-}" ]] || return 1
	_clean_branch_list_contains_exact "$wt_branch" "$open_prs" && return 1
	# The summary list is capped. An exact query also protects branches with
	# open PRs beyond that page, and fails closed when GitHub is unavailable.
	# Local guards and merge proof run first so the scarce REST read below is
	# spent only on candidates that could actually be reclaimed (GH#37500).
	_clean_worktree_index_is_readable "$wt_path" "$wt_branch" "capacity-recovery" || return 1
	worktree_has_changes "$wt_path" && return 1
	_clean_terminal_owner_blocks_cleanup "$wt_path" && return 1
	_skip_cleanup_for_current_worktree "$wt_path" "$wt_branch" && return 1
	_branch_has_active_interactive_claim "$wt_path" "$wt_branch" && return 1
	local local_proof=false needs_head_match=false
	if git merge-base --is-ancestor "refs/heads/$wt_branch" "origin/$default_br" 2>/dev/null ||
		_clean_capacity_patches_upstream "$wt_branch" "$default_br"; then
		local_proof=true
	fi
	if ! _clean_branch_list_contains_exact "$wt_branch" "$merged_prs"; then
		_skip_cleanup_for_grace_period "$wt_path" "$wt_branch" && return 1
		[[ "$local_proof" == true ]] || return 1
	elif [[ "$local_proof" != true ]]; then
		needs_head_match=true
	fi
	local repo_slug="" open_count=""
	repo_slug=$(_clean_repo_slug) || return 1
	if ! open_count=$(gh_pr_list --repo "$repo_slug" --head "$wt_branch" --state open --limit 1 --json number --jq 'length' 2>/dev/null); then
		_WT_CLEAN_CAPACITY_OPEN_QUERY_FAILURES=$((${_WT_CLEAN_CAPACITY_OPEN_QUERY_FAILURES:-0} + 1))
		return 1
	fi
	[[ "$open_count" == 0 ]] || return 1
	if [[ "$needs_head_match" == true ]]; then
		_clean_capacity_merged_head_matches "$wt_branch" "$repo_slug" || return 1
	fi
	return 0
}

# Local patch-id proof: every commit on the branch has an equivalent patch in
# origin/<default> (rebase/cherry-pick merges). `git cherry` prints "-" for
# upstream-present patches and "+" for missing ones; no API read is needed.
_clean_capacity_patches_upstream() {
	local wt_branch="$1" default_br="$2" lines="" ahead="" merges=""
	ahead=$(git rev-list --count "origin/$default_br..refs/heads/$wt_branch" 2>/dev/null) || return 1
	[[ "$ahead" =~ ^[0-9]+$ && "$ahead" -gt 0 ]] || return 1
	# Identical trees prove all content is upstream, even with ahead merges.
	local branch_tree="" upstream_tree=""
	branch_tree=$(git rev-parse "refs/heads/$wt_branch^{tree}" 2>/dev/null) || return 1
	upstream_tree=$(git rev-parse "origin/$default_br^{tree}" 2>/dev/null) || return 1
	[[ -n "$branch_tree" && "$branch_tree" == "$upstream_tree" ]] && return 0
	# Patch IDs cannot prove changes introduced by merges: git cherry omits them.
	merges=$(git rev-list --count --merges "origin/$default_br..refs/heads/$wt_branch" 2>/dev/null) || return 1
	[[ "$merges" =~ ^[0-9]+$ && "$merges" -eq 0 ]] || return 1
	lines=$(git cherry "origin/$default_br" "refs/heads/$wt_branch" 2>/dev/null) || return 1
	[[ -n "$lines" ]] || return 1
	[[ "$lines" != *"+ "* ]] || return 1
	return 0
}

# Containment is sufficient for this pressure-only path, unlike the manual
# zero-ahead heuristic. All owner, clean-tree, open-PR and removal guards remain.
_clean_classify_capacity_worktree() {
	local wt_path="$1" wt_branch="$2" default_br="$3" merged_prs="$4" open_prs="$5"
	_clean_capacity_candidate_allowed "$wt_path" "$wt_branch" "$default_br" "$merged_prs" "$open_prs" || return 1
	_WT_CLEAN_CAPACITY_CANDIDATES=$((${_WT_CLEAN_CAPACITY_CANDIDATES:-0} + 1))
	local proof="$_WT_CLEAN_PROOF_REMOTE_TRACKING_RESULT"
	_WT_CLEAN_LAST_MERGE_TYPE="$_WT_CLEAN_TYPE_REMOTE_TRACKING_MERGED"
	if _clean_branch_list_contains_exact "$wt_branch" "$merged_prs"; then
		_WT_CLEAN_LAST_MERGE_TYPE="$_WT_CLEAN_TYPE_SQUASH_MERGED_PR"
		proof="$_WT_CLEAN_PROOF_GH_MERGED_PR"
	fi
	_WT_CLEAN_LAST_AUDIT_CONTEXT=$(_clean_branch_merge_proof_context "$wt_branch" "$default_br" "$(_clean_branch_head "$wt_branch")" "$proof")
	printf '%s\t%s\n' "$_WT_CLEAN_LAST_MERGE_TYPE" "$_WT_CLEAN_LAST_AUDIT_CONTEXT"
	return 0
}

