#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Candidate cycle budgets and enumeration timing; sourced by the candidates library.
[[ -n "${_PULSE_DISPATCH_CANDIDATES_TIMING_LIB_LOADED:-}" ]] && return 0
_PULSE_DISPATCH_CANDIDATES_TIMING_LIB_LOADED=1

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
#   3 — GraphQL floor passed but REST-core launch headroom is unavailable;
#       caller should stop the loop and log it as REST-core (GH#42446)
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
	case "$_budget_rc" in
	1)
		_dispatch_stats_increment "dispatch_graphql_circuit_blocked"
		_dispatch_stats_increment_candidate_failed "graphql_circuit_breaker"
		return 2
		;;
	3)
		# GH#42446: REST-core refusal behind a healthy GraphQL floor.
		_dispatch_stats_increment "dispatch_rest_core_circuit_blocked"
		_dispatch_stats_increment_candidate_failed "rest_core_circuit_breaker"
		return 3
		;;
	esac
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
