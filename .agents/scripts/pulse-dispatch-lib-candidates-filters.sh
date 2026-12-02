#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Live per-candidate skip filters and launch-failure accounting.
[[ -n "${_PULSE_DISPATCH_CANDIDATES_FILTERS_LIB_LOADED:-}" ]] && return 0
_PULSE_DISPATCH_CANDIDATES_FILTERS_LIB_LOADED=1

#######################################
# Per-candidate skip checks: terminal blockers (t1888), fast-fail (t1888), and
# placeholder/empty issue body (t1899/t1937). Emits the same skip log lines
# the monolithic function used so operator tooling that greps $LOGFILE keeps
# working.
#
# Arguments:
#   $1 - issue number
#   $2 - repo slug
# Returns:
#   0 - candidate is skippable
#   1 - candidate should proceed to dispatch
#######################################
_dispatch_should_skip_candidate() {
	local issue_number="$1"
	local repo_slug="$2"

	pulse_dispatch_debug_log "evaluating skip checks for #${issue_number} (${repo_slug})"
	if _dispatch_skip_for_secrets "$issue_number" "$repo_slug"; then
		return 0
	fi

	if _dispatch_skip_for_benign_block "$issue_number" "$repo_slug"; then
		return 0
	fi
	if _dispatch_skip_for_terminal_blocker "$issue_number" "$repo_slug"; then
		return 0
	fi
	if _dispatch_skip_for_dirty_worktree_recovery "$issue_number" "$repo_slug"; then
		return 0
	fi
	if _dispatch_skip_for_fast_fail "$issue_number" "$repo_slug"; then
		return 0
	fi
	if _dispatch_skip_for_backoff "$issue_number" "$repo_slug"; then
		return 0
	fi
	if _dispatch_skip_for_issue_body "$issue_number" "$repo_slug"; then
		return 0
	fi

	pulse_dispatch_debug_log "#${issue_number}: passed all skip checks — proceeding to dispatch"
	return 1
}

#######################################
# Skip candidates with a recent unresolved worker-dirty-worktree marker.
#
# Arguments:
#   $1 - issue number
#   $2 - repo slug
# Returns:
#   0 - candidate is skippable
#   1 - candidate should continue through skip checks
#######################################
_dispatch_skip_for_dirty_worktree_recovery() {
	local issue_number="$1"
	local repo_slug="$2"

	if _dispatch_recent_dirty_worktree_marker_active "$issue_number" "$repo_slug"; then
		if [[ "${_DISPATCH_DIRTY_MARKER_STATE:-$_DISPATCH_VALUE_UNKNOWN}" == "$_DISPATCH_VALUE_UNKNOWN" ]]; then
			echo "[pulse-wrapper] Dispatch_max: skipping #${issue_number} (${repo_slug}) — DISPATCH_BLOCK_REASON reason=dirty_worktree_evidence_unavailable evidence_kind=${_DISPATCH_DIRTY_MARKER_EVIDENCE_KIND:-$_DISPATCH_VALUE_UNKNOWN} attempted=${_DISPATCH_DIRTY_MARKER_REQUEST_ATTEMPTED:-$_DISPATCH_VALUE_UNKNOWN} deferred_by=${_DISPATCH_DIRTY_MARKER_DEFERRED_BY:-none} retry_at=${_DISPATCH_DIRTY_MARKER_RETRY_AT:-$_DISPATCH_VALUE_UNKNOWN} exit_code=${_DISPATCH_DIRTY_MARKER_EXIT_CODE:-0}" >>"$LOGFILE"
			_dispatch_stats_increment "dispatch_candidate_blocked_dirty_worktree_evidence_unavailable"
			return 0
		fi
		local marker_runner_key=""
		if [[ "${_DISPATCH_DIRTY_MARKER_STATE:-}" == *":runner_key="* ]]; then
			marker_runner_key="${_DISPATCH_DIRTY_MARKER_STATE##*runner_key=}"
		fi
		local local_runner_key=""
		if declare -F runner_identity_key >/dev/null 2>&1; then
			local_runner_key=$(runner_identity_key)
		fi
		if [[ -n "$marker_runner_key" && "$marker_runner_key" == "$local_runner_key" ]]; then
			echo "[pulse-wrapper] Dispatch_max: resuming #${issue_number} (${repo_slug}) on owning runner with preserved dirty worktree" >>"$LOGFILE"
			_dispatch_stats_increment "dispatch_candidate_dirty_worktree_same_runner_resume"
			return 1
		fi
		echo "[pulse-wrapper] Dispatch_max: skipping #${issue_number} (${repo_slug}) — recent worker dirty-worktree recovery marker is unresolved" >>"$LOGFILE"
		_dispatch_stats_increment "dispatch_candidate_skipped_dirty_worktree_recovery"
		return 0
	fi
	if [[ "${_DISPATCH_DIRTY_MARKER_STATE:-}" == expired:* ]]; then
		local resolution_body=""
		resolution_body=$(printf '<!-- ops:start -->\n<!-- worker-dirty-worktree:resolved -->\nWORKER_DIRTY_WORKTREE_RESOLVED reason=owning-runner-window-expired ts=%s\n\nThe bounded same-runner recovery window expired without a pushed checkpoint. The runner-local ledger/archive remains the audit record; this marker is cleared once so cross-runner redispatch can proceed deterministically.\n<!-- ops:end -->' "$(date -u +%Y-%m-%dT%H:%M:%SZ)")
		gh api "repos/${repo_slug}/issues/${issue_number}/comments" \
			--method POST \
			--field body="$resolution_body" >/dev/null 2>&1 || true
		echo "[pulse-wrapper] Dispatch_max: cleared expired dirty-worktree marker for #${issue_number} (${repo_slug}); cross-runner takeover may proceed" >>"$LOGFILE"
		_dispatch_stats_increment "dispatch_candidate_dirty_worktree_recovery_expired"
	fi
	return 1
}

#######################################
# Skip candidates that are benignly blocked by current assignment/block state.
#
# Arguments:
#   $1 - issue number
#   $2 - repo slug
# Returns:
#   0 - candidate is skippable
#   1 - candidate should continue through skip checks
#######################################
_dispatch_skip_for_benign_block() {
	local issue_number="$1"
	local repo_slug="$2"

	local benign_block_reason=""
	if _dispatch_claim_cache_hit "$issue_number" "$repo_slug"; then
		_DISPATCH_CANDIDATE_ELIGIBILITY="$_DISPATCH_ELIGIBILITY_INELIGIBLE"
		_dispatch_stats_increment "dispatch_claim_cache_hit"
		return 0
	fi
	if benign_block_reason=$(_dispatch_benign_blocked_candidate_reason "$issue_number" "$repo_slug"); then
		_DISPATCH_CANDIDATE_ELIGIBILITY="$_DISPATCH_ELIGIBILITY_INELIGIBLE"
		echo "[pulse-wrapper] Dispatch_max: skipping #${issue_number} (${repo_slug}) — skip:already_assigned blocked:${benign_block_reason} from current pulse cycle" >>"$LOGFILE"
		_dispatch_stats_increment "dispatch_candidate_blocked_${benign_block_reason}"
		return 0
	fi
	return 1
}

#######################################
# Skip a candidate covered by an unchanged durable footprint-overlap defer.
# State errors and wake conditions fall through to the authoritative live gate.
# Arguments: issue number, repo slug, prefetched candidate JSON
# Returns: 0 to skip, 1 to continue
#######################################
_dispatch_skip_for_footprint_defer() {
	local issue_number="$1"
	local repo_slug="$2"
	local candidate_json="$3"
	declare -F _footprint_defer_should_suppress >/dev/null 2>&1 || return 1
	_footprint_defer_should_suppress "$issue_number" "$repo_slug" "$candidate_json" || return 1
	_DISPATCH_CANDIDATE_ELIGIBILITY="$_DISPATCH_ELIGIBILITY_INELIGIBLE"
	_dispatch_stats_increment "dispatch_candidate_footprint_defer_suppressed"
	return 0
}

#######################################
# Skip candidates with terminal blockers.
#
# Arguments:
#   $1 - issue number
#   $2 - repo slug
# Returns:
#   0 - candidate is skippable
#   1 - candidate should continue through skip checks
#######################################
_dispatch_skip_for_terminal_blocker() {
	local issue_number="$1"
	local repo_slug="$2"

	# GH#18804: previously this call used `>/dev/null 2>&1` which suppressed
	# the helper's own log lines AND, more dangerously, masked silent
	# false-positive matches across every candidate in a round. The only
	# observable symptom was `candidates=N` followed immediately by
	# `Adaptive settle wait: 0 dispatches` with nothing between.
	#
	# The set -e-safe capture idiom here is REQUIRED, not stylistic:
	# `_dispatch_should_skip_candidate` runs inside the dispatch loop, which
	# itself runs inside the `dispatch_max` subshell
	# created by `fill_dispatched=$(dispatch_max)`.
	# Under `set -euo pipefail` an unguarded `if helper; then` is fine,
	# but ANY internal capture or assignment that fails would abort the
	# subshell silently. Capturing the rc explicitly keeps the failure
	# mode visible in LOGFILE rather than swallowed by the outer `||`.
	# Same bug class as GH#18770, GH#18784, GH#18786 — see
	# `.agents/reference/bash-compat.md` pre-merge checklist item 4.
	local terminal_rc=0
	check_terminal_blockers "$issue_number" "$repo_slug" >>"$LOGFILE" 2>&1 || terminal_rc=$?
	pulse_dispatch_debug_log "#${issue_number}: check_terminal_blockers rc=${terminal_rc}"
	if [[ "$terminal_rc" -eq 0 ]]; then
		echo "[pulse-wrapper] Dispatch_max: skipping #${issue_number} (${repo_slug}) — terminal blocker detected (check_terminal_blockers rc=0)" >>"$LOGFILE"
		_dispatch_stats_increment "dispatch_candidate_skipped_terminal_blocker"
		return 0
	fi
	return 1
}

#######################################
# Skip candidates at the fast-fail threshold after applying age-out repair.
#
# Arguments:
#   $1 - issue number
#   $2 - repo slug
# Returns:
#   0 - candidate is skippable
#   1 - candidate should continue through skip checks
#######################################
_dispatch_skip_for_fast_fail() {
	local issue_number="$1"
	local repo_slug="$2"

	# t2397: Age-out HARD STOP'd issues that have been quiet for >=24h so
	# transient failures (model availability, CI flakes, stale framework bugs)
	# don't permanently strand issues. Called before fast_fail_is_skipped so
	# a just-reset counter allows dispatch in the same cycle.
	fast_fail_age_out "$issue_number" "$repo_slug" || true

	if fast_fail_is_skipped "$issue_number" "$repo_slug"; then
		echo "[pulse-wrapper] Dispatch_max: skipping #${issue_number} (${repo_slug}) — fast-fail threshold reached" >>"$LOGFILE"
		_dispatch_stats_increment "dispatch_candidate_skipped_fast_fail"
		return 0
	fi
	return 1
}

#######################################
# Skip candidates that are under per-issue dispatch backoff.
#
# Arguments:
#   $1 - issue number
#   $2 - repo slug
# Returns:
#   0 - candidate is skippable
#   1 - candidate should continue through skip checks
#######################################
_dispatch_skip_for_backoff() {
	local issue_number="$1"
	local repo_slug="$2"

	# t2781: Per-issue rate_limit backoff — graduated cooldown based on recent
	# rate_limit exits in headless-runtime-metrics.jsonl. Prevents repeated dispatch
	# of issues where every account in the pool rate-limits (the existing fast_fail
	# rate_limit path does an immediate retry when other accounts are available,
	# producing 0s cooldown. This gate adds a per-issue floor independent of pool state).
	if declare -F check_dispatch_backoff >/dev/null 2>&1; then
		local _backoff_output="" _backoff_rc=0
		_backoff_output=$(check_dispatch_backoff "$issue_number" "$repo_slug" 2>&1 >/dev/null) || _backoff_rc=$?
		if [[ "$_backoff_rc" -eq 1 ]]; then
			echo "[pulse-wrapper] Dispatch_max: skipping #${issue_number} (${repo_slug}) — ${_backoff_output}" >>"$LOGFILE"
			_dispatch_stats_increment "dispatch_candidate_skipped_backoff"
			# Record the extended cooldown once at the 4th+ failure threshold.
			if printf '%s' "$_backoff_output" | grep 'BACKOFF_NOTICE_REQUIRED' >/dev/null; then
				local _backoff_count=""
				_backoff_count=$(printf '%s' "$_backoff_output" | grep -oE 'count=[0-9]+' | sed -n '1p' | cut -d= -f2)
				[[ "$_backoff_count" =~ ^[0-9]+$ ]] || _backoff_count="${DISPATCH_BACKOFF_NMR_THRESHOLD:-4}"
				declare -F _db_record_extended_backoff_notice >/dev/null 2>&1 && \
					_db_record_extended_backoff_notice "$issue_number" "$repo_slug" "$_backoff_count" || true
			fi
			return 0
		fi
		# rc=2 → error; fail-open (log warning, continue to dispatch)
		if [[ "$_backoff_rc" -eq 2 ]]; then
			echo "[pulse-wrapper] Dispatch_max: backoff check error for #${issue_number} — proceeding (fail-open)" >>"$LOGFILE"
		fi
	fi
	return 1
}

#######################################
# Skip candidates whose issue body is empty, placeholder, or explicitly lacks
# worker-ready implementation context.
#
# Arguments:
#   $1 - issue number
#   $2 - repo slug
# Returns:
#   0 - candidate is skippable
#   1 - candidate should continue through dispatch
#######################################
_dispatch_skip_for_issue_body() {
	local issue_number="$1"
	local repo_slug="$2"

	# t1899/t1937: Skip issues with placeholder/empty bodies — dispatching a
	# worker to an undescribed issue wastes a session. Use REST here instead of
	# `gh issue view --json body`: this pre-dedup fast-fail runs once per
	# candidate, so a GraphQL-backed CLI read can drain the shared GraphQL budget
	# before workers ever launch.
	local issue_body="" body_read_rc=0
	declare -F gh_record_call >/dev/null 2>&1 && gh_record_call rest "pulse-dispatch-lib.sh" || true
	issue_body=$(gh api "repos/${repo_slug}/issues/${issue_number}" --jq '.body // ""' 2>/dev/null) || body_read_rc=$?
	if [[ "$body_read_rc" -ne 0 ]]; then
		echo "[pulse-wrapper] Dispatch_max: skipping #${issue_number} (${repo_slug}) — DISPATCH_BLOCK_REASON reason=issue_body_evidence_unavailable exit_code=${body_read_rc}" >>"$LOGFILE"
		_dispatch_stats_increment "dispatch_candidate_blocked_issue_body_evidence_unavailable"
		return 0
	fi
	pulse_dispatch_debug_log "#${issue_number}: body length=${#issue_body}"
	if [[ -z "$issue_body" || "$issue_body" == "Task created via claim-task-id.sh" ]]; then
		echo "[pulse-wrapper] Dispatch_max: skipping #${issue_number} (${repo_slug}) — placeholder/empty issue body, needs enrichment before dispatch" >>"$LOGFILE"
		_dispatch_stats_increment "dispatch_candidate_skipped_empty_body"
		return 0
	fi
	if [[ "$issue_body" == *"no description provided — enrich before dispatch"* ]]; then
		echo "[pulse-wrapper] Dispatch_max: skipping #${issue_number} (${repo_slug}) — claim-task-id.sh stub body, needs enrichment before dispatch" >>"$LOGFILE"
		_dispatch_stats_increment "dispatch_candidate_skipped_empty_body"
		return 0
	fi
	if _dispatch_issue_body_missing_worker_context "$issue_body"; then
		echo "[pulse-wrapper] Dispatch_max: skipping #${issue_number} (${repo_slug}) — missing Worker Guidance/How implementation context, needs enrichment before dispatch" >>"$LOGFILE"
		_dispatch_stats_increment "dispatch_candidate_skipped_missing_worker_context"
		return 0
	fi
	return 1
}

#######################################
# Detect issue bodies that explicitly say implementation context is missing and
# would therefore deterministically make /full-loop stop with BLOCKED before
# implementation. Do not reject every body that lacks Worker Guidance here:
# dispatch_with_dedup has a later brief-enrichment layer that can repair older
# issue bodies when a local task brief exists.
#
# Arguments:
#   $1 - issue body
# Returns:
#   0 - body is missing worker implementation context
#   1 - body appears dispatchable
#######################################
_dispatch_issue_body_missing_worker_context() {
	local issue_body="$1"

	if [[ -z "$issue_body" ]]; then
		return 0
	fi
	case "$issue_body" in
	*"needs enrichment before dispatch"* | *"Needs enrichment before dispatch"* | \
		*"missing Worker Guidance/How implementation context"* | \
		*"Missing Worker Guidance/How implementation context"* | \
		*"needs implementation context before dispatch"* | \
		*"Needs implementation context before dispatch"* | \
		*"no implementation details provided"* | \
		*"No implementation details provided"* | \
		*"no implementation details for a worker"* | \
		*"No implementation details for a worker"* | \
		*"no worker guidance provided"* | *"No worker guidance provided"*)
		return 0
		;;
	esac
	return 1
}

#######################################
# Record a check_worker_launch failure. Updates the round counters and, on
# three consecutive no_worker_process failures, invalidates the canary cache
# so the next dispatch forces a re-test instead of trusting a stale "passed N
# minutes ago" signal (t1959).
#######################################
_dispatch_record_launch_failure() {
	if [[ "$_PULSE_LAST_LAUNCH_FAILURE" == "no_worker_process" ]]; then
		_DISPATCH_ROUND_NO_WORKER_FAILURES=$((_DISPATCH_ROUND_NO_WORKER_FAILURES + 1))
		_DISPATCH_CONSECUTIVE_NO_WORKER=$((_DISPATCH_CONSECUTIVE_NO_WORKER + 1))
		if [[ "$_DISPATCH_CONSECUTIVE_NO_WORKER" -ge 3 ]]; then
			if [[ -f "$_DISPATCH_CANARY_CACHE" ]]; then
				rm -f "$_DISPATCH_CANARY_CACHE"
				echo "[pulse-wrapper] Canary cache invalidated after ${_DISPATCH_CONSECUTIVE_NO_WORKER} consecutive no_worker_process failures in round — next dispatch will re-run canary" >>"$LOGFILE"
			fi
			_DISPATCH_CONSECUTIVE_NO_WORKER=0
		fi
	else
		# cli_usage_output or other launch-class failure: don't count toward
		# the consecutive no_worker_process streak.
		_DISPATCH_CONSECUTIVE_NO_WORKER=0
	fi
	return 0
}
