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

_clean_process_age_seconds() {
	local owner_pid="$1"
	local elapsed=""
	local days=0
	local hours=0
	local minutes=0
	local seconds=0
	local colons_only=""
	local colon_count=0

	[[ "$owner_pid" =~ ^[0-9]+$ ]] || return 1
	elapsed=$(ps -p "$owner_pid" -o etime= 2>/dev/null | tr -d ' ') || return 1
	[[ -n "$elapsed" ]] || return 1
	if [[ "$elapsed" == *-* ]]; then
		days="${elapsed%%-*}"
		elapsed="${elapsed#*-}"
	fi
	colons_only="${elapsed//[!:]/}"
	colon_count="${#colons_only}"
	if [[ "$colon_count" -eq 2 ]]; then
		IFS=':' read -r hours minutes seconds <<<"$elapsed"
	elif [[ "$colon_count" -eq 1 ]]; then
		IFS=':' read -r minutes seconds <<<"$elapsed"
	else
		seconds="$elapsed"
	fi
	[[ "$days" =~ ^[0-9]+$ ]] || return 1
	[[ "$hours" =~ ^[0-9]+$ ]] || return 1
	[[ "$minutes" =~ ^[0-9]+$ ]] || return 1
	[[ "$seconds" =~ ^[0-9]+$ ]] || return 1
	days=$((10#${days}))
	hours=$((10#${hours}))
	minutes=$((10#${minutes}))
	seconds=$((10#${seconds}))
	printf '%s\n' "$((days * 86400 + hours * 3600 + minutes * 60 + seconds))"
	return 0
}

_clean_legacy_marker_matches_process_generation() {
	local marker_path="$1"
	local owner_pid="$2"
	local marker_mtime=0
	local now_epoch=0
	local marker_age=0
	local process_age=0

	[[ -f "$marker_path" && "$owner_pid" =~ ^[0-9]+$ ]] || return 1
	kill -0 "$owner_pid" 2>/dev/null || return 1
	# Legacy markers contain only a PID. Compare ages so a process that started
	# after the marker cannot inherit cleanup ownership through PID reuse.
	# Missing timing evidence fails closed and preserves the worktree.
	declare -F _file_mtime_epoch >/dev/null 2>&1 || return 0
	marker_mtime=$(_file_mtime_epoch "$marker_path" 2>/dev/null) || return 0
	process_age=$(_clean_process_age_seconds "$owner_pid" 2>/dev/null) || return 0
	now_epoch=$(date +%s 2>/dev/null) || return 0
	[[ "$marker_mtime" =~ ^[0-9]+$ && "$marker_mtime" -gt 0 ]] || return 0
	[[ "$process_age" =~ ^[0-9]+$ ]] || return 0
	[[ "$now_epoch" =~ ^[0-9]+$ && "$now_epoch" -ge "$marker_mtime" ]] || return 0
	marker_age=$((now_epoch - marker_mtime))
	if [[ $((process_age + _WT_CLEAN_MARKER_CLOCK_SKEW_SECONDS)) -ge "$marker_age" ]]; then
		return 0
	fi
	return 1
}

# GH#32528: Decide whether a live deferred owner's post-merge lease has expired
# because its session relinquished the tree at `complete` (GH#37448), it aged
# out, or its session registered a newer worktree. On expiry, release only the
# exact post-merge registry contract written by full-loop-helper.sh merge; any
# other live registry owner, and every registry retirement check, still blocks.
# Returns 0 when expired, 1 when the owner keeps the worktree.
_clean_deferred_owner_lease_expired() {
	local wt_path="$1"
	local receipt_path="$2"
	local owner_record=""
	local owner_pid=""
	local owner_session=""
	local deferred_at=""
	local reason=""

	owner_record=$(jq -r '[(.owner.pid // "" | tostring), (.owner.session // ""), (.created_at // .updated_at // "")] | @tsv' \
		"$receipt_path" 2>/dev/null) || return 1
	IFS=$'\t' read -r owner_pid owner_session deferred_at <<<"$owner_record"
	[[ "$owner_pid" =~ ^[0-9]+$ ]] || return 1

	if declare -F full_loop_cleanup_owner_relinquished >/dev/null 2>&1 &&
		full_loop_cleanup_owner_relinquished "$receipt_path"; then
		reason="session-relinquished"
	elif declare -F full_loop_cleanup_owner_lease_aged >/dev/null 2>&1 &&
		full_loop_cleanup_owner_lease_aged "$receipt_path"; then
		reason="lease-aged"
	elif [[ -n "$owner_session" && "$owner_session" != "${_FULL_LOOP_OWNER_SESSION_FALLBACK:-full-loop-lifecycle}" ]] &&
		declare -F worktree_owner_session_has_newer_claim >/dev/null 2>&1 &&
		worktree_owner_session_has_newer_claim "$wt_path" "$owner_pid" "$owner_session" "$deferred_at"; then
		reason="session-moved-on"
	else
		return 1
	fi

	if [[ -n "$owner_session" ]] && declare -F unregister_worktree_if_owner_contract >/dev/null 2>&1; then
		unregister_worktree_if_owner_contract "$wt_path" "$owner_pid" "$owner_session" \
			"post-merge-cleanup" >/dev/null 2>&1 || true
	fi
	printf '[worktree-clean] deferred owner lease expired (%s): %s owner_pid=%s\n' \
		"$reason" "$wt_path" "$owner_pid" >&2
	return 0
}

_clean_deferred_parent_alive() {
	local wt_path="$1"
	local marker_path="${wt_path}/${_WT_CLEAN_DEFERRED_MARKER}"
	local receipt_path=""
	_WT_CLEAN_DEFERRED_OWNER_PID=""
	_WT_CLEAN_DEFERRED_RECEIPT=""
	if declare -F full_loop_cleanup_receipt_for_worktree >/dev/null 2>&1; then
		receipt_path=$(full_loop_cleanup_receipt_for_worktree "$wt_path" 2>/dev/null || true)
	fi
	if [[ -n "$receipt_path" && -f "$receipt_path" ]]; then
		_WT_CLEAN_DEFERRED_RECEIPT="$receipt_path"
		if full_loop_cleanup_owner_alive "$receipt_path"; then
			_WT_CLEAN_DEFERRED_OWNER_PID="${_FULL_LOOP_CLEANUP_OWNER_PID:-}"
			_clean_deferred_owner_lease_expired "$wt_path" "$receipt_path" || return 0
			rm -f "$marker_path" 2>/dev/null || true
			return 2
		fi
		_WT_CLEAN_DEFERRED_OWNER_PID="${_FULL_LOOP_CLEANUP_OWNER_PID:-}"
		rm -f "$marker_path" 2>/dev/null || true
		return 2
	fi
	[[ -f "$marker_path" ]] || return 1

	local owner_pid=""
	IFS= read -r owner_pid <"$marker_path" || true
	_WT_CLEAN_DEFERRED_OWNER_PID="$owner_pid"
	if _clean_legacy_marker_matches_process_generation "$marker_path" "$owner_pid"; then
		return 0
	fi
	rm -f "$marker_path" 2>/dev/null || true
	return 2
}

# The census refusal from a seal's stderr, printable and bounded, for the skip
# line. Only the census summary (counts and classes) passes; other stderr, such
# as a traceback naming a path, yields nothing so the caller's fixed text is used.
_clean_lease_refusal_text() {
	local text="$1"
	# Whole seal line: "managed-worktree: <Error>: <census summary of key=value tokens>".
	local census_line='^managed-worktree: [A-Za-z]+: (same-boot process census active or unavailable: [A-Za-z0-9_=(),. -]+)$'
	local line=""
	local last=""
	while IFS= read -r line; do
		[[ "$line" =~ $census_line ]] && last="${BASH_REMATCH[1]}"
	done <<<"$text"
	# The skip line uses echo -e, so drop backslashes along with controls.
	printf '%s' "$last" | LC_ALL=C tr -cd '[:print:]' | tr -d "\\\\" | cut -c1-400
	return 0
}

# Sets _WT_CLEAN_LAST_LEASE_REFUSAL so skips name the cause (GH#38428).
_clean_acquire_removal_lease() {
	local wt_path="$1"
	local wt_branch="$2"
	_WT_CLEAN_LAST_LEASE_REFUSAL="ownership claim refused"
	declare -F claim_worktree_ownership >/dev/null 2>&1 || return 1
	claim_worktree_ownership "$wt_path" "$wt_branch" \
		--owner-pid "$$" --session "$_WT_CLEAN_REMOVAL_LEASE_SESSION" \
		--task "$_WT_CLEAN_REMOVAL_LEASE_TASK" >/dev/null 2>&1 || return 1
	local lifetime_helper="${BASH_SOURCE[0]%/*}/worktree-managed-lifetime.py"
	local managed_status=0
	local seal_error=""
	WORKTREE_REGISTRY_DB="${WORKTREE_REGISTRY_DB:-}" python3 "$lifetime_helper" status "$wt_path" >/dev/null 2>&1 || managed_status=$?
	if [[ "$managed_status" -eq 0 ]]; then
		# Capture only stderr: the seal refusal names the census class.
		if ! seal_error=$(WORKTREE_REGISTRY_DB="${WORKTREE_REGISTRY_DB:-}" python3 "$lifetime_helper" seal "$wt_path" 2>&1 >/dev/null); then
			_WT_CLEAN_LAST_LEASE_REFUSAL=$(_clean_lease_refusal_text "$seal_error")
			[[ -n "$_WT_CLEAN_LAST_LEASE_REFUSAL" ]] || _WT_CLEAN_LAST_LEASE_REFUSAL="managed-worktree seal refused"
			_clean_release_removal_lease "$wt_path" || true
			return 1
		fi
	elif [[ "$managed_status" -ne 3 ]]; then
		_WT_CLEAN_LAST_LEASE_REFUSAL="managed-worktree status unavailable (exit $managed_status)"
		_clean_release_removal_lease "$wt_path" || true
		return 1
	fi
	local receipt_path=""
	if declare -F full_loop_cleanup_receipt_for_worktree >/dev/null 2>&1; then
		receipt_path=$(full_loop_cleanup_receipt_for_worktree "$wt_path" 2>/dev/null || true)
	fi
	if [[ -n "$receipt_path" ]] && ! full_loop_transition_cleanup_receipt "$receipt_path" "$_FULL_LOOP_CLEANUP_LEASED" "$$"; then
		_WT_CLEAN_LAST_LEASE_REFUSAL="cleanup receipt transition refused"
		_clean_release_removal_lease "$wt_path" || true
		return 1
	fi
	_WT_CLEAN_LAST_LEASE_REFUSAL=""
	return 0
}

_clean_has_exact_removal_lease() {
	local wt_path="$1"
	declare -F worktree_has_exact_owner_contract >/dev/null 2>&1 || return 1
	worktree_has_exact_owner_contract "$wt_path" "$$" \
		"$_WT_CLEAN_REMOVAL_LEASE_SESSION" "$_WT_CLEAN_REMOVAL_LEASE_TASK" || return 1
	return 0
}

_clean_release_removal_lease() {
	local wt_path="$1"
	declare -F unregister_worktree_if_owner_contract >/dev/null 2>&1 || return 1
	unregister_worktree_if_owner_contract "$wt_path" "$$" \
		"$_WT_CLEAN_REMOVAL_LEASE_SESSION" "$_WT_CLEAN_REMOVAL_LEASE_TASK" \
		>/dev/null 2>&1 || return 1
	return 0
}

_clean_terminal_owner_blocks_cleanup() {
	local wt_path="$1"
	local deferred_parent_state=0
	_clean_deferred_parent_alive "$wt_path" || deferred_parent_state=$?
	if [[ "$deferred_parent_state" -eq 0 ]]; then
		log_worktree_removal_event "$_WTAR_SKIPPED" "$_WTAR_WH_CALLER" "$wt_path" "parent-runtime-active" "$_WT_CLEAN_MODE_SKIPPED"
		return 0
	fi
	if [[ "$deferred_parent_state" -eq 2 ]]; then
		if is_worktree_owned_by_others "$wt_path"; then
			log_worktree_removal_event "$_WTAR_SKIPPED" "$_WTAR_WH_CALLER" "$wt_path" "$_WT_CLEAN_REASON_OWNED_SKIP" "$_WT_CLEAN_MODE_SKIPPED"
			return 0
		fi
		return 1
	fi
	if is_worktree_owned_by_others "$wt_path"; then
		log_worktree_removal_event "$_WTAR_SKIPPED" "$_WTAR_WH_CALLER" "$wt_path" "$_WT_CLEAN_REASON_OWNED_SKIP" "$_WT_CLEAN_MODE_SKIPPED"
		return 0
	fi
	return 1
}

get_validated_grace_hours() {
	local grace_hours="${WORKTREE_CLEAN_GRACE_HOURS:-4}"

	# Check if it's a valid positive integer
	if [[ "$grace_hours" =~ ^[0-9]+$ ]] && [[ "$grace_hours" -gt 0 ]]; then
		echo "$grace_hours"
		return 0
	fi

	# Invalid value - warn and use default
	echo -e "${YELLOW}Warning: WORKTREE_CLEAN_GRACE_HOURS='$grace_hours' is invalid, using default 4 hours${NC}" >&2
	echo "4"
	return 0
}

# Check if a worktree directory is younger than the grace period.
# Returns 0 (true) if the worktree is within the grace period, 1 (false) if old enough to clean.
# Grace period defaults to WORKTREE_CLEAN_GRACE_HOURS (default: 4 hours).
# Uses directory mtime as a proxy for creation time (set at worktree creation).
# Bash 3.2 compatible — no associative arrays, no bash 4+ features.
worktree_is_in_grace_period() {
	local wt_path="${1:-}"
	local grace_hours
	grace_hours=$(get_validated_grace_hours)
	[[ -z "$wt_path" ]] && return 1
	[[ ! -d "$wt_path" ]] && return 1

	local now_epoch
	now_epoch=$(date +%s 2>/dev/null) || return 1

	local dir_mtime
	dir_mtime=$(_file_mtime_epoch "$wt_path")
	if [[ "$dir_mtime" -eq 0 ]]; then
		# Cannot determine mtime — fail safe (treat as in grace period)
		return 0
	fi

	local age_seconds=$((now_epoch - dir_mtime))
	local grace_seconds=$((grace_hours * 3600))

	if [[ "$age_seconds" -lt "$grace_seconds" ]]; then
		return 0 # Within grace period
	fi
	return 1 # Outside grace period
}

# Check if a branch has an open PR on any remote.
# Returns 0 (true) if an open PR exists, 1 (false) otherwise.
# Requires gh CLI. Returns 0 (skip deletion) if gh is unavailable or fails.
branch_has_open_pr() {
	local branch="${1:-}"
	[[ -z "$branch" ]] && return 1
	command -v gh &>/dev/null || return 0
	local repo_slug
	repo_slug=$(_clean_repo_slug 2>/dev/null || true)
	[[ -z "$repo_slug" ]] && return 0

	local open_count
	if ! open_count=$(gh_pr_list --repo "$repo_slug" --state open --head "$branch" --json number --jq 'length' 2>/dev/null); then
		# gh command failed - return 0 to skip deletion (safety-first)
		return 0
	fi
	[[ "$open_count" -gt 0 ]] && return 0
	return 1
}

# Check if a branch has zero commits ahead of the default branch.
# A branch with 0 commits ahead looks "merged" to git branch --merged but may
# just be a freshly created worktree with no commits yet.
# Returns 0 (true) if zero commits ahead, 1 (false) if has commits.
branch_has_zero_commits_ahead() {
	local branch="${1:-}"
	local default_br="${2:-}"
	[[ -z "$branch" ]] && return 1
	[[ -z "$default_br" ]] && return 1

	local ahead_count
	ahead_count=$(git rev-list --count "refs/heads/$default_br..refs/heads/$branch" 2>/dev/null || echo "1")
	[[ "$ahead_count" -eq 0 ]] && return 0
	# GH#41521: a stale local default makes a branch created from the newer
	# remote default look "ahead", while remote-tracking containment then
	# classifies it as merged. A branch whose only reflog entry is its creation
	# never received a commit, so it is pre-work regardless of default drift.
	_branch_never_committed "$branch" && return 0
	return 1
}

# Succeeds when the branch reflog shows only its creation (no commit, merge,
# reset, rebase, or pull ever moved it). Fails closed when no reflog exists.
_branch_never_committed() {
	local branch="${1:-}"
	local entries=""
	[[ -n "$branch" ]] || return 1
	entries=$(git reflog show --format='%gs' "refs/heads/$branch" -- 2>/dev/null) || return 1
	[[ -n "$entries" && "$entries" != *$'\n'* ]] || return 1
	[[ "$entries" == "branch: Created from "* ]] && return 0
	return 1
}

# Persistent agent homes (Buzz buzz/<host>/<agent> branches, or anything in
# the dedicated Buzz worktree base) are not finished work: cleanup never
# classifies them, whatever their merge state (GH#41521). Buzz maintenance
# (team-interface-buzz-worktree.sh status|maintain) owns their lifecycle.
_clean_is_persistent_agent_worktree() {
	local wt_path="$1"
	local wt_branch="$2"
	local buzz_base=""
	[[ "$wt_branch" == buzz/?*/?* ]] && return 0
	if declare -F aidevops_buzz_worktree_base_dir_configured >/dev/null 2>&1; then
		buzz_base=$(aidevops_buzz_worktree_base_dir_configured 2>/dev/null || true)
	else
		buzz_base="${AIDEVOPS_BUZZ_WORKTREE_BASE_DIR:-${HOME:-}/Git/_worktrees-buzz}"
	fi
	buzz_base="${buzz_base%/}"
	[[ "$buzz_base" == /?* ]] || return 1
	case "$wt_path" in "$buzz_base"/*) return 0 ;; esac
	return 1
}

# Logs an audited skip and succeeds when the worktree is a persistent agent
# home; fails (no output) for ordinary worktrees so classification continues.
# Args: $1=wt_path, $2=wt_branch, $3=default_branch
_clean_skip_persistent_agent_worktree() {
	local wt_path="$1"
	local wt_branch="$2"
	local default_br="$3"
	_clean_is_persistent_agent_worktree "$wt_path" "$wt_branch" || return 1
	log_worktree_removal_event "$_WTAR_SKIPPED" "$_WTAR_WH_CALLER" "$wt_path" "persistent-agent-worktree" "$_WT_CLEAN_MODE_SKIPPED" \
		"branch=$wt_branch target_branch=$default_br owner_guard=persistent-agent"
	return 0
}

# Check whether a worktree's branch has an active interactive-session claim.
# Returns 0 (true) if an active claim exists (stamp present, PID alive),
# 1 otherwise. Fail-OPEN: any error in branch parsing, slug derivation, or
# subprocess invocation returns 1 so the caller falls through to the existing
# 4 safety checks (no regression on degraded environments).
#
# t2916/GH#21074: Two worktree-loss incidents on 2026-04-26 motivated this
# check. Pre-existing safety checks (PID-ownership, 4h grace, open-PR list,
# zero-commit-dirty) all have known failure modes that let active interactive
# work through. The interactive-session claim-stamp directory at
# `~/.aidevops/.agent-workspace/interactive-claims/` is the canonical "an
# interactive session owns this work right now" signal — same source the
# dispatch-dedup gate (`_has_active_claim` in dispatch-dedup-helper.sh) trusts.
#
# Implementation: subprocess-call to interactive-session-helper.sh subcommand
# `branch-has-active-claim` rather than sourcing. Sourcing would drag in the
# full helper graph (orchestrator + 4 sub-libs, ~1500 lines) and reset
# SCRIPT_DIR. Subprocess cost is ~10ms per worktree — for typical sweeps of
# 5-20 worktrees this is negligible vs the source-time parse cost.
_branch_has_active_interactive_claim() {
	local wt_path="$1"
	local wt_branch="$2"

	[[ -z "$wt_branch" ]] && return 1

	# Locate the helper. Prefer the deployed copy (runtime source of truth);
	# fall back to the in-repo copy when running from the canonical repo
	# pre-deploy. Same priority order as worktree-helper.sh:_interactive_session_auto_claim.
	local helper=""
	if [[ -x "${HOME}/.aidevops/agents/scripts/interactive-session-helper.sh" ]]; then
		helper="${HOME}/.aidevops/agents/scripts/interactive-session-helper.sh"
	elif [[ -n "${SCRIPT_DIR:-}" && -x "${SCRIPT_DIR}/interactive-session-helper.sh" ]]; then
		helper="${SCRIPT_DIR}/interactive-session-helper.sh"
	else
		# No helper available — fail OPEN, fall through to existing checks.
		return 1
	fi

	# Subprocess call. Exit 0 = active claim, exit 1 = no claim, any other
	# exit = error (treated as no claim — fail OPEN).
	if "$helper" branch-has-active-claim "$wt_branch" --worktree "$wt_path" >/dev/null 2>&1; then
		return 0
	fi
	return 1
}

_skip_cleanup_emit() {
	local wt_branch="$1"
	local wt_path="$2"
	local reason_message="$3"
	local audit_reason="$4"

	echo -e "  ${RED:-}$wt_branch${NC:-} (${reason_message} - skipping)"
	echo "    $wt_path"
	printf '\n'
	log_worktree_removal_event "${_WTAR_SKIPPED:-}" "${_WTAR_WH_CALLER:-}" "$wt_path" "$audit_reason" "${_WT_CLEAN_MODE_SKIPPED:-}"
	return 0
}

_skip_cleanup_for_current_worktree() {
	local wt_path="$1"
	local wt_branch="$2"
	local current_dir=""

	# GH#22154: Never remove the worktree that is executing cleanup.
	# A caller may run `worktree-helper.sh clean --auto` from a linked worktree
	# whose branch is already merged. Without this guard, the cleanup pass can
	# trash the caller's current directory mid-command, producing getcwd failures
	# and cascading "script not found" errors in the next gate.
	current_dir=$(pwd -P 2>/dev/null || true)
	if [[ -n "$current_dir" ]]; then
		case "$current_dir" in
		"$wt_path" | "$wt_path"/*)
			_skip_cleanup_emit "$wt_branch" "$wt_path" "current working tree" "current-worktree"
			return 0
			;;
		esac
	fi
	return 1
}

_skip_cleanup_for_active_claim() {
	local wt_path="$1"
	local wt_branch="$2"

	# t2916/GH#21074: Active interactive-session claim check.
	# Consults the same canonical claim-stamp directory the dispatch-dedup
	# gate uses. Placed BEFORE the 4h grace cliff so claim-stamp wins on
	# stale work too — a >4h interactive session is still legitimately
	# owned, but the grace cliff would otherwise let cleanup through.
	if _branch_has_active_interactive_claim "$wt_path" "$wt_branch"; then
		_skip_cleanup_emit "$wt_branch" "$wt_path" "active interactive claim" "active-claim"
		return 0
	fi
	return 1
}

_skip_cleanup_for_owner() {
	local wt_path="$1"
	local wt_branch="$2"
	local owner_info=""
	local owner_pid=""
	local owner_dead_seen_at=""

	# Ownership check (t189): skip if owned by another active session
	if ! is_worktree_owned_by_others "$wt_path"; then
		return 1
	fi

	owner_info=$(check_worktree_owner "$wt_path")
	owner_pid="${owner_info%%|*}"
	if declare -F worktree_owner_dead_seen_at >/dev/null 2>&1; then
		owner_dead_seen_at=$(worktree_owner_dead_seen_at "$wt_path")
	fi
	if [[ -n "$owner_dead_seen_at" ]] && ! kill -0 "$owner_pid" 2>/dev/null; then
		_skip_cleanup_emit "$wt_branch" "$wt_path" "dead owner PID $owner_pid in cooldown since $owner_dead_seen_at" "owner-pid-dead"
		return 0
	fi
	_skip_cleanup_emit "$wt_branch" "$wt_path" "owned by active session PID $owner_pid" "$_WT_CLEAN_REASON_OWNED_SKIP"
	return 0
}

_skip_cleanup_for_grace_period() {
	local wt_path="$1"
	local wt_branch="$2"
	local grace_hours=""

	# GH#5694 Safety check A: Grace period
	# Skip worktrees younger than WORKTREE_CLEAN_GRACE_HOURS (default 4h).
	# A freshly created worktree with 0 commits looks "merged" to git branch --merged.
	# The grace period prevents deletion of in-progress work that hasn't been committed yet.
	if worktree_is_in_grace_period "$wt_path"; then
		grace_hours=$(get_validated_grace_hours)
		_skip_cleanup_emit "$wt_branch" "$wt_path" "within grace period ${grace_hours}h" "grace-period"
		return 0
	fi
	return 1
}

_skip_cleanup_for_branch_state() {
	local wt_path="$1"
	local wt_branch="$2"
	local default_br="$3"
	local open_pr_list="$4"
	local force_merged_flag="$5"

	# GH#5694 Safety check B: Open PR. Applies even with --force-merged.
	if _clean_branch_list_contains_exact "$wt_branch" "$open_pr_list"; then
		_skip_cleanup_emit "$wt_branch" "$wt_path" "has open PR" "open-pr"
		return 0
	fi

	# t3545/GH#22606 Safety check C-pre: Empty branch (zero commits ahead).
	# On the non-force-merged path this is pre-work, not merged work, and must
	# be preserved even when the worktree is clean. With --force-merged, fall
	# through to the legacy dirty zero-commit guard and later classification.
	if [[ "$force_merged_flag" != "true" ]] && branch_has_zero_commits_ahead "$wt_branch" "$default_br"; then
		_skip_cleanup_emit "$wt_branch" "$wt_path" "0 commits ahead = empty/pre-work branch" "empty-branch"
		return 0
	fi
	return 1
}

_skip_cleanup_for_dirty_state() {
	local wt_path="$1"
	local wt_branch="$2"
	local default_br="$3"
	local force_merged_flag="$4"

	# GH#5694 Safety check C: Zero-commit + dirty (legacy — kept for the
	# --force-merged path; the empty-branch check above already covers the
	# non-force path). Retained so the audit-log reason "zero-commit-dirty"
	# remains a valid emission and existing diagnostics stay readable.
	if worktree_has_changes "$wt_path" && branch_has_zero_commits_ahead "$wt_branch" "$default_br"; then
		_skip_cleanup_emit "$wt_branch" "$wt_path" "0 commits ahead + dirty files = in-progress, not merged" "zero-commit-dirty"
		return 0
	fi

	# Dirty check: behaviour depends on --force-merged flag.
	# force_merged=true: dirty state is abandoned WIP, safe to force-remove.
	if worktree_has_changes "$wt_path" && [[ "$force_merged_flag" != "true" ]]; then
		_skip_cleanup_emit "$wt_branch" "$wt_path" "has uncommitted changes" "dirty-skip"
		return 0
	fi
	return 1
}

# Check if a worktree should be skipped during cleanup due to safety constraints.
# Returns 0 (true) if worktree should be skipped, 1 (false) if safe to remove.
# Args: $1=worktree_path, $2=worktree_branch, $3=default_branch, $4=open_pr_branches, $5=force_merged
# Prints skip reason to stdout if skipping.
should_skip_cleanup() {
	local wt_path="$1"
	local wt_branch="$2"
	local default_br="$3"
	local open_pr_list="$4"
	local force_merged_flag="$5"

	_skip_cleanup_for_current_worktree "$wt_path" "$wt_branch" && return 0
	_skip_cleanup_for_active_claim "$wt_path" "$wt_branch" && return 0
	_skip_cleanup_for_owner "$wt_path" "$wt_branch" && return 0
	_skip_cleanup_for_grace_period "$wt_path" "$wt_branch" && return 0
	_skip_cleanup_for_branch_state "$wt_path" "$wt_branch" "$default_br" "$open_pr_list" "$force_merged_flag" && return 0
	_skip_cleanup_for_dirty_state "$wt_path" "$wt_branch" "$default_br" "$force_merged_flag" && return 0

	# All safety checks passed
	return 1
}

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
	remote_url="${remote_url#git@github.com:}"
	remote_url="${remote_url#https://github.com/}"
	remote_url="${remote_url#http://github.com/}"
	[[ "$remote_url" == */* ]] || return 1
	printf '%s\n' "$remote_url"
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
	[[ "$_WT_CLEAN_REMOTE_BRANCH_CACHE_READY" == "true" ]] || return 0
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

	if [[ "$_WT_CLEAN_LOCAL_MERGED_CACHE_READY" == "true" ]]; then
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
	if [[ "$_WT_CLEAN_REMOTE_BRANCH_CACHE_READY" == "true" ]]; then
		_clean_branch_list_contains_exact "$wt_branch" "$_WT_CLEAN_PUSHED_BRANCHES"
		return $?
	fi
	branch_was_pushed "$wt_branch"
	return $?
}

_clean_branch_exists_on_remote_cached() {
	local wt_branch="$1"
	if [[ "$_WT_CLEAN_REMOTE_BRANCH_CACHE_READY" == "true" ]]; then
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
			_clean_pr_proof_unknown_add "unknown:repo-slug-unavailable"
			return 1
		fi
	else
		_clean_pr_proof_unknown_add "unknown:gh-unavailable"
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
			_clean_pr_proof_unknown_add "unknown:repo-slug-unavailable"
			return 1
		fi
	else
		_clean_pr_proof_unknown_add "unknown:gh-unavailable"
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
			_clean_pr_proof_unknown_add "unknown:repo-slug-unavailable"
			return 1
		fi
	else
		_clean_pr_proof_unknown_add "unknown:gh-unavailable"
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
	if [[ "$_WT_CLEAN_EXACT_PR_PREFETCH_COMPLETE" == "true" ]]; then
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
		_clean_pr_proof_unknown_add "unknown:repo-slug-unavailable"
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

	_clean_skip_persistent_agent_worktree "$wt_path" "$wt_branch" "$default_br" && return 0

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
_clean_reclaim_branch_cleanup_transports() {
	local repo_context="$1"
	local reclaimed=0
	declare -F reclaim_branch_cleanup_transports >/dev/null 2>&1 || return 0
	reclaimed=$(reclaim_branch_cleanup_transports "$repo_context" "${_WTAR_WH_CALLER:-worktree-helper.sh}") || reclaimed=0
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
		_clean_reclaim_branch_cleanup_transports "$main_worktree_path"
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
