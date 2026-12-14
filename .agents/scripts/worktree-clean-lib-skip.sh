#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# shellcheck disable=SC2034
# =============================================================================
# Worktree Clean Library — Removal leases and skip-cleanup guards
# =============================================================================
# Sub-library of worktree-clean-lib.sh (file-size-debt split, GH#41654).
# Source worktree-clean-lib.sh, not this file directly.
#
# Part of aidevops framework: https://aidevops.sh

[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

# Include guard
[[ -n "${_WORKTREE_CLEAN_LIB_SKIP_LOADED:-}" ]] && return 0
_WORKTREE_CLEAN_LIB_SKIP_LOADED=1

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
		# GH#42955: persist recorded-identity process evidence first so an
		# exited owner no longer shows stale active state. Grants no authority;
		# the seal below still enforces its own census. Failure is non-fatal.
		WORKTREE_REGISTRY_DB="${WORKTREE_REGISTRY_DB:-}" python3 "$lifetime_helper" reconcile-processes "$wt_path" >/dev/null 2>&1 || true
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

# GH#41651: durable hold written by headless-runtime-worker-orphan.sh when a
# worktree holds unpublished post-terminal commits. Cleanup must never remove
# it, even with merged-PR proof or an expired owner row.
_WT_RECOVERY_HOLD_FILE="aidevops-recovery-hold"

_skip_cleanup_for_recovery_hold() {
	local wt_path="$1"
	local wt_branch="$2"
	local git_dir=""

	[[ -d "$wt_path" ]] || return 1
	git_dir=$(git -C "$wt_path" rev-parse --absolute-git-dir 2>/dev/null || true)
	[[ -n "$git_dir" && -f "$git_dir/$_WT_RECOVERY_HOLD_FILE" ]] || return 1
	_skip_cleanup_emit "$wt_branch" "$wt_path" "durable recovery hold: unpublished post-terminal commits" "recovery-hold"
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

	_skip_cleanup_for_recovery_hold "$wt_path" "$wt_branch" && return 0
	_skip_cleanup_for_current_worktree "$wt_path" "$wt_branch" && return 0
	_skip_cleanup_for_active_claim "$wt_path" "$wt_branch" && return 0
	_skip_cleanup_for_owner "$wt_path" "$wt_branch" && return 0
	_skip_cleanup_for_grace_period "$wt_path" "$wt_branch" && return 0
	_skip_cleanup_for_branch_state "$wt_path" "$wt_branch" "$default_br" "$open_pr_list" "$force_merged_flag" && return 0
	_skip_cleanup_for_dirty_state "$wt_path" "$wt_branch" "$default_br" "$force_merged_flag" && return 0

	# All safety checks passed
	return 1
}

