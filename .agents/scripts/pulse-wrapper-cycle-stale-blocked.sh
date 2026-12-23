#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# Pulse Wrapper Cycle -- Stale-Blocked
# =============================================================================
# Cache priming, runaway-log check and stale-blocked reconcile sweep helpers.
# Split from pulse-wrapper-cycle.sh (GH#43654); function bodies moved verbatim.
#
# Usage: source "${SCRIPT_DIR}/pulse-wrapper-cycle-stale-blocked.sh"
#
# Part of aidevops framework: https://aidevops.sh

# Apply strict mode only when executed directly (not when sourced)
[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

# Include guard
[[ -n "${_PULSE_WRAPPER_CYCLE_STALE_BLOCKED_LIB_LOADED:-}" ]] && return 0
_PULSE_WRAPPER_CYCLE_STALE_BLOCKED_LIB_LOADED=1

# t2994: cache priming with staleness gate. Called from main() once per
# launchd invocation, but only fires if the sentinel is missing or older
# than $_prime_max_age seconds (default 7200 = 2h, override via
# AIDEVOPS_PULSE_PRIME_MAX_AGE). Steady-state launchd respawns (every 120s)
# hit a fresh sentinel and skip — prefetch_state inside the cycle keeps
# caches warm naturally and refreshes the sentinel on a successful batch
# refresh (GH#33737: with a 30-min max age and ~65-min paced cycles, the
# prime re-ran for 800-1600s every cycle and starved dispatch). Post-deploy
# first invocations and long quiet periods trigger an actual prime, bounded
# by PULSE_CACHE_PRIME_TIMEOUT and the early-dispatch reserve. Non-fatal — a prime failure must not
# abort the cycle. Honours AIDEVOPS_SKIP_CACHE_PRIME=1 for debug.
#
# Moved here from pulse-lifecycle-helper.sh::_start (t2992) because
# launchd's KeepAlive bypasses the helper — auto-respawn within the
# helper's stop→sleep→start window means _start's _is_running early-return
# skips priming entirely, and the original t2992 hook never fired during
# launchd-managed restarts (the canonical path on macOS).
#
# GH#34331: only a completed prime refreshes the success sentinel, so a prime
# that cannot finish inside its stage bound re-ran for the full timeout every
# cycle. A separate attempt marker limits retries of a stale-sentinel prime to
# one per AIDEVOPS_PULSE_PRIME_RETRY_AFTER_S (default: the max age). A missing
# success sentinel still primes every time (post-install / forced prime).
_pulse_prime_caches_if_stale() {
	[[ "${AIDEVOPS_SKIP_CACHE_PRIME:-0}" == "1" ]] && return 0

	local _prime_helper=""
	local _prime_sentinel=""
	local _prime_attempt=""
	local _prime_max_age=""
	local _prime_retry_after=""
	_prime_helper="${SCRIPT_DIR}/pulse-cache-prime.sh"
	_prime_sentinel="${HOME}/.aidevops/cache/pulse-cache-prime-last-run"
	_prime_attempt="${HOME}/.aidevops/cache/pulse-cache-prime-last-attempt"
	_prime_max_age="${AIDEVOPS_PULSE_PRIME_MAX_AGE:-7200}"
	[[ "$_prime_max_age" =~ ^[0-9]+$ ]] || _prime_max_age=7200
	_prime_retry_after="${AIDEVOPS_PULSE_PRIME_RETRY_AFTER_S:-$_prime_max_age}"
	[[ "$_prime_retry_after" =~ ^[0-9]+$ ]] || _prime_retry_after="$_prime_max_age"

	mkdir -p "$(dirname "$_prime_sentinel")"
	[[ ! -x "$_prime_helper" ]] && return 0

	local _should_prime=0 _now_epoch="" _stamp_epoch="" _age_s=""
	_now_epoch=$(date +%s 2>/dev/null)
	if [[ ! -f "$_prime_sentinel" ]]; then
		_should_prime=1
	else
		_stamp_epoch=$(_file_mtime_epoch "$_prime_sentinel")
		_age_s=$((${_now_epoch:-0} - ${_stamp_epoch:-0}))
		[[ "$_age_s" -gt "$_prime_max_age" ]] && _should_prime=1
		if [[ "$_should_prime" == "1" && -f "$_prime_attempt" ]]; then
			_stamp_epoch=$(_file_mtime_epoch "$_prime_attempt")
			_age_s=$((${_now_epoch:-0} - ${_stamp_epoch:-0}))
			if [[ "$_age_s" -ge 0 && "$_age_s" -lt "$_prime_retry_after" ]]; then
				printf '[pulse-wrapper] Cache prime deferred: last attempt %ss ago (retry after %ss); prefetch_state keeps caches warm (GH#34331)\n' \
					"$_age_s" "$_prime_retry_after" >&2
				_should_prime=0
			fi
		fi
	fi

	if [[ "$_should_prime" == "1" ]]; then
		touch "$_prime_attempt" 2>/dev/null || true
		printf '[pulse-wrapper] Pre-warming pulse caches (t2992 + t2994 stale-gate)...\n' >&2
		"$_prime_helper" >/dev/null 2>&1 || printf '[pulse-wrapper] WARN: cache prime returned non-zero (non-fatal — first cycle may be slow)\n' >&2
	fi
	return 0
}

#######################################
# _pulse_check_runaway_log — sentinel-gated runaway-log detector (GH#21756)
#
# Calls pulse-log-runaway-detector.sh check-and-heal every 5 minutes
# (configurable via PULSE_RUNAWAY_LOG_CHECK_INTERVAL). Catches wrapper
# log growing at MB/s from tight error loops before disk fills.
# Modelled on _pulse_prime_caches_if_stale (t2994).
#
# Fail-open: any internal error returns 0. Never blocks the pulse cycle.
#######################################
_pulse_check_runaway_log() {
	[[ "${AIDEVOPS_SKIP_RUNAWAY_LOG_CHECK:-0}" == "1" ]] && return 0

	local _detector_helper=""
	local _detector_sentinel=""
	local _detector_max_age=""
	_detector_helper="${SCRIPT_DIR}/pulse-log-runaway-detector.sh"
	_detector_sentinel="${HOME}/.aidevops/cache/pulse-runaway-log-check-last-run"
	_detector_max_age="${PULSE_RUNAWAY_LOG_CHECK_INTERVAL:-300}"
	[[ "$_detector_max_age" =~ ^[0-9]+$ ]] || _detector_max_age=300

	mkdir -p "$(dirname "$_detector_sentinel")" 2>/dev/null || return 0
	[[ ! -x "$_detector_helper" ]] && return 0

	local _should_check=0
	if [[ ! -f "$_detector_sentinel" ]]; then
		_should_check=1
	else
		local _now_epoch="" _stamp_epoch="" _age_s=""
		_now_epoch=$(date +%s 2>/dev/null)
		_stamp_epoch=$(_file_mtime_epoch "$_detector_sentinel")
		_age_s=$((${_now_epoch:-0} - ${_stamp_epoch:-0}))
		[[ "$_age_s" -gt "$_detector_max_age" ]] && _should_check=1
	fi

	if [[ "$_should_check" == "1" ]]; then
		"$_detector_helper" check-and-heal 2>>"$WRAPPER_LOGFILE" || true
		# Touch sentinel regardless of outcome (fail-open)
		touch "$_detector_sentinel" 2>/dev/null || true
	fi
	return 0
}

# GH#33957: deadline for the whole stale-blocked sweep. Prefer the enclosing
# stage deadline exported by run_stage_with_timeout (already clamped to the
# cycle budget); otherwise fall back to the configured stage timeout. A margin
# lets the sweep finish and log before the watchdog kill.
# GH#38680: PULSE_STALE_BLOCKED_READY_RESERVE_S (the ready-lane extension the
# stage was granted, or after the lane its unused part) is held back, so the
# extension never lengthens the claim fallback or the rotating sweep.
# GH#39948: the same holds for PULSE_PARTIAL_CONTINUATION_RESERVE_S.
_pulse_stale_blocked_sweep_deadline() {
	local deadline="${PULSE_STAGE_DEADLINE_EPOCH:-}"
	local timeout="${PULSE_STALE_BLOCKED_RECONCILE_TIMEOUT_SECONDS:-60}"
	local margin="${PULSE_STALE_BLOCKED_RECONCILE_MARGIN_SECONDS:-15}"
	local reserve="${PULSE_STALE_BLOCKED_READY_RESERVE_S:-0}"
	local partial_reserve="${PULSE_PARTIAL_CONTINUATION_RESERVE_S:-0}"
	local now_epoch=""
	[[ "$timeout" =~ ^[1-9][0-9]*$ ]] || timeout=60
	[[ "$margin" =~ ^[0-9]+$ ]] || margin=15
	[[ "$reserve" =~ ^[0-9]{1,4}$ ]] || reserve=0
	[[ "$partial_reserve" =~ ^[0-9]{1,4}$ ]] || partial_reserve=0
	if ! [[ "$deadline" =~ ^[1-9][0-9]*$ ]]; then
		now_epoch=$(date +%s 2>/dev/null) || return 1
		deadline=$((now_epoch + timeout))
		reserve=0 partial_reserve=0
	fi
	printf '%s\n' "$((deadline - margin - reserve - partial_reserve))"
	return 0
}

# Pulse-enabled remote repos the stale-blocked cadence covers, in repos.json order.
_pulse_stale_blocked_pulse_repos() {
	local repos_json="$1"
	[[ -f "$repos_json" ]] || return 0
	jq -r '.initialized_repos[] | select(.maintenance != false and .pulse == true and (.local_only // false) == false and .slug != "") | .slug' "$repos_json" 2>/dev/null || true
	return 0
}

# GH#38680: pulse repos whose last stale pass left actionable ready work (every
# native blocker closed, not memo-suppressed; _der_stale_write_ready_hint).
# Local hint reads only. Args: repos_json. Prints one slug per line.
_pulse_stale_blocked_ready_repos() {
	local repos_json="$1" repo="" count="" hint=""
	while IFS= read -r repo; do
		[[ -n "$repo" ]] || continue
		count="" hint="${HOME}/.aidevops/cache/stale-blocked-weight/${repo//\//__}.ready"
		[[ -f "$hint" ]] || continue
		IFS= read -r count <"$hint" 2>/dev/null || true
		[[ "$count" =~ ^[1-9][0-9]{0,5}$ ]] || continue
		printf '%s\n' "$repo"
	done < <(_pulse_stale_blocked_pulse_repos "$repos_json")
	return 0
}

# GH#38680: seconds the stale_blocked_reconcile stage is extended for the ready
# lane: PULSE_STALE_BLOCKED_READY_SECONDS (default 60, 0 disables the lane)
# while a pulse repo has a ready hint, else 0. Local hint reads only.
_pulse_stale_blocked_ready_extension() {
	local ready_seconds="${PULSE_STALE_BLOCKED_READY_SECONDS:-60}"
	local repos_json="${REPOS_JSON:-${HOME}/.config/aidevops/repos.json}"
	[[ "$ready_seconds" =~ ^[0-9]{1,4}$ ]] || ready_seconds=60
	if [[ "$ready_seconds" -gt 0 && -n "$(_pulse_stale_blocked_ready_repos "$repos_json")" ]]; then
		printf '%s\n' "$ready_seconds"
	else
		printf '0\n'
	fi
	return 0
}

# Deadline of a per-cycle lane granted $2 reserve seconds from epoch $1, never
# past the stage deadline less the sweep margin. Prints 0 when there is no
# reserve or start, so the lane does no work.
_pulse_stale_blocked_lane_deadline() {
	local lane_start="$1" reserve="$2" lane_deadline=0
	local stage="${PULSE_STAGE_DEADLINE_EPOCH:-}" margin="${PULSE_STALE_BLOCKED_RECONCILE_MARGIN_SECONDS:-15}"
	[[ "$margin" =~ ^[0-9]+$ ]] || margin=15
	if [[ "$reserve" =~ ^[1-9][0-9]{0,3}$ && "$lane_start" =~ ^[1-9][0-9]*$ ]]; then
		lane_deadline=$((lane_start + reserve))
		if [[ "$stage" =~ ^[1-9][0-9]*$ ]] && [[ $((stage - margin)) -lt "$lane_deadline" ]]; then
			lane_deadline=$((stage - margin))
		fi
	fi
	printf '%s\n' "$lane_deadline"
	return 0
}

# GH#38680: the rotating sweep reached a large repo about once per rotation and
# spent that share mostly on its listing, so its ready dependants (every native
# blocker closed) waited hours (one large repo: ready=13 ready_visited=1). Before the
# rotation, spend the granted reserve (PULSE_STALE_BLOCKED_READY_RESERVE_S) on
# repos with a ready hint: ready-only passes (DER_STALE_BLOCKED_READY_ONLY), a
# fair share each, unused time rolling forward. Every release still goes
# through _der_try_unblock. Args: repos_json. Prints the unused reserve seconds.
_pulse_stale_blocked_run_ready_lane() {
	local repos_json="$1"
	_pulse_stale_blocked_lane_run "$repos_json" "${PULSE_STALE_BLOCKED_READY_RESERVE_S:-0}" \
		_pulse_stale_blocked_ready_repos _pulse_stale_blocked_ready_lane_repo "stale-blocked ready lane" GH#38680
	return 0
}

# One ready-only pass. Args: repo, deadline epoch. Returns the reconciler rc.
_pulse_stale_blocked_ready_lane_repo() {
	local repo="$1" deadline="$2"
	DER_STALE_BLOCKED_READY_ONLY=1 DER_STALE_BLOCKED_DEADLINE_EPOCH="$deadline" \
		DER_STALE_BLOCKED_STOP_EPOCH="$deadline" reconcile_stale_blocked_issues "$repo" >>"$LOGFILE" 2>&1 || return $?
	return 0
}

# Per-cycle lane runner shared by the ready (GH#38680) and partial-continuation
# (GH#39948) lanes: spend reserve $2 seconds on the repos "$3 repos_json"
# prints, a fair share each, unused time rolling forward, running "$4 <repo>
# <deadline>" per repo. A partial (DER_SWEEP_PARTIAL) rc is not a failure.
# Args: repos_json, reserve, list function, repo function, log label, issue ref
# Prints the unused reserve seconds.
_pulse_stale_blocked_lane_run() {
	local repos_json="$1" reserve="$2" list_fn="$3" repo_fn="$4" label="$5" ref="$6"
	local lane_start=0 lane_deadline=0 now_epoch=0 repo="" share_deadline="" left=0 rc=0 done_count=0 complete=0
	local lane_repos=()
	[[ "$reserve" =~ ^[0-9]{1,4}$ ]] || reserve=0
	lane_start=$(date +%s 2>/dev/null) || lane_start=0
	[[ "$lane_start" =~ ^[0-9]+$ ]] || lane_start=0
	lane_deadline=$(_pulse_stale_blocked_lane_deadline "$lane_start" "$reserve")
	if [[ "$lane_deadline" -gt 0 ]]; then
		while IFS= read -r repo; do
			[[ -n "$repo" ]] && lane_repos+=("$repo")
		done < <("$list_fn" "$repos_json")
		left="${#lane_repos[@]}"
	fi
	for repo in "${lane_repos[@]+"${lane_repos[@]}"}"; do
		now_epoch=$(date +%s 2>/dev/null) || break
		[[ "$now_epoch" -lt "$lane_deadline" ]] || break
		share_deadline=$(_pulse_stale_blocked_repo_deadline "$now_epoch" "$lane_deadline" "$left" 1)
		left=$((left - 1))
		rc=0
		"$repo_fn" "$repo" "$share_deadline" || rc=$?
		done_count=$((done_count + 1))
		if [[ "$rc" -eq 0 ]]; then
			complete=$((complete + 1))
		elif [[ "$rc" -ne "${DER_SWEEP_PARTIAL:-3}" ]]; then
			echo "[pulse-wrapper] ${label}: ${repo} rc=${rc} (${ref})" >>"$LOGFILE"
		fi
	done
	[[ "${#lane_repos[@]}" -eq 0 ]] || echo "[pulse-wrapper] ${label} completed repos=${done_count}/${#lane_repos[@]} complete=${complete} reserve=${reserve}s (${ref})" >>"$LOGFILE"
	now_epoch=$(date +%s 2>/dev/null) || now_epoch="$lane_start"
	reserve=$((reserve - (now_epoch - lane_start)))
	[[ "$reserve" -ge 0 ]] || reserve=0
	printf '%s\n' "$reserve"
	return 0
}

# GH#39948: a merged partial stranded in review waited for the rotation's
# partial-continuation pass, which shares the stale-blocked budget with every
# pulse repo (one large repo: 35 issues stranded, about 15s of revisit every
# one to three weeks). Local demand makes a repo due for the per-cycle lane: a
# due recheck hint (armed when the merge-time guard met a live lease or an
# unconfirmed merge), a mid-traversal cursor (a pending issue, or a token other
# than "1") or an open merged-PR walk. Local reads only.
# Args: state path (<dir>/<owner>__<repo>), now_epoch
# Returns: 0 when the repo has demand, 1 otherwise
_pulse_partial_continuation_repo_has_demand() {
	local base="$1" now_epoch="$2" due="" line="" token="" loaded=0
	if [[ -r "${base}.recheck" ]]; then
		IFS= read -r due <"${base}.recheck" || true
		[[ "$due" =~ ^[0-9]{1,12}$ && "$due" -le "$now_epoch" ]] && return 0
	fi
	if [[ -r "${base}.merged-walk" ]]; then
		while IFS= read -r line; do
			[[ "$line" != start=* ]] || return 0
		done <"${base}.merged-walk"
	fi
	[[ -r "$base" ]] || return 1
	while IFS= read -r line; do
		if [[ "$loaded" -eq 0 ]]; then
			token="$line" loaded=1
		elif [[ "$line" =~ ^[0-9]+$ ]]; then
			return 0
		fi
	done <"$base"
	[[ "$loaded" -eq 1 && "$token" != "1" ]] && return 0
	return 1
}

# Pulse repos with partial-continuation demand. Args: repos_json. One slug per line.
_pulse_partial_continuation_demand() {
	local repos_json="$1" now_epoch=0 repo=""
	local dir="${PULSE_PARTIAL_RECONCILE_STATE_DIR:-${HOME}/.aidevops/cache/partial-continuation}"
	declare -F _pm_reconcile_partial_continuations >/dev/null 2>&1 || return 0
	now_epoch=$(date +%s 2>/dev/null) || return 0
	while IFS= read -r repo; do
		[[ -n "$repo" ]] || continue
		if _pulse_partial_continuation_repo_has_demand "${dir}/${repo//\//__}" "$now_epoch"; then
			printf '%s\n' "$repo"
		fi
	done < <(_pulse_stale_blocked_pulse_repos "$repos_json")
	return 0
}

# Seconds the stale_blocked_reconcile stage is extended for the lane:
# PULSE_PARTIAL_CONTINUATION_LANE_SECONDS (default 60, 0 disables the lane)
# while any pulse repo has demand, else 0.
_pulse_partial_continuation_extension() {
	local lane_seconds="${PULSE_PARTIAL_CONTINUATION_LANE_SECONDS:-60}"
	local repos_json="${REPOS_JSON:-${HOME}/.config/aidevops/repos.json}"
	[[ "$lane_seconds" =~ ^[0-9]{1,4}$ ]] || lane_seconds=60
	if [[ "$lane_seconds" -gt 0 && -n "$(_pulse_partial_continuation_demand "$repos_json")" ]]; then
		printf '%s\n' "$lane_seconds"
	else
		printf '0\n'
	fi
	return 0
}

# Before the rotation, spend the granted reserve (PULSE_PARTIAL_CONTINUATION_RESERVE_S)
# on repos with demand, a fair share each, unused time rolling forward. A
# complete pass stamps partial-continuation-complete, so the rotation skips it.
# Every write still goes through the merge-time guard.
# Args: repos_json. Prints the unused reserve seconds.
_pulse_partial_continuation_lane() {
	local repos_json="$1"
	_pulse_stale_blocked_lane_run "$repos_json" "${PULSE_PARTIAL_CONTINUATION_RESERVE_S:-0}" \
		_pulse_partial_continuation_demand _pulse_partial_continuation_lane_repo "partial-continuation lane" GH#39948
	return 0
}

# One partial-continuation pass; a complete one stamps its cadence.
# Args: repo, deadline epoch. Returns the pass rc.
_pulse_partial_continuation_lane_repo() {
	local repo="$1" deadline="$2" rc=0
	_pm_reconcile_partial_continuations "$repo" "$deadline" 2>>"$LOGFILE" || rc=$?
	[[ "$rc" -ne 0 ]] || _pulse_stale_blocked_repo_mark_complete "$repo" partial-continuation-complete
	return "$rc"
}

# t18663: per-repo completion stamp for one pass of the stale-blocked cadence.
# Pass kinds: stale-blocked-complete (default) and partial-continuation-complete
# (the GH#34432 revisit that shares this cadence).
_pulse_stale_blocked_repo_stamp() {
	local repo="$1" kind="${2:-stale-blocked-complete}"
	[[ "$repo" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ && "$kind" =~ ^[a-z-]+$ ]] || return 1
	printf '%s/.aidevops/cache/%s/%s\n' "$HOME" "$kind" "${repo//\//__}"
	return 0
}

# Returns 0 when the repo finished a clean pass within the cadence interval.
# A missing, unreadable or future-dated stamp makes the repo due again.
# Args: repo interval now_epoch [pass kind]
_pulse_stale_blocked_repo_fresh() {
	local repo="$1" interval="$2" now_epoch="$3" kind="${4:-stale-blocked-complete}" stamp="" stamp_epoch=""
	stamp=$(_pulse_stale_blocked_repo_stamp "$repo" "$kind") || return 1
	[[ -f "$stamp" ]] || return 1
	stamp_epoch=$(_file_mtime_epoch "$stamp")
	[[ "$stamp_epoch" =~ ^[0-9]+$ && "$now_epoch" =~ ^[0-9]+$ ]] || return 1
	[[ "$now_epoch" -ge "$stamp_epoch" && $((now_epoch - stamp_epoch)) -lt "$interval" ]]
	return $?
}

# GH#34432 regression: with many due repos an even split rounds each share
# down to 0s, so the partial-continuation pass returned partial at once for
# every repo, no repo was ever stamped complete, and all repos stayed due on
# every cycle — leaving the largest backlog one stale-block visit per cycle.
# Give each repo a minimum share (capped at the sweep deadline); repos that
# finish are stamped fresh and drop out, so the due set converges.
# GH#34939: use the previous pass's remaining candidate count as a weight,
# without reordering the rotating queue. Unknown backlogs have weight one.
# Args: now_epoch sweep_deadline weight_left [repo_weight]. Prints deadline.
_pulse_stale_blocked_repo_deadline() {
	local now_epoch="$1" sweep_deadline="$2" repos_left="$3"
	local repo_weight="${4:-1}"
	local min_share="${PULSE_STALE_BLOCKED_MIN_REPO_SECONDS:-5}" share=0 deadline=0
	[[ "$min_share" =~ ^[0-9]+$ ]] || min_share=5
	[[ "$repos_left" =~ ^[1-9][0-9]*$ ]] || repos_left=1
	share=$(((sweep_deadline - now_epoch) * repo_weight / repos_left))
	[[ "$share" -ge "$min_share" ]] || share="$min_share"
	deadline=$((now_epoch + share))
	[[ "$deadline" -le "$sweep_deadline" ]] || deadline="$sweep_deadline"
	printf '%s\n' "$deadline"
	return 0
}

# Bounded, best-effort scheduling hint, never an unblock verdict. Ignore stale
# backlog hints once the stale pass is fresh (only partial continuation is due).
_pulse_stale_blocked_repo_weight() {
	local repo="$1" interval="$2" now_epoch="$3" weight="" partial_page=""
	local file="${HOME}/.aidevops/cache/stale-blocked-weight/${repo//\//__}"
	if ! _pulse_stale_blocked_repo_fresh "$repo" "$interval" "$now_epoch" && [[ -f "$file" ]]; then
		IFS= read -r weight <"$file" 2>/dev/null || true
	fi
	[[ "$weight" =~ ^[1-9][0-9]{0,5}$ ]] || weight=1
	file="${PULSE_PARTIAL_RECONCILE_STATE_DIR:-${HOME}/.aidevops/cache/partial-continuation}/${repo//\//__}"
	if ! _pulse_stale_blocked_repo_fresh "$repo" "$interval" "$now_epoch" partial-continuation-complete && [[ -r "$file" ]]; then
		IFS= read -r partial_page <"$file" || partial_page=""
		partial_page="${partial_page#a}"
		if [[ "$partial_page" =~ ^[1-9][0-9]{0,2}$ && "$partial_page" -gt "$weight" ]]; then
			weight="$partial_page"
		fi
	fi
	printf '%s\n' "$weight"
	return 0
}

# Keep the reconciler's diagnostics in the normal log and persist its remaining
# backlog for the next sweep. Capture only this invocation, never scan a growing
# Pulse log. A missing summary or failed cache write leaves scheduling fail-open.
_pulse_stale_blocked_run_and_measure() {
	local repo="$1" repo_deadline="$2" sweep_deadline="$3" rc=0 diagnostic="" weight=""
	local file="${HOME}/.aidevops/cache/stale-blocked-weight/${repo//\//__}"
	if ! mkdir -p "${file%/*}" 2>/dev/null || ! diagnostic=$(mktemp "${file}.XXXXXX" 2>/dev/null); then
		DER_STALE_BLOCKED_DEADLINE_EPOCH="$repo_deadline" DER_STALE_BLOCKED_STOP_EPOCH="$sweep_deadline" \
			reconcile_stale_blocked_issues "$repo" 2>>"$LOGFILE" || rc=$?
		return "$rc"
	fi
	DER_STALE_BLOCKED_DEADLINE_EPOCH="$repo_deadline" DER_STALE_BLOCKED_STOP_EPOCH="$sweep_deadline" \
		reconcile_stale_blocked_issues "$repo" 2>"$diagnostic" || rc=$?
	cat "$diagnostic" >>"$LOGFILE"
	weight=$(awk '/^\[dependency-reconciler\] stale sweep / {
		pending = visited = prefiltered = 0
		for (i = 1; i <= NF; i++) {
			split($i, field, "=")
			if (field[2] !~ /^[0-9]+$/) continue
			if (field[1] == "pending") pending = field[2]
			if (field[1] == "visited") visited = field[2]
			if (field[1] == "prefiltered_open_blocker") prefiltered = field[2]
		}
		remaining = pending - visited - prefiltered
		print (remaining > 0 ? remaining : 1)
	}' "$diagnostic")
	if [[ "$weight" =~ ^[1-9][0-9]{0,5}$ ]]; then
		printf '%s\n' "$weight" >"$diagnostic" && mv -f "$diagnostic" "$file" 2>/dev/null || true
	fi
	rm -f "$diagnostic"
	return "$rc"
}

# Best effort: a stamp that cannot be written only keeps the repo due.
# Args: repo [pass kind]
_pulse_stale_blocked_repo_mark_complete() {
	local repo="$1" kind="${2:-stale-blocked-complete}" stamp=""
	stamp=$(_pulse_stale_blocked_repo_stamp "$repo" "$kind") || return 0
	mkdir -p "${stamp%/*}" 2>/dev/null || return 0
	touch "$stamp" 2>/dev/null || true
	return 0
}

# Returns 0 when every pass run on this cadence is fresh for the repo.
_pulse_stale_blocked_repo_all_fresh() {
	local repo="$1" interval="$2" now_epoch="$3"
	_pulse_stale_blocked_repo_fresh "$repo" "$interval" "$now_epoch" || return 1
	if declare -F _pm_reconcile_draft_checkpoint_blocks >/dev/null 2>&1; then
		_pulse_stale_blocked_repo_fresh "$repo" "$interval" "$now_epoch" draft-checkpoint-unblock-complete || return 1
	fi
	if declare -F _pm_reconcile_partial_continuations >/dev/null 2>&1; then
		_pulse_stale_blocked_repo_fresh "$repo" "$interval" "$now_epoch" partial-continuation-complete || return 1
	fi
	return 0
}

# Optional passes on the stale-blocked cadence, in run order: "function:stamp kind".
_PULSE_STALE_BLOCKED_OPTIONAL_PASSES="_pm_reconcile_draft_checkpoint_blocks:draft-checkpoint-unblock-complete _pm_reconcile_partial_continuations:partial-continuation-complete"

# GH#36041: seconds to hold back for the due optional passes that run after the
# given stamp kind (all of them when the kind is empty): one minimum pass share
# each, so a pass whose share reaches the sweep deadline leaves time for them.
# Args: repo interval now_epoch [after_kind]. Prints the reserve in seconds.
_pulse_stale_blocked_later_reserve() {
	local repo="$1" interval="$2" now_epoch="$3" after_kind="${4:-}"
	local min_pass="${PULSE_STALE_BLOCKED_MIN_PASS_SECONDS:-${PULSE_STALE_BLOCKED_MIN_REPO_SECONDS:-5}}"
	local reserve=0 pass_spec="" pass_share=0 counting=false
	[[ "$min_pass" =~ ^[0-9]+$ ]] || min_pass=5
	[[ -n "$after_kind" ]] || counting=true
	for pass_spec in $_PULSE_STALE_BLOCKED_OPTIONAL_PASSES; do
		if [[ "$counting" == false ]]; then
			[[ "${pass_spec#*:}" == "$after_kind" ]] && counting=true
			continue
		fi
		declare -F "${pass_spec%%:*}" >/dev/null 2>&1 || continue
		_pulse_stale_blocked_repo_fresh "$repo" "$interval" "$now_epoch" "${pass_spec#*:}" && continue
		pass_share="$min_pass"
		if [[ "${pass_spec#*:}" == partial-continuation-complete ]]; then
			pass_share="${PULSE_PARTIAL_RECONCILE_MIN_SECONDS:-15}"
			[[ "$pass_share" =~ ^[0-9]+$ ]] || pass_share=15
			[[ "$pass_share" -ge "$min_pass" ]] || pass_share="$min_pass"
		fi
		reserve=$((reserve + pass_share))
	done
	printf '%s\n' "$reserve"
	return 0
}

# GH#36041: hold back the due optional passes' shares from the stale pass's
# repo share. The stale pass keeps its own minimum.
# Args: repo repo_deadline interval now_epoch. Prints the stale-pass deadline.
_pulse_stale_blocked_stale_deadline() {
	local repo="$1" repo_deadline="$2" interval="$3" now_epoch="$4"
	local min_repo="${PULSE_STALE_BLOCKED_MIN_REPO_SECONDS:-5}" reserve=0 deadline=0
	[[ "$min_repo" =~ ^[0-9]+$ ]] || min_repo=5
	[[ "$repo_deadline" =~ ^[0-9]+$ && "$now_epoch" =~ ^[0-9]+$ ]] || {
		printf '%s\n' "$repo_deadline"
		return 0
	}
	reserve=$(_pulse_stale_blocked_later_reserve "$repo" "$interval" "$now_epoch")
	deadline=$((repo_deadline - reserve))
	[[ "$deadline" -ge $((now_epoch + min_repo)) ]] || deadline=$((now_epoch + min_repo))
	[[ "$deadline" -le "$repo_deadline" ]] || deadline="$repo_deadline"
	printf '%s\n' "$deadline"
	return 0
}

# GH#38039: log the age of a pass's complete stamp so starvation is visible.
# Args: repo kind now_epoch. Never fails.
_pulse_stale_blocked_log_stamp_age() {
	local repo="$1" kind="$2" now_epoch="$3" stamp="" mtime="" age="never"
	stamp=$(_pulse_stale_blocked_repo_stamp "$repo" "$kind") || return 0
	if [[ -f "$stamp" ]]; then
		mtime=$(_file_mtime_epoch "$stamp")
		[[ "$mtime" =~ ^[0-9]+$ && "$now_epoch" =~ ^[0-9]+$ && "$now_epoch" -ge "$mtime" ]] && age=$((now_epoch - mtime))
	fi
	echo "[pulse-wrapper] stale-blocked sweep: ${kind%-complete} pass due for ${repo}: complete_stamp_age_s=${age}" >>"$LOGFILE"
	return 0
}

# GH#38039: hard stop for the stale pass: the sweep deadline minus the due
# optional passes' reserve, never earlier than its own deadline (so it keeps its
# share) and never later than the sweep deadline.
# Args: repo stale_deadline sweep_deadline interval now_epoch. Prints the stop epoch.
_pulse_stale_blocked_stale_stop() {
	local repo="$1" stale_deadline="$2" sweep_deadline="$3" interval="$4" now_epoch="$5"
	local reserve=0 stop=0
	[[ "$stale_deadline" =~ ^[0-9]+$ && "$sweep_deadline" =~ ^[0-9]+$ ]] || {
		printf '%s\n' "$sweep_deadline"
		return 0
	}
	reserve=$(_pulse_stale_blocked_later_reserve "$repo" "$interval" "$now_epoch")
	stop=$((sweep_deadline - reserve))
	[[ "$stop" -ge "$stale_deadline" ]] || stop="$stale_deadline"
	[[ "$stop" -le "$sweep_deadline" ]] || stop="$sweep_deadline"
	printf '%s\n' "$stop"
	return 0
}

# GH#36041: the stale sweep stops at the repo deadline, so a later pass given
# that same deadline found it already expired. It spent its listing reads,
# returned partial before its first candidate, and never completed on large
# repos. Each optional pass gets at least its own minimum share; beyond that it
# leaves the later passes' reserve, and never runs past the sweep deadline.
# Args: repo_deadline sweep_deadline now_epoch [later_reserve]. Prints the deadline.
_pulse_stale_blocked_pass_deadline() {
	local repo_deadline="$1" sweep_deadline="$2" now_epoch="$3" later_reserve="${4:-0}"
	local min_share="${PULSE_STALE_BLOCKED_MIN_PASS_SECONDS:-${PULSE_STALE_BLOCKED_MIN_REPO_SECONDS:-5}}"
	local deadline="" floor=0 cap=0
	[[ "$min_share" =~ ^[0-9]+$ ]] || min_share=5
	[[ "$later_reserve" =~ ^[0-9]+$ ]] || later_reserve=0
	floor=$((now_epoch + min_share))
	deadline="$repo_deadline"
	[[ "$deadline" =~ ^[0-9]+$ ]] || deadline=0
	[[ "$deadline" -ge "$floor" ]] || deadline="$floor"
	cap=$((sweep_deadline - later_reserve))
	[[ "$cap" -ge "$floor" ]] || cap="$floor"
	[[ "$deadline" -le "$cap" ]] || deadline="$cap"
	[[ "$deadline" -le "$sweep_deadline" ]] || deadline="$sweep_deadline"
	printf '%s\n' "$deadline"
	return 0
}

# Run one optional cadence pass when its function is loaded and its stamp is
# stale. A clean pass stamps its own kind. Once the sweep deadline has passed,
# the pass is deferred without any GitHub read. The pass receives its deadline
# and the sweep deadline as a hard stop (passes may ignore the third argument).
# Args: function stamp_kind repo repo_deadline sweep_deadline interval now_epoch
# Returns: 0 when skipped or complete, DER_SWEEP_PARTIAL when deferred, else
#          the pass exit code
_pulse_stale_blocked_optional_pass() {
	local pass_fn="$1" kind="$2" repo="$3" repo_deadline="$4" sweep_deadline="$5" interval="$6" now_epoch="$7"
	local pass_rc=0 pass_now="" pass_deadline="" later_reserve=0
	declare -F "$pass_fn" >/dev/null 2>&1 || return 0
	_pulse_stale_blocked_repo_fresh "$repo" "$interval" "$now_epoch" "$kind" && return 0
	[[ "$sweep_deadline" =~ ^[0-9]+$ ]] || sweep_deadline="$repo_deadline"
	pass_now=$(date +%s 2>/dev/null) || pass_now="$sweep_deadline"
	[[ "$pass_now" =~ ^[0-9]+$ ]] || pass_now="$sweep_deadline"
	if [[ "$pass_now" -ge "$sweep_deadline" ]]; then
		echo "[pulse-wrapper] stale-blocked sweep: ${kind%-complete} pass deferred for ${repo}: sweep deadline reached (GH#36041)" >>"$LOGFILE"
		return "${DER_SWEEP_PARTIAL:-3}"
	fi
	_pulse_stale_blocked_log_stamp_age "$repo" "$kind" "$pass_now"
	later_reserve=$(_pulse_stale_blocked_later_reserve "$repo" "$interval" "$now_epoch" "$kind")
	if [[ "$kind" == partial-continuation-complete ]]; then
		local partial_min="${PULSE_PARTIAL_RECONCILE_MIN_SECONDS:-15}"
		[[ "$partial_min" =~ ^[0-9]+$ ]] || partial_min=15
		pass_deadline=$(PULSE_STALE_BLOCKED_MIN_PASS_SECONDS="$partial_min" _pulse_stale_blocked_pass_deadline "$repo_deadline" "$sweep_deadline" "$pass_now" "$later_reserve")
	else
		pass_deadline=$(_pulse_stale_blocked_pass_deadline "$repo_deadline" "$sweep_deadline" "$pass_now" "$later_reserve")
	fi
	"$pass_fn" "$repo" "$pass_deadline" "$sweep_deadline" 2>>"$LOGFILE" || pass_rc=$?
	[[ "$pass_rc" -eq 0 ]] && _pulse_stale_blocked_repo_mark_complete "$repo" "$kind"
	return "$pass_rc"
}

# Run the due passes for one repo within its deadline. The stale-blocked sweep
# runs first: dependency unblocking feeds dispatch directly, while the GH#34432
# partial-continuation revisit reads a paginated timeline per in-review issue
# and, run first, consumed whole shares (large repos logged visited=0). Each
# pass keeps its own stamp, so one pass's remaining pages (rc 3) never hide the
# other's completion; previously every repo with a full in-review page stayed
# partial forever (fresh_repos=0). GH#36028: the draft-checkpoint unblock pass
# runs second; it costs one REST read when no blocked auto-dispatch issue exists.
# GH#36041: the stale pass leaves time for the due later passes, and each of
# them gets its own minimum share (_pulse_stale_blocked_stale_deadline,
# _pulse_stale_blocked_pass_deadline) rather than the stale pass's leftovers.
# Args: repo repo_deadline sweep_deadline interval now_epoch
# Returns: 0 when all passes are complete, DER_SWEEP_PARTIAL when any pass needs
#          more time, another non-zero code when a pass failed (failure wins)
_pulse_stale_blocked_sweep_repo() {
	local repo="$1" repo_deadline="$2" sweep_deadline="$3" interval="$4" now_epoch="$5"
	local partial_rc="${DER_SWEEP_PARTIAL:-3}" rc=0 pass_rc=0 pass_spec="" stale_deadline="" stale_stop=""
	if ! _pulse_stale_blocked_repo_fresh "$repo" "$interval" "$now_epoch"; then
		stale_deadline=$(_pulse_stale_blocked_stale_deadline "$repo" "$repo_deadline" "$interval" "$now_epoch")
		# GH#38039: the hard stop must keep the later passes' reserve; handing
		# over sweep_deadline let an overrunning stale pass consume it.
		stale_stop=$(_pulse_stale_blocked_stale_stop "$repo" "$stale_deadline" "$sweep_deadline" "$interval" "$now_epoch")
		_pulse_stale_blocked_run_and_measure "$repo" "$stale_deadline" "$stale_stop" || pass_rc=$?
		if [[ "$pass_rc" -eq 0 ]]; then
			_pulse_stale_blocked_repo_mark_complete "$repo"
		else
			rc="$pass_rc"
		fi
	fi
	for pass_spec in $_PULSE_STALE_BLOCKED_OPTIONAL_PASSES; do
		pass_rc=0
		_pulse_stale_blocked_optional_pass "${pass_spec%%:*}" "${pass_spec#*:}" \
			"$repo" "$repo_deadline" "$sweep_deadline" "$interval" "$now_epoch" || pass_rc=$?
		if [[ "$pass_rc" -ne 0 ]] && [[ "$rc" -eq 0 || "$rc" -eq "$partial_rc" ]]; then
			rc="$pass_rc"
		fi
	done
	return "$rc"
}

# GH#38104: release this device's own expired checkpoint claims straight from the
# device-local ledger. Cost is O(own expired claims) with no repo scan and no
# dependency on the shared stage deadline beyond a small floor; an empty or
# unexpired ledger makes no GitHub reads. GH#38144: runs as its own critical
# `checkpoint_ledger_sweep` stage, so a budget deferral of the deferrable
# stale_blocked_reconcile stage can no longer strand an expired own claim.
_pulse_sweep_checkpoint_ledger() {
	local claim_ledger="${AIDEVOPS_CHECKPOINT_CLAIM_LEDGER:-${HOME}/.aidevops/state/checkpoint-claims.jsonl}"
	[[ -s "$claim_ledger" && -x "${SCRIPT_DIR}/dispatch-claim-helper.sh" ]] || return 0
	"${SCRIPT_DIR}/dispatch-claim-helper.sh" sweep-checkpoint-ledger "$(($(date +%s) + ${PULSE_CHECKPOINT_LEDGER_SWEEP_SECONDS:-30}))" >>"${LOGFILE:-/dev/null}" 2>&1 || true
	return 0
}

_pulse_stale_claim_deadline() {
	local now_epoch="$1" sweep_deadline="$2" ready_min="${PULSE_STALE_BLOCKED_READY_MIN_SECONDS:-15}"
	local claim_deadline=$((now_epoch + (sweep_deadline - now_epoch) / 2))
	[[ "$ready_min" =~ ^[0-9]+$ ]] || ready_min=15
	[[ "$claim_deadline" -le $((sweep_deadline - ready_min)) ]] || claim_deadline=$((sweep_deadline - ready_min))
	printf '%s\n' "$claim_deadline"
	return 0
}

# Fallback rotation (claims predating the ledger): revisited even when the
# stale-blocked cadence is fresh, as their issue is normally not blocked.
# Args: repos_json. Returns 1 only when no deadline can be computed.
_pulse_stale_blocked_claim_fallback() {
	local repos_json="$1" repo_slug="" sweep_deadline="" now_epoch="" claim_deadline=""
	local claim_repos=() claim_index=0 claim_start=0 claim_position=0
	local claim_cursor="${HOME}/.aidevops/cache/checkpoint-claim-next-repo"
	declare -F _pdcu_sweep_expired_claims >/dev/null 2>&1 || return 0
	sweep_deadline=$(_pulse_stale_blocked_sweep_deadline) || return 1
	now_epoch=$(date +%s) || return 1
	claim_deadline=$(_pulse_stale_claim_deadline "$now_epoch" "$sweep_deadline")
	while IFS= read -r repo_slug; do
		[[ -n "$repo_slug" ]] && claim_repos+=("$repo_slug")
	done < <(_pulse_stale_blocked_pulse_repos "$repos_json")
	[[ ! -f "$claim_cursor" ]] || IFS= read -r claim_start <"$claim_cursor" || claim_start=0
	[[ "$claim_start" =~ ^[0-9]{1,9}$ ]] || claim_start=0
	for ((claim_index = 0; claim_index < ${#claim_repos[@]}; claim_index++)); do
		now_epoch=$(date +%s) || break
		[[ "$now_epoch" -lt "$claim_deadline" ]] || break
		claim_position=$(((claim_start + claim_index) % ${#claim_repos[@]}))
		_pdcu_cursor_write "$claim_cursor" "$(((claim_position + 1) % ${#claim_repos[@]}))"
		_pdcu_sweep_expired_claims "${claim_repos[claim_position]}" "$claim_deadline" || true
	done
	return 0
}

_pulse_reconcile_stale_blocked_if_due() {
	[[ "${AIDEVOPS_SKIP_STALE_BLOCKED_RECONCILE:-0}" == "1" ]] && return 0
	local sentinel="${HOME}/.aidevops/cache/pulse-stale-blocked-reconcile-last-run"
	local interval="${PULSE_STALE_BLOCKED_RECONCILE_INTERVAL:-1800}"
	local now_epoch="" stamp_epoch="" age_s="" repos_json="${REPOS_JSON:-${HOME}/.config/aidevops/repos.json}"
	local repo_slug="" failures=0 partial=0 rc=0 index=0 repo_count=0 sweep_deadline="" repo_deadline="" start_offset=0 position=0
	local partial_rc="${DER_SWEEP_PARTIAL:-3}" due_count=0 fresh=0 weight=0 weight_left=0
	local next_repo_file="${HOME}/.aidevops/cache/pulse-stale-blocked-next-repo"
	local repos=() due=() weights=() ready_unused=0 partial_unused=0
	[[ "$interval" =~ ^[0-9]+$ ]] || interval=1800
	[[ -f "$repos_json" ]] || return 0
	_pulse_stale_blocked_claim_fallback "$repos_json" || return 0
	# GH#38680: ready dependants first, every cycle, independent of the cadence.
	ready_unused=$(_pulse_stale_blocked_run_ready_lane "$repos_json") || ready_unused=0
	# GH#39948: then stranded merged partials, also every cycle.
	partial_unused=$(_pulse_partial_continuation_lane "$repos_json") || partial_unused=0
	if [[ -f "$sentinel" ]]; then
		now_epoch=$(date +%s 2>/dev/null) || return 0
		stamp_epoch=$(_file_mtime_epoch "$sentinel")
		age_s=$((now_epoch - ${stamp_epoch:-0}))
		[[ "$age_s" -ge "$interval" ]] || return 0
	fi
	mkdir -p "${sentinel%/*}" 2>/dev/null || return 0
	while IFS= read -r repo_slug; do
		[[ -n "$repo_slug" ]] && repos+=("$repo_slug")
	done < <(_pulse_stale_blocked_pulse_repos "$repos_json")
	repo_count="${#repos[@]}"
	sweep_deadline=$(PULSE_STALE_BLOCKED_READY_RESERVE_S="$ready_unused" \
		PULSE_PARTIAL_CONTINUATION_RESERVE_S="$partial_unused" _pulse_stale_blocked_sweep_deadline) || return 0
	# Each due repo gets a backlog-weighted share of the remaining budget; unused time
	# rolls forward, and each repo's cursor resumes partial passes. Once the
	# sweep deadline passes, remaining due repos are deferred as partial rather
	# than started. The persisted next-repo position advances before each
	# start, so a deferred or killed sweep begins with the next repo in line.
	if [[ -f "$next_repo_file" ]]; then
		IFS= read -r start_offset <"$next_repo_file" 2>/dev/null || true
	fi
	[[ "$start_offset" =~ ^[0-9]+$ ]] || start_offset=0
	[[ "$repo_count" -gt 0 ]] && start_offset=$((start_offset % repo_count))
	# t18663: a repo with a clean pass inside the interval is not re-listed.
	# Only partial, failed or never-swept repos share the budget, so one large
	# resumable backlog no longer makes every repo re-list on every cycle.
	now_epoch=$(date +%s 2>/dev/null) || now_epoch=0
	for ((index = 0; index < repo_count; index++)); do
		position=$(((start_offset + index) % repo_count))
		if _pulse_stale_blocked_repo_all_fresh "${repos[position]}" "$interval" "$now_epoch"; then
			fresh=$((fresh + 1))
			continue
		fi
		due+=("$position")
		weight=$(_pulse_stale_blocked_repo_weight "${repos[position]}" "$interval" "$now_epoch")
		weights+=("$weight")
		weight_left=$((weight_left + weight))
	done
	due_count="${#due[@]}"
	for ((index = 0; index < due_count; index++)); do
		now_epoch=$(date +%s 2>/dev/null) || now_epoch="$sweep_deadline"
		if [[ "$now_epoch" -ge "$sweep_deadline" ]]; then
			partial=$((partial + due_count - index))
			break
		fi
		position="${due[index]}"
		printf '%s\n' "$(((position + 1) % repo_count))" >"$next_repo_file" 2>/dev/null || true
		repo_deadline=$(_pulse_stale_blocked_repo_deadline "$now_epoch" "$sweep_deadline" "$weight_left" "${weights[index]}")
		weight_left=$((weight_left - weights[index]))
		rc=0
		# GH#34432: this bounded per-repo cadence also revisits partial merges
		# whose lease was still live at merge time. Only a clean, complete pass
		# stamps its own cadence; partial and failed passes stay due.
		_pulse_stale_blocked_sweep_repo "${repos[position]}" "$repo_deadline" \
			"$sweep_deadline" "$interval" "$now_epoch" || rc=$?
		if [[ "$rc" -eq "$partial_rc" ]]; then
			partial=$((partial + 1))
		elif [[ "$rc" -ne 0 ]]; then
			failures=$((failures + 1))
		fi
	done
	# The cadence sentinel marks a complete traversal; partial passes resume
	# on the next cycle instead of waiting a full interval.
	if [[ "$partial" -eq 0 ]]; then
		touch "$sentinel" 2>/dev/null || true
	fi
	echo "[pulse-wrapper] stale-blocked reconciliation completed failures=${failures} partial_repos=${partial} repos=${repo_count} fresh_repos=${fresh} cadence=${interval}s" >>"$LOGFILE"
	return 0
}
