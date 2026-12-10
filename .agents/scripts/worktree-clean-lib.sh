#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# shellcheck disable=SC2034
# =============================================================================
# Worktree Clean Library — Merged-branch worktree cleanup helpers
# =============================================================================
# Functions for detecting and removing worktrees whose branches have been
# merged, squash-merged, remote-deleted, or abandoned (closed PR).
#
# Extracted from worktree-helper.sh (GH#21409) to reduce the orchestrator
# below the 2000-line file-size-debt threshold.
#
# Usage: source "${SCRIPT_DIR}/worktree-clean-lib.sh"
#
# Dependencies:
#   - shared-constants.sh (colour vars, register/unregister_worktree, etc.)
#   - audit-worktree-removal-helper.sh (log_worktree_removal_event, _WTAR_*)
#     Must be sourced by the orchestrator before this library is loaded.
#   - worktree-helper.sh helper functions (resolved at call time):
#       worktree_has_changes, branch_was_pushed,
#       _branch_exists_on_any_remote, get_default_branch,
#       localdev_auto_branch_rm, assert_git_available,
#       assert_main_worktree_sane
#   - _WTAR_WH_CALLER must be set in the orchestrator before calling any
#     function in this library.
#
# Part of aidevops framework: https://aidevops.sh

# Apply strict mode only when executed directly (not when sourced)
[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

# Include guard
[[ -n "${_WORKTREE_CLEAN_LIB_LOADED:-}" ]] && return 0
_WORKTREE_CLEAN_LIB_LOADED=1
# Cleared again below if a sub-library import fails, so a retry reloads.
_WT_CLEAN_DEFERRED_MARKER=".agents/.full-loop-cleanup-deferred"
_WT_CLEAN_DEFERRED_OWNER_PID=""
_WT_CLEAN_REASON_OWNED_SKIP="owned-skip"
_WT_CLEAN_REMOVAL_LEASE_SESSION="cleanup:$$"
_WT_CLEAN_REMOVAL_LEASE_TASK="worktree-removal"
_WT_CLEAN_MARKER_CLOCK_SKEW_SECONDS=2

# SCRIPT_DIR fallback — covers sourcing from test harnesses or direct invocation
if [[ -z "${SCRIPT_DIR:-}" ]]; then
	# Pure-bash dirname replacement — avoids external binary dependency
	_lib_path="${BASH_SOURCE[0]%/*}"
	[[ "$_lib_path" == "${BASH_SOURCE[0]}" ]] && _lib_path="."
	SCRIPT_DIR="$(cd "$_lib_path" && pwd)"
	unset _lib_path
fi
# Private lifecycle retirement predicate (GH#41503), from this library's own directory.
if ! declare -F aidevops_worktree_is_private_retirement >/dev/null 2>&1; then
	_wt_clean_lib_dir="${BASH_SOURCE[0]%/*}"
	[[ "$_wt_clean_lib_dir" == "${BASH_SOURCE[0]}" ]] && _wt_clean_lib_dir="."
	# shellcheck source=./worktree-paths.sh
	source "${_wt_clean_lib_dir}/worktree-paths.sh" || return 1
	unset _wt_clean_lib_dir
fi

if [[ -f "${SCRIPT_DIR}/full-loop-cleanup-receipt.sh" ]]; then
	# shellcheck source=./full-loop-cleanup-receipt.sh
	source "${SCRIPT_DIR}/full-loop-cleanup-receipt.sh"
fi

# --- Functions ---
# --- Source sub-libraries (resolved from this library's own directory) ---
_wt_clean_sub_dir="${BASH_SOURCE[0]%/*}"
[[ "$_wt_clean_sub_dir" == "${BASH_SOURCE[0]}" ]] && _wt_clean_sub_dir="."

# shellcheck source=./worktree-clean-lib-skip.sh
source "${_wt_clean_sub_dir}/worktree-clean-lib-skip.sh" || { unset _WORKTREE_CLEAN_LIB_LOADED; return 1; }
# shellcheck source=./worktree-clean-lib-proof.sh
source "${_wt_clean_sub_dir}/worktree-clean-lib-proof.sh" || { unset _WORKTREE_CLEAN_LIB_LOADED; return 1; }
# shellcheck source=./worktree-clean-lib-archive.sh
source "${_wt_clean_sub_dir}/worktree-clean-lib-archive.sh" || { unset _WORKTREE_CLEAN_LIB_LOADED; return 1; }
# shellcheck source=./worktree-clean-lib-remove.sh
source "${_wt_clean_sub_dir}/worktree-clean-lib-remove.sh" || { unset _WORKTREE_CLEAN_LIB_LOADED; return 1; }
unset _wt_clean_sub_dir

# --- Orchestrator ---

# Clean up worktrees whose branches have been merged, remote-deleted, or squash-merged.
# Supports --auto (non-interactive) and --force-merged (skip confirmation for merged).
# Safety checks (GH#5694):
#   - Grace period: worktrees younger than WORKTREE_CLEAN_GRACE_HOURS (default 4h) are skipped
#   - Open PR check: worktrees with an open PR are skipped (active work in progress)
#   - Zero-commit + dirty check: branch with 0 commits ahead AND dirty files = in-progress, not merged
# t2559: preflight guard for cmd_clean. Combines L1 (empty-derivation),
# L2 (sane main-worktree-path), and L3 (git-in-PATH) into a single entry point.
# On success, prints the validated main_worktree_path to stdout and returns 0.
# On any failure, prints the reason to stderr and returns 1 so cmd_clean can
# refuse to touch any filesystem state.
#
# Extracted to keep cmd_clean body under the 100-line complexity threshold
# while preserving all four defensive layers from the 2026-04-20 incident.
_clean_preflight_main_worktree() {
	# L3: refuse to run cleanup at all if git is missing from PATH.
	# Without git, the worktree-list derivation below returns empty, and the
	# downstream `[[ "$worktree_path" != "$main_wt_path" ]]` guard reduces to
	# "!= empty" — always true for real paths — and canonical gets swept.
	if command -v assert_git_available >/dev/null 2>&1; then
		if ! assert_git_available; then
			echo -e "${RED}Refusing worktree cleanup — git not in PATH${NC}" >&2
			return 1
		fi
	fi

	# L1: derive main worktree path from porcelain; fail loud on empty output.
	# The first entry in `git worktree list --porcelain` is always the main
	# worktree. Avoid piping through head — with set -o pipefail and many
	# worktrees, head closes the pipe early → git SIGPIPE (exit 141) →
	# pipefail → set -e abort.
	if ! git rev-parse --git-dir >/dev/null 2>&1; then
		echo -e "${YELLOW}Warning: skipping worktree cleanup — current directory is not a git repository${NC}" >&2
		return 1
	fi

	local _porcelain main_worktree_path
	_porcelain=$(git worktree list --porcelain 2>/dev/null)
	if [[ -z "$_porcelain" ]]; then
		echo -e "${RED}FATAL: 'git worktree list --porcelain' returned empty — refusing cleanup${NC}" >&2
		return 1
	fi
	main_worktree_path="${_porcelain%%$'\n'*}"           # first line
	main_worktree_path="${main_worktree_path#worktree }" # strip prefix

	# L2: validate the extracted path is sane (non-empty, absolute) before
	# handing it to cleanup loops as the "never trash this" anchor.
	if command -v assert_main_worktree_sane >/dev/null 2>&1; then
		if ! assert_main_worktree_sane "$main_worktree_path"; then
			echo -e "${RED}Refusing worktree cleanup — main_worktree_path derivation is not sane${NC}" >&2
			return 1
		fi
	elif [[ -z "$main_worktree_path" || "${main_worktree_path:0:1}" != "/" ]]; then
		# Fallback when canonical-guard-helper is missing: still refuse to run.
		echo -e "${RED}FATAL: derived main_worktree_path is empty or non-absolute: '$main_worktree_path'${NC}" >&2
		return 1
	fi

	printf '%s\n' "$main_worktree_path"
	return 0
}

# Drain retained branch-cleanup deletion transports first (GH#35490). The pass
# is local and API-free, so a bounded capacity cleanup recovers dispatch slots
# even when the GitHub-dependent merged-branch pass later times out.
# Args: $1=repository context, $2=automatic cleanup (defaults to true).
_clean_reclaim_branch_cleanup_transports() {
	local repo_context="$1"
	local auto_cleanup="${2:-true}"
	local explicit_mode=""
	local reclaimed=0
	declare -F reclaim_branch_cleanup_transports >/dev/null 2>&1 || return 0
	[[ "$auto_cleanup" == true ]] || explicit_mode="explicit"
	reclaimed=$(reclaim_branch_cleanup_transports "$repo_context" "${_WTAR_WH_CALLER:-worktree-helper.sh}" "" "$explicit_mode") || reclaimed=0
	[[ "$reclaimed" =~ ^[0-9]+$ && "$reclaimed" -gt 0 ]] || return 0
	echo -e "${GREEN}Reclaimed ${reclaimed} retained branch-cleanup transport worktree(s)${NC}" >&2
	return 0
}

_clean_parse_options() {
	while [[ $# -gt 0 ]]; do
		case "${1:-}" in
		--auto) auto_mode=true ;;
		--capacity) _WT_CLEAN_CAPACITY_MODE=true ;;
		--force-merged) force_merged=true ;;
		*) break ;;
		esac
		shift
	done
	if [[ "$_WT_CLEAN_CAPACITY_MODE" == true ]]; then
		[[ "$auto_mode" == true && "$force_merged" == false ]] || return 1
		_WT_CLEAN_CAPACITY_CURSOR="$(git rev-parse --git-common-dir)/aidevops-capacity-clean.cursor"
	fi
	return 0
}

cmd_clean() {
	local auto_mode=false
	local force_merged=false
	local _WT_CLEAN_CAPACITY_MODE=false
	local _WT_CLEAN_CAPACITY_CURSOR=""
	_clean_parse_options "$@" || return 1

	# t2559: run the combined L1+L2+L3 preflight. On any refusal, bail before
	# touching filesystem state. This is the primary defence against the
	# 2026-04-20 canonical-trash incident (see _clean_preflight_main_worktree).
	local main_worktree_path
	if ! main_worktree_path=$(_clean_preflight_main_worktree); then
		return 1
	fi
	if [[ "$_WT_CLEAN_CAPACITY_MODE" != true ]] && declare -F full_loop_reconcile_cleanup_receipts >/dev/null 2>&1; then
		full_loop_reconcile_cleanup_receipts
	fi
	if [[ "$_WT_CLEAN_CAPACITY_MODE" != true ]]; then
		_clean_reclaim_branch_cleanup_transports "$main_worktree_path" "$auto_mode"
	fi

	echo -e "${BOLD}Checking for worktrees with merged branches...${NC}" >&2
	echo "" >&2

	local default_branch
	default_branch=$(get_default_branch)
	_clean_prepare_git_branch_caches "$default_branch"

	# Prune remote-tracking refs to detect deleted branches (GH#39980: ref-only)
	# Prune all remotes, not just origin (GH#3797)
	local remote_state_unknown
	_clean_apply_fetch_report "$(_clean_fetch_remotes "$default_branch")"
	remote_state_unknown="$_WT_CLEAN_REMOTE_STATE_UNKNOWN"
	if ! _clean_refresh_remote_branch_cache; then
		remote_state_unknown=true
	fi

	# Build PR branch lists for squash-merge detection and open-PR safety check.
	# NOTE: bash 3.2 (macOS default) lacks declare -A — do NOT use associative arrays.
	_WT_CLEAN_PR_PROOF_UNKNOWN_REASONS=
	local merged_pr_branches
	if ! merged_pr_branches=$(_clean_build_merged_pr_branches); then
		_clean_pr_proof_unknown_add "unknown:merged-pr-list-unavailable"
	fi
	_WT_CLEAN_EXACT_PR_PREFETCH_COMPLETE=false
	local exact_merged_pr_branches=""
	local exact_prefetch_status=0
	exact_merged_pr_branches=$(_clean_build_exact_merged_pr_branches "$default_branch") || exact_prefetch_status=$?
	if [[ -n "$exact_merged_pr_branches" ]]; then
		merged_pr_branches="${merged_pr_branches}${merged_pr_branches:+$'\n'}${exact_merged_pr_branches}"
	fi
	if [[ "$exact_prefetch_status" -eq 0 ]]; then
		_WT_CLEAN_EXACT_PR_PREFETCH_COMPLETE=true
	fi

	local open_pr_branches
	if ! open_pr_branches=$(_clean_build_open_pr_branches); then
		_clean_pr_proof_unknown_add "unknown:open-pr-list-unavailable"
	fi

	# Capacity classification never uses closed-PR proof. Avoid a needless API
	# request and do not let its failure veto otherwise proven candidates.
	local closed_pr_branches=""
	if [[ "$_WT_CLEAN_CAPACITY_MODE" != true ]] && ! closed_pr_branches=$(_clean_build_closed_pr_branches); then
		_clean_pr_proof_unknown_add "unknown:closed-pr-list-unavailable"
	fi

	local response="n"
	if [[ "$auto_mode" == "true" ]]; then
		# The removal pass performs the complete classification and every mutable
		# safety check. Avoid a redundant preview pass when no user confirmation
		# is possible; interactive cleanup retains the candidate preview.
		response="y"
	else
		if ! _clean_scan_merged "$default_branch" "$main_worktree_path" "$remote_state_unknown" "$merged_pr_branches" "$open_pr_branches" "$force_merged" "$closed_pr_branches"; then
			echo -e "${GREEN}No merged worktrees to clean up${NC}" >&2
			return 0
		fi
		echo "" >&2
		echo -e "${YELLOW}Remove these worktrees? [y/N]${NC}" >&2
		read -r response
	fi

	if [[ "$response" =~ ^[Yy]$ ]]; then
		# Second pass: remove merged worktrees
		local cleanup_status=0
		_clean_remove_merged "$default_branch" "$main_worktree_path" "$remote_state_unknown" "$merged_pr_branches" "$open_pr_branches" "$force_merged" "$closed_pr_branches" || cleanup_status=$?
		if [[ "$_WT_CLEAN_CAPACITY_MODE" != true ]] && declare -F full_loop_reconcile_cleanup_receipts >/dev/null 2>&1; then
			full_loop_reconcile_cleanup_receipts
		fi
		if [[ "$cleanup_status" -ne 0 ]]; then
			echo -e "${YELLOW}Cleanup completed with one or more removal failures${NC}" >&2
			return 1
		fi
		echo -e "${GREEN}Cleanup complete${NC}" >&2
	else
		echo "Cancelled" >&2
	fi

	return 0
}
