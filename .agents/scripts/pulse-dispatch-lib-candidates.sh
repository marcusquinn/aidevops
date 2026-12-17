#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Extracted from pulse-dispatch-lib.sh; source the orchestrator, not this file.
# Candidate orchestrator: filters, cycle timing, capability and pre-ranking state
# live in guarded sibling modules. Keep prepasses, credential admission, timeout
# execution and model/checkpoint admission here for existing source-path contracts.
[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail
[[ -n "${_PULSE_DISPATCH_CANDIDATES_LIB_LOADED:-}" ]] && return 0
_PULSE_DISPATCH_CANDIDATES_LIB_LOADED=1

# Match issue-sync-lib.sh for direct sourcing without a caller-owned SCRIPT_DIR.
# Sibling imports still use BASH_SOURCE so an inherited SCRIPT_DIR cannot redirect them.
if [[ -z "${SCRIPT_DIR:-}" ]]; then
	SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fi

# shellcheck source=terminal-blocker-circuit.sh
source "${BASH_SOURCE[0]%/*}/terminal-blocker-circuit.sh"

# GH#41486: resolve the aidevops CLI without relying on the caller's PATH; a
# supervisor sandbox can lack ~/.local/bin. Order: AIDEVOPS_BIN (path or bare
# name), PATH, then the user bin dirs. Prints the path; returns 1 when absent.
_dispatch_resolve_aidevops_bin() {
	local candidate="" dir=""
	for candidate in "${AIDEVOPS_BIN:-}" aidevops; do
		[[ -n "$candidate" ]] || continue
		if [[ "$candidate" == */* ]]; then
			[[ -f "$candidate" && -x "$candidate" ]] || continue
			printf '%s' "$candidate"
			return 0
		fi
		candidate=$(command -v "$candidate" 2>/dev/null) || continue
		[[ -n "$candidate" && -x "$candidate" ]] || continue
		printf '%s' "$candidate"
		return 0
	done
	for dir in "${XDG_BIN_HOME:-}" "${HOME:-}/.local/bin"; do
		[[ -n "$dir" && "$dir" != "/.local/bin" ]] || continue
		candidate="${dir%/}/aidevops"
		if [[ -f "$candidate" && -x "$candidate" ]]; then
			printf '%s' "$candidate"
			return 0
		fi
	done
	return 1
}

# Log why secret-name evidence is unavailable. Cause text is fixed or numeric:
# never secret names, values, or command output.
_dispatch_secret_evidence_unavailable() {
	local issue_number="$1" cause="$2"
	echo "[pulse-wrapper] #${issue_number}: secret name evidence unavailable (${cause}); yielding" >>"${LOGFILE:-/dev/null}"
	return 0
}

# Names-only credential admission. Return 0 only when every declared name is
# present; 1 means this runner must yield and, when an issue number is given as
# $2, the yield cause is logged. The issue JSON is never evaluated.
_dispatch_secret_missing_names() {
	local issue_json="$1" issue_number="${2:-?}"
	local declared="" listing="" name="" missing="" line="" aidevops_bin="" list_rc=0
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
	' 2>/dev/null) || {
		_dispatch_secret_evidence_unavailable "$issue_number" "declaration parse failed"
		return 1
	}
	[[ -n "$declared" ]] || return 0
	# Fail closed on malformed declarations or an unavailable local name store.
	aidevops_bin=$(_dispatch_resolve_aidevops_bin) || {
		_dispatch_secret_evidence_unavailable "$issue_number" "aidevops not found"
		return 1
	}
	listing=$("$aidevops_bin" secret list 2>/dev/null) || list_rc=$?
	if [[ "$list_rc" -ne 0 ]]; then
		_dispatch_secret_evidence_unavailable "$issue_number" "aidevops secret list failed rc=${list_rc}"
		return 1
	fi
	while IFS= read -r name; do
		if [[ ! "$name" =~ ^[A-Za-z_][A-Za-z_0-9]*$ ]]; then
			_dispatch_secret_evidence_unavailable "$issue_number" "invalid declared name"
			return 1
		fi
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
	# shellcheck source=./dispatch-preflight-read.sh
	source "${BASH_SOURCE[0]%/*}/dispatch-preflight-read.sh"
	issue_json=$(_dispatch_preflight_read gh api "repos/${repo_slug}/issues/${issue_number}" 2>/dev/null) || {
		echo "[pulse-wrapper] #${issue_number}: secret gate issue fetch failed; yielding" >>"$LOGFILE"
		return 0
	}
	# The callee logs the yield cause (GH#41486).
	missing=$(_dispatch_secret_missing_names "$issue_json" "$issue_number") || return 0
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

# shellcheck source=./pulse-dispatch-lib-candidates-filters.sh
# shellcheck disable=SC1091  # sibling library resolved from the source file
source "${BASH_SOURCE[0]%/*}/pulse-dispatch-lib-candidates-filters.sh"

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

# shellcheck source=./pulse-dispatch-lib-candidates-timing.sh
# shellcheck disable=SC1091  # sibling library resolved from the source file
source "${BASH_SOURCE[0]%/*}/pulse-dispatch-lib-candidates-timing.sh"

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

# GH#43205: runner-wide state directory for in-flight opus concurrency cap
# reservations shared across parallel dispatch_max candidate subshells.
_dispatch_opus_cap_state_dir() {
	if [[ -n "${PULSE_OPUS_CAP_STATE_DIR:-}" ]]; then
		printf '%s\n' "$PULSE_OPUS_CAP_STATE_DIR"
		return 0
	fi
	printf '%s/opus-cap-reservations\n' "${AIDEVOPS_TEMP_DIR:-${HOME}/.aidevops/.agent-workspace/tmp}"
	return 0
}

# Stable filename for one (repo_slug, issue_number) opus reservation marker.
_dispatch_opus_cap_marker_name() {
	local repo_slug="$1"
	local issue_number="$2"
	local safe_repo="${repo_slug//[^A-Za-z0-9._-]/_}"
	printf '%s__%s\n' "${safe_repo:-repo}" "$issue_number"
	return 0
}

# Check whether an already-running opus worker in the ps snapshot corresponds
# to a reservation marker's (repo_slug, issue_number) so newly spawned workers
# are never double-counted against their own handoff reservation (GH#43205).
_dispatch_opus_ps_has_live_issue() {
	local ps_snapshot="$1"
	local effective_uid="$2"
	local marker_repo="$3"
	local marker_issue="$4"
	local repo_name="${marker_repo##*/}"
	printf '%s\n' "$ps_snapshot" | awk -v uid="$effective_uid" -v issue="$marker_issue" -v repo="$repo_name" '
		$1 != uid || $4 ~ /^[ZT]/ { next }
		{
			cmd = ""
			for (i = 5; i <= NF; i++) cmd = cmd " " $i
			if (cmd !~ /[[:space:]\/]\.?opencode[0-9]*[[:space:]]+run([[:space:]]|$)/) next
			if (cmd !~ /[[:space:]]-m[[:space:]]+anthropic\/claude-opus/) next
			if (cmd !~ ("(issue-" issue "|Issue #" issue ")([^0-9]|$)")) next
			if (repo != "" && cmd ~ /--dir[[:space:]]+/ && cmd !~ ("/" repo "([^A-Za-z0-9_]|$)")) next
			found = 1
			exit 0
		}
		END { exit (found ? 0 : 1) }
	'
	return $?
}

# Count fresh pending opus reservations that do not yet appear in ps_snapshot
# and prune expired or already-live handoff markers (GH#43205).
_dispatch_opus_cap_pending_count() {
	local state_dir="$1"
	local ps_snapshot="$2"
	local effective_uid="$3"
	local exclude_name="$4"
	local grace="${PULSE_OPUS_CAP_RESERVATION_GRACE:-120}"
	[[ "$grace" =~ ^[0-9]+$ ]] || grace=120
	local now=0 count=0 marker="" marker_name="" marker_repo="" marker_issue="" marker_epoch=0
	now=$(date +%s)
	for marker in "$state_dir"/*; do
		[[ -f "$marker" ]] || continue
		marker_name="${marker##*/}"
		[[ "$marker_name" == "$exclude_name" ]] && continue
		marker_repo=""
		marker_issue=""
		marker_epoch=0
		read -r marker_repo marker_issue marker_epoch <"$marker" 2>/dev/null || true
		[[ "$marker_epoch" =~ ^[0-9]+$ ]] || marker_epoch=0
		if ((now - marker_epoch >= grace)); then
			rm -f "$marker" 2>/dev/null || true
			continue
		fi
		if [[ -n "$effective_uid" && "$marker_issue" =~ ^[0-9]+$ ]] &&
			_dispatch_opus_ps_has_live_issue "$ps_snapshot" "$effective_uid" "$marker_repo" "$marker_issue"; then
			rm -f "$marker" 2>/dev/null || true
			continue
		fi
		count=$((count + 1))
	done
	printf '%d\n' "$count"
	return 0
}

# Acquire a bounded atomic mkdir lock for the opus cap reservation directory,
# reclaiming a stale lock left behind by a killed process.
_dispatch_opus_cap_lock() {
	local lock_dir="$1"
	local attempt=0 stale_check=""
	while ((attempt < 50)); do
		if mkdir "$lock_dir" 2>/dev/null; then
			return 0
		fi
		if ((attempt == 25)); then
			stale_check=$(find "$lock_dir" -maxdepth 0 -mmin +1 2>/dev/null || true)
			[[ -n "$stale_check" ]] && rmdir "$lock_dir" 2>/dev/null || true
		fi
		attempt=$((attempt + 1))
		sleep 0.1 2>/dev/null || sleep 1
	done
	return 1
}

# Drop the opus cap reservation marker written by this candidate when dispatch
# fails, times out without launching, or is deferred by a later gate (GH#43205).
_dispatch_model_cap_release_reservation() {
	local repo_slug="$1"
	local issue_number="$2"
	if [[ "${_DISPATCH_MODEL_CAP_RESERVED:-0}" == "1" && "$issue_number" =~ ^[0-9]+$ ]]; then
		local state_dir="" marker_name=""
		state_dir=$(_dispatch_opus_cap_state_dir)
		marker_name=$(_dispatch_opus_cap_marker_name "$repo_slug" "$issue_number")
		rm -f "${state_dir}/${marker_name}" 2>/dev/null || true
	fi
	_DISPATCH_MODEL_CAP_RESERVED=0
	return 0
}

#######################################
# t3022 / GH#43205: Per-model concurrency cap guard with atomic reservation.
#
# Prevents 429 rate-limit cascades when multiple thinking-tier workers are
# launched simultaneously. A single Anthropic account sustains many
# concurrent sonnet workers but only ~3-4 concurrent opus before hitting
# 429s that make workers 20-min zombies (observed: 3 opus-4-6 workers
# killed at the same minute with rate_limit, ts=1777397345-1777397359).
#
# Counts logical in-flight opus workers with _dispatch_count_opus_worker_roots
# (one per worker process chain, not one per OS process — GH#33976) PLUS fresh
# in-flight admission reservations written under an atomic mkdir lock across
# parallel dispatch_max candidate subshells (GH#43205). Returns 1 (deferred)
# when the candidate's model is opus and inflight >= cap. Sonnet/haiku and
# auto-routed candidates (empty model_override) always return 0.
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
# Globals:
#   _DISPATCH_MODEL_CAP_RESERVED - set to 1 when this call wrote a marker
# Returns:
#   0 - proceed with dispatch (not opus, or inflight < cap)
#   1 - deferred (opus inflight >= cap); caller should `return 1`
#######################################
_dispatch_check_model_concurrency_cap() {
	local issue_number="$1"
	local repo_slug="$2"
	local resolved_model="$3"
	_DISPATCH_MODEL_CAP_RESERVED=0

	# Empty model = ordered auto-selection (no explicit model:* label) — skip cap check.
	[[ -z "$resolved_model" ]] && return 0

	# Only cap thinking-tier work; standard and simple are unaffected.
	case "$resolved_model" in
	*claude-opus*) ;; # fall through to cap enforcement below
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

	local state_dir="" lock_dir="" locked=0 marker_name=""
	if declare -F _dispatch_opus_cap_state_dir >/dev/null 2>&1; then
		state_dir=$(_dispatch_opus_cap_state_dir)
		marker_name=$(_dispatch_opus_cap_marker_name "$repo_slug" "$issue_number")
		mkdir -p "$state_dir" 2>/dev/null || true
		lock_dir="${state_dir}/.lock"
		if _dispatch_opus_cap_lock "$lock_dir"; then
			locked=1
		fi
	fi

	# Count logical in-flight opus workers (GH#33976) plus pending reservations
	# from concurrent parallel subshells (GH#43205).
	local _effective_uid="" ps_snapshot="" live_opus=0 pending_opus=0 opus_inflight=0
	_effective_uid=$(id -u 2>/dev/null) || _effective_uid=""
	if [[ "$_effective_uid" =~ ^[0-9]+$ ]]; then
		ps_snapshot=$(ps axwwo uid=,pid=,ppid=,stat=,command= 2>/dev/null || true)
		live_opus=$(printf '%s\n' "$ps_snapshot" |
			_dispatch_count_opus_worker_roots "$_effective_uid") || live_opus=0
	fi
	[[ "$live_opus" =~ ^[0-9]+$ ]] || live_opus=0
	if [[ -n "$state_dir" && -d "$state_dir" ]] && declare -F _dispatch_opus_cap_pending_count >/dev/null 2>&1; then
		pending_opus=$(_dispatch_opus_cap_pending_count "$state_dir" "$ps_snapshot" "$_effective_uid" "$marker_name") || pending_opus=0
	fi
	[[ "$pending_opus" =~ ^[0-9]+$ ]] || pending_opus=0
	opus_inflight=$((live_opus + pending_opus))

	pulse_dispatch_debug_log "#${issue_number}: opus_concurrency_cap check inflight=${opus_inflight} cap=${opus_cap} live=${live_opus} pending=${pending_opus} model=${resolved_model}"

	if ((opus_inflight >= opus_cap)); then
		if ((locked == 1)); then
			rmdir "$lock_dir" 2>/dev/null || true
		fi
		echo "[pulse-wrapper] Dispatch_max: #${issue_number} (${repo_slug}) deferred — opus_concurrency_cap: inflight=${opus_inflight} cap=${opus_cap} model=${resolved_model} (retry next cycle)" >>"$LOGFILE"
		_dispatch_stats_increment "dispatch_candidate_deferred_model_cap"
		return 1
	fi

	if [[ -n "$state_dir" && -d "$state_dir" && -n "$marker_name" ]]; then
		if printf '%s %s %s\n' "$repo_slug" "$issue_number" "$(date +%s)" >"${state_dir}/${marker_name}" 2>/dev/null; then
			_DISPATCH_MODEL_CAP_RESERVED=1
		fi
	fi
	if ((locked == 1)); then
		rmdir "$lock_dir" 2>/dev/null || true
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

# shellcheck source=./pulse-dispatch-lib-candidates-capability.sh
# shellcheck disable=SC1091  # sibling library resolved from the source file
source "${BASH_SOURCE[0]%/*}/pulse-dispatch-lib-candidates-capability.sh"

# shellcheck source=./pulse-dispatch-lib-candidates-state.sh
# shellcheck disable=SC1091  # sibling library resolved from the source file
source "${BASH_SOURCE[0]%/*}/pulse-dispatch-lib-candidates-state.sh"

# These definitions remain in the original file because existing regression
# suites inspect their source directly, rather than sourcing the public entrypoint.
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
	# shellcheck source=./dispatch-preflight-read.sh
	source "${BASH_SOURCE[0]%/*}/dispatch-preflight-read.sh"

	# t1899/t1937: Skip issues with placeholder/empty bodies — dispatching a
	# worker to an undescribed issue wastes a session. Use REST here instead of
	# `gh issue view --json body`: this pre-dedup fast-fail runs once per
	# candidate, so a GraphQL-backed CLI read can drain the shared GraphQL budget
	# before workers ever launch.
	local issue_raw="" issue_body="" body_read_rc=0
	declare -F gh_record_call >/dev/null 2>&1 && gh_record_call rest "pulse-dispatch-lib.sh" || true
	issue_raw=$(_dispatch_preflight_read gh api "repos/${repo_slug}/issues/${issue_number}" 2>/dev/null) || body_read_rc=$?
	if [[ "$body_read_rc" -eq 0 ]]; then
		issue_body=$(jq -r '.body // ""' <<<"$issue_raw" 2>/dev/null) || body_read_rc=$?
	fi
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
		# GH#42859: an unverifiable PR-target lookup is transient lookup
		# pressure, not a PR target; the candidate retries next cycle.
		if [[ "$recent_lines" == *"reason=pr_lookup_uncertain signal=transient"* ]]; then
			echo "[pulse-wrapper] Dispatch_max: #${issue_number} (${repo_slug}) pre-launch failure reason=pr_lookup_uncertain transient=true" >>"$LOGFILE"
			_dispatch_stats_increment_candidate_failed "pr_lookup_uncertain"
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
