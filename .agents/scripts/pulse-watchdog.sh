#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# pulse-watchdog.sh — Pulse watchdog — child-process guard, per-command/stage timeouts, progress/idle checks, watchdog runner.
#
# Extracted from pulse-wrapper.sh in Phase 3 of the phased decomposition
# (parent: GH#18356, plan: todo/plans/pulse-wrapper-decomposition.md §6).
#
# This module is sourced by pulse-wrapper.sh. It MUST NOT be executed
# directly — it relies on the orchestrator having sourced:
#   shared-constants.sh
#   worker-lifecycle-common.sh
# and having defined all PULSE_* configuration constants and mutable
# _PULSE_HEALTH_* counters in the bootstrap section.
#
# Functions in this module (in source order):
#   - guard_child_processes
#   - run_cmd_with_timeout
#   - run_stage_with_timeout
#   - _watchdog_check_progress
#   - _watchdog_check_idle
#   - _check_watchdog_conditions
#   - _run_pulse_watchdog
#
# This is a pure move from pulse-wrapper.sh. The function bodies are
# byte-identical to their pre-extraction form. Any change must go in a
# separate follow-up PR after the full decomposition (Phase 12) lands.

# Include guard — prevent double-sourcing.
[[ -n "${_PULSE_WATCHDOG_LOADED:-}" ]] && return 0
_PULSE_WATCHDOG_LOADED=1

# GH#21842: Watchdog informational log — separate from $LOGFILE which the
# byte-delta progress monitor reads. Writing watchdog status messages back
# to $LOGFILE is the t3058-class self-write anti-pattern: it shows up as
# log growth on the next 60s poll, evaluates as 'progress', resets the
# stall counter, and silently delays stall detection by one poll interval
# per stall cycle. Route these writes to a sibling file the monitor never
# reads so the progress signal stays clean.
PULSE_WATCHDOG_LOG="${PULSE_WATCHDOG_LOG:-${HOME}/.aidevops/logs/pulse-watchdog.log}"
# t3071 / t3089: Canonical lifecycle log for progress/idle resume markers —
# same log used by worker-activity-watchdog.sh. Lifecycle markers belong here,
# not in PULSE_WATCHDOG_LOG, so they land alongside other lifecycle events and
# remain invisible to the byte-delta progress monitor. Mirrors the LIFECYCLE_LOG
# variable in worker-activity-watchdog.sh:93 (t3058 fix pattern).
LIFECYCLE_LOG="${LIFECYCLE_LOG:-${HOME}/.aidevops/logs/pulse-dispatch.log}"

#######################################
# Process guard: kill child processes exceeding RSS or runtime limits (t1398)
#
# Scans all child processes of the current pulse (and their descendants)
# for resource violations. ShellCheck processes get stricter limits due
# to their known exponential expansion risk (see t1398.2).
#
# This is a secondary defense — the primary defense is the hardened
# ShellCheck invocation (no -x, --norc, per-file timeout, ulimit -v).
# This guard catches any ShellCheck process that escapes those limits.
#
# Called from the watchdog loop inside run_pulse() every 60s.
#
# Arguments:
#   $1 - (optional) PID of the primary pulse process to exempt from
#        CHILD_RUNTIME_LIMIT (governed by PULSE_STALE_THRESHOLD instead)
# Returns: 0 always (best-effort, never breaks the pulse)
#######################################
guard_child_processes() {
	local pulse_pid="${1:-}"
	local killed=0
	local total_freed_mb=0

	# Get all descendant PIDs of the current shell process.
	# Use 'command' (full command line) instead of 'comm' (basename only)
	# so that patterns like 'node.*opencode' can match. (CodeRabbit review)
	local descendants
	descendants=$(ps -eo pid,ppid,rss,etime,command | awk -v parent=$$ '
		BEGIN { pids[parent]=1 }
		{ if ($2 in pids) { pids[$1]=1; print $0 } }
	') || return 0

	while IFS= read -r line; do
		[[ -z "$line" ]] && continue

		# Fields from ps -eo pid,ppid,rss,etime,command
		# command is last and may contain spaces — read captures the rest
		local pid _ppid rss etime cmd_full
		read -r pid _ppid rss etime cmd_full <<<"$line"

		# Validate numeric fields
		[[ "$pid" =~ ^[0-9]+$ ]] || continue
		[[ "$rss" =~ ^[0-9]+$ ]] || rss=0

		local age_seconds
		age_seconds=$(_get_process_age "$pid")

		# Extract basename for limit selection (e.g., /usr/bin/shellcheck → shellcheck)
		local cmd_base="${cmd_full%% *}"
		cmd_base="${cmd_base##*/}"

		# Determine limits: ShellCheck gets stricter limits
		local rss_limit="$CHILD_RSS_LIMIT_KB"
		local runtime_limit="$CHILD_RUNTIME_LIMIT"
		if [[ "$cmd_base" == "shellcheck" ]]; then
			rss_limit="$SHELLCHECK_RSS_LIMIT_KB"
			runtime_limit="$SHELLCHECK_RUNTIME_LIMIT"
		fi

		local violation=""
		if [[ "$rss" -gt "$rss_limit" ]]; then
			local rss_mb=$((rss / 1024))
			local limit_mb=$((rss_limit / 1024))
			violation="RSS ${rss_mb}MB > ${limit_mb}MB limit"
		elif [[ -n "$pulse_pid" && "$pid" == "$pulse_pid" ]]; then
			# Primary pulse process — runtime governed by PULSE_STALE_THRESHOLD,
			# not CHILD_RUNTIME_LIMIT. Skip runtime check but keep RSS check.
			:
		elif [[ -n "${_PULSE_ROUTINES_TICKER_PID:-}" && "$pid" == "$_PULSE_ROUTINES_TICKER_PID" ]]; then
			# Cycle-owned routines ticker (GH#37914) lives as long as the
			# cycle. Skip runtime check but keep RSS check.
			:
		elif [[ "$age_seconds" -gt "$runtime_limit" ]]; then
			violation="runtime ${age_seconds}s > ${runtime_limit}s limit"
		fi

		if [[ -n "$violation" ]]; then
			local rss_mb=$((rss / 1024))
			# Sanitise cmd_base before logging to prevent log injection via
			# crafted process names containing control characters. (GH#2892)
			local safe_cmd_base
			safe_cmd_base=$(_sanitize_log_field "$cmd_base")
			# t3056 / GH#21781: Structured lifecycle line for kill-reason telemetry
			printf '[lifecycle] worker_killed pid=%s reason=process_guard_%s trigger_age=%ss session=pulse ts=%s\n' \
				"$pid" "$safe_cmd_base" "$age_seconds" \
				"$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
				>>"${LOGFILE:-/dev/null}" 2>/dev/null || true
			echo "[pulse-wrapper] Process guard: killing PID $pid ($safe_cmd_base) — $violation" >>"$LOGFILE"
			_kill_tree "$pid" || true
			sleep 1
			if kill -0 "$pid" 2>/dev/null; then
				_force_kill_tree "$pid" || true
			fi
			killed=$((killed + 1))
			total_freed_mb=$((total_freed_mb + rss_mb))
		fi
	done <<<"$descendants"

	if [[ "$killed" -gt 0 ]]; then
		echo "[pulse-wrapper] Process guard: killed $killed process(es), freed ~${total_freed_mb}MB" >>"$LOGFILE"
	fi
	return 0
}

#######################################
# Run a command with a per-call timeout (t1482)
#
# Lighter than run_stage_with_timeout — no logging, no stage semantics.
# Designed for sub-helpers inside prefetch_state that can hang on gh API
# calls. Kills the entire process group on timeout.
#
# Arguments:
#   $1 - timeout in seconds
#   $2..N - command and arguments
#
# Returns:
#   0   - command completed successfully
#   124 - command timed out and was killed
#   else- command exit code
#######################################
run_cmd_with_timeout() {
	local timeout_secs="$1"
	shift
	[[ "$timeout_secs" =~ ^[0-9]+$ ]] || timeout_secs=60

	"$@" &
	local cmd_pid=$!

	local elapsed=0
	while kill -0 "$cmd_pid" 2>/dev/null; do
		if [[ "$elapsed" -ge "$timeout_secs" ]]; then
			_kill_tree "$cmd_pid" || true
			sleep 1
			if kill -0 "$cmd_pid" 2>/dev/null; then
				_force_kill_tree "$cmd_pid" || true
			fi
			wait "$cmd_pid" 2>/dev/null || true
			return 124
		fi
		sleep 2
		elapsed=$((elapsed + 2))
	done

	wait "$cmd_pid"
	return $?
}

#######################################
# Run a stage with a wall-clock timeout
#
# Arguments:
#   $1 - stage name (for logs)
#   $2 - timeout seconds
#   $3... - command/function to execute
#
# Exit codes:
#   0   - stage completed successfully
#   124 - stage timed out and was killed
#   else- stage exited with command exit code
#######################################
# Return the remaining cycle budget after a finalisation reserve. Missing or
# invalid clocks/configuration fail open so standalone routines retain their
# existing timeout behaviour. Pass 0 for admission checks that own a reserve.
#
# t19364: a worker-exit refill-only run holds the dispatch lock (not the
# instance lock) for its whole drain, and the
# cycle's dispatch stages skip while it does. A fixed clock there ended most
# rounds at the candidate admission reserve with slots free, then paid a fresh
# census next pass. Its lease is that lock with a fresh heartbeat: candidate
# admission refreshes it and contenders reclaim it past the same ceiling.
# Round top-ups and refill passes keep their own bounds.
_pulse_dispatch_lock_lease_active() {
	local lockdir="" heartbeat="" ceiling="${PULSE_LOCK_MAX_AGE_S:-1800}" epoch_now=""
	[[ "${PULSE_REFILL_ONLY:-0}" == 1 && "${_LOCK_OWNED:-false}" != true ]] || return 1
	declare -F pulse_dispatch_lock_still_owned >/dev/null 2>&1 || return 1
	declare -F pulse_dispatch_lockdir >/dev/null 2>&1 || return 1
	pulse_dispatch_lock_still_owned || return 1
	lockdir=$(pulse_dispatch_lockdir) || return 1
	read -r heartbeat 2>/dev/null <"${lockdir}/heartbeat_epoch" || return 1
	[[ "$heartbeat" =~ ^[1-9][0-9]*$ && "$ceiling" =~ ^[1-9][0-9]*$ ]] || return 1
	epoch_now=$(date +%s) || return 1
	((heartbeat <= epoch_now && epoch_now - heartbeat <= ceiling)) || return 1
	return 0
}

# A dispatch lease is elastic only for the actual instance owner, or for a
# split-lock refill-only run that owns the dispatch lock (t19364). Standalone
# routines and housekeeping keep their bounded cycle semantics.
_pulse_dispatch_lease_active() {
	local owner="" heartbeat="" now="" ceiling="${PULSE_LOCK_MAX_AGE_S:-1800}"
	[[ "${PULSE_ELASTIC_DISPATCH_ENABLED:-1}" == 1 && -n "${LOCKDIR:-}" ]] || return 1
	_pulse_dispatch_lock_lease_active && return 0
	# Silence stderr before opening: after lock release (supervisor phase) the
	# lock files are absent and `<file 2>/dev/null` would still log the error.
	read -r owner 2>/dev/null <"${LOCKDIR}/pid" || return 1
	[[ "$owner" == "$$" ]] && kill -0 "$owner" 2>/dev/null || return 1
	read -r heartbeat 2>/dev/null <"${LOCKDIR}/supervisor_heartbeat_epoch" || return 1
	[[ "$heartbeat" =~ ^[1-9][0-9]*$ && "$ceiling" =~ ^[1-9][0-9]*$ ]] || return 1
	now=$(date +%s) || return 1
	((heartbeat <= now && now - heartbeat <= ceiling)) || return 1
	return 0
}

_pulse_cycle_remaining_seconds() {
	if [[ "${_PULSE_ELASTIC_DISPATCH:-0}" == 1 ]] && _pulse_dispatch_lease_active; then
		return 1 # No fixed deadline; candidate watchdogs and quota gates still apply.
	fi
	local reserve="${1:-${AIDEVOPS_PULSE_CYCLE_FINALISE_RESERVE_S:-90}}"
	local start="${PULSE_START_EPOCH:-}" stale="${PULSE_STALE_THRESHOLD:-}"
	local lock="${PULSE_LOCK_MAX_AGE_S:-1800}" now=""
	# GH#38747: inside a fused stage the exhausted cycle clock would cap the
	# stage's own work to nothing; its grant (already inside the lock lease
	# minus the finalisation reserve) is the budget instead.
	if [[ "${PULSE_STAGE_FUSE_DEADLINE_EPOCH:-}" =~ ^[1-9][0-9]*$ ]]; then
		now=$(date +%s 2>/dev/null) || return 1
		[[ "$now" =~ ^[0-9]+$ ]] || return 1
		printf '%s\n' "$((PULSE_STAGE_FUSE_DEADLINE_EPOCH - now))"
		return 0
	fi
	[[ "$reserve" =~ ^[0-9]+$ && "$start" =~ ^[0-9]+$ &&
		"$stale" =~ ^[1-9][0-9]*$ && "$lock" =~ ^[1-9][0-9]*$ ]] || return 1
	now=$(date +%s 2>/dev/null) || return 1
	[[ "$now" =~ ^[0-9]+$ && "$now" -ge "$start" ]] || return 1
	[[ "$lock" -lt "$stale" ]] && stale="$lock"
	printf '%s\n' "$((start + stale - now - reserve))"
	return 0
}

# GH#37811: report whether the main dispatch round can no longer be admitted
# this cycle, using the round's own admission plan (full, bounded or skip).
# The cycle clock only moves forward, so a skip now stays a skip. Without the
# dispatch library or a cycle clock the plan is unknown; report admittable so
# callers keep the GH#37051 reserve.
# Returns: 0 when the round would be skipped, 1 otherwise
_pulse_main_dispatch_round_unadmittable() {
	local plan=""
	declare -F _dispatch_round_budget_plan >/dev/null 2>&1 || return 1
	declare -F _dispatch_round_plan_skips >/dev/null 2>&1 || return 1
	plan=$(_dispatch_round_budget_plan before 2>/dev/null) || return 1
	_dispatch_round_plan_skips "$plan" || return 1
	return 0
}

# GH#38747: once elastic dispatch filled whole cycles, every stage measured
# against the cycle-start clock deferred for 20-28h, including 2-12s stages
# that free slots (reap_orphan_workers) and delete ghost CI runs
# (stale_queued_runs). A named stage whose last start is older than
# AIDEVOPS_PULSE_STAGE_STARVATION_S (default 3600) may run once more with a
# short timeout. All such fused stages share AIDEVOPS_PULSE_STAGE_FUSE_BUDGET_S
# (default 300) per cycle, and each must finish inside the owner's lock lease
# (heartbeat + PULSE_LOCK_MAX_AGE_S - reserve), which is the limit contenders
# use before force-reclaiming the lock. Only the instance-lock owner stamps or
# fuses stages; standalone routines and tests are unchanged.
# Store the stage state directory in the named variable (no subshell).
_pulse_stage_state_dir() {
	# Unique name: a local called "dir" would shadow the caller's variable.
	local _pulse_stage_dest="$1"
	printf -v "$_pulse_stage_dest" '%s' "${AIDEVOPS_PULSE_STAGE_STATE_DIR:-${HOME}/.aidevops/.agent-workspace/state/pulse-stages}"
	return 0
}

# Print the owner heartbeat epoch; fails unless this process owns the lock.
_pulse_stage_owner_heartbeat() {
	local owner=""
	local heartbeat=""
	[[ -n "${LOCKDIR:-}" ]] || return 1
	read -r owner 2>/dev/null <"${LOCKDIR}/pid" || return 1
	[[ "$owner" == "$$" ]] || return 1
	read -r heartbeat 2>/dev/null <"${LOCKDIR}/supervisor_heartbeat_epoch" || return 1
	[[ "$heartbeat" =~ ^[1-9][0-9]*$ ]] || return 1
	printf '%s\n' "$heartbeat"
	return 0
}

# Seconds of fused stage time already used by this cycle (0 for other cycles).
_pulse_stage_fuse_spent() {
	local file="$1" pid="" start="" spent=""
	read -r pid start spent 2>/dev/null <"$file" || {
		printf '0\n'
		return 0
	}
	if [[ "$pid" == "$$" && "$start" == "${PULSE_START_EPOCH:-}" && "$spent" =~ ^[0-9]+$ ]]; then
		printf '%s\n' "$spent"
	else
		printf '0\n'
	fi
	return 0
}

# Stamp a named stage's start (lock owner only; dynamic candidate names skip).
_pulse_stage_note_start() {
	local stage="$1" dir=""
	[[ "$stage" =~ ^[a-z][a-z_]*$ ]] || return 0
	_pulse_stage_owner_heartbeat >/dev/null || return 0
	_pulse_stage_state_dir dir
	mkdir -p "$dir" 2>/dev/null || return 0
	date +%s >"${dir}/${stage}.start" 2>/dev/null || true
	rm -f "${dir}/${stage}.first_deferral" 2>/dev/null || true
	return 0
}

# Consume the fuse marker the grant just wrote. Returns 0 only when the marker
# names this process and cycle; any other (stale) marker is discarded, so a
# later normal run is never charged to a fuse budget.
_pulse_stage_fuse_claim() {
	local stage="$1" dir="" pid="" start=""
	[[ "$stage" =~ ^[a-z][a-z_]*$ ]] || return 1
	_pulse_stage_state_dir dir
	[[ -f "${dir}/${stage}.fused" ]] || return 1
	read -r pid start 2>/dev/null <"${dir}/${stage}.fused" || pid=""
	rm -f "${dir}/${stage}.fused"
	[[ "$pid" == "$$" && "$start" == "${PULSE_START_EPOCH:-0}" ]] || return 1
	return 0
}

# Charge a finished fused stage's duration to this cycle's fuse budget.
# Args: stage, seconds, fused flag (1 only for a claimed fuse grant).
_pulse_stage_fuse_finish() {
	local stage="$1" seconds="$2" fused="${3:-0}" dir="" spent=0
	[[ "$fused" == 1 && "$stage" =~ ^[a-z][a-z_]*$ ]] || return 0
	_pulse_stage_state_dir dir
	[[ "$seconds" =~ ^[0-9]+$ ]] || seconds=0
	spent=$(_pulse_stage_fuse_spent "${dir}/fuse-cycle")
	printf '%s %s %s\n' "$$" "${PULSE_START_EPOCH:-0}" "$((spent + seconds))" >"${dir}/fuse-cycle" 2>/dev/null || true
	return 0
}

# Print a fused timeout for a stage the cycle clock would defer.
# Args: stage, requested timeout, effective reserve, optional borrow budget
# (GH#38840: caps the per-cycle fuse budget when lending dispatch reserve),
# optional deferrable starvation bound (GH#39179). With that bound, a stage
# that never started measures it from its first deferral, so a fresh or wiped
# state dir cannot let deferrable stages take the shared slice at once.
# Returns 1 (defer as before) unless the stage has starved and the fuse
# budget and lock lease both leave at least 15s.
_pulse_stage_starvation_fuse() {
	local stage="$1" timeout_seconds="$2" reserve="$3" borrow="${4:-}" deferrable_bound="${5:-}"
	local starvation="${deferrable_bound:-${AIDEVOPS_PULSE_STAGE_STARVATION_S:-3600}}" cap="${AIDEVOPS_PULSE_STAGE_FUSE_TIMEOUT_S:-120}"
	local budget="${AIDEVOPS_PULSE_STAGE_FUSE_BUDGET_S:-300}" ceiling="${PULSE_LOCK_MAX_AGE_S:-1800}"
	local dir=""
	local heartbeat=""
	local now="" last=0 age="never" spent=0 grant=0 note=""
	# A stage nested inside a fused stage stays within its parent's grant.
	[[ -z "${PULSE_STAGE_FUSE_DEADLINE_EPOCH:-}" ]] || return 1
	[[ "$stage" =~ ^[a-z][a-z_]*$ && ! -f "${STOP_FLAG:-/nonexistent}" ]] || return 1
	[[ "$starvation" =~ ^[0-9]+$ && "$cap" =~ ^[0-9]+$ && "$budget" =~ ^[0-9]+$ ]] || return 1
	[[ "$ceiling" =~ ^[1-9][0-9]*$ && "$reserve" =~ ^[0-9]+$ && "$timeout_seconds" =~ ^[0-9]+$ ]] || return 1
	if [[ -n "$borrow" ]]; then
		[[ "$borrow" =~ ^[0-9]+$ ]] || return 1
		((borrow >= budget)) || budget="$borrow"
		note=" reserve_borrow=${borrow}s"
	fi
	heartbeat=$(_pulse_stage_owner_heartbeat) || return 1
	now=$(date +%s) || return 1
	[[ "$now" =~ ^[0-9]+$ ]] || return 1
	_pulse_stage_state_dir dir
	read -r last 2>/dev/null <"${dir}/${stage}.start" || last=0
	[[ "$last" =~ ^[0-9]+$ ]] || last=0
	if ((last == 0)) && [[ -n "$deferrable_bound" ]]; then
		read -r last 2>/dev/null <"${dir}/${stage}.first_deferral" || last=0
		if [[ ! "$last" =~ ^[1-9][0-9]*$ ]]; then
			mkdir -p "$dir" 2>/dev/null && printf '%s\n' "$now" >"${dir}/${stage}.first_deferral" 2>/dev/null
			return 1
		fi
	fi
	((last == 0)) || age="$((now - last))s"
	((last == 0 || now - last >= starvation)) || return 1
	spent=$(_pulse_stage_fuse_spent "${dir}/fuse-cycle")
	grant="$timeout_seconds"
	((grant <= cap)) || grant="$cap"
	((grant <= budget - spent)) || grant=$((budget - spent))
	((grant <= heartbeat + ceiling - reserve - now)) || grant=$((heartbeat + ceiling - reserve - now))
	((grant >= 15)) || return 1
	mkdir -p "$dir" 2>/dev/null || return 1
	printf '%s %s\n' "$$" "${PULSE_START_EPOCH:-0}" >"${dir}/${stage}.fused" 2>/dev/null || return 1
	echo "[pulse-wrapper] Stage starvation fuse: ${stage} last_start_age=${age} timeout=${grant}s fuse_spent=${spent}s${note} (GH#38747)" >>"$LOGFILE"
	printf '%s\n' "$grant"
	return 0
}

# GH#38840: every stage before the main round sees the protected dispatch
# reserve, so the fuse above never reached the orphan reaper, stale queued-run
# cleanup or capacity refresh (35h without a start on a 20-slot runner while
# early dispatch spent each cycle clock). A starved budget-priority "critical"
# stage may borrow up to AIDEVOPS_PULSE_STAGE_RESERVE_BORROW_S (default 120;
# 0 disables) of that reserve per cycle, charged to the shared fuse spend.
# GH#39179: deferrable stages never borrowed, so dirty_pr_sweep went 6 days
# without a start and TODO-only conflicted PRs waited for a human. They now
# borrow the same capped slice after a longer bound,
# AIDEVOPS_PULSE_STAGE_DEFERRABLE_BORROW_STARVATION_S (default 2h, twice the
# critical bound; 0 disables), so starved critical stages win the shared slice
# first. Progress stages, and every stage when the classifier is absent, defer.
# Prints "<borrow budget>" for a critical stage and "<borrow budget>
# <deferrable bound>" for a deferrable one; returns 1 when it may not borrow.
_pulse_stage_reserve_borrow_budget() {
	local stage="$1" borrow="${AIDEVOPS_PULSE_STAGE_RESERVE_BORROW_S:-120}" class=""
	local bound="${AIDEVOPS_PULSE_STAGE_DEFERRABLE_BORROW_STARVATION_S:-7200}"
	[[ "$borrow" =~ ^[1-9][0-9]*$ ]] || return 1
	declare -F _pulse_stage_priority_class >/dev/null 2>&1 || return 1
	class=$(_pulse_stage_priority_class "$stage" 2>/dev/null) || return 1
	case "$class" in
	critical)
		printf '%s\n' "$borrow"
		return 0
		;;
	deferrable) ;;
	*) return 1 ;;
	esac
	[[ "$bound" =~ ^[0-9]{1,9}$ ]] || return 1
	bound=$((10#$bound))
	((bound > 0)) || return 1
	printf '%s %s\n' "$borrow" "$bound"
	return 0
}

# t19074 (GH#38802): the t19015 drain fast exit skips the whole maintenance
# tail, and the fuse above never sees those stages. With hourly bundle
# activations every cycle drained after early dispatch, so stale queued runs,
# the orphan reaper, graph refresh and TODO sync went 6-34h without a start.
# The lock owner stamps each completed tail. A drained cycle whose last tail is
# older than AIDEVOPS_PULSE_DRAIN_TAIL_STARVATION_S (default: the stage
# starvation bound; 0 disables) runs its remaining stages once.
# t19300 (GH#39960): such a cycle no longer exits early, so suppressing its
# dispatch bought no activation latency and left 20-35 min without launches
# (_pulse_drain_suppresses_dispatch, pulse-dispatch-lib.sh). Dispatch continues
# under the override unless AIDEVOPS_PULSE_DRAIN_TAIL_DISPATCH=0.
_pulse_drain_tail_note_complete() {
	local dir=""
	_pulse_stage_owner_heartbeat >/dev/null || return 0
	_pulse_stage_state_dir dir
	mkdir -p "$dir" 2>/dev/null || return 0
	date +%s >"${dir}/maintenance_tail.complete" 2>/dev/null || true
	return 0
}

# t19300: dispatch entries read the verdict from command-substitution
# subshells, where _PULSE_DRAIN_TAIL_OVERRIDE does not reach the parent, so the
# owner records it in its lock directory. Releasing the lock removes the file;
# the owner line keeps a later lock holder from adopting it.
_pulse_drain_tail_verdict_file() {
	printf '%s\n' "${LOCKDIR}/drain_tail_override"
	return 0
}

# Print the recorded verdict (0 or 1) for this lock owner.
_pulse_drain_tail_verdict_read() {
	local line="" owner="" verdict="" file=""
	[[ -n "${LOCKDIR:-}" ]] || return 1
	file=$(_pulse_drain_tail_verdict_file)
	[[ -f "$file" ]] || return 1
	while IFS= read -r line || [[ -n "$line" ]]; do
		case "$line" in
		owner=*) owner="${line#owner=}" ;;
		verdict=*) verdict="${line#verdict=}" ;;
		esac
	done 2>/dev/null <"$file"
	[[ "$owner" == "$$" && "$verdict" =~ ^[01]$ ]] || return 1
	printf '%s\n' "$verdict"
	return 0
}

# Record the verdict; best effort, the in-process cache still applies.
_pulse_drain_tail_verdict_write() {
	local verdict="$1" file="" temporary=""
	file=$(_pulse_drain_tail_verdict_file)
	temporary=$(mktemp "${file}.XXXXXX" 2>/dev/null) || return 0
	if printf 'owner=%s\nverdict=%s\n' "$$" "$verdict" >"$temporary" 2>/dev/null &&
		mv -f "$temporary" "$file" 2>/dev/null; then
		return 0
	fi
	rm -f "$temporary" 2>/dev/null || true
	return 0
}

# Decide once per cycle whether a drained cycle must run its tail.
# Args: $1 - activated bundle (log label)
# Returns: 0 to run the remaining stages, 1 to keep the t19015 fast exit
_pulse_drain_tail_starved() {
	local bundle="$1"
	local bound="${AIDEVOPS_PULSE_DRAIN_TAIL_STARVATION_S:-${AIDEVOPS_PULSE_STAGE_STARVATION_S:-3600}}"
	local dir="" last="" now="" age="never" recorded="" dispatch_note="non-dispatch stages"
	case "${_PULSE_DRAIN_TAIL_OVERRIDE:-}" in
	1) return 0 ;;
	0) return 1 ;;
	esac
	if recorded=$(_pulse_drain_tail_verdict_read); then
		_PULSE_DRAIN_TAIL_OVERRIDE="$recorded"
		[[ "$recorded" == "1" ]] && return 0
		return 1
	fi
	_PULSE_DRAIN_TAIL_OVERRIDE=0
	[[ "$bound" =~ ^[0-9]+$ && "$bound" -gt 0 ]] || return 1
	_pulse_stage_owner_heartbeat >/dev/null || return 1
	now=$(date +%s) || return 1
	_pulse_stage_state_dir dir
	read -r last 2>/dev/null <"${dir}/maintenance_tail.complete" || last=""
	if [[ "$last" =~ ^[1-9][0-9]*$ ]] && ((last <= now)); then
		if ((now - last < bound)); then
			_pulse_drain_tail_verdict_write 0
			return 1
		fi
		age="$((now - last))s ago"
	fi
	_PULSE_DRAIN_TAIL_OVERRIDE=1
	_pulse_drain_tail_verdict_write 1
	[[ "${AIDEVOPS_PULSE_DRAIN_TAIL_DISPATCH:-1}" == "0" ]] || dispatch_note="stages with dispatch (t19300)"
	echo "[pulse-wrapper] Cooperative drain: maintenance tail starved (last completed ${age}, bound ${bound}s); running remaining ${dispatch_note} before activated bundle ${bundle} starts (t19074, GH#38802)" >>"$LOGFILE"
	if declare -F pulse_stats_increment >/dev/null 2>&1; then
		pulse_stats_increment "pulse_drain_tail_starvation_override" 2>/dev/null || true
	fi
	return 0
}

# GH#20025: Append a structured timing record for a finished or timed-out
# stage, and charge a fused stage's duration to the fuse budget (GH#38747).
# Format: ISO-timestamp \t stage_name \t duration_seconds \t exit_code
#         \t cycle_owner_pid \t executor_pid
# Args: stage, duration, status, executor pid, fused flag (default 0).
_pulse_stage_record_timing() {
	local stage_name="$1" duration="$2" status="$3" stage_pid="$4" fused="${5:-0}"
	_pulse_stage_fuse_finish "$stage_name" "$duration" "$fused"
	[[ -n "${PULSE_STAGE_TIMINGS_LOG:-}" ]] || return 0
	printf '%s\t%s\t%d\t%d\t%d\t%d\n' \
		"$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
		"$stage_name" \
		"$duration" \
		"$status" \
		"$$" \
		"$stage_pid" >>"$PULSE_STAGE_TIMINGS_LOG" 2>/dev/null || true
	return 0
}

_pulse_stage_cycle_timeout() {
	local stage_name="$1" timeout_seconds="$2" remaining="" dispatch_reserved=0 fused="" borrow="" deferrable_bound=""
	[[ "${AIDEVOPS_PULSE_STAGE_CYCLE_CLAMP:-1}" == "1" ]] || { printf '%s\n' "$timeout_seconds"; return 0; }
	local reserve="${AIDEVOPS_PULSE_CYCLE_FINALISE_RESERVE_S:-90}"
	local finalise_reserve="$reserve"
	local dispatch_reserve="${_PULSE_MAIN_DISPATCH_RESERVE_S:-0}"
	# GH#37051: every pre-dispatch stage, including nested cleanup and graph
	# work, must leave the main round its enumeration + candidate budget.
	# Dispatch itself shadows this internal reserve, not its admission gates.
	# GH#37811: once the round cannot be admitted, the reserve protects
	# nothing; stages keep only the finalisation reserve instead of deferring.
	if [[ "$reserve" =~ ^[0-9]+$ && "$dispatch_reserve" =~ ^[0-9]+$ && "$dispatch_reserve" -gt "$reserve" ]]; then
		if _pulse_main_dispatch_round_unadmittable; then
			echo "[pulse-wrapper] Stage dispatch reserve released: ${stage_name} main dispatch round cannot be admitted this cycle (GH#37811)" >>"$LOGFILE"
		else
			reserve="$dispatch_reserve"
			dispatch_reserved=1
		fi
	fi
	remaining=$(_pulse_cycle_remaining_seconds "$reserve") || { printf '%s\n' "$timeout_seconds"; return 0; }
	if [[ "$remaining" -lt 15 ]]; then
		# GH#38747: a protected main-dispatch reserve is fused only through the
		# bounded stage borrow (GH#38840, GH#39179). The borrowed grant's lease
		# check keeps just the finalisation reserve: the dispatch reserve is
		# what is being lent.
		if ((dispatch_reserved == 0)); then
			fused=$(_pulse_stage_starvation_fuse "$stage_name" "$timeout_seconds" "$reserve") || fused=""
		elif borrow=$(_pulse_stage_reserve_borrow_budget "$stage_name"); then
			read -r borrow deferrable_bound <<<"$borrow"
			fused=$(_pulse_stage_starvation_fuse "$stage_name" "$timeout_seconds" "$finalise_reserve" "$borrow" "$deferrable_bound") || fused=""
		fi
		if [[ -n "$fused" ]]; then
			printf '%s\n' "$fused"
			return 0
		fi
		echo "[pulse-wrapper] Stage deferred: ${stage_name} cycle budget exhausted" >>"$LOGFILE"
		return 124
	fi
	if [[ "$remaining" -lt "$timeout_seconds" ]]; then
		echo "[pulse-wrapper] Stage cycle budget clamp: ${stage_name} ${timeout_seconds}s -> ${remaining}s" >>"$LOGFILE"
		timeout_seconds="$remaining"
	fi
	printf '%s\n' "$timeout_seconds"
	return 0
}

# GH#43742: caller-local outcome state (never exported) so callers can
# distinguish pre-start cycle deferral from a real watchdog timeout while
# keeping the shared 124 exit-code contract intact.
_pulse_stage_set_outcome() {
	local outcome="$1"
	local duration="${2:-}"
	_PULSE_STAGE_LAST_OUTCOME="$outcome"
	_PULSE_STAGE_LAST_DURATION="$duration"
	return 0
}

run_stage_with_timeout() {
	local stage_name="$1"
	local timeout_seconds="$2"
	shift 2

	_pulse_stage_set_outcome "" ""
	_PULSE_STAGE_LAST_TIMEOUT=""

	if [[ -z "$stage_name" ]] || [[ "$#" -lt 1 ]]; then
		_pulse_stage_set_outcome "invalid_args" 0
		echo "[pulse-wrapper] run_stage_with_timeout: invalid arguments" >>"$LOGFILE"
		return 1
	fi
	[[ "$timeout_seconds" =~ ^[0-9]+$ ]] || timeout_seconds="$PRE_RUN_STAGE_TIMEOUT"
	if [[ "$timeout_seconds" -lt 1 ]]; then
		timeout_seconds=1
	fi
	local cycle_rc=0
	timeout_seconds=$(_pulse_stage_cycle_timeout "$stage_name" "$timeout_seconds") || cycle_rc=$?
	if [[ "$cycle_rc" -ne 0 ]]; then
		_pulse_stage_set_outcome "deferred" 0
		return "$cycle_rc"
	fi
	local fused=0
	_pulse_stage_fuse_claim "$stage_name" && fused=1

	local stage_start
	stage_start=$(date +%s)
	echo "[pulse-wrapper] Stage start: ${stage_name} (timeout ${timeout_seconds}s)" >>"$LOGFILE"
	_pulse_stage_note_start "$stage_name"

	(
		# Background stages inherit the parent's shell state but must never run
		# process-owner EXIT cleanup such as terminal Pulse cycle publication.
		trap - EXIT
		# GH#33957: expose the effective (cycle-clamped) kill deadline so
		# resumable stages can stop cleanly before the watchdog fires.
		export PULSE_STAGE_DEADLINE_EPOCH="$((stage_start + timeout_seconds))"
		# GH#38747: a fused stage's own cycle-clock caps use its grant.
		((fused == 0)) || export PULSE_STAGE_FUSE_DEADLINE_EPOCH="$PULSE_STAGE_DEADLINE_EPOCH"
		"$@"
	) &
	local stage_pid=$!
	_PULSE_STAGE_LAST_TIMEOUT="$timeout_seconds"
	local last_heartbeat=0

	while kill -0 "$stage_pid" 2>/dev/null; do
		local now
		now=$(date +%s)
		local elapsed=$((now - stage_start))
		if [[ "$elapsed" -gt "$timeout_seconds" ]]; then
			# t3056 / GH#21781: Structured lifecycle line for kill-reason telemetry
			printf '[lifecycle] worker_killed pid=%s reason=stage_timeout_%ss trigger_age=%ss session=%s ts=%s\n' \
				"$stage_pid" "$timeout_seconds" "$elapsed" "$stage_name" \
				"$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
				>>"${LOGFILE:-/dev/null}" 2>/dev/null || true
			echo "[pulse-wrapper] Stage timeout: ${stage_name} exceeded ${timeout_seconds}s (pid ${stage_pid})" >>"$LOGFILE"
			_kill_tree "$stage_pid" || true
			sleep 2
			if kill -0 "$stage_pid" 2>/dev/null; then
				_force_kill_tree "$stage_pid" || true
			fi
			wait "$stage_pid" 2>/dev/null || true
			_pulse_stage_record_timing "$stage_name" "$elapsed" 124 "$stage_pid" "$fused"
			_pulse_stage_set_outcome "timeout" "$elapsed"
			return 124
		fi
		# GH#35695: Refresh only while the owner is actively supervising an
		# in-deadline stage. Keep the two-second timeout cadence, but bound
		# health writes to once a minute. Nested/standalone stages fail closed.
		if [[ "$((now - last_heartbeat))" -ge 60 ]]; then
			if declare -F _pulse_cycle_state_stage_heartbeat >/dev/null 2>&1; then
				_pulse_cycle_state_stage_heartbeat || true
			fi
			last_heartbeat="$now"
		fi
		sleep 2
	done

	wait "$stage_pid"
	local stage_status=$?
	local stage_end
	stage_end=$(date +%s)
	local stage_duration=$((stage_end - stage_start))
	_pulse_stage_record_timing "$stage_name" "$stage_duration" "$stage_status" "$stage_pid" "$fused"

	if [[ "$stage_status" -ne 0 ]]; then
		_pulse_stage_set_outcome "failed" "$stage_duration"
		echo "[pulse-wrapper] Stage failed: ${stage_name} exited with ${stage_status} (${stage_duration}s)" >>"$LOGFILE"
		return "$stage_status"
	fi

	_pulse_stage_set_outcome "completed" "$stage_duration"
	echo "[pulse-wrapper] Stage complete: ${stage_name} (${stage_status}, ${stage_duration}s)" >>"$LOGFILE"
	return 0
}

#######################################
# Log per-substage timing to PULSE_STAGE_TIMINGS_LOG and LOGFILE. (GH#21470)
#
# Used inside functions that run under run_stage_with_timeout (i.e. in a
# backgrounded subshell). Captures the elapsed time between a $SECONDS
# snapshot taken before the substage call and the current $SECONDS value.
#
# Usage:
#   local _ss0=$SECONDS
#   some_function
#   _log_substage_timing "substage:parent_name/substage_name" "$_ss0" "$?"
#
# Writes the same TSV format as run_stage_with_timeout so both outer stage
# and substage records land in one log and can be analysed uniformly:
#   ISO-timestamp <TAB> stage_name <TAB> duration_s <TAB> exit_code
#     <TAB> cycle_owner_pid <TAB> executor_pid
#
# Returns: 0 (always — never fails the caller)
#######################################
_pulse_resolve_executor_pid() {
	local executor_pid="$1"
	if [[ -z "$executor_pid" ]]; then
		# Bash 3.2 has no BASHPID and $$ remains the cycle-owner PID inside a
		# subshell. The command-substitution child sees the caller as its PPID.
		executor_pid="$(exec sh -c 'printf "%s" "$PPID"')" || return 1
	fi
	[[ "$executor_pid" =~ ^[1-9][0-9]*$ ]] || return 1
	_PULSE_EXECUTOR_PID="$executor_pid"
	return 0
}

_log_substage_timing() {
	local substage_name="$1"
	local start_secs="${2:-0}"
	local exit_code="${3:-0}"
	local outcome="${4:-}"
	local display_code="$exit_code"
	local duration=$((SECONDS - start_secs))
	local executor_pid=""
	[[ "$outcome" == "skipped" ]] && display_code="skipped"
	[[ "$duration" =~ ^[0-9]+$ ]] || duration=0
	echo "[pulse-wrapper] Substage: ${substage_name} (${display_code}, ${duration}s)" >>"${LOGFILE:-/dev/null}"
	if [[ -n "${PULSE_STAGE_TIMINGS_LOG:-}" ]]; then
		if _pulse_resolve_executor_pid "${BASHPID:-}"; then
			executor_pid="$_PULSE_EXECUTOR_PID"
		else
			executor_pid="unavailable"
		fi
		printf '%s\t%s\t%d\t%d\t%d\t%s\n' \
			"$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
			"$substage_name" \
			"$duration" \
			"$exit_code" \
			"$$" \
			"$executor_pid" >>"$PULSE_STAGE_TIMINGS_LOG" 2>/dev/null || true
	fi
	return 0
}

#######################################
# Run the pulse — with internal watchdog timeout (t1397, t1398, t1398.3, GH#2958)
#
# The pulse runs until opencode exits naturally. A watchdog loop checks
# every 60s for three termination conditions:
#
#   1. Wall-clock timeout (t1397): kills if elapsed > PULSE_STALE_THRESHOLD.
#      This is the hard ceiling — no pulse should ever run longer than this.
#      Raised to 60 min (from 30 min) because quality sweeps across 8+ repos
#      legitimately need more time (GH#2958).
#
#   2. Idle detection (t1398.3): tracks consecutive seconds where the
#      process tree's CPU usage is below PULSE_IDLE_CPU_THRESHOLD. When
#      idle time exceeds PULSE_IDLE_TIMEOUT, the process is killed. This
#      catches the opencode idle-state bug much faster than the wall-clock
#      timeout — typically within 5 minutes of the pulse completing, vs
#      60 minutes for the stale threshold.
#
#   3. Progress detection (GH#2958): tracks whether the log file is growing.
#      If the log file size hasn't changed for PULSE_PROGRESS_TIMEOUT seconds,
#      the process is stuck — producing no output despite running. This catches
#      cases where CPU is nonzero (network I/O wait, spinning) but no actual
#      work is being done. Resets whenever new output appears.
#
# The watchdog also runs guard_child_processes() every 60s to kill any
# child process exceeding RSS or runtime limits (t1398).
#
# Previous design relied on the NEXT launchd invocation's check_dedup()
# to kill stale processes. This failed because launchd StartInterval only
# fires when the previous invocation has exited — and the wrapper blocks
# on `wait`, so the next invocation never starts. The watchdog is now
# internal to the same process that spawned opencode.
#######################################
#######################################
# Check watchdog termination conditions for a single poll iteration (GH#5627)
#
# Evaluates stop flag, wall-clock, progress, and idle conditions.
# Returns the kill reason via stdout (empty if no kill needed).
#
# Arguments (positional — avoids associative arrays for bash 3.2):
#   $1 - opencode_pid
#   $2 - start_epoch
#   $3 - effective_cold_start_timeout
#   $4 - last_log_size (current value)
#   $5 - progress_stall_seconds (current value)
#   $6 - has_seen_progress ("true" or "false")
#   $7 - idle_seconds (current value)
#
# Outputs (3 lines to stdout, read by caller):
#   Line 1: kill_reason (empty string if none)
#   Line 2: updated last_log_size
#   Line 3: updated progress_stall_seconds
#   Line 4: updated has_seen_progress
#   Line 5: updated idle_seconds
#######################################
#######################################
# Check log progress and detect stalls (GH#2958).
# Updates WD_LAST_LOG_SIZE, WD_PROGRESS_STALL_SECONDS,
# WD_HAS_SEEN_PROGRESS, WD_KILL_REASON via dynamic scoping.
# Arguments: $1=effective_cold_start_timeout
#######################################
_watchdog_check_progress() {
	local effective_cold_start_timeout="$1"

	local current_log_size=0
	if [[ -f "$LOGFILE" ]]; then
		current_log_size=$(wc -c <"$LOGFILE" 2>/dev/null || echo "0")
		current_log_size="${current_log_size// /}"
	fi
	[[ "$current_log_size" =~ ^[0-9]+$ ]] || current_log_size=0

	# Log grew — process is making progress
	if [[ "$current_log_size" -gt "$WD_LAST_LOG_SIZE" ]]; then
		WD_HAS_SEEN_PROGRESS=true
		if [[ "$WD_PROGRESS_STALL_SECONDS" -gt 0 ]]; then
			# t3071 / t3089: route to LIFECYCLE_LOG (pulse-dispatch.log), not $LOGFILE
			# or $PULSE_WATCHDOG_LOG. This is a lifecycle marker — it belongs alongside
			# other per-issue lifecycle events. Writing to $LOGFILE is the t3058-class
			# self-write anti-pattern: the byte-delta monitor would see the write as
			# progress on the next poll and falsely reset the stall counter.
			# Style-guide contract: shell-style-guide.md "Watchdog self-write anti-pattern".
			echo "[pulse-watchdog] Progress resumed after ${WD_PROGRESS_STALL_SECONDS}s stall (log grew by $((current_log_size - WD_LAST_LOG_SIZE)) bytes)" >>"$LIFECYCLE_LOG" 2>/dev/null || true
		fi
		WD_LAST_LOG_SIZE="$current_log_size"
		WD_PROGRESS_STALL_SECONDS=0
		return 0
	fi

	# Log hasn't grown — increment stall counter
	WD_PROGRESS_STALL_SECONDS=$((WD_PROGRESS_STALL_SECONDS + 60))
	local progress_timeout="$PULSE_PROGRESS_TIMEOUT"
	if [[ "$WD_HAS_SEEN_PROGRESS" == false ]]; then
		progress_timeout="$effective_cold_start_timeout"
	fi

	if [[ "$WD_PROGRESS_STALL_SECONDS" -lt "$progress_timeout" ]]; then
		return 0
	fi

	# t3060: Enum prefix (UPPERCASE_CLASS:prose) replaces prose substring matching
	# in the classifier below. Refactoring the prose body cannot silently break
	# the classifier — only an explicit prefix change can.
	if [[ "$WD_HAS_SEEN_PROGRESS" == false ]]; then
		WD_KILL_REASON="COLD_START_TIMEOUT:Pulse cold-start stalled for ${WD_PROGRESS_STALL_SECONDS}s — no first output (log size: ${current_log_size} bytes, threshold: ${effective_cold_start_timeout}s)"
	else
		WD_KILL_REASON="PROGRESS_TIMEOUT:Pulse stalled for ${WD_PROGRESS_STALL_SECONDS}s — no log output (log size: ${current_log_size} bytes, threshold: ${PULSE_PROGRESS_TIMEOUT}s) (GH#2958)"
	fi
	return 0
}

#######################################
# Check CPU idle detection (t1398.3).
# Updates WD_IDLE_SECONDS, WD_KILL_REASON via dynamic scoping.
# Arguments: $1=opencode_pid
#######################################
_watchdog_check_idle() {
	local opencode_pid="$1"

	if [[ "$WD_HAS_SEEN_PROGRESS" != true ]]; then
		WD_IDLE_SECONDS=0
		return 0
	fi

	local tree_cpu
	tree_cpu=$(_get_process_tree_cpu "$opencode_pid")

	# Process is active — reset idle counter
	if [[ "$tree_cpu" -ge "$PULSE_IDLE_CPU_THRESHOLD" ]]; then
		if [[ "$WD_IDLE_SECONDS" -gt 0 ]]; then
			# t3071 / t3089: route to LIFECYCLE_LOG (pulse-dispatch.log), not $LOGFILE
			# or $PULSE_WATCHDOG_LOG. Idle-resume is a lifecycle marker — same rationale
			# as progress-resume above. Style-guide: shell-style-guide.md "Watchdog
			# self-write anti-pattern (t3058 / t3071)".
			echo "[pulse-watchdog] Pulse active again (CPU ${tree_cpu}%) after ${WD_IDLE_SECONDS}s idle — resetting idle counter" >>"$LIFECYCLE_LOG" 2>/dev/null || true
		fi
		WD_IDLE_SECONDS=0
		return 0
	fi

	WD_IDLE_SECONDS=$((WD_IDLE_SECONDS + 60))
	if [[ "$WD_IDLE_SECONDS" -ge "$PULSE_IDLE_TIMEOUT" ]]; then
		# t3060: Enum prefix — see _watchdog_check_progress for rationale.
		WD_KILL_REASON="IDLE_TIMEOUT:Pulse idle for ${WD_IDLE_SECONDS}s (CPU ${tree_cpu}% < ${PULSE_IDLE_CPU_THRESHOLD}%, threshold ${PULSE_IDLE_TIMEOUT}s) (t1398.3)"
	fi
	return 0
}

_check_watchdog_conditions() {
	local opencode_pid="$1"
	local start_epoch="$2"
	local effective_cold_start_timeout="$3"
	local last_log_size="$4"
	local progress_stall_seconds="$5"
	local has_seen_progress="$6"
	local idle_seconds="$7"

	local now
	now=$(date +%s)
	local elapsed=$((now - start_epoch))

	# Use WD_ prefixed vars for dynamic scoping with sub-helpers
	WD_KILL_REASON=""
	WD_LAST_LOG_SIZE="$last_log_size"
	WD_PROGRESS_STALL_SECONDS="$progress_stall_seconds"
	WD_HAS_SEEN_PROGRESS="$has_seen_progress"
	WD_IDLE_SECONDS="$idle_seconds"

	# Check 0: Stop flag — user ran `aidevops pulse stop` during this cycle (t2943)
	# t3060: Enum prefix — see _watchdog_check_progress for rationale.
	if [[ -f "$STOP_FLAG" ]]; then
		WD_KILL_REASON="STOP_FLAG:Stop flag detected during active pulse — user requested stop"
	# Check 1: Wall-clock stale threshold (hard ceiling)
	elif [[ "$elapsed" -gt "$PULSE_STALE_THRESHOLD" ]]; then
		WD_KILL_REASON="WALL_CLOCK_STALE:Pulse exceeded stale threshold (${elapsed}s > ${PULSE_STALE_THRESHOLD}s)"
	# Skip checks 2 and 3 during the first 3 minutes to allow startup/init.
	elif [[ "$elapsed" -ge 180 ]]; then
		_watchdog_check_progress "$effective_cold_start_timeout"
		if [[ -z "$WD_KILL_REASON" ]]; then
			_watchdog_check_idle "$opencode_pid"
		fi
	fi

	# Output updated state (one value per line for caller to read)
	echo "$WD_KILL_REASON"
	echo "$WD_LAST_LOG_SIZE"
	echo "$WD_PROGRESS_STALL_SECONDS"
	echo "$WD_HAS_SEEN_PROGRESS"
	echo "$WD_IDLE_SECONDS"
	return 0
}

#######################################
# Run the pulse watchdog loop (GH#5627, extracted from run_pulse)
#
# Polls every 60s for termination conditions and resource violations.
# Kills the pulse process when any condition triggers.
#
# Arguments:
#   $1 - opencode_pid
#   $2 - start_epoch
#   $3 - effective_cold_start_timeout
#######################################
_run_pulse_watchdog() {
	local opencode_pid="$1"
	local start_epoch="$2"
	local effective_cold_start_timeout="$3"
	local last_active_refill_epoch=0
	local watchdog_stop_reason=""

	# Idle detection state (t1398.3)
	local idle_seconds=0

	# Progress detection state (GH#2958)
	local last_log_size=0
	local progress_stall_seconds=0
	local has_seen_progress=false
	if [[ -f "$LOGFILE" ]]; then
		last_log_size=$(wc -c <"$LOGFILE" 2>/dev/null || echo "0")
		last_log_size="${last_log_size// /}"
	fi

	while ps -p "$opencode_pid" >/dev/null; do
		# Read watchdog state from the check function.
		# _check_watchdog_conditions outputs 5 lines; we read them back.
		# This avoids subshell variable scoping issues while keeping the
		# check logic in a testable function.
		local watchdog_output
		watchdog_output=$(_check_watchdog_conditions "$opencode_pid" "$start_epoch" \
			"$effective_cold_start_timeout" "$last_log_size" "$progress_stall_seconds" \
			"$has_seen_progress" "$idle_seconds")

		local kill_reason
		kill_reason=$(echo "$watchdog_output" | sed -n '1p')
		last_log_size=$(echo "$watchdog_output" | sed -n '2p')
		progress_stall_seconds=$(echo "$watchdog_output" | sed -n '3p')
		has_seen_progress=$(echo "$watchdog_output" | sed -n '4p')
		idle_seconds=$(echo "$watchdog_output" | sed -n '5p')

		# Single kill block — avoids duplicating the kill+force-kill sequence.
		if [[ -n "$kill_reason" ]]; then
			watchdog_stop_reason="$kill_reason"
			# t3056 / GH#21781: Classify kill reason for structured telemetry.
			# t3060 / GH#21788: Setters in _watchdog_check_progress, _watchdog_check_idle,
			# and _check_watchdog_conditions emit "<UPPER_CLASS>:<prose>". We extract
			# the prefix via ${var%%:*} (deterministic — no substring drift) and map to
			# the canonical lowercase class. Default `pulse_unknown` defends against
			# missing/unknown prefixes (a setter added without its enum mapping here).
			local _pw_reason_prefix="${kill_reason%%:*}"
			local _pw_reason_class="pulse_unknown"
			case "$_pw_reason_prefix" in
			WALL_CLOCK_STALE) _pw_reason_class="wall_clock_stale" ;;
			COLD_START_TIMEOUT) _pw_reason_class="cold_start_timeout" ;;
			PROGRESS_TIMEOUT) _pw_reason_class="progress_timeout" ;;
			IDLE_TIMEOUT) _pw_reason_class="idle_timeout" ;;
			STOP_FLAG) _pw_reason_class="stop_flag" ;;
			esac
			local _pw_elapsed=$(( $(date +%s) - start_epoch ))
			printf '[lifecycle] worker_killed pid=%s reason=%s trigger_age=%ss session=pulse ts=%s\n' \
				"$opencode_pid" "$_pw_reason_class" "$_pw_elapsed" \
				"$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
				>>"${LOGFILE:-/dev/null}" 2>/dev/null || true
			echo "[pulse-wrapper] ${kill_reason} — killing" >>"$LOGFILE"
			_kill_tree "$opencode_pid" || true
			sleep 2
			if kill -0 "$opencode_pid" 2>/dev/null; then
				_force_kill_tree "$opencode_pid" || true
			fi
			break
		fi

		# GH#35710: refresh released-instance supervisor liveness at the 60s cadence.
		# Stay in the owning shell; never turn heartbeat writes into log progress.
		if declare -F _pulse_cycle_state_supervisor_heartbeat >/dev/null; then
			_pulse_cycle_state_supervisor_heartbeat || true
		fi

		# Process guard: kill children exceeding RSS/runtime limits (t1398)
		guard_child_processes "$opencode_pid"

		if [[ -z "$kill_reason" ]]; then
			last_active_refill_epoch=$(maybe_refill_underfilled_pool_during_active_pulse \
				"$last_active_refill_epoch" "$progress_stall_seconds" "$idle_seconds" "$has_seen_progress")
		fi
		# Sleep 60s then re-check. Portable across bash 3.2+ (macOS default).
		sleep 60
	done

	# Reap the process (may already be dead) and preserve its status. A watchdog
	# stop is itself unsuccessful even when the terminated child races to exit 0.
	local child_rc=0
	wait "$opencode_pid" 2>/dev/null || child_rc=$?
	if [[ -n "$watchdog_stop_reason" ]]; then
		return 1
	fi
	return "$child_rc"
}
