#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Extracted from pulse-dispatch-lib.sh; source the orchestrator, not this file.
[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail
[[ -n "${_PULSE_DISPATCH_CANDIDATES_LIB_LOADED:-}" ]] && return 0
_PULSE_DISPATCH_CANDIDATES_LIB_LOADED=1

# shellcheck source=terminal-blocker-circuit.sh
source "${BASH_SOURCE[0]%/*}/terminal-blocker-circuit.sh"

# Names-only credential admission. Return 0 only when every declared name is
# present; 1 means this runner must yield. The issue JSON is never evaluated.
_dispatch_secret_missing_names() {
	local issue_json="$1"
	local declared="" listing="" name="" missing="" line=""
	# Union of labels, body marker and requires-secrets: lines, matching
	# runner-capability-helper.sh. Empty names become "!" so validation fails closed.
	declared=$(printf '%s' "$issue_json" | jq -r '
		. as $issue |
		([.labels[]? | if type == "object" then .name else . end |
		  select(type == "string" and startswith("needs-secret:")) | sub("^needs-secret:"; "")] +
		 [($issue.body // "" | capture("<!-- aidevops:needs-secrets (?<names>[A-Za-z_0-9 ]+) -->")? | .names // "" | split(" ")[] | select(length > 0))] +
		 [($issue.body // "" | split("\n")[] | select(startswith("requires-secrets:")) | sub("^requires-secrets:"; "") | gsub("^\\s+|\\s+$"; "") |
		   (if . == "" then "!" else split("[,\\s]+"; null)[] | if . == "" then "!" else . end end))]
		) | unique | .[]
	' 2>/dev/null) || return 1
	[[ -n "$declared" ]] || return 0
	# Fail closed on malformed declarations or an unavailable local name store.
	listing=$(aidevops secret list 2>/dev/null) || return 1
	while IFS= read -r name; do
		[[ "$name" =~ ^[A-Za-z_][A-Za-z_0-9]*$ ]] || return 1
		local found=0
		while IFS= read -r line; do
			line="${line#"${line%%[![:space:]]*}"}"
			[[ "$line" == "$name" ]] && found=1
		done <<<"$listing"
		[[ "$found" -eq 1 ]] || missing="${missing:+$missing }$name"
	done <<<"$declared"
	printf '%s' "$missing"
	return 0
}

_dispatch_skip_for_secrets() {
	local issue_number="$1" repo_slug="$2" issue_json="" missing="" created="" age=0 threshold=""
	issue_json=$(gh api "repos/${repo_slug}/issues/${issue_number}" 2>/dev/null) || {
		echo "[pulse-wrapper] #${issue_number}: secret gate issue fetch failed; yielding" >>"$LOGFILE"
		return 0
	}
	missing=$(_dispatch_secret_missing_names "$issue_json") || {
		echo "[pulse-wrapper] #${issue_number}: secret name evidence unavailable; yielding" >>"$LOGFILE"
		return 0
	}
	[[ -n "$missing" ]] || return 1
	echo "[pulse-wrapper] #${issue_number}: runner lacks declared secret names; yielding" >>"$LOGFILE"
	threshold="${AIDEVOPS_SECRET_STARVATION_SECONDS:-86400}"
	[[ "$threshold" =~ ^[0-9]+$ ]] || threshold=86400
	created=$(printf '%s' "$issue_json" | jq -r '.updated_at // .created_at // ""')
	created=$(date -u -d "$created" +%s 2>/dev/null) || \
		created=$(date -u -j -f '%Y-%m-%dT%H:%M:%SZ' "$created" +%s 2>/dev/null) || created=0
	[[ "$created" -gt 0 ]] || return 0
	age=$(($(date -u +%s) - created))
	if [[ "$age" -ge "$threshold" ]]; then
		_dispatch_secret_starvation_notice "$issue_number" "$repo_slug" "$missing" "$issue_json" || true
	fi
	return 0
}

_dispatch_secret_starvation_notice() {
	local issue_number="$1" repo_slug="$2" missing="$3" issue_json="$4" comments="" marker="<!-- aidevops:secret-starvation -->"
	local comments_endpoint="repos/${repo_slug}/issues/${issue_number}/comments"
	comments=$(gh api "$comments_endpoint" --paginate --jq '.[].body' 2>/dev/null) || return 1
	if [[ "$comments" != *"$marker"* ]]; then
		gh api "$comments_endpoint" --method POST \
			--field body="$(printf '%s\n%s' "$marker" "Dispatch has waited for a runner with these required secret names: ${missing}. No secret values were accessed.")" >/dev/null || return 1
	fi
	# GH#38360: a starved secret needs credentials provisioned on a runner.
	# Status and companion membership are checked independently.
	local companion="${BLOCKED_NEEDS_CREDENTIALS:-needs-credentials}"
	local -a edit_args=()
	local has_label="any(.labels[]?; (if type == \"object\" then .name else . end) == \$l)" wanted=""
	for wanted in status:blocked "$companion"; do
		printf '%s' "$issue_json" | jq -e --arg l "$wanted" "$has_label" >/dev/null || edit_args+=(--add-label "$wanted")
	done
	if [[ ${#edit_args[@]} -gt 0 ]]; then
		declare -F ensure_blocked_companion_label >/dev/null 2>&1 &&
			ensure_blocked_companion_label "$repo_slug" "$companion"
		gh issue edit "$issue_number" --repo "$repo_slug" "${edit_args[@]}" >/dev/null || return 1
	fi
	return 0
}

_dispatch_run_prepasses() {
	local available_slots="$1"

	local triage_outcome="" prior_outcome="" cumulative_outcome=""
	local triage_attempted=0 triage_posted=0 triage_infrastructure_failed=0
	local prior_attempted=0 remaining_budget=0 marker_exists=0 run_triage=0 refresh_state=0
	local triage_budget="${PULSE_TRIAGE_BUDGET_PER_CYCLE:-2}" triage_marker=""
	triage_outcome=$(_dispatch_triage_fallback_outcome 0)
	prior_outcome=$(_dispatch_triage_fallback_outcome 0)
	[[ "$triage_budget" =~ ^[0-9]+$ ]] || triage_budget=2
	triage_marker=$(_dispatch_cycle_cache_path "pulse-triage-prepass" ".done" 2>/dev/null || true)
	if [[ -n "$triage_marker" && -L "$triage_marker" ]]; then
		rm -f "$triage_marker" 2>/dev/null || triage_marker=""
	elif [[ -n "$triage_marker" && -f "$triage_marker" ]]; then
		marker_exists=1
		prior_outcome=$(<"$triage_marker")
		if ! _dispatch_triage_outcome_is_valid "$prior_outcome"; then
			echo "[pulse-wrapper] Dispatch_max: invalid cumulative triage marker — rebuilding it" >>"$LOGFILE"
			prior_outcome=$(_dispatch_triage_fallback_outcome 0)
			marker_exists=0
		fi
	fi
	prior_attempted=$(printf '%s' "$prior_outcome" | jq -r '.attempted // 0' 2>/dev/null || printf '0')
	[[ "$prior_attempted" =~ ^[0-9]+$ ]] || prior_attempted=0
	remaining_budget=$((triage_budget - prior_attempted))
	((remaining_budget < 0)) && remaining_budget=0

	if [[ "$marker_exists" -eq 0 ]]; then
		run_triage=1
	elif [[ "$remaining_budget" -gt 0 ]] && _dispatch_triage_marker_refresh_is_due "$triage_marker"; then
		run_triage=1
		refresh_state=1
	elif [[ "$remaining_budget" -le 0 ]]; then
		echo "[pulse-wrapper] Dispatch_max: triage prepass already consumed this cycle's independent budget" >>"$LOGFILE"
	else
		echo "[pulse-wrapper] Dispatch_max: triage prepass snapshot is still fresh" >>"$LOGFILE"
	fi

	if [[ "$run_triage" -eq 1 ]]; then
		if ! _dispatch_rest_core_progress_allows_next "dispatch_triage_prepass"; then
			printf '%s %s %s\n' "$available_slots" "$triage_attempted" "$triage_infrastructure_failed"
			return 0
		fi
		if [[ "$refresh_state" -eq 1 ]] && \
			{ ! command -v refresh_triage_review_state >/dev/null 2>&1 || ! refresh_triage_review_state; }; then
			echo "[pulse-wrapper] Dispatch_max: triage state refresh failed — preserving prior snapshot and recording one infrastructure failure" >>"$LOGFILE"
			triage_outcome=$(_dispatch_triage_fallback_outcome 1)
		else
			triage_outcome=$(dispatch_triage_reviews "$remaining_budget" 2>>"$LOGFILE") || triage_outcome=$(_dispatch_triage_fallback_outcome 1)
		fi
		if ! _dispatch_triage_outcome_is_valid "$triage_outcome"; then
			echo "[pulse-wrapper] Dispatch_max: invalid triage outcome envelope — recording one infrastructure failure" >>"$LOGFILE"
			triage_outcome=$(_dispatch_triage_fallback_outcome 1)
		fi
		cumulative_outcome=$(_dispatch_triage_outcomes_sum "$prior_outcome" "$triage_outcome") || cumulative_outcome="$triage_outcome"
		[[ -z "$triage_marker" ]] || _dispatch_write_triage_marker "$triage_marker" "$cumulative_outcome" || true
	fi
	triage_attempted=$(printf '%s' "$triage_outcome" | jq -r '.attempted // 0' 2>/dev/null || printf '0')
	triage_posted=$(printf '%s' "$triage_outcome" | jq -r '.posted // 0' 2>/dev/null || printf '0')
	triage_infrastructure_failed=$(printf '%s' "$triage_outcome" | jq -r '.infrastructure_failed // 0' 2>/dev/null || printf '0')
	[[ "$triage_attempted" =~ ^[0-9]+$ ]] || triage_attempted=0
	[[ "$triage_posted" =~ ^[0-9]+$ ]] || triage_posted=0
	[[ "$triage_infrastructure_failed" =~ ^[0-9]+$ ]] || triage_infrastructure_failed=0
	if [[ "$triage_attempted" -gt 0 || "$triage_infrastructure_failed" -gt 0 ]]; then
		echo "[pulse-wrapper] Dispatch_max: triage attempted=${triage_attempted} posted=${triage_posted} infrastructure_failed=${triage_infrastructure_failed} implementation_slots_consumed=0 implementation_slots_available=${available_slots}" >>"$LOGFILE"
	fi
	if [[ "$triage_posted" -gt 0 ]]; then
		_dispatch_invalidate_candidate_snapshot "triage_state_changed" || true
	fi

	local enrichment_remaining
	if ! _dispatch_rest_core_progress_allows_next "dispatch_enrichment_prepass"; then
		printf '%s %s %s\n' "$available_slots" "$triage_attempted" "$triage_infrastructure_failed"
		return 0
	fi
	enrichment_remaining=$(dispatch_enrichment_workers "$available_slots" 2>>"$LOGFILE") || enrichment_remaining="$available_slots"
	[[ "$enrichment_remaining" =~ ^[0-9]+$ ]] || enrichment_remaining="$available_slots"
	local enrichment_dispatched=$((available_slots - enrichment_remaining))
	if [[ "$enrichment_dispatched" -gt 0 ]]; then
		echo "[pulse-wrapper] Dispatch_max: dispatched ${enrichment_dispatched} enrichment worker(s), ${enrichment_remaining} slots remaining for implementation" >>"$LOGFILE"
	fi
	available_slots="$enrichment_remaining"

	printf '%s %s %s\n' "$available_slots" "$triage_attempted" "$triage_infrastructure_failed"
	return 0
}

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

#######################################
# GH#34428: return code for a candidate deferred because the cycle budget fell
# below the per-candidate floor before its stage started. dispatch_with_dedup
# returns 0-3 and 124 is the stage timeout, so 75 (EX_TEMPFAIL) is distinct.
#######################################
_DISPATCH_CYCLE_BUDGET_DEFER_RC=75

#######################################
# Compute the per-candidate stage timeout for one repository: the adaptive
# recommendation (or legacy fixed value), raised to the ceremony floor.
# Arguments: $1 repo slug
# Stdout: "<timeout_seconds> <timeout_ms> <probe_mode>"
#######################################
_dispatch_candidate_timeout_plan() {
	local repo_slug="$1"

	# t3003: adaptive per-candidate timeout. When DISPATCH_TIMING_ADAPTIVE=1
	# (default), dispatch-timing-helper.sh recommends a budget based on the
	# EWMA + p95 of recent successful dispatches; on timeouts it switches to
	# probe mode (2x last_timeout). Old fixed DISPATCH_PER_CANDIDATE_TIMEOUT
	# is preserved as the legacy fallback when the helper is unavailable or
	# DISPATCH_TIMING_ADAPTIVE=0.
	local timeout_seconds="$DISPATCH_PER_CANDIDATE_TIMEOUT"
	local timeout_ms=$((timeout_seconds * 1000))
	local probe_mode="false"
	if [[ "${DISPATCH_TIMING_ADAPTIVE:-1}" == "1" ]] && command -v dispatch-timing-helper.sh >/dev/null 2>&1; then
		local recommended_output
		recommended_output=$(dispatch-timing-helper.sh recommend --repo "$repo_slug" 2>/dev/null || echo "")
		# Output is two lines: timeout_ms and probe_bool
		local recommended_ms="" probe_bool="false"
		mapfile -t -n 2 < <(printf '%s\n' "$recommended_output")
		recommended_ms="${MAPFILE[0]:-}"
		probe_bool="${MAPFILE[1]:-false}"
		if [[ "$recommended_ms" =~ ^[0-9]+$ ]] && ((recommended_ms > 0)); then
			timeout_ms="$recommended_ms"
			timeout_seconds=$((recommended_ms / 1000))
			((timeout_seconds < 1)) && timeout_seconds=1
			probe_mode="$probe_bool"
		fi
	fi

	# t3026: floor per-candidate timeout to cover full ceremony cost.
	# Pulse dispatch ceremony (gh issue view + brief check + eligibility +
	# pre-dispatch validators + CLAIM_WON audit comment + body composition
	# with footer + worker spawn / npm install / node startup) takes ~75-160s
	# baseline; with backpressure it adds 20-40s. The adaptive helper's MIN
	# (DISPATCH_TIMING_MIN_TIMEOUT_MS, default 30s) is sized for the simplest
	# case (dedup-skip path that returns in <5s) and is too low for the full
	# ceremony — when adaptive recommended drops below ceremony cost, EVERY
	# candidate timeouts at rc=124 and dispatched=0/N. Canonical failure:
	# 2026-04-28 dispatch cycle iter=62, 148 candidates, dispatched=0,
	# adaptive timeout collapsed to 180s. Floor at 360s was insufficient
	# (post-t3040 evidence: ceremony_total avg=341s, max=341s — every
	# candidate hit rc=124 timeout). t3043 raises to 600s to give the
	# 419s avg ceremony (gh_issue_view 3s + dedup_check 134s + assign 35s
	# + precreate_worktree 75s + lock 7s + eligibility 11s + predispatch 8s
	# + tier 4s + worker_launch 142s) ~50% headroom for tail variance.
	# Follow-up t3043 (#21659) targets reducing per-stage cost to <60s.
	local floor_seconds="${DISPATCH_PER_CANDIDATE_TIMEOUT_FLOOR:-600}"
	if [[ "$floor_seconds" =~ ^[0-9]+$ ]] && ((timeout_seconds < floor_seconds)); then
		timeout_seconds="$floor_seconds"
		timeout_ms=$((floor_seconds * 1000))
	fi
	printf '%s %s %s\n' "$timeout_seconds" "$timeout_ms" "$probe_mode"
	return 0
}

#######################################
# t2989: Run dispatch_with_dedup with a per-candidate wall-clock timeout.
#
# Wraps the call in run_stage_with_timeout (default 30s, env override
# DISPATCH_PER_CANDIDATE_TIMEOUT). On timeout, kills the entire process
# tree, emits a distinct log line, and bumps the
# dispatch_per_candidate_timeout counter in pulse-stats.json so cycle
# cadence regressions are visible to operators without a deep log dive.
#
# GH#18804 isolation contract preserved: dispatch_with_dedup has no
# shared-variable contract with the caller; it only mutates GitHub state
# via gh API and fork-execs the worker via nohup, both of which survive
# subshell isolation. run_stage_with_timeout backgrounds the call via
# "$@ &" — strictly stronger isolation than the previous (...) subshell
# while still capturing rc via ||.
#
# Arguments:
#   $1 - issue_number (used for stage name + log lines AND passed through)
#   $2 - repo_slug    (used for log lines AND passed through)
#   $3..$9 - remaining dispatch_with_dedup positional args (dispatch_title,
#            issue_title, self_login, repo_path, prompt, dedup_key,
#            model_override). All "$@" forwarded verbatim to
#            dispatch_with_dedup.
#
# Returns:
#   0     - dispatch_with_dedup completed successfully
#   75    - deferred: cycle budget below the per-candidate floor, stage not
#           started (_DISPATCH_CYCLE_BUDGET_DEFER_RC, GH#34428)
#   124   - per-candidate timeout (already logged + counter bumped)
#   other - dispatch_with_dedup non-zero rc (failed dedup check, etc.)
#######################################
_dispatch_with_timeout() {
	local issue_number="$1"
	local repo_slug="$2"
	local timeout_seconds="" timeout_ms="" probe_mode="false" timeout_plan=""
	timeout_plan=$(_dispatch_candidate_timeout_plan "$repo_slug")
	read -r timeout_seconds timeout_ms probe_mode <<<"$timeout_plan"

	# GH#34428: a parallel candidate admitted above the floor may reach this
	# point after its pre-stage checks have consumed the margin. Defer rather
	# than start a stage that the cycle clamp would shorten below the floor.
	if _dispatch_cycle_budget_defers_candidate "$issue_number" "$repo_slug"; then
		return "$_DISPATCH_CYCLE_BUDGET_DEFER_RC"
	fi

	local start_ms dispatch_rc=0 outcome elapsed_ms
	local stage_rc=0 raw_rc_file=""
	raw_rc_file=$(mktemp 2>/dev/null || printf '/tmp/aidevops-dispatch-raw-rc.%s.%s' "$$" "$issue_number")
	start_ms=$(_dispatch_now_ms)
	run_stage_with_timeout "dispatch_candidate_${issue_number}" "$timeout_seconds" \
		_dispatch_stage_rc_adapter "$raw_rc_file" dispatch_with_dedup "$@" || stage_rc=$?
	if [[ -s "$raw_rc_file" ]]; then
		read -r dispatch_rc <"$raw_rc_file" || dispatch_rc="$stage_rc"
	else
		dispatch_rc="$stage_rc"
	fi
	rm -f "$raw_rc_file" 2>/dev/null || true
	elapsed_ms=$(($(_dispatch_now_ms) - start_ms))
	echo "[pulse-wrapper] Dispatch_max: dispatch_with_dedup returned rc=${dispatch_rc} for #${issue_number} elapsed_ms=${elapsed_ms} timeout_used_ms=${timeout_ms}" >>"$LOGFILE"

	if [[ "$dispatch_rc" -eq 124 ]]; then
		outcome="timeout"
		# t2989 + t3003: per-candidate timeout — log distinctly, bump counter,
		# record outcome so the next recommendation enters probe mode.
		# t3056 / GH#21781: Structured lifecycle line for kill-reason telemetry
		printf '[lifecycle] worker_killed pid=dispatch reason=wait_loop_timeout_%ss trigger_age=%sms session=issue-%s ts=%s\n' \
			"$timeout_seconds" "$elapsed_ms" "$issue_number" \
			"$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
			>>"${LOGFILE:-/dev/null}" 2>/dev/null || true
		echo "[pulse-wrapper] Dispatch_max: per-candidate timeout (${timeout_seconds}s) on #${issue_number} (${repo_slug}) — killing candidate, continuing loop" >>"$LOGFILE"
		if declare -F pulse_stats_increment >/dev/null 2>&1; then
			pulse_stats_increment "dispatch_per_candidate_timeout" 2>/dev/null || true
		fi
	elif [[ "$dispatch_rc" -eq 0 ]]; then
		outcome="$_DISPATCH_OUTCOME_SUCCESS"
	elif [[ "$dispatch_rc" -eq 2 ]]; then
		outcome="noop"
	else
		outcome="skip"
	fi

	# t3003: record outcome for adaptive timing. Non-fatal — never block the
	# dispatch loop on a recording failure. Pass --probe flag when escalated.
	if command -v dispatch-timing-helper.sh >/dev/null 2>&1; then
		dispatch-timing-helper.sh record \
			--repo "$repo_slug" --issue "$issue_number" --outcome "$outcome" \
			--elapsed-ms "$elapsed_ms" --timeout-used-ms "$timeout_ms" \
			--probe "$probe_mode" \
			>/dev/null 2>&1 || true
	fi

	return "$dispatch_rc"
}

# t19365: the observed reserve scans the stages log, so callers re-read the
# fixed cycle clock after that lookup; a second boundary must not pass between
# the two reads. Stdout: remaining seconds. Returns 1 when no fixed clock
# applies (missing helper, elastic lease, or a non-integer value).
_dispatch_fresh_cycle_remaining() {
	local remaining=""
	declare -F _pulse_cycle_remaining_seconds >/dev/null 2>&1 || return 1
	remaining=$(_pulse_cycle_remaining_seconds "${AIDEVOPS_PULSE_CYCLE_FINALISE_RESERVE_S:-90}") || return 1
	[[ "$remaining" =~ ^-?[0-9]+$ ]] || return 1
	printf '%s\n' "$remaining"
	return 0
}

#######################################
# GH#34428: re-check the per-candidate floor where the dispatch stage starts.
# _dispatch_graphql_budget_allows_next runs before the candidate's pre-stage
# checks and requires floor + _dispatch_prestage_margin_seconds (GH#36603);
# this guard deliberately keeps the bare floor, so the margin absorbs the
# pre-stage work and no stage starts below the floor. Fails open when the
# remaining-seconds helper is unavailable or returns a non-integer.
#
# Arguments: $1 issue number, $2 repo slug (log line only)
# Returns: 0 defer (logged + counted), 1 proceed
#######################################
_dispatch_cycle_budget_defers_candidate() {
	local issue_number="$1" repo_slug="$2" remaining=""
	local floor_seconds=""
	declare -F _pulse_cycle_remaining_seconds >/dev/null 2>&1 || return 1
	remaining=$(_pulse_cycle_remaining_seconds "${AIDEVOPS_PULSE_CYCLE_FINALISE_RESERVE_S:-90}") || return 1
	[[ "$remaining" =~ ^-?[0-9]+$ ]] || return 1
	# t19365: the observed reserve scans the stages log; read it only when a
	# fixed cycle clock applies (an elastic lease returns no remainder), then
	# compare against a clock read taken after the scan.
	floor_seconds=$(_dispatch_ceremony_reserve_seconds)
	remaining=$(_dispatch_fresh_cycle_remaining) || return 1
	((remaining < floor_seconds)) || return 1
	echo "[pulse-wrapper] Dispatch_max: deferring #${issue_number} (${repo_slug}) — cycle budget ${remaining}s below per-candidate floor ${floor_seconds}s; stage not started, retry next cycle (GH#34428)" >>"$LOGFILE"
	_dispatch_stats_increment "dispatch_candidate_deferred_cycle_budget"
	return 0
}

#######################################
# Stop dispatch loops when REST-core launch headroom is unavailable.
#######################################
_dispatch_rest_core_progress_allows_next() {
	local context="$1"
	local budget_rc=0
	if declare -F pulse_rest_core_priority_allows_next >/dev/null 2>&1; then
		pulse_rest_core_priority_allows_next progress "$context" || budget_rc=$?
	elif declare -F pulse_rest_core_priority_allows >/dev/null 2>&1; then
		pulse_rest_core_priority_allows progress || budget_rc=$?
	else
		return 0
	fi
	[[ "$budget_rc" -eq 0 ]] && return 0
	_dispatch_stats_increment "dispatch_rest_core_circuit_blocked"
	_dispatch_stats_increment_candidate_failed "rest_core_circuit_breaker"
	return 1
}

#######################################
# Return 0 when dispatch ceremony should be serialized near the REST reserve.
# The serial zone includes the soft cap plus the in-flight allowance so a large
# parallel batch cannot arrive at the progress launch floor simultaneously.
#######################################
_dispatch_rest_core_requires_serial() {
	declare -F pulse_rest_core_priority_snapshot >/dev/null 2>&1 || return 1
	local gate_ttl=""
	if declare -F _cb_rest_core_gate_probe_ttl >/dev/null 2>&1; then
		gate_ttl=$(_cb_rest_core_gate_probe_ttl)
	fi
	local decision="" mode="" remaining="" limit="" adaptive="" soft_cap="" hard_floor="" reset_epoch=""
	decision=$(pulse_rest_core_priority_snapshot "$gate_ttl") || decision="unknown ? ? ? ? ? ?"
	read -r mode remaining limit adaptive soft_cap hard_floor reset_epoch <<<"$decision"
	case "$mode" in
	disabled) return 1 ;;
	unknown | reserve | emergency) return 0 ;;
	esac
	if [[ ! "$remaining" =~ ^[0-9]+$ || ! "$soft_cap" =~ ^[0-9]+$ ]]; then
		return 0
	fi
	local allowance=250
	if declare -F _cb_rest_core_in_flight_allowance >/dev/null 2>&1; then
		allowance=$(_cb_rest_core_in_flight_allowance)
	fi
	[[ "$allowance" =~ ^[0-9]+$ ]] || allowance=250
	[[ "$remaining" -le $((soft_cap + allowance)) ]] && return 0
	return 1
}

# GH#33560: persisted enumeration EWMA (seconds), shared by wrapper admission
# and direct/refill dispatch entrypoints. Keep a conservative cold-cache minimum:
# cheap cached snapshots must not erase the reserve needed for a fresh scan.
# GH#33737: the EWMA is only refreshed after an enumeration runs, but admission
# skips enumeration when the EWMA is too large to fit the cycle. A stale high
# value therefore blocked dispatch indefinitely (886s held for 9h+, 0 workers).
# Expire measurements older than AIDEVOPS_PULSE_ENUMERATION_ESTIMATE_MAX_AGE_S
# back to the cold-cache minimum so admission probes again; the post-
# enumeration floor check still prevents a launch without budget.
_dispatch_enumeration_expected_seconds() {
	local timing_file="${HOME}/.aidevops/cache/pulse-dispatch-enumeration-seconds" expected=300
	local max_age="${AIDEVOPS_PULSE_ENUMERATION_ESTIMATE_MAX_AGE_S:-7200}" mtime="" now=""
	# A first-wave scan stops once it can fill its free slots or its bounded
	# budget elapses (GH#34331). Its estimate must not inherit a paced
	# all-repository census that exceeds a whole cycle.
	[[ "${_PULSE_FIRST_DISPATCH_WAVE:-0}" != "1" ]] || timing_file="${timing_file}-first-wave"
	if [[ -f "$timing_file" && ! -L "$timing_file" ]]; then
		read -r expected <"$timing_file" || expected=300
		if [[ "$max_age" =~ ^[1-9][0-9]*$ ]] && declare -F _file_mtime_epoch >/dev/null 2>&1; then
			mtime=$(_file_mtime_epoch "$timing_file" 2>/dev/null) || mtime=""
			now=$(date +%s 2>/dev/null) || now=""
			if [[ "$mtime" =~ ^[1-9][0-9]*$ && "$now" =~ ^[0-9]+$ ]] && ((now - mtime > max_age)); then
				expected=300
			fi
		fi
	fi
	[[ "$expected" =~ ^[0-9]{1,5}$ ]] || expected=300
	expected=$((10#$expected))
	((expected >= 300 && expected <= 86400)) || expected=300
	printf '%s\n' "$expected"
	return 0
}

# GH#36603: slack between candidate admission (_dispatch_graphql_budget_allows_next)
# and the stage-start floor guard (_dispatch_cycle_budget_defers_candidate).
# Both compared against the same floor, and every pre-dispatch reserve landed
# dispatch exactly on it, so a pass that housekeeping clamped to its full
# allowance lost a few seconds to pre-stage checks and deferred every
# candidate at 592-599s. Admission and the reserves add this margin; the
# stage-start guard keeps the bare floor, so no stage starts below it.
# DISPATCH_PRESTAGE_MARGIN_SECONDS=0 restores the previous zero-slack sizing.
_dispatch_prestage_margin_seconds() {
	local margin="${DISPATCH_PRESTAGE_MARGIN_SECONDS:-60}"
	[[ "$margin" =~ ^[0-9]{1,4}$ ]] || margin=60
	printf '%s\n' "$((10#$margin))"
	return 0
}

# Admission uses recent completed ceremony p90 (milliseconds on disk), never
# the per-candidate watchdog floor. Bound memory to the last 200 samples.
# t19365: scan only the log tail. The whole 31 MB log cost ~1 s per call;
# its last 40,000 lines held 290 samples (2026-11-25), so the result matched.
_dispatch_ceremony_reserve_seconds() {
	local timing_file="${AIDEVOPS_DISPATCH_STAGES_LOG:-${HOME}/.aidevops/logs/dispatch-stages.tsv}" reserve=""
	local tail_lines="${DISPATCH_CEREMONY_RESERVE_TAIL_LINES:-40000}"
	[[ "$tail_lines" =~ ^[1-9][0-9]{0,7}$ ]] || tail_lines=40000
	if [[ -f "$timing_file" && ! -L "$timing_file" ]]; then
		reserve=$(tail -n "$tail_lines" "$timing_file" | awk '{count=split($0, fields, "\t"); elapsed=fields[5]
			if (fields[4] == "dedup.ceremony_total" && elapsed ~ /^[0-9]+$/ && elapsed > 0 && (fields[6] == "complete" || count == 5)) samples[n++ % 200]=elapsed}
			END {for (i in samples) print samples[i]}' | sort -n | awk '{a[NR]=$0} END {if (NR) {p=int((NR*9+9)/10); print int((a[p]+999)/1000)}}') || reserve=""
	fi
	# No completed samples yet: conservative cold start, independent of the
	# configurable execution timeout. Any observed distribution replaces it.
	[[ "$reserve" =~ ^[1-9][0-9]{0,4}$ ]] || reserve=600
	printf '%s\n' "$reserve"
	return 0
}

_dispatch_record_enumeration_seconds() {
	local started_ms="$1" ended_ms="" elapsed=0 expected=0 timing_dir="${HOME}/.aidevops/cache" temporary=""
	local timing_file="${timing_dir}/pulse-dispatch-enumeration-seconds"
	[[ "${_PULSE_FIRST_DISPATCH_WAVE:-0}" != "1" ]] || timing_file="${timing_file}-first-wave"
	ended_ms=$(_dispatch_now_ms) || return 0
	[[ "$started_ms" =~ ^[0-9]{1,16}$ && "$ended_ms" =~ ^[0-9]{1,16}$ ]] || return 0
	((ended_ms >= started_ms)) || return 0
	elapsed=$(((ended_ms - started_ms + 999) / 1000))
	((elapsed <= 86400)) || return 0
	expected=$(_dispatch_enumeration_expected_seconds)
	expected=$(((3 * expected + elapsed + 3) / 4))
	((expected >= 300)) || expected=300
	mkdir -p "$timing_dir" 2>/dev/null || return 0
	temporary=$(mktemp "${timing_dir}/pulse-dispatch-enumeration.XXXXXX") || return 0
	printf '%s\n' "$expected" >"$temporary"
	mv -f "$temporary" "$timing_file" 2>/dev/null || rm -f "$temporary"
	return 0
}

# GH#37623: minimum slack (seconds beyond floor + pre-stage margin) for which a
# round that cannot fit its full-census estimate still runs a bounded census.
# AIDEVOPS_PULSE_BOUNDED_ENUMERATION_MIN_S=0 disables the bounded fallback.
_dispatch_bounded_enumeration_min_seconds() {
	local minimum="${AIDEVOPS_PULSE_BOUNDED_ENUMERATION_MIN_S:-120}"
	[[ "$minimum" =~ ^[0-9]{1,5}$ ]] || minimum=120
	printf '%s\n' "$((10#$minimum))"
	return 0
}

# GH#37623: a full census reserves its whole EWMA (782s observed) before it may
# start, so every round with less left was skipped while slots stayed free. A
# first-wave style census (GH#34331) stops once it holds a fresh candidate for
# every free slot or its budget elapses, so it fits the slack the full census
# cannot. Give it half the slack (capped at the first-wave budget) and leave the
# other half for the one-repository overrun past its between-repo deadline
# check. The post-enumeration floor + margin check still guards every launch.
# Args: $1=remaining $2=floor $3=margin. Stdout: budget seconds; status 1 when
# the slack is below the bounded minimum or the fallback is disabled.
_dispatch_bounded_enumeration_budget_seconds() {
	local remaining="$1" floor="$2" margin="$3" minimum="" configured="${PULSE_FIRST_WAVE_ENUMERATION_BUDGET_S:-180}" slack=0 budget=0
	[[ "$remaining" =~ ^-?[0-9]+$ && "$floor" =~ ^[0-9]+$ && "$margin" =~ ^[0-9]+$ ]] || return 1
	minimum=$(_dispatch_bounded_enumeration_min_seconds)
	((minimum > 0)) || return 1
	[[ "$configured" =~ ^[0-9]{1,5}$ ]] || configured=180
	configured=$((10#$configured))
	slack=$((remaining - floor - margin))
	((slack >= minimum)) || return 1
	budget=$((slack / 2))
	((budget <= configured)) || budget="$configured"
	printf '%s\n' "$budget"
	return 0
}

# Classify the remaining cycle budget for one dispatch round stage.
# Stdout: "<mode> <bounded_budget> <remaining> <floor> <margin> <enumeration>"
# where mode is full (fits, or the gate/clock is unavailable), bounded (before
# stage only: the full census does not fit but a bounded census does) or skip.
_dispatch_round_budget_plan() {
	local stage="${1:-before}" remaining="" floor="${DISPATCH_PER_CANDIDATE_TIMEOUT_FLOOR:-600}" enumeration=0 margin=0 budget=0 mode=skip is_before=0
	if declare -F _pulse_dispatch_lease_active >/dev/null 2>&1 && _pulse_dispatch_lease_active; then
		printf 'full 0\n'
		return 0
	fi
	if [[ "${AIDEVOPS_PULSE_DISPATCH_BUDGET_RESERVE:-1}" != "1" ]] || ! declare -F _pulse_cycle_remaining_seconds >/dev/null 2>&1; then
		printf 'full 0\n'
		return 0
	fi
	remaining=$(_pulse_cycle_remaining_seconds "${AIDEVOPS_PULSE_CYCLE_FINALISE_RESERVE_S:-90}") || remaining=""
	if [[ ! "$remaining" =~ ^-?[0-9]+$ ]]; then
		printf 'full 0\n'
		return 0
	fi
	floor=$(_dispatch_ceremony_reserve_seconds) # t19365: only when compared
	[[ "$floor" =~ ^[1-9][0-9]*$ ]] || floor=600
	margin=$(_dispatch_prestage_margin_seconds)
	[[ "$stage" != "before" ]] || is_before=1
	((is_before == 0)) || enumeration=$(_dispatch_enumeration_expected_seconds)
	# t19365: compare against a clock read taken after the reserve lookups.
	if ! remaining=$(_dispatch_fresh_cycle_remaining); then
		printf 'full 0\n'
		return 0
	fi
	if ((remaining >= floor + margin + enumeration)); then
		mode=full
	elif ((is_before == 1)) && budget=$(_dispatch_bounded_enumeration_budget_seconds "$remaining" "$floor" "$margin"); then
		mode=bounded
	else
		budget=0
	fi
	printf '%s %s %s %s %s %s %s\n' "$mode" "$budget" "$remaining" "$floor" "$margin" "$enumeration" "$is_before"
	return 0
}

# Return 0 when a plan line from _dispatch_round_budget_plan skips its stage.
_dispatch_round_plan_skips() {
	local plan="$1"
	[[ "${plan%% *}" == "skip" ]] && return 0
	return 1
}

# Log and count one budget-skipped round stage from its plan line.
_dispatch_log_round_budget_skip() {
	local context="$1" stage="$2" plan="$3" mode="" budget="" remaining="" floor="" margin="" enumeration="" is_before=0 bounded_detail=""
	read -r mode budget remaining floor margin enumeration is_before <<<"$plan"
	[[ "$is_before" != 1 ]] || bounded_detail=" bounded_census_min=$(_dispatch_bounded_enumeration_min_seconds)s"
	echo "[pulse-wrapper] ${context} skipped ${stage} candidate enumeration: cycle wall-clock budget below dispatch reserve (remaining=${remaining}s floor=${floor}s prestage_margin=${margin}s enumeration=${enumeration}s${bounded_detail}); refill trigger retained for a fresh-budget pass (GH#33560)" >>"$LOGFILE"
	_dispatch_stats_increment "pulse_dispatch_cycle_budget_skipped"
	return 0
}

# A skipped round returns a distinct status to its orchestrator, not a successful
# empty queue. That lets the existing event refill failure path restore its signal.
# Before enumeration, a round that only fits a bounded census is admitted
# (GH#37623); _dispatch_enumerate_ranked_round picks the census scope.
_dispatch_cycle_budget_admits_round() {
	local context="$1" stage="${2:-before}" plan=""
	plan=$(_dispatch_round_budget_plan "$stage")
	_dispatch_round_plan_skips "$plan" || return 0
	_dispatch_log_round_budget_skip "$context" "$stage" "$plan"
	return 1
}

# GH#37623: a full-census call that served a candidate snapshot captured before
# it started measured a cache read, not a scan. Recording it would decay the
# full-census estimate the cold-cache minimum protects (GH#33560). A durable
# first wave that re-enumerates an exhausted or short remainder keeps its
# original captured_at (attempt-ledger expiry), so the scan time is read from
# enumerated_at; that re-scan was real work, not a snapshot read (GH#38200).
# Args: $1=scan limit $2=normalization mode $3=started_ms
_dispatch_enumeration_served_snapshot() {
	local scan_limit="$1" normalization_mode="$2" started_ms="$3" snapshot_file="" captured=""
	[[ "${PULSE_DISPATCH_CANDIDATE_SNAPSHOT_ENABLED:-1}" != "0" ]] || return 1
	declare -F _dispatch_candidate_snapshot_path >/dev/null 2>&1 || return 1
	[[ "$started_ms" =~ ^[0-9]{1,16}$ ]] || return 1
	snapshot_file=$(_dispatch_candidate_snapshot_path "$scan_limit" "$normalization_mode" 2>/dev/null) || return 1
	[[ -f "$snapshot_file" && ! -L "$snapshot_file" ]] || return 1
	captured=$(jq -r '.enumerated_at // .captured_at // empty' "$snapshot_file" 2>/dev/null) || return 1
	[[ "$captured" =~ ^[0-9]{1,12}$ ]] || return 1
	((captured < started_ms / 1000)) && return 0
	return 1
}

# GH#37623: log measured enumeration wall time next to the estimate it feeds.
# Only a completed full census that scanned is a representative sample: failed
# passes and snapshot reads would distort the estimate, and a bounded census is
# truncated by design, so those are logged but not recorded.
# Args: $1=census mode (full|bounded) $2=outcome (ok|unavailable)
#       $3=started_ms $4=scan limit $5=normalization mode
_dispatch_finish_enumeration_timing() {
	local mode="$1" outcome="$2" started_ms="$3" scan_limit="$4" normalization_mode="$5"
	local ended_ms="" elapsed="unknown" before="" after="" sample="not_recorded"
	ended_ms=$(_dispatch_now_ms 2>/dev/null) || ended_ms=""
	if [[ "$started_ms" =~ ^[0-9]{1,16}$ && "$ended_ms" =~ ^[0-9]{1,16}$ ]] && ((ended_ms >= started_ms)); then
		elapsed="$(((ended_ms - started_ms + 999) / 1000))s"
	fi
	before=$(_dispatch_enumeration_expected_seconds)
	if [[ "$mode" == "full" && "$outcome" == "ok" ]]; then
		if _dispatch_enumeration_served_snapshot "$scan_limit" "$normalization_mode" "$started_ms"; then
			sample="snapshot_hit"
		else
			_dispatch_record_enumeration_seconds "$started_ms"
			sample="recorded"
		fi
	fi
	after=$(_dispatch_enumeration_expected_seconds)
	echo "[pulse-wrapper] Dispatch_max: candidate enumeration timing census=${mode} outcome=${outcome} elapsed=${elapsed} sample=${sample} estimate=${before}s->${after}s (GH#37623)" >>"$LOGFILE"
	return 0
}

# GH#37623: bounded census through the first-wave scope (GH#34331): stop at one
# fresh candidate per free slot or the budget, rotate the first-wave cursor, and
# keep the partial result out of the full-scan snapshot key.
# Args: $1=scan limit $2=normalization mode $3=budget seconds
_dispatch_bounded_ranked_candidates_json() {
	local scan_limit="$1" normalization_mode="$2"
	local _PULSE_FIRST_DISPATCH_WAVE=1 PULSE_FIRST_WAVE_ENUMERATION_BUDGET_S="$3"
	_dispatch_ranked_candidates_json "$scan_limit" "$normalization_mode" || return 1
	return 0
}

# Enumerate the launch-path backlog without broad diagnostic counters (GH#29255).
# Stdout: non-empty ranked JSON on success. Status: 1 unavailable, 2 empty,
# 3 budget-deferred. Keep timing/guard logic out of the dispatch orchestrator.
_dispatch_enumerate_ranked_round() {
	local scan_limit="$1" normalization_mode="$2" slots="$3" started_ms="" ranked_json="" count=0
	local plan="" census="" budget=0 enumerate_rc=0
	# GH#34331: dynamically scoped candidate target for a first-wave census
	# (read only when _PULSE_FIRST_DISPATCH_WAVE=1); never exported to workers.
	local _PULSE_FIRST_WAVE_CANDIDATE_TARGET="$slots"
	plan=$(_dispatch_round_budget_plan before)
	read -r census budget _ <<<"$plan"
	if _dispatch_round_plan_skips "$plan"; then
		_dispatch_log_round_budget_skip "Dispatch_max" before "$plan"
		return 3
	fi
	started_ms=$(_dispatch_now_ms) || started_ms=""
	if [[ "$census" == "bounded" ]]; then
		local _remaining="" _floor="" _margin="" _enumeration=""
		read -r _ _ _remaining _floor _margin _enumeration _ <<<"$plan"
		echo "[pulse-wrapper] Dispatch_max: full candidate census does not fit (remaining=${_remaining}s floor=${_floor}s prestage_margin=${_margin}s enumeration=${_enumeration}s); running bounded census budget=${budget}s target=${slots} (GH#37623)" >>"$LOGFILE"
		_dispatch_stats_increment "dispatch_bounded_census"
		ranked_json=$(_dispatch_bounded_ranked_candidates_json "$scan_limit" "$normalization_mode" "$budget") || enumerate_rc=1
	else
		census=full
		ranked_json=$(_dispatch_ranked_candidates_json "$scan_limit" "$normalization_mode") || enumerate_rc=1
	fi
	if [[ "$enumerate_rc" -ne 0 ]]; then
		_dispatch_finish_enumeration_timing "$census" unavailable "$started_ms" "$scan_limit" "$normalization_mode"
		echo "[pulse-wrapper] Dispatch_max deferred: candidate enumeration unavailable (available=${slots}); not an empty queue" >>"$LOGFILE"
		_dispatch_stats_increment "dispatch_candidate_enumeration_unavailable"
		return 1
	fi
	_dispatch_finish_enumeration_timing "$census" ok "$started_ms" "$scan_limit" "$normalization_mode"
	_dispatch_cycle_budget_admits_round "Dispatch_max" after || return 3
	count=$(printf '%s' "$ranked_json" | jq 'length' 2>/dev/null) || count=0
	[[ "$count" =~ ^[0-9]+$ ]] || count=0
	if [[ "$count" -eq 0 ]]; then
		echo "[pulse-wrapper] Dispatch_max skipped: no ranked candidates (available=${slots})" >>"$LOGFILE"
		return 2
	fi
	printf '%s\n' "$ranked_json"
	return 0
}

#######################################
# Stop dispatch loops when the GraphQL reserve is already below the circuit
# breaker threshold. The rate_limit endpoint is free, so this protects the
# high-fanout loop without spending additional GraphQL points.
#
# Returns:
#   0 — budget is sufficient, unavailable, or checker is not loaded
#   1 — cycle wall-clock budget is below the per-candidate floor plus the
#       pre-stage margin (logged here)
#   2 — GraphQL budget is below threshold; caller should stop the loop
#######################################
_dispatch_graphql_budget_allows_next() {
	# Both serial and parallel candidate loops call this before any candidate
	# API work. Refresh on forward progress for direct/refill callers too.
	_dispatch_refresh_owner_lease
	# Admission uses observed ceremony plus pre-stage slack; execution keeps
	# its independent 600s watchdog.
	local cycle_remaining="" floor_seconds="" margin=0
	if declare -F _pulse_cycle_remaining_seconds >/dev/null 2>&1 && cycle_remaining=$(_pulse_cycle_remaining_seconds "${AIDEVOPS_PULSE_CYCLE_FINALISE_RESERVE_S:-90}"); then
		# t19365: read the observed reserve only when a fixed clock applies.
		floor_seconds=$(_dispatch_ceremony_reserve_seconds)
		margin=$(_dispatch_prestage_margin_seconds)
		# Compare against a clock read taken after the reserve lookup.
		if cycle_remaining=$(_dispatch_fresh_cycle_remaining) &&
			[[ "$cycle_remaining" -lt $((floor_seconds + margin)) ]]; then
			echo "[pulse-wrapper] Dispatch_max stopping early: cycle wall-clock budget below candidate admission reserve (remaining=${cycle_remaining}s floor=${floor_seconds}s prestage_margin=${margin}s)" >>"$LOGFILE"
			return 1
		fi
	fi
	if ! declare -F is_graphql_budget_sufficient >/dev/null 2>&1; then
		return 0
	fi

	local _budget_rc=0
	is_graphql_budget_sufficient >/dev/null 2>&1 || _budget_rc=$?
	if [[ "$_budget_rc" -eq 1 ]]; then
		_dispatch_stats_increment "dispatch_graphql_circuit_blocked"
		_dispatch_stats_increment_candidate_failed "graphql_circuit_breaker"
		return 2
	fi
	return 0
}

#######################################
# t3003: bash 3.2-compatible millisecond timestamp.
# GNU date supports %N (nanoseconds); macOS BSD date does not. We strip the
# trailing 6 digits to convert ns→ms when GNU date is present, otherwise fall
# back to seconds×1000 (sufficient resolution for ≥1s timeouts).
#######################################
_dispatch_now_ms() {
	local ns
	ns=$(date +%s%N 2>/dev/null)
	if [[ "$ns" =~ ^[0-9]+$ ]] && ((${#ns} >= 13)); then
		# GNU date: epoch_seconds + 9-digit nanoseconds → strip 6 → ms
		echo "${ns%??????}"
	else
		# BSD date or unsupported %N — fall back to second resolution
		echo $(($(date +%s) * 1000))
	fi
	return 0
}

#######################################
# GH#33976: count logical in-flight opus OpenCode workers.
#
# One headless worker appears as a chain of processes whose argv all carry
# the inner `opencode run ... -m anthropic/claude-opus-<version>` command:
# the sandbox-exec-helper.sh wrapper (its argv embeds the child command), the
# opencode launcher and, for npm installs, the native .opencode binary. A
# per-process count therefore inflates inflight 2-3x. Count only chain
# roots: matching processes whose parent is not itself a match. This holds
# for any wrapper depth, setsid/env launches and install layout. Like
# list_active_worker_processes (GH#31934), only processes owned by the
# effective UID count, and zombie/stopped processes are excluded.
#
# Arguments:
#   $1 - effective numeric UID
# Input (stdin): `ps axwwo uid=,pid=,ppid=,stat=,command=` snapshot
# Output: logical worker count on stdout
# Returns: 0 always
#######################################
_dispatch_count_opus_worker_roots() {
	local effective_uid="$1"
	awk -v uid="$effective_uid" '
		$1 != uid || $4 ~ /^[ZT]/ { next }
		{
			cmd = ""
			for (i = 5; i <= NF; i++) cmd = cmd " " $i
			if (cmd !~ /[[:space:]\/]\.?opencode[0-9]*[[:space:]]+run([[:space:]]|$)/) next
			if (cmd !~ /[[:space:]]-m[[:space:]]+anthropic\/claude-opus/) next
			matched[$2] = 1
			parent[$2] = $3
		}
		END {
			n = 0
			for (pid in matched) if (!(parent[pid] in matched)) n++
			print n
		}
	'
	return 0
}

#######################################
# t3022: Per-model concurrency cap guard.
#
# Prevents 429 rate-limit cascades when multiple thinking-tier workers are
# launched simultaneously. A single Anthropic account sustains many
# concurrent sonnet workers but only ~3-4 concurrent opus before hitting
# 429s that make workers 20-min zombies (observed: 3 opus-4-6 workers
# killed at the same minute with rate_limit, ts=1777397345-1777397359).
#
# Counts logical in-flight opus workers with _dispatch_count_opus_worker_roots
# (one per worker process chain, not one per OS process — GH#33976). Returns
# 1 (deferred) when the candidate's model is opus and inflight >= cap.
# Sonnet/haiku and auto-routed candidates (empty model_override) always
# return 0.
#
# Deferred candidates are retried next pulse cycle — they are NOT NMR'd
# or fast-fail penalised. This is a temporary yield, not a block.
#
# Cap resolution order (highest to lowest):
#   1. AIDEVOPS_OPUS_CONCURRENCY_CAP env var
#   2. OPUS_CONCURRENCY_CAP in .agents/configs/dispatch-model-caps.conf
#   3. Built-in default (4)
#
# Arguments:
#   $1 - issue_number (for logging)
#   $2 - repo_slug (for logging)
#   $3 - resolved_model (e.g. "anthropic/claude-opus-4-6" or "" for auto)
# Returns:
#   0 - proceed with dispatch (not opus, or inflight < cap)
#   1 - deferred (opus inflight >= cap); caller should `return 1`
#######################################
_dispatch_check_model_concurrency_cap() {
	local issue_number="$1"
	local repo_slug="$2"
	local resolved_model="$3"

	# Empty model = ordered auto-selection (no explicit model:* label) — skip cap check.
	[[ -z "$resolved_model" ]] && return 0

	# Only cap thinking-tier work; standard and simple are unaffected.
	case "$resolved_model" in
	*claude-opus*) ;;  # fall through to cap enforcement below
	*) return 0 ;;
	esac

	# Load per-model caps from config with inline defaults.
	# Defaults match the documented values in dispatch-model-caps.conf.
	local OPUS_CONCURRENCY_CAP=4
	local _caps_conf="${SCRIPT_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}/../configs/dispatch-model-caps.conf"
	if [[ -f "$_caps_conf" ]]; then
		# shellcheck disable=SC1090
		source "$_caps_conf" 2>/dev/null || true
	fi
	# Env var takes highest precedence (overrides both default and conf file).
	local opus_cap="${AIDEVOPS_OPUS_CONCURRENCY_CAP:-${OPUS_CONCURRENCY_CAP}}"

	# Count logical in-flight opus workers (GH#33976). One probe counts every
	# opus version, including opus workers chosen by auto-routing (only
	# explicitly pinned candidates are deferred). A failed probe counts 0,
	# preserving the fail-open behaviour of the original pgrep probe.
	local _effective_uid="" opus_inflight=0
	_effective_uid=$(id -u 2>/dev/null) || _effective_uid=""
	if [[ "$_effective_uid" =~ ^[0-9]+$ ]]; then
		opus_inflight=$(ps axwwo uid=,pid=,ppid=,stat=,command= 2>/dev/null |
			_dispatch_count_opus_worker_roots "$_effective_uid") || opus_inflight=0
	fi
	[[ "$opus_inflight" =~ ^[0-9]+$ ]] || opus_inflight=0

	pulse_dispatch_debug_log "#${issue_number}: opus_concurrency_cap check inflight=${opus_inflight} cap=${opus_cap} model=${resolved_model}"

	if ((opus_inflight >= opus_cap)); then
		echo "[pulse-wrapper] Dispatch_max: #${issue_number} (${repo_slug}) deferred — opus_concurrency_cap: inflight=${opus_inflight} cap=${opus_cap} model=${resolved_model} (retry next cycle)" >>"$LOGFILE"
		_dispatch_stats_increment "dispatch_candidate_deferred_model_cap"
		return 1
	fi
	return 0
}

#######################################
# GH#33743: runner-local cooldown for deterministic runner_capability_unmet
# deferrals (missing secret, failing probe, invalid requirement map). Without
# it, a runner that can never satisfy a requirement re-probes every pass and
# the candidate can consume the whole first-wave fill. The record is keyed on
# repo/issue plus a fingerprint of the requirement inputs: dispatch-class
# labels, the issue updatedAt (any body edit, including requires-secrets:,
# changes it) and the runner's .aidevops.json requirement map. A changed
# fingerprint or the bounded TTL re-arms the probe. Skips are advisory only:
# the fresh final capability gate before the claim is unchanged (GH#33399).
#######################################
_DISPATCH_CAPABILITY_COOLDOWN_TTL_SECONDS="${AIDEVOPS_DISPATCH_CAPABILITY_COOLDOWN_SECONDS:-21600}"
[[ "$_DISPATCH_CAPABILITY_COOLDOWN_TTL_SECONDS" =~ ^[0-9]+$ ]] || _DISPATCH_CAPABILITY_COOLDOWN_TTL_SECONDS=21600
((_DISPATCH_CAPABILITY_COOLDOWN_TTL_SECONDS <= 86400)) || _DISPATCH_CAPABILITY_COOLDOWN_TTL_SECONDS=86400
# jq: number, updatedAt and sorted dispatch-class labels (last: may be empty).
_DISPATCH_CAPABILITY_FIELDS_JQ='[(.number // "" | tostring), (.updatedAt // ""), ([.labels[]? | (.name? // .) | select(type == "string" and startswith("dispatch-class:"))] | sort | join(","))] | @tsv'

# GH#34526: reuse the ownership negative cache, not a parallel checkpoint store.
_DISPATCH_CHECKPOINT_COOLDOWN_SECONDS="${AIDEVOPS_DISPATCH_CHECKPOINT_COOLDOWN_SECONDS:-1800}"
[[ "$_DISPATCH_CHECKPOINT_COOLDOWN_SECONDS" =~ ^[0-9]+$ ]] || _DISPATCH_CHECKPOINT_COOLDOWN_SECONDS=1800
((_DISPATCH_CHECKPOINT_COOLDOWN_SECONDS <= 3600)) || _DISPATCH_CHECKPOINT_COOLDOWN_SECONDS=3600

_dispatch_checkpoint_cooldown_eligible() {
	local lines="$1"
	[[ "$lines" == *"WORKER_DRAFT_CHECKPOINT:"* &&
		("$lines" == *"BLOCKED_CHECKPOINT_ATTENTION_EXISTS"* || "$lines" == *"STALLED_CHECKPOINT_CONTINUATION_SKIPPED"*) &&
		"$lines" != *"launch failed rc="* &&
		"$lines" != *"checkpoint_routed"* && "$lines" != *"CONTINUATION_ROUTED"* ]] || return 1
	return 0
}

_dispatch_checkpoint_fingerprint() {
	local candidate="$1" labels=""
	labels=$(jq -cer '[.labels[]? | .name? // .] | sort' <<<"$candidate" 2>/dev/null) || return 1
	_dispatch_capability_fingerprint "" "$labels" ""
	return $?
}

# This enumeration pass performs only local PR snapshot reads, no network or
# attention/continuation reads. Only the
# specifically confirmed benign checkpoint reason can bypass ownership checks.
_dispatch_filter_checkpoint_cooled_candidates() {
	local repo="$1" candidates="$2" candidate="" issue="" skipped="" filtered=""
	local dir="$HOME/.aidevops/logs/dispatch-negative-cache"
	if [[ "$_DISPATCH_CHECKPOINT_COOLDOWN_SECONDS" -eq 0 || ! -d "$dir" ||
		! "$repo" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] ||
		! compgen -G "${dir}/${repo%%/*}--${repo##*/}--*" >/dev/null 2>&1; then
		printf '%s\n' "$candidates"
		return 0
	fi
	while IFS= read -r candidate; do
		_dispatch_negative_cache_reason "$candidate" worker_draft_checkpoint_cooldown snapshot_only >/dev/null || continue
		issue=$(jq -r '.number' <<<"$candidate") || continue
		skipped="${skipped:+${skipped},}${issue}"
	done < <(jq -c --arg repo "$repo" '.[] | . + {repo_slug: $repo}' <<<"$candidates" 2>/dev/null)
	if [[ -z "$skipped" ]] || ! filtered=$(jq -c --arg skipped "$skipped" \
		'($skipped | split(",") | map(tonumber)) as $cooled | map(select((.number as $n | $cooled | index($n)) == null))' <<<"$candidates" 2>/dev/null); then
		printf '%s\n' "$candidates"
		return 0
	fi
	echo "[pulse-wrapper] Dispatch enumeration: ${repo} draft checkpoint cooldown skipped #${skipped//,/ #} (issue and labels unchanged; ttl=${_DISPATCH_CHECKPOINT_COOLDOWN_SECONDS}s)" >>"$LOGFILE"
	_dispatch_stats_increment "dispatch_candidate_checkpoint_cooldown_filtered"
	printf '%s\n' "$filtered"
	return 0
}

_dispatch_capability_cooldown_dir() {
	printf '%s/.aidevops/logs/dispatch-capability-cooldown\n' "$HOME"
	return 0
}

_dispatch_capability_cooldown_path() {
	local issue="$1" repo="$2"
	[[ "$issue" =~ ^[0-9]+$ && "$repo" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || return 1
	printf '%s/%s--%s--%s\n' "$(_dispatch_capability_cooldown_dir)" "${repo%%/*}" "${repo##*/}" "$issue"
	return 0
}

# GH#39723: `aidevops update` re-registers every repo, stamping `updated` and
# `version` on each registry entry. Those stamps are bookkeeping, not runner
# capability, so they must not wake capability holds: hashing the raw file
# re-probed every held issue with a fresh worker after each framework update.
# Any other registry change stays a wake signal (GH#35788).
_DISPATCH_CAPABILITY_REGISTRY_JQ='if (.initialized_repos | type) == "array" then .initialized_repos |= map(if type == "object" then del(.updated, .version) else . end) else . end'

# Prints "<crc> <size>" for the registry without update stamps; falls back to
# the raw-file checksum when the registry cannot be projected.
_dispatch_capability_registry_checksum() {
	local registry="$1" projected=""
	if projected=$(jq -cS "$_DISPATCH_CAPABILITY_REGISTRY_JQ" "$registry" 2>/dev/null) && [[ -n "$projected" ]]; then
		printf '%s\n' "$projected" | cksum
		return 0
	fi
	cksum <"$registry" 2>/dev/null
	return $?
}

# Checksum of the runner-local requirement map; "none" when absent.
_dispatch_capability_config_fingerprint() {
	local repo_path="$1" config="" crc="" size=""
	local registry="${AIDEVOPS_REPOS_FILE:-${REPOS_JSON:-${HOME}/.config/aidevops/repos.json}}"
	local policy_crc="" policy_size="" readiness=""
	# GH#35788: policy approval and installed tools are wake signals, not a
	# reason to wait out the old runner-local TTL. Only hashes/states leave here.
	if [[ -f "$registry" && ! -L "$registry" ]]; then
		read -r policy_crc policy_size < <(_dispatch_capability_registry_checksum "$registry") || policy_crc=""
	fi
	if [[ -n "$repo_path" && -d "$repo_path" ]]; then
		readiness=$(bash "${BASH_SOURCE[0]%/*}/worktree-js-readiness-helper.sh" probe "$repo_path" --json 2>/dev/null |
			jq -r '.state // "unknown"') || readiness="unknown"
	fi
	printf '%s-%s-%s:' "$policy_crc" "$policy_size" "$readiness"
	config="${repo_path%/}/.aidevops.json"
	if [[ -n "$repo_path" && -f "$config" && ! -L "$config" ]]; then
		read -r crc size < <(cksum <"$config" 2>/dev/null) || crc=""
	fi
	if [[ "$crc" =~ ^[0-9]+$ && "$size" =~ ^[0-9]+$ ]]; then
		printf '%s-%s\n' "$crc" "$size"
	else
		printf 'none\n'
	fi
	return 0
}

_dispatch_capability_fingerprint() {
	local updated="$1" classes="$2" config_fp="$3" crc="" size=""
	read -r crc size < <(printf '%s\t%s\t%s' "$updated" "$classes" "$config_fp" | cksum) || return 1
	[[ "$crc" =~ ^[0-9]+$ ]] || return 1
	printf '%s-%s\n' "$crc" "$size"
	return 0
}

# Returns 0 while an unexpired record matches the fingerprint. Stale or
# mismatched records are removed so the next probe starts clean.
_dispatch_capability_cooldown_active() {
	local issue="$1" repo="$2" fingerprint="$3"
	local file="" stamp="" cached="" signal="" now=""
	local owner='' self="${4:-}"
	[[ "$_DISPATCH_CAPABILITY_COOLDOWN_TTL_SECONDS" -gt 0 ]] || return 1
	file=$(_dispatch_capability_cooldown_path "$issue" "$repo") || return 1
	[[ -f "$file" && ! -L "$file" ]] || return 1
	IFS=$'\t' read -r stamp cached signal owner <"$file" || return 1
	now=$(date +%s)
	# GH#37752: a record imported from this runner's own release observation
	# is bound to the brief revision, not a clock; the TTL only bounds
	# log-derived records.
	if [[ ! "$stamp" =~ ^[0-9]+$ || "$cached" != "$fingerprint" ]] ||
		((now < stamp)) ||
		{ [[ "$signal" != worker_observation ]] &&
			((now - stamp >= _DISPATCH_CAPABILITY_COOLDOWN_TTL_SECONDS)); }; then
		rm -f "$file" 2>/dev/null || true
		return 1
	fi
	# Worker evidence is login-bound even if two identities share this HOME.
	if [[ -n "$owner" ]]; then
		[[ -n "$self" ]] || self=$(gh api user --jq '.login' 2>/dev/null) || return 1
		[[ "$self" == "$owner" ]] || return 1
	fi
	return 0
}

# Record an eligible deferral from this attempt's structured log line.
# Arguments: candidate JSON (ranked: number, repo_slug, repo_path, updatedAt,
#            labels), this attempt's candidate-scoped log lines
_dispatch_capability_cooldown_record() {
	local candidate="$1" recent_lines="$2"
	local stamp="${3:-$(date +%s)}"
	local owner="${4:-}"
	local fields="" issue="" repo="" repo_path="" signal="" file="" tmp=""
	local updated='' classes='' fingerprint='' config_fp=''
	[[ "$_DISPATCH_CAPABILITY_COOLDOWN_TTL_SECONDS" -gt 0 && -n "$candidate" ]] || return 0
	[[ "$recent_lines" =~ DISPATCH_BLOCK_REASON\ reason=runner_capability_unmet\ signal=([a-z_]+)\ cooldown=eligible ]] || return 0
	signal="${BASH_REMATCH[1]}"
	fields=$(jq -r "$_DISPATCH_CAPABILITY_FIELDS_JQ" <<<"$candidate" 2>/dev/null) || return 0
	IFS=$'\t' read -r issue updated classes <<<"$fields"
	[[ "$updated" =~ ^[0-9TZ:.-]+$ ]] || return 0
	repo=$(jq -r '.repo_slug // ""' <<<"$candidate" 2>/dev/null) || return 0
	repo_path=$(jq -r '.repo_path // ""' <<<"$candidate" 2>/dev/null) || return 0
	file=$(_dispatch_capability_cooldown_path "$issue" "$repo") || return 0
	config_fp=$(_dispatch_capability_config_fingerprint "$repo_path") || return 0
	fingerprint=$(_dispatch_capability_fingerprint "$updated" "$classes" "$config_fp") || return 0
	mkdir -p "${file%/*}" 2>/dev/null || return 0
	tmp=$(mktemp "${file}.XXXXXX") || return 0
	chmod 600 "$tmp" 2>/dev/null || { rm -f "$tmp"; return 0; }
	if printf '%s\t%s\t%s\t%s\n' "$stamp" "$fingerprint" "$signal" "$owner" >"$tmp" && mv -f "$tmp" "$file"; then
		# GH#37752: a fresh local verdict anchors the capability it was made under.
		# Preserve any capability-change cutoff until a newer observation replaces
		# it. If the inputs changed since the anchor (the observation import was
		# skipped, e.g. a failed fetch), advance the cutoff exactly as
		# _dispatch_capability_anchor_unchanged does, so pre-change observations
		# never hold under the new capability once this record's TTL expires.
		if [[ "$signal" != worker_observation ]]; then
			local prev_fp="" prev_cut=0
			if [[ -f "${file}.capability" && ! -L "${file}.capability" ]]; then
				IFS=$'\t' read -r prev_fp prev_cut <"${file}.capability" || true
			fi
			[[ "$prev_cut" =~ ^[0-9]+$ ]] || prev_cut=0
			[[ -z "$prev_fp" || "$prev_fp" == "$config_fp" ]] || prev_cut=$(date +%s)
			printf '%s\t%s\n' "$config_fp" "$prev_cut" >"${file}.capability" 2>/dev/null || true
		fi
		echo "[pulse-wrapper] Dispatch_max: #${issue} (${repo}) runner_capability_unmet cooldown recorded signal=${signal} ttl=${_DISPATCH_CAPABILITY_COOLDOWN_TTL_SECONDS}s" >>"$LOGFILE"
		_dispatch_stats_increment "dispatch_candidate_capability_cooldown_recorded"
	else
		rm -f "$tmp"
	fi
	return 0
}

# GH#37752: sidecar holding the runner-local capability fingerprint seen when
# an observation was first honoured. Returns 0 to honour the observation;
# returns 1 (and clears the anchor) when the runner's capability inputs
# changed since, so the probe re-runs. A fresh worker verdict re-anchors.
_dispatch_capability_anchor_unchanged() {
	local issue="$1" repo="$2" repo_path="$3" stamp="$4"
	local file="" anchor="" current="" saved="" changed_at=""
	file=$(_dispatch_capability_cooldown_path "$issue" "$repo") || return 0
	anchor="${file}.capability"
	current=$(_dispatch_capability_config_fingerprint "$repo_path") || return 0
	mkdir -p "${file%/*}" 2>/dev/null || return 0
	if [[ -f "$anchor" && ! -L "$anchor" ]]; then
		IFS=$'\t' read -r saved changed_at <"$anchor" || saved=""
		if [[ "$saved" != "$current" ]]; then
			# Capability inputs changed: re-probe, and ignore every observation
			# made before this change (only a newer release re-arms the hold).
			printf '%s\t%s\n' "$current" "$(date +%s)" >"$anchor" 2>/dev/null || true
			return 1
		fi
		[[ "$changed_at" =~ ^[0-9]+$ ]] || changed_at=0
		((stamp > changed_at)) || return 1
		return 0
	fi
	# No anchor: capability at release is unknown. Honour only a recent
	# observation (bounded fallback); an older one re-probes once.
	if (($(date +%s) - stamp > 3600)); then
		printf '%s\t%s\n' "$current" "$(date +%s)" >"$anchor" 2>/dev/null || true
		return 1
	fi
	printf '%s\t0\n' "$current" >"$anchor" 2>/dev/null || true
	return 0
}

# Import worker-discovered gaps at the live candidate gate. Subsequent passes
# use the existing pre-ranking cache filter, without repeating worker launches.
# Optional $4 is the round's resolved login (GH#36616): reuse it so a dispatch
# round spends one `gh api user` call, not one more per candidate.
_dispatch_capability_cooldown_from_observation() {
	local candidate="$1" issue="$2" repo="$3"
	local self="${4:-}" issue_json='' comments='' stamp='' now=''
	declare -F terminal_blocker_runner_capability_observation_epoch >/dev/null || return 0
	[[ -n "$self" ]] || self=$(gh api user --jq '.login' 2>/dev/null) || return 0
	[[ -n "$self" ]] || return 0
	issue_json=$(gh api "repos/${repo}/issues/${issue}" 2>/dev/null) || return 0
	# Keep this login's own evidence and permission-validated later peer claims
	# even when App-routed reads report CONTRIBUTOR/NONE (GH#37784).
	comments=$(terminal_blocker_fetch_capability_comments "$issue" "$repo" "$self") || return 0
	stamp=$(TERMINAL_BLOCKER_SELF_LOGIN="$self" terminal_blocker_runner_capability_observation_epoch \
		"$comments" "$issue_json" "$repo" "$issue") || return 0
	[[ "$stamp" =~ ^[0-9]+$ ]] || return 0
	now=$(date +%s)
	((now >= stamp)) || return 0
	# GH#37752: the observation holds until the brief revision changes or a
	# trusted retry follows (both checked by the epoch helper), or this
	# runner's capability inputs change. The anchor remembers those inputs.
	_dispatch_capability_anchor_unchanged "$issue" "$repo" "$(jq -r '.repo_path // ""' <<<"$candidate" 2>/dev/null)" "$stamp" || return 0
	_dispatch_capability_cooldown_record "$candidate" \
		'DISPATCH_BLOCK_REASON reason=runner_capability_unmet signal=worker_observation cooldown=eligible' "$stamp" "$self"
	return 0
}

# Dispatch-time check for candidates taken from a short-lived ranked snapshot
# captured before the record was written. Returns 0 to skip.
# Optional $5 is the round's resolved GitHub login, forwarded to avoid
# re-resolving it per candidate (GH#36616).
_dispatch_skip_for_capability_cooldown() {
	local candidate="$1" issue="$2" repo="$3" repo_path="$4" self_login="${5:-}"
	local fields="" number=""
	local updated='' classes='' fingerprint=''
	[[ "$_DISPATCH_CAPABILITY_COOLDOWN_TTL_SECONDS" -gt 0 ]] || return 1
	_dispatch_capability_cooldown_path "$issue" "$repo" >/dev/null || return 1
	fields=$(jq -r "$_DISPATCH_CAPABILITY_FIELDS_JQ" <<<"$candidate" 2>/dev/null) || return 1
	IFS=$'\t' read -r number updated classes <<<"$fields"
	[[ "$number" == "$issue" && "$updated" =~ ^[0-9TZ:.-]+$ ]] || return 1
	fingerprint=$(_dispatch_capability_fingerprint "$updated" "$classes" \
		"$(_dispatch_capability_config_fingerprint "$repo_path")") || return 1
	if ! _dispatch_capability_cooldown_active "$issue" "$repo" "$fingerprint" "$self_login"; then
		_dispatch_capability_cooldown_from_observation "$candidate" "$issue" "$repo" "$self_login"
		_dispatch_capability_cooldown_active "$issue" "$repo" "$fingerprint" "$self_login" || return 1
	fi
	_DISPATCH_CANDIDATE_ELIGIBILITY="$_DISPATCH_ELIGIBILITY_INELIGIBLE"
	echo "[pulse-wrapper] Dispatch_max: skipping #${issue} (${repo}) — runner_capability_unmet cooldown active (requirements unchanged)" >>"$LOGFILE"
	_dispatch_stats_increment "dispatch_candidate_skipped_capability_cooldown"
	return 0
}

#######################################
# GH#35038: consolidated issues that the dispatch management-label gate
# (_has_consolidated_label in pulse-dispatch-commit-gates.sh) always rejects
# cost a full 12-21s dispatch_with_dedup attempt every cycle. The pre-ranking
# filter applies that same shared predicate; dispatch_with_dedup keeps the
# gate as defense-in-depth. Candidate JSON carries .body only when the issue
# snapshot fetched it, so a consolidated candidate that has the auto-dispatch
# handoff but no body gets one bounded REST body read. Every read or parse
# failure keeps the candidate (fail-open to the dispatch-time gate).
#######################################
_DISPATCH_CONSOLIDATED_BODY_READ_MAX="${AIDEVOPS_DISPATCH_CONSOLIDATED_BODY_READ_MAX:-5}"
[[ "$_DISPATCH_CONSOLIDATED_BODY_READ_MAX" =~ ^[0-9]+$ ]] || _DISPATCH_CONSOLIDATED_BODY_READ_MAX=5
_DISPATCH_CONSOLIDATED_ATTENTION_MAX="${AIDEVOPS_DISPATCH_CONSOLIDATED_ATTENTION_MAX:-3}"
[[ "$_DISPATCH_CONSOLIDATED_ATTENTION_MAX" =~ ^[0-9]+$ ]] || _DISPATCH_CONSOLIDATED_ATTENTION_MAX=3
_DISPATCH_CONSOLIDATED_ATTENTION_TTL_SECONDS="${AIDEVOPS_DISPATCH_CONSOLIDATED_ATTENTION_TTL_SECONDS:-21600}"
[[ "$_DISPATCH_CONSOLIDATED_ATTENTION_TTL_SECONDS" =~ ^[0-9]+$ ]] || _DISPATCH_CONSOLIDATED_ATTENTION_TTL_SECONDS=21600
_DISPATCH_CONSOLIDATED_ATTENTION_MARKER="aidevops:consolidated-checkpoint-attention"
# jq: true when the candidate's labels contain $label (object or string names).
# shellcheck disable=SC2016  # $label is jq program syntax, not a shell expansion
_DISPATCH_HAS_LABEL_JQ='((.labels // []) | map(.name? // .) | index($label)) != null'

# Runner-local stamp path for the consolidated checkpoint attention lookup.
_dispatch_consolidated_attention_stamp_path() {
	local repo="$1" issue="$2"
	[[ "$repo" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ && "$issue" =~ ^[1-9][0-9]*$ ]] || return 1
	printf '%s/.aidevops/logs/dispatch-consolidated-attention/%s--%s--%s\n' \
		"$HOME" "${repo%%/*}" "${repo##*/}" "$issue"
	return 0
}

# Returns 0 while this issue's attention lookup ran within the TTL (skip it).
_dispatch_consolidated_attention_fresh() {
	local repo="$1" issue="$2"
	local stamp_file='' stamp='' now=''
	[[ "$_DISPATCH_CONSOLIDATED_ATTENTION_TTL_SECONDS" -gt 0 ]] || return 0
	stamp_file=$(_dispatch_consolidated_attention_stamp_path "$repo" "$issue") || return 0
	[[ -f "$stamp_file" && ! -L "$stamp_file" ]] || return 1
	read -r stamp <"$stamp_file" || return 1
	now=$(date +%s)
	[[ "$stamp" =~ ^[0-9]+$ ]] && ((now >= stamp && now - stamp < _DISPATCH_CONSOLIDATED_ATTENTION_TTL_SECONDS)) && return 0
	return 1
}

#######################################
# Surface one stranded draft checkpoint on a consolidated issue that lost its
# auto-dispatch handoff (GH#35038). Posts at most one trusted attention comment
# per draft PR head; it never changes labels (auto-dispatch is not re-added),
# assignees or PR state, and never dispatches. A runner-local TTL stamp bounds
# the PR/comment lookups to one per issue per TTL (the caller checks it with
# _dispatch_consolidated_attention_fresh). Best-effort: all output goes to
# LOGFILE so the caller's candidate JSON stdout stays clean.
# Arguments: repo slug, issue number
#######################################
_dispatch_consolidated_checkpoint_attention() {
	local repo="$1" issue="$2"
	local stamp_file='' prs='' draft='' pr='' head='' key=''
	local comments='' body='' ref_pattern='' seen_rc=0
	stamp_file=$(_dispatch_consolidated_attention_stamp_path "$repo" "$issue") || return 0
	prs=$(gh pr list --repo "$repo" --state open --search "#${issue} draft:true" \
		--json number,title,body,isDraft,headRefOid --limit 20 2>/dev/null) || return 0
	# Same explicit-reference rule as the dispatch draft-checkpoint lookup:
	# bare prose mentions are context, not checkpoint ownership.
	ref_pattern="([^[:alnum:]_]|^)((close[sd]?|fix(e[sd])?|resolve[sd]?|for|refs?):?[[:space:]]+([a-zA-Z0-9._-]+/[a-zA-Z0-9._-]+)?#${issue}|GH#${issue})([^[:alnum:]_]|$)"
	draft=$(jq -r --arg pattern "$ref_pattern" '
		[.[]? | select(.isDraft == true and ((.headRefOid // "") | test("^[0-9a-fA-F]{40,64}$")) and
			(((.title // "") | test($pattern; "i")) or ((.body // "") | test($pattern; "i"))))]
		| .[0] // empty | "\(.number) \(.headRefOid)"' <<<"$prs" 2>/dev/null) || return 0
	if [[ -n "$draft" ]]; then
		read -r pr head <<<"$draft"
		[[ "$pr" =~ ^[1-9][0-9]*$ && "$head" =~ ^[0-9a-fA-F]{40,64}$ ]] || return 0
		key="${_DISPATCH_CONSOLIDATED_ATTENTION_MARKER} pr=${pr} head=${head}"
		comments=$(gh api --paginate "repos/${repo}/issues/${issue}/comments?per_page=100" 2>/dev/null) || return 0
		# GH#38021: App installation reads report a private organization member
		# as CONTRIBUTOR, so resolve the author's write permission when possible.
		if declare -F _gh_keyed_comment_has_write_author >/dev/null 2>&1; then
			_gh_keyed_comment_has_write_author "$repo" "$comments" "$key" || seen_rc=$?
		else
			jq -se --arg key "$key" 'flatten | any(.[];
				((.author_association // "") as $a | $a == "OWNER" or $a == "MEMBER" or $a == "COLLABORATOR") and
				((.body // "") | contains($key)))' <<<"$comments" >/dev/null 2>&1 || seen_rc=1
		fi
		if [[ "$seen_rc" -eq 0 ]]; then
			echo "[pulse-wrapper] Dispatch enumeration: CONSOLIDATED_CHECKPOINT_ATTENTION_EXISTS #${issue} (${repo}) draft PR #${pr} head=${head}" >>"$LOGFILE"
		elif [[ "$seen_rc" -ne 1 ]]; then
			echo "[pulse-wrapper] Dispatch enumeration: CONSOLIDATED_CHECKPOINT_ATTENTION_UNVERIFIED #${issue} (${repo}) draft PR #${pr} head=${head} — author write access unconfirmed; not posting this TTL" >>"$LOGFILE"
		else
			body="<!-- ops:start — workers: skip this comment, it is audit trail not implementation context -->
<!-- ${key} -->
CONSOLIDATED_CHECKPOINT_ATTENTION pr=${pr} head=${head}

This \`consolidated\` issue has no \`auto-dispatch\` label while draft PR #${pr} remains open at head \`${head}\`. The dispatch management-label gate rejects consolidated issues without the explicit \`auto-dispatch\` handoff, so Pulse skips this issue during candidate enumeration and nothing resumes or retires the checkpoint automatically. This record changes no labels and grants no continuation or approval.

Next action for the brief owner (write access required), one of:

1. If this is the canonical consolidated spec (its body keeps the \`_Supersedes #N — this issue is the consolidated spec._\` line) and work should continue, re-add \`auto-dispatch\`; ordinary draft-checkpoint handling then resumes.
2. Recover or finish the exact draft head through the guarded continuation workflow in \`reference/checkpoint-revision-recovery.md\`.
3. If the work landed elsewhere or is no longer planned, close draft PR #${pr} and this issue with a pointer to the verified outcome.

Posted once per draft PR head.
<!-- ops:end -->"
			gh api "repos/${repo}/issues/${issue}/comments" --method POST --raw-field body="$body" >/dev/null 2>&1 || {
				echo "[pulse-wrapper] Dispatch enumeration: consolidated checkpoint attention post failed for #${issue} (${repo}) draft PR #${pr}; retrying next cycle" >>"$LOGFILE"
				return 0
			}
			echo "[pulse-wrapper] Dispatch enumeration: CONSOLIDATED_CHECKPOINT_ATTENTION_POSTED #${issue} (${repo}) draft PR #${pr} head=${head}" >>"$LOGFILE"
			_dispatch_stats_increment "dispatch_consolidated_checkpoint_attention_posted"
		fi
	fi
	mkdir -p "${stamp_file%/*}" 2>/dev/null || return 0
	date +%s >"$stamp_file" 2>/dev/null || true
	return 0
}

#######################################
# Enumeration filter: drop consolidated candidates that dispatch_with_dedup
# would always reject, logging one summary line per repository (GH#35038).
# Stranded draft checkpoints on excluded issues without auto-dispatch are
# surfaced through _dispatch_consolidated_checkpoint_attention.
#
# Arguments: repo slug, candidates JSON array
# Stdout: filtered JSON array (input unchanged when nothing is consolidated)
#######################################
_dispatch_filter_consolidated_candidates() {
	local repo_slug="$1" candidates_json="$2"
	local auto_label="${_PULSE_DISPATCH_AUTO_LABEL:-auto-dispatch}"
	local candidate='' meta='' issue='' body='' skipped='' filtered=''
	local body_reads=0 attention_checks=0
	local -a stranded=()
	if ! declare -F _has_consolidated_label >/dev/null 2>&1 ||
		! jq -e --arg label consolidated "any(.[]?; ${_DISPATCH_HAS_LABEL_JQ})" <<<"$candidates_json" >/dev/null 2>&1; then
		printf '%s\n' "$candidates_json"
		return 0
	fi
	while IFS= read -r candidate; do
		issue=$(jq -r '.number // ""' <<<"$candidate" 2>/dev/null) || continue
		[[ "$issue" =~ ^[1-9][0-9]*$ ]] || continue
		meta="$candidate"
		if jq -e --arg label "$auto_label" "(has(\"body\") | not) and (${_DISPATCH_HAS_LABEL_JQ})" <<<"$candidate" >/dev/null 2>&1; then
			# Only a canonical body marker can make this one dispatchable.
			[[ "$repo_slug" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || continue
			((body_reads < _DISPATCH_CONSOLIDATED_BODY_READ_MAX)) || continue
			body_reads=$((body_reads + 1))
			body=$(gh api "repos/${repo_slug}/issues/${issue}" --jq '.body // ""' 2>/dev/null) || continue
			meta=$(jq -c --arg body "$body" '. + {body: $body}' <<<"$candidate" 2>/dev/null) || continue
		fi
		_has_consolidated_label "$meta" || continue
		skipped="${skipped:+${skipped},}${issue}"
		if ! jq -e --arg label "$auto_label" "$_DISPATCH_HAS_LABEL_JQ" <<<"$candidate" >/dev/null 2>&1; then
			stranded+=("$issue")
			# Stranded without auto-dispatch: age it so the AI brief owner sees it even with no draft PR.
			bash "${_PULSE_DISPATCH_LIB_DIR:-${SCRIPT_DIR:-.}}/dispatch-exclusion-age-helper.sh" note "$repo_slug" "$issue" consolidated_stranded >/dev/null 2>&1 || true
		else
			# t19178: age auto-dispatch exclusions so persistent ones reach the AI brief owner.
			bash "${_PULSE_DISPATCH_LIB_DIR:-${SCRIPT_DIR:-.}}/dispatch-exclusion-age-helper.sh" note "$repo_slug" "$issue" consolidated >/dev/null 2>&1 || true
		fi
	done < <(jq -c --arg label consolidated ".[]? | select(${_DISPATCH_HAS_LABEL_JQ})" <<<"$candidates_json" 2>/dev/null)
	if [[ -z "$skipped" ]]; then
		printf '%s\n' "$candidates_json"
		return 0
	fi
	if ! filtered=$(jq -c --arg skipped "$skipped" \
		'($skipped | split(",") | map(tonumber)) as $excluded | map(select((.number as $n | $excluded | index($n)) == null) | del(.body))' \
		<<<"$candidates_json" 2>/dev/null); then
		printf '%s\n' "$candidates_json"
		return 0
	fi
	echo "[pulse-wrapper] Dispatch enumeration: ${repo_slug} consolidated management-label gate skipped #${skipped//,/ #} (blocked:consolidated would always reject; GH#35038)" >>"$LOGFILE"
	# GH#37600: count each excluded candidate, not each repository pass, so the
	# counter is comparable with the dispatch-time blocked:consolidated count.
	local -a skipped_issues=()
	IFS=',' read -r -a skipped_issues <<<"$skipped"
	for issue in ${skipped_issues[@]+"${skipped_issues[@]}"}; do
		_dispatch_stats_increment "dispatch_candidate_consolidated_filtered"
	done
	# Stranded checkpoints: excluded issues that lost the auto-dispatch handoff.
	for issue in ${stranded[@]+"${stranded[@]}"}; do
		_dispatch_consolidated_attention_fresh "$repo_slug" "$issue" && continue
		((attention_checks < _DISPATCH_CONSOLIDATED_ATTENTION_MAX)) || break
		attention_checks=$((attention_checks + 1))
		_dispatch_consolidated_checkpoint_attention "$repo_slug" "$issue"
	done
	printf '%s\n' "$filtered"
	return 0
}

#######################################
# GH#41025: runner-local snapshot of the candidates the pre-ranking filters
# held back, so pulse-check counts only work this dispatcher would attempt.
# pulse-check-queue-scan.py reads it read-only and ignores stale snapshots.
#######################################
_dispatch_candidate_holds_dir() {
	printf '%s/.aidevops/logs/dispatch-candidate-holds\n' "$HOME"
	return 0
}

_dispatch_candidate_holds_file() {
	local repo="$1"
	[[ "$repo" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || return 1
	printf '%s/%s--%s.json\n' "$(_dispatch_candidate_holds_dir)" "${repo%%/*}" "${repo##*/}"
	return 0
}

# Prints the candidate issue numbers as a compact JSON array ([] on error).
_dispatch_candidate_numbers() {
	local candidates_json="$1" numbers=""
	numbers=$(jq -c '[.[]? | .number? | numbers]' <<<"${candidates_json:-[]}" 2>/dev/null) || numbers='[]'
	printf '%s\n' "${numbers:-[]}"
	return 0
}

# Atomically writes the held issue numbers per reason. Each stage's holds are
# its input numbers minus its output numbers. Best effort: callers ignore
# failure, and a missing or stale snapshot makes pulse-check count every
# candidate as eligible (fail open).
# Arguments: snapshot file, then number arrays at entry, after the
# consolidated filter, after the checkpoint filter, and after the capability
# filter.
_dispatch_candidate_holds_record() {
	local file="$1" entry="$2" consolidated="$3" checkpoint="$4" final="$5"
	local tmp="" now=""
	[[ -n "$file" ]] || return 1
	now=$(date +%s)
	mkdir -p "${file%/*}" 2>/dev/null || return 1
	tmp=$(mktemp "${file}.XXXXXX" 2>/dev/null) || return 1
	if ! jq -n --argjson now "$now" --argjson entry "${entry:-[]}" \
		--argjson consolidated "${consolidated:-[]}" --argjson checkpoint "${checkpoint:-[]}" \
		--argjson final "${final:-[]}" \
		'{schema: "aidevops-dispatch-candidate-holds/v1", stored_at: $now,
			consolidation_hold: ($entry - $consolidated),
			checkpoint_cooldown: ($consolidated - $checkpoint),
			capability_cooldown: ($checkpoint - $final)}' >"$tmp" 2>/dev/null ||
		! mv -f "$tmp" "$file" 2>/dev/null; then
		rm -f "$tmp" 2>/dev/null || true
		return 1
	fi
	return 0
}

#######################################
# Enumeration filter: drop this repository's cooled-down candidates before
# ranking, so a repository whose candidates are all cooled down is not the
# first wave's "first nonempty" repository (GH#33647). Fails open: any
# parse or state error returns the input unchanged.
#
# Arguments: repo slug, repo path, candidates JSON array, optional holds
#   snapshot file (GH#41025; only the full census scan passes it)
# Stdout: filtered JSON array
#######################################
_dispatch_filter_capability_cooled_candidates() {
	local repo_slug="$1" repo_path="$2" candidates_json="$3" holds_file="${4:-}"
	local dir="" config_fp="" rows="" issue="" skipped="" filtered=""
	local updated='' classes='' fingerprint=''
	local entry_numbers='' consolidated_numbers='' checkpoint_numbers=''
	[[ -z "$holds_file" ]] || entry_numbers=$(_dispatch_candidate_numbers "$candidates_json")
	# Keep the engine's existing pre-ranking filter entrypoint for every reason.
	candidates_json=$(_dispatch_filter_consolidated_candidates "$repo_slug" "$candidates_json")
	[[ -z "$holds_file" ]] || consolidated_numbers=$(_dispatch_candidate_numbers "$candidates_json")
	candidates_json=$(_dispatch_filter_checkpoint_cooled_candidates "$repo_slug" "$candidates_json")
	[[ -z "$holds_file" ]] || checkpoint_numbers=$(_dispatch_candidate_numbers "$candidates_json")
	filtered="$candidates_json"
	dir=$(_dispatch_capability_cooldown_dir)
	if [[ "$_DISPATCH_CAPABILITY_COOLDOWN_TTL_SECONDS" -ne 0 && -d "$dir" &&
		"$repo_slug" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] &&
		compgen -G "${dir}/${repo_slug%%/*}--${repo_slug##*/}--*" >/dev/null 2>&1; then
		config_fp=$(_dispatch_capability_config_fingerprint "$repo_path")
		rows=$(jq -r ".[] | ${_DISPATCH_CAPABILITY_FIELDS_JQ}" <<<"$candidates_json" 2>/dev/null) || rows=""
		while IFS=$'\t' read -r issue updated classes; do
			[[ "$issue" =~ ^[0-9]+$ && "$updated" =~ ^[0-9TZ:.-]+$ ]] || continue
			fingerprint=$(_dispatch_capability_fingerprint "$updated" "$classes" "$config_fp") || continue
			_dispatch_capability_cooldown_active "$issue" "$repo_slug" "$fingerprint" || continue
			skipped="${skipped:+${skipped},}${issue}"
		done <<<"$rows"
		if [[ -z "$skipped" ]] || ! filtered=$(jq -c --arg skipped "$skipped" \
			'($skipped | split(",") | map(tonumber)) as $cooled | map(select((.number as $n | $cooled | index($n)) == null))' \
			<<<"$candidates_json" 2>/dev/null); then
			filtered="$candidates_json"
		else
			echo "[pulse-wrapper] Dispatch enumeration: ${repo_slug} runner_capability_unmet cooldown skipped #${skipped//,/ #} (requirements unchanged; ttl=${_DISPATCH_CAPABILITY_COOLDOWN_TTL_SECONDS}s)" >>"$LOGFILE"
			_dispatch_stats_increment "dispatch_candidate_capability_cooldown_filtered"
		fi
	fi
	if [[ -n "$holds_file" ]]; then
		_dispatch_candidate_holds_record "$holds_file" "$entry_numbers" "$consolidated_numbers" \
			"$checkpoint_numbers" "$(_dispatch_candidate_numbers "$filtered")" || true
	fi
	printf '%s\n' "$filtered"
	return 0
}

#######################################
# GH#34363: attempt-recency rotation. Rounds are bounded by the cycle budget
# and each attempt costs a full dedup/eligibility ceremony, so a deterministic
# ranking re-attempted the same blocked head candidates every cycle and never
# reached the untried tail. Every DISPATCH_CANDIDATE_ATTEMPT stamps the
# candidate; a confirmed worker launch clears the stamp. dispatch_max then puts
# candidates stamped within the window after fresh urgent work, oldest attempt
# first within each tier, sharing attempts with fresh rank-0 work (GH#36712).
# Order only: every live gate still runs for every
# attempted candidate. Runner-local soft state; 0 disables; capped at 7 days.
#######################################
_DISPATCH_ATTEMPT_RECENCY_WINDOW_SECONDS="${AIDEVOPS_DISPATCH_ATTEMPT_RECENCY_SECONDS:-86400}"
[[ "$_DISPATCH_ATTEMPT_RECENCY_WINDOW_SECONDS" =~ ^(0|[1-9][0-9]{0,6})$ ]] || _DISPATCH_ATTEMPT_RECENCY_WINDOW_SECONDS=86400
((_DISPATCH_ATTEMPT_RECENCY_WINDOW_SECONDS <= 604800)) || _DISPATCH_ATTEMPT_RECENCY_WINDOW_SECONDS=604800

_dispatch_attempt_recency_dir() {
	printf '%s/.aidevops/cache/dispatch-attempt-recency\n' "$HOME"
	return 0
}

_dispatch_attempt_recency_path() {
	local issue="$1" repo="$2"
	[[ "$issue" =~ ^[0-9]+$ && "$repo" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || return 1
	printf '%s/%s--%s--%s\n' "$(_dispatch_attempt_recency_dir)" "${repo%%/*}" "${repo##*/}" "$issue"
	return 0
}

# Arguments: issue number, repo slug, attempt epoch. Best effort; returns 0.
_dispatch_attempt_recency_stamp() {
	local issue="$1" repo="$2" epoch="$3" file tmp
	((_DISPATCH_ATTEMPT_RECENCY_WINDOW_SECONDS > 0)) || return 0
	[[ "$epoch" =~ ^[1-9][0-9]{0,11}$ ]] || return 0
	file=$(_dispatch_attempt_recency_path "$issue" "$repo") || return 0
	mkdir -p "${file%/*}" 2>/dev/null || return 0
	tmp=$(mktemp "${file}.XXXXXX" 2>/dev/null) || return 0
	if ! { printf '%s\n' "$epoch" >"$tmp" && mv -f "$tmp" "$file"; } 2>/dev/null; then
		rm -f "$tmp" 2>/dev/null || true
	fi
	return 0
}

# Arguments: issue number, repo slug. Called once a worker launch is confirmed.
_dispatch_attempt_recency_clear() {
	local issue="$1" repo="$2" file=""
	file=$(_dispatch_attempt_recency_path "$issue" "$repo") || return 0
	rm -f "$file" 2>/dev/null || true
	return 0
}

# Emit "<owner>--<repo>--<issue>\t<epoch>" for each stamp inside the window and
# remove expired, future-dated and malformed stamps. In-flight mktemp files do
# not match the exact name and are left alone.
# Arguments: stamp directory, current epoch
_dispatch_attempt_recency_stamps() {
	local dir="$1" now="$2" file name stamp
	for file in "$dir"/*; do
		name="${file##*/}"
		[[ "$name" =~ ^[A-Za-z0-9._-]+--[A-Za-z0-9._-]+--[0-9]+$ && -f "$file" && ! -L "$file" ]] || continue
		stamp=""
		IFS= read -r stamp 2>/dev/null <"$file" || true
		if [[ "$stamp" =~ ^[1-9][0-9]{0,11}$ ]] && ((stamp <= now && now - stamp < _DISPATCH_ATTEMPT_RECENCY_WINDOW_SECONDS)); then
			printf '%s\t%s\n' "$name" "$stamp"
		else
			rm -f "$file" 2>/dev/null || true
		fi
	done
	return 0
}

#######################################
# Order one round's ranked candidates for attempt-recency rotation (see
# above): fresh urgent candidates lead strictly by tier (GH#32703). Then share
# attempts 3:1 between urgent retries and fresh rank-0 work, so a blocked urgent
# backlog cannot consume the whole first wave (GH#36712). Each stream retains
# tier/oldest-attempt/incoming-rank order; unused share is borrowed immediately.
# Each shared slot starts with fresh work, including waves of fewer than four attempts.
# Rank-0 retries remain last. Fails open: any state or jq error returns the input
# unchanged. "Fresh" means no stamp inside the runner-local recency window.
#
# Arguments: ranked candidate JSON array
# Stdout: reordered JSON array
#######################################
_dispatch_order_attempt_recency_candidates() {
	# Every local below is assigned before it is read (dispatch_max style).
	local candidates_json="$1" dir now stamps result demoted ordered
	dir=$(_dispatch_attempt_recency_dir)
	now=$(date +%s)
	if ((_DISPATCH_ATTEMPT_RECENCY_WINDOW_SECONDS == 0)) || [[ ! -d "$dir" || ! "$now" =~ ^[0-9]+$ ]]; then
		printf '%s\n' "$candidates_json"
		return 0
	fi
	stamps=$(_dispatch_attempt_recency_stamps "$dir" "$now")
	if [[ -z "$stamps" ]] || ! result=$(jq -c --arg stamps "$stamps" '
		def stamp_key: "\((.repo_slug // "") | sub("/"; "--"))--\(.number // "")";
		($stamps | split("\n") | map(select(length > 0) | split("\t") | {key: .[0], value: (.[1] | tonumber)}) | from_entries) as $at |
		[to_entries[] | {i: .key, c: .value, tier: (.value.priority_rank // 0), at: $at[.value | stamp_key]}] as $rows |
		($rows | sort_by([-.tier, (if .at == null then 0 else 1 end), (.at // 0), .i])) as $sorted |
		($sorted | map(select(.tier > 0 and .at == null))) as $urgent |
		($sorted | map(select(.tier > 0 and .at != null))) as $retries |
		($sorted | map(select(.tier <= 0 and .at == null))) as $fresh |
		($sorted | map(select(.tier <= 0 and .at != null))) as $tail |
		($rows | map(select(.at != null)) | length),
		(($urgent +
			(([$retries | to_entries[] | {slot: ((.key / 3) | floor), stream: 1, i: .key, row: .value}] +
			  [$fresh | to_entries[] | {slot: .key, stream: 0, i: .key, row: .value}]) |
			 sort_by([.slot, .stream, .i]) | map(.row)) + $tail) | map(.c))
	' <<<"$candidates_json" 2>/dev/null) || ! { IFS= read -r demoted && IFS= read -r ordered; } <<<"$result" ||
		[[ ! "$demoted" =~ ^[1-9][0-9]*$ || -z "$ordered" ]]; then
		# No stamped candidate in this round (or a parse failure): keep the
		# incoming order byte-for-byte.
		printf '%s\n' "$candidates_json"
		return 0
	fi
	echo "[pulse-wrapper] Dispatch_max: attempt-recency rotation — ${demoted} candidate(s) attempted without launch in the last ${_DISPATCH_ATTEMPT_RECENCY_WINDOW_SECONDS}s; fresh urgent work first, urgent retries share attempts 3:1 with fresh rank-0 work (GH#34363/GH#36712)" >>"$LOGFILE"
	_dispatch_stats_increment "dispatch_candidate_attempt_recency_demoted"
	printf '%s\n' "$ordered"
	return 0
}

#######################################
# Move a status:available candidate to status:blocked after dispatch proved
# an unresolved dependency (an open blocker, or a superseded blocker whose
# successor is open). Left available, the issue re-entered the candidate
# set every cycle and spent ~20-60s of dispatch evaluation each time, while
# telling humans it was ready. Once blocked, it leaves the candidate set and
# the dependency reconcilers return it to available when the blocker closes.
# Inconclusive lookups (failed/unavailable reads) are never normalized.
#
# Arguments:
#   $1 - issue number
#   $2 - repo slug
#   $3 - recent pulse log lines for this candidate
# Returns: 0 always (best effort).
#######################################
_dispatch_normalize_dependency_blocked_candidate() {
	local issue_number="$1"
	local repo_slug="$2"
	local recent_lines="$3"
	local owner="${repo_slug%%/*}" name="${repo_slug#*/}" open_count=""
	[[ "${AIDEVOPS_DISPATCH_NORMALIZE_DEP_BLOCKED:-1}" == "1" ]] || return 0
	[[ "$(type -t _refresh_ensure_unresolved_is_blocked 2>/dev/null)" == "function" ]] || return 0
	[[ "$issue_number" =~ ^[0-9]+$ && "$repo_slug" == */* ]] || return 0
	# Positive evidence only: the supersession verdict line (it names the
	# repo, so it is attributable to this candidate), or a fresh native read
	# showing at least one OPEN blocker. Unknown or failed reads do nothing.
	if [[ "$recent_lines" != *"#${issue_number} blocker ${repo_slug}#"*" is open — keeping blocked (GH#34341)"* ]]; then
		# shellcheck disable=SC2016 # GraphQL variables are expanded by GitHub.
		open_count=$(gh api graphql -F owner="$owner" -F name="$name" -F number="$issue_number" \
			-f query='query($owner:String!,$name:String!,$number:Int!){repository(owner:$owner,name:$name){issue(number:$number){blockedBy(first:50){nodes{state}}}}}' \
			--jq '[.data.repository.issue.blockedBy.nodes[]? | select(.state == "OPEN")] | length' 2>/dev/null) || return 0
		[[ "$open_count" =~ ^[1-9][0-9]*$ ]] || return 0
	fi
	if _refresh_ensure_unresolved_is_blocked "$repo_slug" "$issue_number"; then
		_dispatch_stats_increment "dispatch_candidate_dependency_normalized"
	fi
	return 0
}

#######################################
# Record a non-zero dispatch_with_dedup outcome for one candidate.
#
# Arguments:
#   $1 - issue number
#   $2 - repo slug
#   $3 - dispatch_with_dedup return code
#   $4 - optional ranked candidate JSON (enables the GH#33743 cooldown record)
# Returns: 0 always (caller handles the skip/continue decision).
#######################################
_dispatch_record_nonzero_dispatch_result() {
	local issue_number="$1"
	local repo_slug="$2"
	local dispatch_rc="$3"
	local candidate_json="${4:-}"
	local recent_lines=""
	# Attempt-local write receipt: eligibility alone does not prove persistence.
	_DISPATCH_CHECKPOINT_COOLDOWN_RECORDED=0

	recent_lines=$(_dispatch_candidate_recent_lines "$issue_number" "$repo_slug") || recent_lines=""
	echo "[pulse-wrapper] Dispatch_max: skipping #${issue_number} (${repo_slug}) — dispatch_with_dedup returned rc=${dispatch_rc}" >>"$LOGFILE"
	if [[ "$recent_lines" == *"worker_launch_rc_"* ]]; then
		echo "[pulse-wrapper] Dispatch_max: #${issue_number} (${repo_slug}) launch failed before validation" >>"$LOGFILE"
		_dispatch_stats_increment "dispatch_worker_launch_failed"
		_dispatch_stats_increment_candidate_failed "launch_error"
		return 0
	fi
	if [[ "$dispatch_rc" -eq 2 ]]; then
		if [[ "$recent_lines" == *"blocked_by_native_lookup_unavailable"* ]]; then
			echo "[pulse-wrapper] Dispatch_max: #${issue_number} (${repo_slug}) pre-launch failure reason=blocked_by_native_lookup_unavailable" >>"$LOGFILE"
			_dispatch_stats_increment_candidate_failed "blocked_by_native_lookup_unavailable"
			return 0
		fi
		# GH#33524: transient metadata failure; the candidate retries next cycle.
		if [[ "$recent_lines" == *"reason=issue_metadata_unavailable signal=transient"* ]]; then
			echo "[pulse-wrapper] Dispatch_max: #${issue_number} (${repo_slug}) pre-launch failure reason=issue_metadata_unavailable transient=true" >>"$LOGFILE"
			_dispatch_stats_increment_candidate_failed "issue_metadata_unavailable"
			return 0
		fi
		_dispatch_stats_increment "dispatch_candidate_noop"
		return 0
	fi

	local failure_reason
	failure_reason=$(_dispatch_candidate_failure_reason "$issue_number" "$repo_slug" "$dispatch_rc" "$recent_lines")
	if _dispatch_candidate_benign_block_reason "$failure_reason"; then
		_DISPATCH_CANDIDATE_ELIGIBILITY="$_DISPATCH_ELIGIBILITY_INELIGIBLE"
		_dispatch_mark_benign_blocked_candidate "$issue_number" "$repo_slug" "$failure_reason"
		case "$failure_reason" in
		dedup_active_claim | dedup_active_claim_durable_launch) _dispatch_claim_cache_record "$issue_number" "$repo_slug" "$recent_lines" ;;
		esac
		echo "[pulse-wrapper] Dispatch_max: #${issue_number} (${repo_slug}) blocked:${failure_reason} benign dispatch block" >>"$LOGFILE"
		_dispatch_stats_increment "dispatch_candidate_blocked_${failure_reason}"
		if [[ "$failure_reason" == dedup_active_claim || "$failure_reason" == worker_draft_checkpoint_blocked ]] && _dispatch_checkpoint_cooldown_eligible "$recent_lines"; then
			local checkpoint_pr="" checkpoint_pattern='WORKER_DRAFT_CHECKPOINT: draft PR #([1-9][0-9]*)'
			if [[ "$recent_lines" =~ $checkpoint_pattern ]]; then
				checkpoint_pr="${BASH_REMATCH[1]}"
				_dispatch_negative_cache_record "$candidate_json" worker_draft_checkpoint_cooldown "$checkpoint_pr"
			fi
		fi
		[[ "$failure_reason" != blocked_by_unresolved ]] ||
			_dispatch_normalize_dependency_blocked_candidate "$issue_number" "$repo_slug" "$recent_lines"
		return 0
	fi

	echo "[pulse-wrapper] Dispatch_max: #${issue_number} (${repo_slug}) pre-launch failure stage=dispatch_with_dedup rc=${dispatch_rc} reason=${failure_reason}" >>"$LOGFILE"
	_dispatch_stats_increment_candidate_failed "$failure_reason"
	if [[ "$failure_reason" == runner_capability_unmet ]]; then
		_dispatch_capability_cooldown_record "$candidate_json" "$recent_lines"
	fi
	return 0
}

#######################################
# Process a single dispatch candidate: extract fields, skip if ineligible,
# dispatch via dispatch_with_dedup, verify worker launch, and track the
# outcome for adaptive batch throttling.
#
# Arguments:
#   $1 - candidate JSON object (one line of `jq -c '.[]'`)
#   $2 - self_login (GitHub user for dedup)
#   $3 - available_slots (for throttle-clear log message)
#
# Returns:
#   0 - candidate dispatched and launch verified (caller should increment
#       dispatched_count; if _DISPATCH_THROTTLE_CLEARED=1 also restore
#       _effective_slots)
#   1 - candidate skipped or dispatch failed (caller should `continue`)
#   75 - deferred before its stage started: cycle budget below the
#        per-candidate floor (_DISPATCH_CYCLE_BUDGET_DEFER_RC, GH#34428)
#
# Side effects:
#   - Updates _DISPATCH_ROUND_DISPATCHED / _DISPATCH_ROUND_NO_WORKER_FAILURES /
#     _DISPATCH_CONSECUTIVE_NO_WORKER for the round.
#   - Clears _DISPATCH_THROTTLE_FILE and sets _DISPATCH_THROTTLE_CLEARED=1 on a
#     successful launch while throttle was active.
#######################################
