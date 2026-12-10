#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# shellcheck disable=SC2034
# =============================================================================
# Worktree Clean Library — Classification, scan and removal
# =============================================================================
# Sub-library of worktree-clean-lib.sh (file-size-debt split, GH#41654).
# Source worktree-clean-lib.sh, not this file directly.
#
# Part of aidevops framework: https://aidevops.sh

[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

# Include guard
[[ -n "${_WORKTREE_CLEAN_LIB_REMOVE_LOADED:-}" ]] && return 0
_WORKTREE_CLEAN_LIB_REMOVE_LOADED=1

# Returns 0 when the worktree is pinned (persistent agent or durable recovery hold).
_clean_skip_pinned_worktree() {
	local wt_path="$1"
	local wt_branch="$2"
	local default_br="$3"

	_clean_skip_persistent_agent_worktree "$wt_path" "$wt_branch" "$default_br" && return 0
	# GH#41651: durable recovery hold beats every removal route, including the
	# terminal-PR path in _clean_classify_worktree that bypasses should_skip_cleanup.
	_skip_cleanup_for_recovery_hold "$wt_path" "$wt_branch" && return 0
	_clean_skip_registry_managed_worktree "$wt_path" && return 0
	return 1
}

# Returns 0 when a non-interactive sweep must leave the worktree to the
# lifecycle registry: it holds an open generation marker, so Bash removal would
# create an unattributed registry absence (GH#42509). Interactive clean and
# legacy (unenrolled) worktrees are unaffected.
_clean_skip_registry_managed_worktree() {
	local wt_path="$1"
	local gitdir=""

	[[ "${auto_mode:-false}" == true ]] || return 1
	[[ "${AIDEVOPS_PRIVATE_WORKLOAD:-0}" != 1 && "${AIDEVOPS_LIFECYCLE_DISABLED:-0}" != 1 ]] || return 1
	gitdir=$(git -C "$wt_path" rev-parse --absolute-git-dir 2>/dev/null) || return 1
	[[ -e "${gitdir}/aidevops-generation.json" ]] || return 1
	printf 'Skipping %s: managed by lifecycle registry\n' "$wt_path" >&2
	log_worktree_removal_event "$_WTAR_SKIPPED" "$_WTAR_WH_CALLER" "$wt_path" "registry-managed" "$_WT_CLEAN_MODE_SKIPPED"
	return 0
}

# Determine if a worktree entry is merged, and print it if so.
# Args: $1=wt_path, $2=wt_branch, $3=default_branch, $4=remote_state_unknown,
#       $5=merged_pr_branches, $6=open_pr_branches, $7=force_merged,
#       $8=closed_pr_branches
# Outputs merge_type<TAB>audit_context to stdout if safely merged.
_clean_classify_worktree() {
	local wt_path="$1"
	local wt_branch="$2"
	local default_br="$3"
	local remote_unknown="$4"
	local merged_prs="$5"
	local open_prs="$6"
	local force_merged="$7"
	local closed_prs="${8:-}"

	local merge_type=""
	local head_sha="unknown"
	local proof_result="unavailable"
	local audit_context=""
	_WT_CLEAN_LAST_MERGE_TYPE=""
	_WT_CLEAN_LAST_AUDIT_CONTEXT=""
	_WT_CLEAN_LAST_PRESERVE_BRANCH="$_WT_CLEAN_BOOL_FALSE"

	_clean_skip_pinned_worktree "$wt_path" "$wt_branch" "$default_br" && return 0

	if [[ "${_WT_CLEAN_CAPACITY_MODE:-false}" == true ]]; then
		_clean_classify_capacity_worktree "$wt_path" "$wt_branch" "$default_br" "$merged_prs" "$open_prs" || true
		return 0
	fi

	if _clean_protected_contains "$wt_path" &&
		! _clean_branch_has_terminal_pr_proof "$wt_branch" "$merged_prs" "$closed_prs"; then
		log_worktree_removal_event "$_WTAR_SKIPPED" "$_WTAR_WH_CALLER" "$wt_path" "$_WT_CLEAN_REASON_PROTECTED_PASS" "$_WT_CLEAN_MODE_SKIPPED" \
			"branch=$wt_branch target_branch=$default_br owner_guard=protected protected_status=pass-local"
		return 0
	fi

	if ! merge_type=$(_clean_select_merge_type "$wt_path" "$wt_branch" "$default_br" "$remote_unknown" "$merged_prs" "$closed_prs"); then
		return 0
	fi

	head_sha=$(_clean_branch_head "$wt_branch" 2>/dev/null || printf '%s' "unknown")
	local proof_pair
	if proof_pair=$(_clean_resolve_merge_proof "$wt_branch" "$default_br" "$merge_type" "$merged_prs"); then
		IFS=$'\t' read -r merge_type proof_result <<<"$proof_pair"
	else
		IFS=$'\t' read -r merge_type proof_result <<<"$proof_pair"
		proof_result="$_WT_CLEAN_PROOF_NOT_ANCESTOR"
		if _clean_skip_unknown_pr_proof "$wt_path" "$wt_branch" "$default_br" "$head_sha"; then
			return 0
		fi
		local closed_issue_number
		if closed_issue_number=$(_clean_closed_issue_archive_allowed "$wt_path" "$wt_branch" "$default_br" "$open_prs"); then
			merge_type="$_WT_CLEAN_TYPE_CLOSED_ISSUE_ARCHIVE"
			audit_context=$(_clean_branch_merge_proof_context "$wt_branch" "$default_br" "$head_sha" "$proof_result")
			audit_context="${audit_context} issue=${closed_issue_number} recovery_path=branch-preserved-closed-issue"
			_WT_CLEAN_LAST_MERGE_TYPE="$merge_type"
			_WT_CLEAN_LAST_AUDIT_CONTEXT="$audit_context"
			_WT_CLEAN_LAST_PRESERVE_BRANCH="$_WT_CLEAN_BOOL_TRUE"
			printf '%s\t%s\n' "$merge_type" "$audit_context"
			return 0
		fi
		audit_context=$(_clean_branch_merge_proof_context "$wt_branch" "$default_br" "$head_sha" "$proof_result")
		log_worktree_removal_event "$_WTAR_SKIPPED" "$_WTAR_WH_CALLER" "$wt_path" "branch-merged-unproven" "$_WT_CLEAN_MODE_SKIPPED" "$audit_context"
		return 0
	fi

	# Terminal PR/closed-issue proof means the worktree is no longer active work.
	# Keep hard current/canonical/process-cwd guards, but do not let stale owner,
	# protected-pass, grace, or dirty markers preserve terminal clutter forever.
	if _clean_merge_type_has_terminal_pr_proof "$merge_type" ||
		_clean_branch_has_terminal_pr_proof "$wt_branch" "$merged_prs" "$closed_prs"; then
		_clean_terminal_owner_blocks_cleanup "$wt_path" && return 0
		_skip_cleanup_for_current_worktree "$wt_path" "$wt_branch" && return 0
	else
		# Apply safety checks using shared helper
		if should_skip_cleanup "$wt_path" "$wt_branch" "$default_br" "$open_prs" "$force_merged"; then
			_clean_protected_mark "$wt_path"
			return 0
		fi
	fi

	if [[ "$merge_type" == "$_WT_CLEAN_TYPE_REMOTE_TRACKING_MERGED" ]]; then
		audit_context=$(_clean_branch_merge_proof_context "$wt_branch" "$default_br" "$head_sha" "$proof_result" "$_WT_CLEAN_PROOF_REMOTE_TRACKING_DEFAULT")
	elif _clean_branch_requires_ancestor_proof "$merge_type"; then
		audit_context=$(_clean_branch_merge_proof_context "$wt_branch" "$default_br" "$head_sha" "$proof_result")
	else
		audit_context=$(_clean_branch_merge_proof_context "$wt_branch" "$default_br" "$head_sha" "$proof_result" "$_WT_CLEAN_PROOF_GH_MERGED_PR_STATE")
	fi

	if [[ "$merge_type" == "remote deleted" ]]; then
		if _clean_skip_unknown_pr_proof "$wt_path" "$wt_branch" "$default_br" "$head_sha"; then
			return 0
		fi
	fi

	if worktree_has_changes "$wt_path" && [[ "$force_merged" == "true" ]]; then
		# PR is confirmed merged — dirty state is abandoned WIP, safe to force-remove
		merge_type="$merge_type, dirty (force)"
	fi

	_WT_CLEAN_LAST_MERGE_TYPE="$merge_type"
	_WT_CLEAN_LAST_AUDIT_CONTEXT="$audit_context"
	printf '%s\t%s\n' "$merge_type" "$audit_context"
	return 0
}

# Scan worktrees and print those eligible for cleanup. Returns 0 if any found, 1 if none.
# Args: $1=default_branch, $2=main_worktree_path, $3=remote_state_unknown,
#       $4=merged_pr_branches, $5=open_pr_branches, $6=force_merged,
#       $7=closed_pr_branches
_clean_scan_merged() {
	local default_br="$1"
	local main_wt_path="$2"
	local remote_unknown="$3"
	local merged_prs="$4"
	local open_prs="$5"
	local force_merged="$6"
	local closed_prs="${7:-}"

	local found_any=false
	local worktree_path=""
	local worktree_branch=""

	while IFS= read -r line; do
		if [[ "$line" =~ ^worktree\ (.+)$ ]]; then
			worktree_path="${BASH_REMATCH[1]}"
		elif [[ "$line" =~ ^branch\ refs/heads/(.+)$ ]]; then
			worktree_branch="${BASH_REMATCH[1]}"
		elif [[ -z "$line" ]]; then
			if [[ -n "$worktree_branch" ]] && [[ "$worktree_branch" != "$default_br" ]] && [[ "$worktree_path" != "$main_wt_path" ]]; then
				local merge_type
				_clean_classify_worktree "$worktree_path" "$worktree_branch" "$default_br" "$remote_unknown" "$merged_prs" "$open_prs" "$force_merged" "$closed_prs" >/dev/null
				merge_type="$_WT_CLEAN_LAST_MERGE_TYPE"
				if [[ -n "$merge_type" ]]; then
					found_any=true
					echo -e "  ${YELLOW}$worktree_branch${NC} ($merge_type)" >&2
					echo "    $worktree_path" >&2
					echo "" >&2
				fi
			fi
			worktree_path=""
			worktree_branch=""
		fi
	done < <(
		_clean_removal_inventory
	)

	[[ "$found_any" == "true" ]] && return 0
	return 1
}

# Capture verified compact recovery evidence before any source removal. This is the
# only physical-removal preparation permitted when process-CWD visibility is
# degraded, so interruption or a late lock always leaves a recoverable archive.
_clean_archive_worktree_recoverably() {
	local worktree_path="$1"
	local caller="${2:-${_WTAR_WH_CALLER:-worktree-helper.sh}}"
	_WT_CLEAN_RECOVERABLE_FAILURE_DETAIL=""
	_WT_CLEAN_RECOVERABLE_ARCHIVE_PATH=""

	[[ -n "$worktree_path" ]] || return 1
	if [[ ! -e "$worktree_path" && ! -L "$worktree_path" ]]; then
		_WT_CLEAN_RECOVERABLE_FAILURE_DETAIL="path-already-gone"
		return 0
	fi
	if ! archive_worktree_path_recoverably "$worktree_path" "$caller" \
		"recoverable-cleanup"; then
		_WT_CLEAN_RECOVERABLE_FAILURE_DETAIL="archive-copy-failed"
		return 1
	fi
	_WT_CLEAN_RECOVERABLE_ARCHIVE_PATH="$WORKTREE_RECOVERABLE_ARCHIVE_PATH"
	return 0
}

_clean_merge_type_has_terminal_pr_state() {
	local merge_type="$1"
	case "$merge_type" in
	"$_WT_CLEAN_TYPE_SQUASH_MERGED_PR" | "$_WT_CLEAN_TYPE_CLOSED_PR") return 0 ;;
	esac
	return 1
}

_clean_remove_recoverably_after_lease() {
	local worktree_path="$1"
	local audit_context="$2"
	local recoverable_archive=""

	if ! _clean_archive_worktree_recoverably "$worktree_path"; then
		log_worktree_removal_event "$_WTAR_SKIPPED" "$_WTAR_WH_CALLER" "$worktree_path" \
			"recoverable-archive-failed" "$_WT_CLEAN_MODE_SKIPPED" \
			"$audit_context recoverable_backends=${_WT_CLEAN_RECOVERABLE_FAILURE_DETAIL:-unknown}"
		_WT_CLEAN_LAST_REMOVAL_OUTCOME="$_WT_CLEAN_OUTCOME_FAILED"
		return 1
	fi
	recoverable_archive="$_WT_CLEAN_RECOVERABLE_ARCHIVE_PATH"
	if [[ -z "$recoverable_archive" && ! -e "$worktree_path" && ! -L "$worktree_path" ]]; then
		return 0
	fi
	if ! _clean_has_exact_removal_lease "$worktree_path"; then
		log_worktree_removal_event "$_WTAR_SKIPPED" "$_WTAR_WH_CALLER" "$worktree_path" \
			"cleanup-lease-changed-after-archive" "$_WT_CLEAN_MODE_SKIPPED" "$audit_context"
		_WT_CLEAN_LAST_REMOVAL_OUTCOME="$_WT_CLEAN_OUTCOME_FAILED"
		return 1
	fi
	if ! remove_archived_worktree_path "$worktree_path" "$recoverable_archive" \
		"$_WTAR_WH_CALLER" "$_WT_CLEAN_REASON_BRANCH_MERGED" "$audit_context" \
		"$_WT_CLEAN_BOOL_TRUE" "$_WT_CLEAN_BOOL_FALSE"; then
		log_worktree_removal_event "$_WTAR_SKIPPED" "$_WTAR_WH_CALLER" "$worktree_path" \
			"recoverable-remove-failed" "$_WT_CLEAN_MODE_SKIPPED" "$audit_context"
		_WT_CLEAN_LAST_REMOVAL_OUTCOME="$_WT_CLEAN_OUTCOME_FAILED"
		return 1
	fi
	return 0
}

_clean_worktree_index_is_readable() {
	local worktree_path="$1"
	local worktree_branch="$2"
	local audit_context="$3"

	# An absent source has no index to protect; the archive step reports
	# path-already-gone and only stale metadata remains to be pruned.
	if [[ ! -e "$worktree_path" && ! -L "$worktree_path" ]]; then
		return 0
	fi
	if GIT_OPTIONAL_LOCKS=0 git -C "$worktree_path" status --porcelain >/dev/null 2>&1; then
		return 0
	fi
	log_worktree_removal_event "$_WTAR_SKIPPED" "$_WTAR_WH_CALLER" "$worktree_path" \
		"unreadable-git-state" "$_WT_CLEAN_MODE_SKIPPED" \
		"branch=${worktree_branch:-detached} $audit_context"
	echo -e "${YELLOW}Skipped $worktree_branch - Git index/state is unreadable${NC}" >&2
	return 1
}

# GH#41717: retire one verified tree by renaming it into <base>/.reclaim-trash
# and deregistering it (O(1)); the reaper deletes it later. Returns 1 for any
# refusal (locked, symlink, cross-device rename, no python) leaving the tree
# untouched so the caller falls back to `git worktree remove`.
# Args: $1 = worktree path
_clean_retire_to_trash() {
	local worktree_path="$1"
	local tool="${SCRIPT_DIR:-}/../worker-lifecycle/worktree-trash-reap.py"
	local python=""
	[[ -n "${SCRIPT_DIR:-}" && -f "$tool" ]] || return 1
	[[ ! -L "$worktree_path" && -d "$worktree_path" ]] || return 1
	python=$(command -v python3) || return 1
	"$python" -E -s -B "$tool" --retire "$worktree_path" >/dev/null 2>&1 || return 1
	[[ ! -e "$worktree_path" ]] || return 1
	# Newline-separated so bases containing spaces stay one entry.
	case $'\n'"${_WT_CLEAN_TRASH_BASES}"$'\n' in
	*$'\n'"${worktree_path%/*}"$'\n'*) ;;
	*) _WT_CLEAN_TRASH_BASES="${_WT_CLEAN_TRASH_BASES:+${_WT_CLEAN_TRASH_BASES}$'\n'}${worktree_path%/*}" ;;
	esac
	return 0
}

# GH#41717: trash retirement first (the reaper deletes later); any refusal
# leaves the tree untouched and falls back to `git worktree remove`.
# Git is the final physical-removal authority: cleanup never falls back to rm.
# Sets _WT_CLEAN_LAST_REMOVAL_VIA to trash or git.
# Args: $1 = worktree path, $2 = true when --force applies
_clean_remove_trash_or_git() {
	local worktree_path="$1"
	local use_force="$2"
	local remove_flag=""
	_WT_CLEAN_LAST_REMOVAL_VIA="git"
	# A dirty tree without --force-merged proof must still be refused by
	# non-forced `git worktree remove`, so it is never retired.
	if { [[ "$use_force" == "$_WT_CLEAN_BOOL_TRUE" ]] || ! worktree_has_changes "$worktree_path"; } &&
		_clean_retire_to_trash "$worktree_path"; then
		_WT_CLEAN_LAST_REMOVAL_VIA="trash"
		return 0
	fi
	[[ "$use_force" != "$_WT_CLEAN_BOOL_TRUE" ]] || remove_flag="--force"
	# shellcheck disable=SC2086
	git worktree remove $remove_flag "$worktree_path" 2>/dev/null || return 1
	return 0
}

# Launch the detached trash reaper once per pass for each base that received
# trash. flock inside the reaper collapses concurrent launches.
_clean_launch_trash_reapers() {
	local tool="${SCRIPT_DIR:-}/../worker-lifecycle/worktree-trash-reap.py"
	local python="" base=""
	[[ -n "$_WT_CLEAN_TRASH_BASES" && -f "$tool" ]] || return 0
	python=$(command -v python3) || return 0
	while IFS= read -r base; do
		[[ -n "$base" && -d "${base}/.reclaim-trash" ]] || continue
		if command -v setsid >/dev/null 2>&1; then
			setsid nohup "$python" -E -s -B "$tool" --base-dir "$base" \
				</dev/null >>"${AIDEVOPS_CLEANUP_LOG:-${HOME}/.aidevops/logs/cleanup_worktrees.log}" 2>&1 &
		else
			nohup "$python" -E -s -B "$tool" --base-dir "$base" \
				</dev/null >>"${AIDEVOPS_CLEANUP_LOG:-${HOME}/.aidevops/logs/cleanup_worktrees.log}" 2>&1 &
		fi
		disown "$!" 2>/dev/null || true
	done <<<"$_WT_CLEAN_TRASH_BASES"
	_WT_CLEAN_TRASH_BASES=""
	return 0
}

_clean_remove_classified_worktree() {
	local worktree_path="$1"
	local worktree_branch="$2"
	local force_merged="$3"
	local preserve_branch="$4"
	local audit_context="$5"
	local repo_context="$6"
	local removal_mode="${7:-$_WT_CLEAN_MODE_PERMANENT}"
	local recovery_authorized="${8:-$_WT_CLEAN_BOOL_FALSE}"
	local use_force="$_WT_CLEAN_BOOL_FALSE"
	local removed="$_WT_CLEAN_BOOL_FALSE"
	local guard_status=0
	local audit_reason="$_WT_CLEAN_REASON_BRANCH_MERGED"
	local completed_mode="$_WT_CLEAN_MODE_PERMANENT"
	_WT_CLEAN_LAST_REMOVAL_OUTCOME="$_WT_CLEAN_OUTCOME_SKIPPED"

	if worktree_removal_guard "$worktree_path" "$_WTAR_WH_CALLER" "$_WT_CLEAN_REASON_BRANCH_MERGED"; then
		guard_status=0
	else
		guard_status=$?
	fi
	if [[ "$removal_mode" == "$_WT_CLEAN_MODE_RECOVERABLE" ]]; then
		[[ "$recovery_authorized" == "$_WT_CLEAN_BOOL_TRUE" ]] || return 1
		[[ "$guard_status" -eq 0 ]] || return 1
	elif [[ "$guard_status" -ne 0 ]]; then
		return "$guard_status"
	fi
	_clean_worktree_index_is_readable "$worktree_path" "$worktree_branch" "$audit_context" || return 1
	if [[ "$removal_mode" == "$_WT_CLEAN_MODE_RECOVERABLE" ]]; then
		worktree_has_changes "$worktree_path" && return 1
		_branch_has_active_interactive_claim "$worktree_path" "$worktree_branch" && return 1
		_clean_has_exact_removal_lease "$worktree_path" || return 1
	fi

	if worktree_has_changes "$worktree_path" && [[ "$force_merged" == "$_WT_CLEAN_BOOL_TRUE" ]]; then
		use_force="$_WT_CLEAN_BOOL_TRUE"
	fi
	if [[ "$removal_mode" == "$_WT_CLEAN_MODE_RECOVERABLE" ]]; then
		_clean_remove_recoverably_after_lease "$worktree_path" "$audit_context" || return 1
		removed="$_WT_CLEAN_BOOL_TRUE"
		completed_mode="$_WT_CLEAN_MODE_RECOVERABLE"
	elif [[ "$preserve_branch" == "$_WT_CLEAN_BOOL_TRUE" ]]; then
		if _clean_remove_preserving_branch "$worktree_path" "$worktree_branch" "$audit_context"; then
			removed="$_WT_CLEAN_BOOL_TRUE"
			audit_reason="$_WT_CLEAN_REASON_CLOSED_ISSUE_ARCHIVE"
			completed_mode="$_WT_CLEAN_MODE_BRANCH_PRESERVED"
			if [[ -n "$_WT_CLEAN_LAST_ARCHIVE_ID" ]]; then
				audit_context="${audit_context} dirty_backup=${_WT_CLEAN_LAST_ARCHIVE_ID}"
			fi
		fi
	else
		if _clean_remove_trash_or_git "$worktree_path" "$use_force"; then
			removed="$_WT_CLEAN_BOOL_TRUE"
			if [[ "$_WT_CLEAN_LAST_REMOVAL_VIA" == trash ]]; then
				audit_context="${audit_context} removal=trash"
				completed_mode="$_WT_CLEAN_MODE_TRASH"
			fi
		fi
	fi
	if [[ "$removed" != "$_WT_CLEAN_BOOL_TRUE" ]]; then
		_WT_CLEAN_LAST_REMOVAL_OUTCOME="$_WT_CLEAN_OUTCOME_FAILED"
		echo -e "${RED}Failed to remove $worktree_branch - may have uncommitted changes${NC}" >&2
		return 1
	fi
	if ! prune_missing_worktree_metadata "$repo_context" "$worktree_path"; then
		log_worktree_removal_event "$_WTAR_SKIPPED" "$_WTAR_WH_CALLER" "$worktree_path" \
			"metadata-prune-failed" "$_WT_CLEAN_MODE_PARTIAL" "$audit_context"
		_WT_CLEAN_LAST_REMOVAL_OUTCOME="$_WT_CLEAN_OUTCOME_FAILED"
		return 1
	fi
	_clean_release_removal_lease "$worktree_path" || true
	# GH#34285: remove aidevops-labelled Docker resources for this worktree.
	if declare -F docker_resource_auto_teardown >/dev/null 2>&1; then
		docker_resource_auto_teardown "$worktree_path"
	fi
	if [[ "$preserve_branch" != "$_WT_CLEAN_BOOL_TRUE" ]]; then
		localdev_auto_branch_rm "$worktree_branch"
		if [[ -f "${SCRIPT_DIR}/local-branch-cleanup-helper.sh" ]]; then
			bash "${SCRIPT_DIR}/local-branch-cleanup-helper.sh" --repo "$repo_context" --branch "$worktree_branch" --apply ||
				printf 'branch preserved: local branch cleanup failed for %s\n' "$worktree_branch" >&2
		else
			printf 'branch preserved: local branch cleanup helper unavailable for %s\n' "$worktree_branch" >&2
		fi
	fi
	log_worktree_removal_event "$_WTAR_REMOVED" "$_WTAR_WH_CALLER" "$worktree_path" "$audit_reason" "$completed_mode" "$audit_context"
	if declare -F full_loop_mark_cleanup_cleaned_for_worktree >/dev/null 2>&1; then
		full_loop_mark_cleanup_cleaned_for_worktree "$worktree_path" || true
	fi
	printf '%s\n' "$_WT_CLEAN_COMPLETED_EVENT"
	_WT_CLEAN_LAST_REMOVAL_OUTCOME="$_WT_CLEAN_OUTCOME_REMOVED"
	return 0
}

_clean_remove_candidate_after_lease() {
	local worktree_path="$1"
	local worktree_branch="$2"
	local force_merged="$3"
	local preserve_branch="$4"
	local audit_context="$5"
	local main_wt_path="$6"
	_WT_CLEAN_LAST_REMOVAL_OUTCOME="$_WT_CLEAN_OUTCOME_SKIPPED"

	if ! worktree_removal_guard "$worktree_path" "$_WTAR_WH_CALLER" "$_WT_CLEAN_REASON_BRANCH_MERGED"; then
		_clean_release_removal_lease "$worktree_path" || true
		echo -e "${YELLOW}Skipped $worktree_branch - removal guard refused path${NC}" >&2
		return 1
	fi

	if _clean_remove_classified_worktree "$worktree_path" "$worktree_branch" "$force_merged" "$preserve_branch" "$audit_context" "$main_wt_path"; then
		return 0
	fi
	_clean_release_removal_lease "$worktree_path" || true
	return 1
}

# Remove worktrees that are eligible for cleanup (second pass after user confirmation).

# Succeed when a porcelain record names a private lifecycle retirement tree.
_clean_record_is_private_retirement() {
	local record="$1"
	local record_path="${record%%$'\n'*}"
	[[ "$record_path" == "worktree "* ]] || return 1
	aidevops_worktree_is_private_retirement "${record_path#worktree }" && return 0
	return 1
}

# Every cleanup enumeration of registered worktrees. Private lifecycle
# retirement trees are omitted: only the journaled lifecycle sweep may classify
# or remove them (GH#41503). Rotate a capacity pass after the last attempted
# worktree. The cursor affects ordering only; classification, leases and
# physical-removal guards still run.
_clean_removal_inventory() {
	local record="" line="" saved="" start=0 index=0 offset=0
	local records=()
	if [[ "${_WT_CLEAN_CAPACITY_MODE:-false}" == true && -f "$_WT_CLEAN_CAPACITY_CURSOR" ]]; then
		IFS= read -r saved <"$_WT_CLEAN_CAPACITY_CURSOR" || true
	fi
	while IFS= read -r line; do
		record="${record}${line}"$'\n'
		if [[ -z "$line" ]]; then
			if ! _clean_record_is_private_retirement "$record"; then
				records+=("$record")
				[[ -z "$saved" || "$record" != "worktree ${saved}"$'\n'* ]] || start=${#records[@]}
			fi
			record=""
		fi
	done < <(
		git worktree list --porcelain
		printf '\n'
	)
	for ((offset = 0; offset < ${#records[@]}; offset++)); do
		index=$(((start + offset) % ${#records[@]}))
		printf '%s' "${records[$index]}"
	done
	return 0
}

# t19076 (GH#38818): read-only. Returns 0 (stop) when a capacity pass has a
# valid deadline that has passed, so the pass ends before the caller's hard
# timeout can kill git inside `git worktree remove` and leave a half-deleted
# tree. Touches neither the cursor nor the attempt count.
_clean_capacity_deadline_stop() {
	local candidate="$1"
	local deadline="${AIDEVOPS_WORKTREE_CLEAN_DEADLINE_EPOCH:-}"
	[[ "${_WT_CLEAN_CAPACITY_MODE:-false}" == true ]] || return 1
	[[ "$deadline" =~ ^[0-9]{9,11}$ ]] || return 1
	[[ "$(date +%s)" -ge "$deadline" ]] || return 1
	echo "Capacity pass: deadline reached before ${candidate}; no further removals this pass" >&2
	return 0
}

# Args: $1=default_branch, $2=main_worktree_path, $3=remote_state_unknown,
#       $4=merged_pr_branches, $5=open_pr_branches, $6=force_merged,
#       $7=closed_pr_branches
_clean_capacity_checkpoint() {
	local wt_path="$1"
	[[ "${_WT_CLEAN_CAPACITY_MODE:-false}" == true ]] || return 0
	# GH#41717: removal is O(1) via trash, so a valid deadline is the only stop;
	# the fixed cap remains only as a guard when no deadline was supplied.
	if [[ ! "${AIDEVOPS_WORKTREE_CLEAN_DEADLINE_EPOCH:-}" =~ ^[0-9]{9,11}$ ]]; then
		[[ "$capacity_attempted" -lt 20 ]] || return 1
	fi
	! _clean_capacity_deadline_stop "$wt_path" || return 1
	# Write ahead so a slow/interrupted removal cannot starve later trees.
	printf '%s\n' "$wt_path" >"$_WT_CLEAN_CAPACITY_CURSOR" || return 1
	capacity_attempted=$((capacity_attempted + 1))
	return 0
}

# GH#37342: capacity vetoes are fail-closed and were silent, so a pass that
# examined trees but removed nothing was indistinguishable from "no candidates".
# Print one summary per capacity pass (stderr reaches cleanup_worktrees.log).
_clean_capacity_report() {
	local attempted="$1"
	local unknown_reasons="none"
	[[ "${_WT_CLEAN_CAPACITY_MODE:-false}" == true ]] || return 0
	unknown_reasons=$(_clean_pr_proof_unknown_context) || unknown_reasons="none"
	printf 'Capacity pass: attempted=%s candidates=%s pr_proof_unknown=%s open_query_failures=%s\n' \
		"$attempted" "${_WT_CLEAN_CAPACITY_CANDIDATES:-0}" "$unknown_reasons" \
		"${_WT_CLEAN_CAPACITY_OPEN_QUERY_FAILURES:-0}" >&2
	return 0
}

_clean_remove_merged() {
	local default_br="$1"
	local main_wt_path="$2"
	local remote_unknown="$3"
	local merged_prs="$4"
	local open_prs="$5"
	local force_merged="$6"
	local closed_prs="${7:-}"

	local worktree_path=""
	local worktree_branch=""
	local removal_failures=0
	local capacity_attempted=0
	_WT_CLEAN_CAPACITY_CANDIDATES=0
	_WT_CLEAN_CAPACITY_OPEN_QUERY_FAILURES=0

	while IFS= read -r line; do
		if [[ "$line" =~ ^worktree\ (.+)$ ]]; then
			worktree_path="${BASH_REMATCH[1]}"
		elif [[ "$line" =~ ^branch\ refs/heads/(.+)$ ]]; then
			worktree_branch="${BASH_REMATCH[1]}"
		elif [[ -z "$line" ]]; then
			if [[ -n "$worktree_branch" ]] && [[ "$worktree_branch" != "$default_br" ]] && [[ "$worktree_path" != "$main_wt_path" ]]; then
				_clean_capacity_checkpoint "$worktree_path" || break
				if _clean_protected_contains "$worktree_path" &&
					! _clean_branch_has_terminal_pr_proof "$worktree_branch" "$merged_prs" "$closed_prs"; then
					log_worktree_removal_event "$_WTAR_SKIPPED" "$_WTAR_WH_CALLER" "$worktree_path" "$_WT_CLEAN_REASON_PROTECTED_PASS" "$_WT_CLEAN_MODE_SKIPPED" \
						"branch=$worktree_branch target_branch=$default_br owner_guard=protected protected_status=pass-local"
					worktree_path=""
					worktree_branch=""
					continue
				fi
				local merge_type
				local audit_context
				_clean_classify_worktree "$worktree_path" "$worktree_branch" "$default_br" "$remote_unknown" "$merged_prs" "$open_prs" "$force_merged" "$closed_prs" >/dev/null
				merge_type="$_WT_CLEAN_LAST_MERGE_TYPE"
				audit_context="$_WT_CLEAN_LAST_AUDIT_CONTEXT"
				local preserve_branch="$_WT_CLEAN_LAST_PRESERVE_BRANCH"
				if [[ -n "$merge_type" ]]; then
					# Classification can outlast the deadline; re-check before any lease.
					_clean_capacity_deadline_stop "$worktree_path" && break
					echo -e "${BLUE}Removing $worktree_branch...${NC}" >&2
					if _clean_protected_contains "$worktree_path" &&
						! _clean_branch_has_terminal_pr_proof "$worktree_branch" "$merged_prs" "$closed_prs"; then
						log_worktree_removal_event "$_WTAR_SKIPPED" "$_WTAR_WH_CALLER" "$worktree_path" "$_WT_CLEAN_REASON_PROTECTED_PASS" "$_WT_CLEAN_MODE_SKIPPED" \
							"branch=$worktree_branch target_branch=$default_br owner_guard=protected protected_status=pass-local"
						echo -e "${YELLOW}Skipped $worktree_branch - protected earlier in this cleanup pass${NC}" >&2
						worktree_path=""
						worktree_branch=""
						continue
					fi
					if is_worktree_owned_by_others "$worktree_path"; then
						log_worktree_removal_event "$_WTAR_SKIPPED" "$_WTAR_WH_CALLER" "$worktree_path" "$_WT_CLEAN_REASON_OWNED_SKIP" "$_WT_CLEAN_MODE_SKIPPED"
						echo -e "${YELLOW}Skipped $worktree_branch - worktree was reclaimed before removal${NC}" >&2
						worktree_path=""
						worktree_branch=""
						continue
					fi
					if ! _clean_acquire_removal_lease "$worktree_path" "$worktree_branch"; then
						log_worktree_removal_event "$_WTAR_SKIPPED" "$_WTAR_WH_CALLER" "$worktree_path" "cleanup-lease-skip" "$_WT_CLEAN_MODE_SKIPPED"
						echo -e "${YELLOW}Skipped $worktree_branch - cleanup lease was not acquired${_WT_CLEAN_LAST_LEASE_REFUSAL:+: $_WT_CLEAN_LAST_LEASE_REFUSAL}${NC}" >&2
						worktree_path=""
						worktree_branch=""
						continue
					fi
					if ! _clean_remove_candidate_after_lease "$worktree_path" "$worktree_branch" "$force_merged" "$preserve_branch" \
						"$audit_context" "$main_wt_path"; then
						if [[ "$_WT_CLEAN_LAST_REMOVAL_OUTCOME" == "$_WT_CLEAN_OUTCOME_FAILED" ]]; then
							removal_failures=$((removal_failures + 1))
						fi
					fi
				fi
			fi
			worktree_path=""
			worktree_branch=""
		fi
	done < <(
		_clean_removal_inventory
	)

	_clean_launch_trash_reapers
	_clean_capacity_report "$capacity_attempted"
	[[ "$removal_failures" -eq 0 ]] || return 1
	return 0
}

