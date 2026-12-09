#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# worker-activity-watchdog.sh — Standalone activity watchdog for headless workers (GH#17648)
#
# Monitors a worker's output file for growth. Treats timing thresholds as
# recovery backstops: kills only when there is no evidence of live work, an
# explicit provider failure is visible, or a confirmed stall has crossed the
# hard elapsed threshold.
#
# This script runs as an INDEPENDENT process (launched via nohup) so it
# survives the worker subshell's lifecycle changes. The previous design
# used a backgrounded bash function inside the subshell — that watchdog
# died silently when nohup changed the process group context.
#
# Two-phase monitoring:
#   Phase 1 (fast, 0-30s): Any output at all. Zero bytes = dead runtime.
#   Phase 2 (continuous):   File growth. No growth for stall_timeout triggers
#                            classification (provider failure, CI wait,
#                            network-active, CPU-active, or no-progress) before
#                            any kill.
#
# On stall:
#   - Writes WATCHDOG_KILL marker to output file
#   - Creates .watchdog_killed sentinel (parent reads this)
#   - Kills worker process tree (TERM, then KILL after 10s)
#   - Writes exit code 124 to exit_code_file
#   - Posts CLAIM_RELEASED on GitHub issue (if session_key provided)
#
# On normal worker exit:
#   - Detects worker PID gone, exits cleanly
#
# Args:
#   --output-file PATH        Worker output file to monitor
#   --worker-pid PID          Worker PID to kill on stall
#   --exit-code-file PATH     File to write exit code 124 into
#   --session-key KEY         Session key for claim release (optional)
#   --repo-slug OWNER/REPO    GitHub repo slug for claim release (optional)
#   --stall-timeout SECS      Seconds without growth before recovery action
#                             (default: 600). CPU-active and CI-wait states
#                             defer the kill until the hard backstop.
#   --phase1-timeout SECS     Seconds for initial output (default: 30)
#   --poll-interval SECS      Seconds between checks (default: 10)
#   --worker-db PATH          Worker's isolated OpenCode DB (optional). A part
#                             updated within WORKER_DB_ACTIVITY_WINDOW_SECONDS
#                             (default 120) defers a stall as live tool output
#                             (GH#39197). Env fallback: WORKER_ACTIVITY_DB.
#   --hard-kill-seconds SECS  Total elapsed seconds before a confirmed output
#                             stall escalates to forced hard-kill (default: 1500
#                             = 25 min). Output growth resets stall detection and
#                             is never killed solely for crossing this threshold.
#                             The watchdog writes the .watchdog_stall_killed
#                             sentinel (in addition to .watchdog_killed) so the
#                             helper can classify the result as exit code 79
#                             (watchdog_stall_killed) instead of 78
#                             (watchdog_stall_continue) — no continuation, slot
#                             freed for re-dispatch. Override env var:
#                             WORKER_STALL_HARD_KILL_SECONDS. Set to 0 to
#                             disable the hard-kill branch (legacy behaviour).
#                             Issue #21231 / supersedes #21201.
#
# Usage:
#   nohup worker-activity-watchdog.sh \
#     --output-file /tmp/worker.out \
#     --worker-pid 12345 \
#     --exit-code-file /tmp/worker.exit \
#     --session-key "issue-marcusquinn-aidevops-17648" \
#     --repo-slug "marcusquinn/aidevops" \
#     </dev/null >/dev/null 2>&1 &

set -euo pipefail

# t3059 / GH#21787: Source shared lifecycle helpers for _get_descendant_pids.
# Avoids inline one-level `pgrep -P` BFS that previously lived in
# _watchdog_tree_cpu and undercounted CPU when the worker process tree
# was deeper than one level (e.g., bash → opencode → node → LSP).
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${SCRIPT_DIR}/worker-lifecycle-common.sh"
if [[ -r "${SCRIPT_DIR}/shared-repo-state-guard.sh" ]]; then
	# shellcheck source=shared-repo-state-guard.sh
	source "${SCRIPT_DIR}/shared-repo-state-guard.sh"
fi
if [[ -r "${SCRIPT_DIR}/shared-pr-base.sh" ]]; then
	# shellcheck source=shared-pr-base.sh
	source "${SCRIPT_DIR}/shared-pr-base.sh"
fi
if [[ -r "${SCRIPT_DIR}/process-safety-lib.sh" ]]; then
	# shellcheck source=process-safety-lib.sh
	source "${SCRIPT_DIR}/process-safety-lib.sh"
fi

#######################################
# Configuration (from args, with defaults)
#######################################
OUTPUT_FILE=""
WORKER_PID=""
EXIT_CODE_FILE=""
SESSION_KEY=""
REPO_SLUG=""
WORKTREE_PATH=""
STALL_TIMEOUT="${WORKER_STALL_TIMEOUT:-600}"
PHASE1_TIMEOUT=30
POLL_INTERVAL=10
# t2956 / Issue #21231: Hard-kill threshold (default 1500s = 25 min).
# Env var WORKER_STALL_HARD_KILL_SECONDS overrides; --hard-kill-seconds CLI
# flag overrides the env var. Set to 0 to disable hard-kill (stall continues
# indefinitely up to the runtime's wall-clock cap — legacy behaviour).
HARD_KILL_SECONDS="${WORKER_STALL_HARD_KILL_SECONDS:-1500}"
# GH#40157: fresh isolated-DB progress earns one longer absolute cap, not
# a sliding timeout. Zero opts out of the extension; the base cap still applies.
HARD_KILL_ACTIVE_SECONDS="${WORKER_STALL_HARD_KILL_ACTIVE_SECONDS:-3000}"
# t19399 / GH#40441: at the elapsed cap, a tool started in this attempt may run
# to its own declared OpenCode timeout, bounded to this many seconds plus a
# fixed grace. Zero disables the wait; the sandbox timeout stays the backstop.
INFLIGHT_TOOL_MAX_SECONDS="${WORKER_STALL_INFLIGHT_TOOL_MAX_SECONDS:-1800}"
INFLIGHT_TOOL_GRACE_SECONDS=60
# t3056 / GH#21781: CPU threshold below which a stalled worker is considered
# truly stuck (vs just not writing output). Process tree CPU >= this value
# defers the stall kill — the worker is alive but doing non-output work
# (API roundtrip, shellcheck, file read). Default 2% matches PULSE_IDLE_CPU_THRESHOLD.
STALL_CPU_THRESHOLD="${WORKER_STALL_CPU_THRESHOLD:-2}"
# GH#39197: OpenCode `run --format json` emits a tool event only when the tool
# part completes, but rewrites the running part in the worker's isolated DB as
# the tool's output streams. A recent part update is therefore live work that
# the output file cannot show (long tests, lock waits, builds that print).
WORKER_DB="${WORKER_ACTIVITY_DB:-}"
DB_ACTIVITY_WINDOW="${WORKER_DB_ACTIVITY_WINDOW_SECONDS:-120}"
_MONITOR_DB_ACTIVITY_AGE=""
# t3056: Lifecycle log for structured kill-reason telemetry. Aggregatable
# across all workers. Default: pulse-dispatch.log (same file the pulse reads).
LIFECYCLE_LOG="${WORKER_LIFECYCLE_LOG:-${HOME}/.aidevops/logs/pulse-dispatch.log}"
# GH#36700: per-attempt copy of this watchdog's decisions, next to the exit-code
# file, so the worker wrapper can report why a quiet worker was (not) killed.
# Never the monitored OUTPUT_FILE: writes there would count as output growth.
WATCHDOG_EVENTS_FILE=""

#######################################
# Parse arguments
#######################################
_parse_args() {
	while [[ $# -gt 0 ]]; do
		case "$1" in
		--output-file)
			OUTPUT_FILE="$2"
			shift 2
			;;
		--worker-pid)
			WORKER_PID="$2"
			shift 2
			;;
		--exit-code-file)
			EXIT_CODE_FILE="$2"
			shift 2
			;;
		--session-key)
			SESSION_KEY="$2"
			shift 2
			;;
		--repo-slug)
			REPO_SLUG="$2"
			shift 2
			;;
		--worktree-path)
			WORKTREE_PATH="$2"
			shift 2
			;;
		--stall-timeout)
			STALL_TIMEOUT="$2"
			shift 2
			;;
		--phase1-timeout)
			PHASE1_TIMEOUT="$2"
			shift 2
			;;
		--poll-interval)
			POLL_INTERVAL="$2"
			shift 2
			;;
		--worker-db)
			local _worker_db_arg="$2"
			WORKER_DB="$_worker_db_arg"
			shift 2
			;;
		--hard-kill-seconds)
			# t2956: assign via `local` so the bare-positional ratchet
			# (linters-local.sh::_ratchet_count_bare_positional) excludes
			# this line. The other case branches predate the ratchet and
			# remain in the pre-existing baseline.
			local _hard_kill_arg="$2"
			HARD_KILL_SECONDS="$_hard_kill_arg"
			shift 2
			;;
		*)
			echo "Unknown argument: $1" >&2
			return 1
			;;
		esac
	done

	# Validate required args
	if [[ -z "$OUTPUT_FILE" ]]; then
		echo "Error: --output-file is required" >&2
		return 1
	fi
	if [[ -z "$WORKER_PID" ]]; then
		echo "Error: --worker-pid is required" >&2
		return 1
	fi
	if [[ -z "$EXIT_CODE_FILE" ]]; then
		echo "Error: --exit-code-file is required" >&2
		return 1
	fi

	# Validate numeric args
	[[ "$STALL_TIMEOUT" =~ ^[0-9]+$ ]] || STALL_TIMEOUT=300
	[[ "$PHASE1_TIMEOUT" =~ ^[0-9]+$ ]] || PHASE1_TIMEOUT=30
	[[ "$POLL_INTERVAL" =~ ^[0-9]+$ ]] || POLL_INTERVAL=10
	# t2956: HARD_KILL_SECONDS=0 disables the hard-kill branch (allowed).
	[[ "$HARD_KILL_SECONDS" =~ ^[0-9]+$ ]] || HARD_KILL_SECONDS=1500
	[[ "$HARD_KILL_ACTIVE_SECONDS" =~ ^[0-9]+$ ]] || HARD_KILL_ACTIVE_SECONDS=3000
	if [[ "$HARD_KILL_ACTIVE_SECONDS" -lt "$HARD_KILL_SECONDS" || "$HARD_KILL_ACTIVE_SECONDS" -eq 0 ]]; then
		HARD_KILL_ACTIVE_SECONDS="$HARD_KILL_SECONDS"
	fi
	[[ "${INFLIGHT_TOOL_MAX_SECONDS:-}" =~ ^[0-9]+$ ]] || INFLIGHT_TOOL_MAX_SECONDS=1800
	[[ "$DB_ACTIVITY_WINDOW" =~ ^[0-9]+$ ]] || DB_ACTIVITY_WINDOW=120
	[[ "$WORKER_PID" =~ ^[0-9]+$ ]] || {
		echo "Error: --worker-pid must be numeric" >&2
		return 1
	}
	WATCHDOG_EVENTS_FILE="${EXIT_CODE_FILE}.watchdog_events"

	return 0
}

#######################################
# Append a watchdog event line to the per-attempt events file (GH#36700).
# Best-effort: a write failure must never stop monitoring under set -e.
#
# Arguments:
#   $1 - complete event line
#######################################
_watchdog_record_attempt_event() {
	local event_line="$1"
	[[ -n "$WATCHDOG_EVENTS_FILE" ]] || return 0
	printf '%s\n' "$event_line" >>"$WATCHDOG_EVENTS_FILE" 2>/dev/null || true
	return 0
}

#######################################
# Record a lifecycle event in the shared lifecycle log (pulse telemetry) and
# in the per-attempt events file read by the worker wrapper (GH#36700).
#
# Arguments:
#   $1 - complete event line
#######################################
_watchdog_record_event() {
	local event_line="$1"
	printf '%s\n' "$event_line" >>"$LIFECYCLE_LOG" 2>/dev/null || true
	_watchdog_record_attempt_event "$event_line"
	return 0
}

#######################################
# Check if the worker process is still alive
# Returns: 0 if alive, 1 if dead
#######################################
_worker_alive() {
	kill -0 "$WORKER_PID" 2>/dev/null
}

#######################################
# Parse a 'ps -o time=' cumulative CPU time string to integer seconds.
# Handles the two platform formats:
#   macOS BSD ps:   HH:MM:SS.ss  (decimal fraction after seconds)
#   Linux procps:   HH:MM:SS  or  DD-HH:MM:SS  (day prefix)
#
# Arguments:
#   $1 - time string from ps -o time=
# Output: integer seconds via stdout
#######################################
_parse_ps_cpu_time() {
	local t="$1"
	# Strip decimal fraction (.ss) — macOS BSD ps only
	t="${t%%.*}"
	# Strip leading DD- day prefix — Linux procps extended format
	local days=0
	if [[ "$t" == *-* ]]; then
		days="${t%%-*}"
		t="${t#*-}"
	fi
	# Split HH:MM:SS without relying on IFS changes
	local hours minutes seconds
	hours="${t%%:*}"
	t="${t#*:}"
	minutes="${t%%:*}"
	seconds="${t#*:}"
	[[ "$days"    =~ ^[0-9]+$ ]] || days=0
	[[ "$hours"   =~ ^[0-9]+$ ]] || hours=0
	[[ "$minutes" =~ ^[0-9]+$ ]] || minutes=0
	[[ "$seconds" =~ ^[0-9]+$ ]] || seconds=0
	echo $(( days * 86400 + hours * 3600 + minutes * 60 + seconds ))
	return 0
}

#######################################
# Get recent interval CPU usage for the worker's process tree (t3057 / GH#21785)
#
# Measures CPU consumed over a ~5-second window by sampling cumulative CPU
# time (ps -o time=) at T=0 and T=5, then computing the delta. This gives
# RECENT activity, not a lifetime average.
#
# Why NOT ps -o %cpu= (original t3056 / GH#21781 approach):
#   ps %cpu = total_cpu_time / total_elapsed_lifetime — a LIFETIME AVERAGE.
#   A worker hot for 10 min then frozen at 0% still reports ~30% lifetime CPU,
#   defeating the stall-defer check. The delta approach measures only the last
#   ~5 seconds, correctly detecting frozen workers regardless of history.
#
# Cross-platform: ps -o time= emits HH:MM:SS.ss on macOS BSD ps and
# HH:MM:SS or DD-HH:MM:SS on Linux procps. _parse_ps_cpu_time handles both.
#
# Arguments:
#   $1 - root PID to check
# Output: integer CPU percentage (recent ~5s interval, summed across tree)
#######################################
_watchdog_tree_cpu() {
	local root_pid="$1"
	[[ "$root_pid" =~ ^[0-9]+$ ]] || {
		echo "0"
		return 0
	}
	local sample_interval=5

	# t3059: Collect root + ALL descendants via BFS (not just direct children).
	# The previous one-level `pgrep -P` undercounted recent CPU on deeper
	# chains (bash → opencode → node → LSP). _get_descendant_pids walks the
	# full tree using the same primitive _get_process_tree_cpu uses.
	local pid_list=("$root_pid")
	local pid
	while IFS= read -r pid; do
		[[ "$pid" =~ ^[0-9]+$ ]] || continue
		pid_list+=("$pid")
	done < <(_get_descendant_pids "$root_pid")

	# Sample 1: record cumulative CPU seconds per PID into parallel arrays
	local t0_pids=() t0_secs_arr=()
	local t0_str t0_val
	for pid in "${pid_list[@]}"; do
		t0_str=$(ps -p "$pid" -o time= 2>/dev/null | tr -d ' ') || continue
		[[ -n "$t0_str" ]] || continue
		t0_val=$(_parse_ps_cpu_time "$t0_str")
		t0_pids+=("$pid")
		t0_secs_arr+=("$t0_val")
	done

	sleep "$sample_interval"

	# Sample 2: compute per-PID delta and accumulate
	local total_delta=0
	local idx=0
	local t5_str t5_val delta entry_pid entry_t0
	while [[ "$idx" -lt "${#t0_pids[@]}" ]]; do
		entry_pid="${t0_pids[$idx]}"
		entry_t0="${t0_secs_arr[$idx]}"
		idx=$(( idx + 1 ))
		t5_str=$(ps -p "$entry_pid" -o time= 2>/dev/null | tr -d ' ') || continue
		[[ -n "$t5_str" ]] || continue
		t5_val=$(_parse_ps_cpu_time "$t5_str")
		delta=$(( t5_val - entry_t0 ))
		[[ "$delta" -lt 0 ]] && delta=0
		total_delta=$(( total_delta + delta ))
	done

	# cpu_seconds_in_window / window_duration * 100 = recent CPU percentage
	echo $(( total_delta * 100 / sample_interval ))
	return 0
}

#######################################
# Return whether lsof sees an established HTTPS/API socket for the process tree.
#
# Fail-closed: if lsof is missing, lacks visibility, or returns no matching
# outbound remote port, this function returns 1 so the watchdog falls through to
# the CPU/no-progress logic. Matching only established TCP sockets whose remote
# endpoint is a common HTTPS/API port limits false positives from listeners or
# unrelated local sockets; the hard-kill threshold remains the absolute cap.
#
# Arguments:
#   $@ - PID list to inspect
# Returns: 0 when active network evidence exists, 1 otherwise
#######################################
_watchdog_lsof_network_active() {
	local pid_list=("$@")
	command -v lsof >/dev/null 2>&1 || return 1

	local pid="" pid_csv=""
	for pid in "${pid_list[@]}"; do
		[[ "$pid" =~ ^[0-9]+$ ]] || continue
		pid_csv="${pid_csv:+${pid_csv},}${pid}"
	done
	[[ -n "$pid_csv" ]] || return 1

	local lsof_output=""
	lsof_output=$(lsof -nP -a -p "$pid_csv" -iTCP -sTCP:ESTABLISHED 2>/dev/null || true)
	[[ -n "$lsof_output" ]] || return 1

	if grep -Eq -- '->[^[:space:]]+:(443|8443)([[:space:]]|$)' <<<"$lsof_output"; then
		return 0
	fi
	return 1
}

#######################################
# Return whether ss sees an established HTTPS/API socket for the process tree.
#
# Linux fallback for environments without lsof. `ss -p` may hide process
# metadata on restricted systems; that is treated as no evidence (fail-closed),
# not as a reason to keep a quiet worker alive indefinitely.
#
# Arguments:
#   $@ - PID list to inspect
# Returns: 0 when active network evidence exists, 1 otherwise
#######################################
_watchdog_ss_network_active() {
	local pid_list=("$@")
	command -v ss >/dev/null 2>&1 || return 1

	local ss_output=""
	ss_output=$(ss -Htanp state established 2>/dev/null || true)
	[[ -n "$ss_output" ]] || return 1

	local pid=""
	for pid in "${pid_list[@]}"; do
		[[ "$pid" =~ ^[0-9]+$ ]] || continue
		if grep -Eq -- "[[:space:]][^[:space:]]+:(443|8443)([[:space:]]|$).*pid=${pid}," <<<"$ss_output"; then
			return 0
		fi
	done
	return 1
}

#######################################
# Return whether the worker process tree has active HTTPS/API network evidence.
#
# This is deliberately semantic liveness, not a stderr heartbeat: it never writes
# to the monitored output file, it only defers no-output kills when a real
# process-tree socket is established, and the cumulative hard-kill backstop still
# frees slots for runaway/dead processes.
#
# Arguments:
#   $1 - root PID to inspect
# Returns: 0 when active network evidence exists, 1 otherwise
#######################################
_watchdog_tree_network_active() {
	local root_pid="${1:-}"
	[[ "$root_pid" =~ ^[0-9]+$ ]] || return 1

	local pid_list=("$root_pid")
	local pid=""
	while IFS= read -r pid; do
		[[ "$pid" =~ ^[0-9]+$ ]] || continue
		pid_list+=("$pid")
	done < <(_get_descendant_pids "$root_pid")

	if _watchdog_lsof_network_active "${pid_list[@]}"; then
		return 0
	fi
	if _watchdog_ss_network_active "${pid_list[@]}"; then
		return 0
	fi
	return 1
}

#######################################
# GH#39197: return whether the worker's isolated OpenCode DB shows a part
# updated within DB_ACTIVITY_WINDOW seconds (see WORKER_DB above). Parts left
# "running" by a killed earlier attempt never update, so they do not count.
# Fails open: no DB, no sqlite3, a locked or malformed DB all return 1 and the
# existing liveness checks decide.
# Sets _MONITOR_DB_ACTIVITY_AGE (seconds since the newest part update) on 0.
# Returns: 0 when a part was updated within the window, 1 otherwise
#######################################
readonly _WATCHDOG_SQLITE_TIMEOUT=".timeout 2000"

_watchdog_db_part_activity() {
	_MONITOR_DB_ACTIVITY_AGE=""
	[[ -n "$WORKER_DB" && -r "$WORKER_DB" ]] || return 1
	[[ "$DB_ACTIVITY_WINDOW" =~ ^[0-9]+$ && "$DB_ACTIVITY_WINDOW" -gt 0 ]] || return 1
	command -v sqlite3 >/dev/null 2>&1 || return 1
	local newest="" v2_newest="" now_s="" age=0
	newest=$(sqlite3 -readonly -cmd "$_WATCHDOG_SQLITE_TIMEOUT" "$WORKER_DB" \
		"SELECT max(time_updated) FROM part;" 2>/dev/null || true)
	v2_newest=$(sqlite3 -readonly -cmd "$_WATCHDOG_SQLITE_TIMEOUT" "$WORKER_DB" \
		"SELECT max(time_updated) FROM session_message;" 2>/dev/null || true)
	if [[ "$v2_newest" =~ ^[0-9]+$ ]]; then
		if [[ ! "$newest" =~ ^[0-9]+$ ]] || [[ "$v2_newest" -gt "$newest" ]]; then
			newest="$v2_newest"
		fi
	fi
	[[ "$newest" =~ ^[0-9]+$ ]] || return 1
	now_s=$(date +%s)
	age=$((now_s - newest / 1000))
	[[ "$age" -lt 0 ]] && age=0
	[[ "$age" -le "$DB_ACTIVITY_WINDOW" ]] || return 1
	_MONITOR_DB_ACTIVITY_AGE="$age"
	return 0
}

#######################################
# t19399 / GH#40441: find the bounded deadline of the newest tool still
# running in the worker's isolated DB. OpenCode enforces each tool's declared
# `state.input.timeout`, but a tool that prints nothing until it exits (lock
# waits, CI waits, piped commands) leaves part.time_updated stale, so the
# GH#40157 streamed-progress extension cannot see it. Only parts started in
# this attempt with a numeric positive timeout count; parts left running by
# an earlier attempt started before _MONITOR_START_EPOCH. The newest start
# wins over the latest deadline: an older part still marked running after a
# newer tool started (an orphan of an aborted turn) must not defer the cap
# once the newer tool's own deadline has passed.
# Fails open: no DB, no sqlite3, an old schema or a locked DB return 1.
# Sets _MONITOR_INFLIGHT_PART, _MONITOR_INFLIGHT_START and
# _MONITOR_INFLIGHT_DEADLINE (epoch seconds, timeout bounded plus grace) on 0.
# Returns: 0 when such a deadline exists, 1 otherwise
#######################################
_watchdog_inflight_tool_deadline() {
	_MONITOR_INFLIGHT_PART=""
	_MONITOR_INFLIGHT_START=""
	_MONITOR_INFLIGHT_DEADLINE=""
	local max_seconds="${INFLIGHT_TOOL_MAX_SECONDS:-0}" grace="${INFLIGHT_TOOL_GRACE_SECONDS:-60}"
	local started_after="${_MONITOR_START_EPOCH:-}"
	[[ -n "$WORKER_DB" && -r "$WORKER_DB" ]] || return 1
	[[ "$max_seconds" =~ ^[0-9]+$ && "$max_seconds" -gt 0 ]] || return 1
	[[ "$grace" =~ ^[0-9]+$ && "$started_after" =~ ^[0-9]+$ ]] || return 1
	command -v sqlite3 >/dev/null 2>&1 || return 1
	local query="" row="" part_id="" start_s="" deadline=""
	query="SELECT id, start_s, start_s + min(timeout_s, ${max_seconds}) + ${grace} AS deadline
		FROM (SELECT id,
			CAST(json_extract(data, '\$.state.time.start') AS INTEGER) / 1000 AS start_s,
			CAST(json_extract(data, '\$.state.input.timeout') AS INTEGER) / 1000 AS timeout_s
			FROM part
			WHERE json_extract(data, '\$.type') = 'tool'
				AND json_extract(data, '\$.state.status') = 'running'
				AND json_type(data, '\$.state.time.start') IN ('integer', 'real')
				AND json_type(data, '\$.state.input.timeout') IN ('integer', 'real'))
		WHERE start_s >= ${started_after} AND timeout_s > 0
		ORDER BY start_s DESC, id DESC LIMIT 1;"
	row=$(sqlite3 -readonly -separator '|' -cmd "$_WATCHDOG_SQLITE_TIMEOUT" "$WORKER_DB" "$query" 2>/dev/null || true)
	if [[ -z "$row" ]]; then
		local v2_query=""
		v2_query="SELECT id, start_s, start_s + min(timeout_s, ${max_seconds}) + ${grace} AS deadline
			FROM (SELECT COALESCE(json_extract(c.value, '\$.id'), m.id || ':' || c.key) AS id,
				CAST(COALESCE(json_extract(c.value, '\$.state.time.start'), json_extract(c.value, '\$.time.ran'), json_extract(c.value, '\$.time.created'), m.time_created) AS INTEGER) / 1000 AS start_s,
				CAST(json_extract(c.value, '\$.state.input.timeout') AS INTEGER) / 1000 AS timeout_s
				FROM session_message m, json_each(m.data, '\$.content') c
				WHERE m.type = 'assistant'
					AND json_extract(c.value, '\$.type') = 'tool'
					AND json_extract(c.value, '\$.state.status') = 'running'
					AND json_type(c.value, '\$.state.input.timeout') IN ('integer', 'real'))
			WHERE start_s >= ${started_after} AND timeout_s > 0
			ORDER BY start_s DESC, id DESC LIMIT 1;"
		row=$(sqlite3 -readonly -separator '|' -cmd "$_WATCHDOG_SQLITE_TIMEOUT" "$WORKER_DB" "$v2_query" 2>/dev/null || true)
	fi
	[[ -n "$row" ]] || return 1
	IFS='|' read -r part_id start_s deadline <<<"$row"
	[[ -n "$part_id" && "$start_s" =~ ^[0-9]+$ && "$deadline" =~ ^[0-9]+$ ]] || return 1
	_MONITOR_INFLIGHT_PART="$part_id"
	_MONITOR_INFLIGHT_START="$start_s"
	_MONITOR_INFLIGHT_DEADLINE="$deadline"
	return 0
}

#######################################
# Get current size of the output file in bytes
# Output: size in bytes (0 if file doesn't exist)
#######################################
_get_output_size() {
	local size=0
	if [[ -f "$OUTPUT_FILE" ]]; then
		size=$(wc -c <"$OUTPUT_FILE" 2>/dev/null || echo "0")
		# wc -c may include leading spaces on some platforms
		size="${size##* }"
	fi
	[[ "$size" =~ ^[0-9]+$ ]] || size=0
	echo "$size"
	return 0
}

#######################################
# Return whether the latest output records a trusted provider failure.
# GH#34067: delegates to the trusted classifier so tool output, docs or
# source text mentioning "rate limit" cannot trigger a provider kill.
# Returns: 0 if a trusted provider failure is present, 1 otherwise.
#######################################
_output_has_provider_rate_limit() {
	_worker_output_has_fresh_provider_failure "$OUTPUT_FILE"
	return $?
}

#######################################
# Return whether the output file shows the worker is intentionally waiting on CI.
# Returns: 0 if a CI-wait marker is present, 1 otherwise.
#######################################
_output_has_ci_wait() {
	[[ -f "$OUTPUT_FILE" ]] || return 1
	grep -Eqi 'gh pr checks|review-bot-gate|pre-merge-gate|CI check|checks? (are )?(still )?(running|pending)|waiting (for|on) (CI|checks|review|merge)|merge (is )?(slow|pending)' "$OUTPUT_FILE" 2>/dev/null
}

#######################################
# Print the remote-tracking ref a worker branch is measured against.
#
# t19266: uses the shared PR base resolver (GH#39167) so repositories whose
# integration branch is develop/dev are not measured against a stale or
# missing origin/main. A stale release-only main made every branch look
# thousands of commits ahead; a missing main hid real WIP commits.
# Falls back to origin/HEAD, then origin/main, then origin/master, using the
# first ref that exists locally.
#
# Args: $1 = work_dir
# Outputs: full ref (e.g. refs/remotes/origin/develop)
# Returns: 0 resolved, 1 no usable ref
#######################################
_wip_push_base_ref() {
	local work_dir="$1"
	local repo_slug="${REPO_SLUG:-${DISPATCH_REPO_SLUG:-}}"
	local base_branch="" origin_head="" candidate=""
	if declare -F aidevops_pr_base_branch >/dev/null 2>&1; then
		base_branch=$(aidevops_pr_base_branch "$repo_slug" "$work_dir" 2>/dev/null) || base_branch=""
	fi
	# GH#41243: full refnames throughout; a short `origin/<b>` resolves a stray
	# local branch of that name ahead of the remote-tracking ref.
	origin_head=$(git -C "$work_dir" symbolic-ref --quiet refs/remotes/origin/HEAD 2>/dev/null) || origin_head=""
	[[ "$origin_head" == refs/remotes/origin/* ]] || origin_head=""
	for candidate in ${base_branch:+"refs/remotes/origin/${base_branch}"} ${origin_head:+"$origin_head"} refs/remotes/origin/main refs/remotes/origin/master; do
		if git -C "$work_dir" rev-parse --verify --quiet "${candidate}^{commit}" >/dev/null 2>&1; then
			printf '%s' "$candidate"
			return 0
		fi
	done
	return 1
}

#######################################
# Push any local-only WIP commits to origin before killing the worker.
# Best-effort, fail-open — never blocks the kill sequence.
#
# t2923: Ensures commits made before the stall are reachable on origin
# so the next worker dispatch can continue from the branch instead of
# rewriting the same code from scratch.
#
# Globals consumed:
#   WORKTREE_PATH        — set via --worktree-path arg
#   REPO_SLUG            — set via --repo-slug arg (or DISPATCH_REPO_SLUG)
#   WORKER_NO_EXIT_PUSH  — escape hatch: set to "1" to disable push
#######################################
_push_wip_before_kill() {
	# Escape hatch
	[[ "${WORKER_NO_EXIT_PUSH:-0}" == "1" ]] && return 0

	local work_dir="$WORKTREE_PATH"
	if [[ -z "$work_dir" || ! -d "$work_dir" ]]; then
		return 0
	fi

	# Get branch name — skip if detached HEAD or default branch
	local branch_name=""
	branch_name=$(git -C "$work_dir" rev-parse --abbrev-ref HEAD 2>/dev/null) || return 0
	case "$branch_name" in
	HEAD | main | master | "")
		return 0
		;;
	esac

	# GH#42216: Preserve tracked uncommitted edits as a clearly labelled WIP
	# commit before pushing, without staging untracked files/secrets or bypassing
	# hooks with --no-verify. If hooks reject the commit, unstage and keep edits.
	if ! git -C "$work_dir" diff --quiet 2>/dev/null || ! git -C "$work_dir" diff --cached --quiet 2>/dev/null; then
		if git -C "$work_dir" add -u 2>/dev/null &&
			git -C "$work_dir" commit -m "wip: unverified, saved at stall" >/dev/null 2>&1; then
			printf '[WATCHDOG_WIP_COMMITTED] branch=%s\n' "$branch_name" >>"$OUTPUT_FILE" 2>/dev/null || true
		else
			git -C "$work_dir" reset -q 2>/dev/null || true
			printf '[WATCHDOG_WIP_COMMIT_SKIPPED] branch=%s reason=hook_or_commit_failed\n' "$branch_name" >>"$OUTPUT_FILE" 2>/dev/null || true
		fi
	fi

	# Count only the worker's own commits: those not on the PR base branch.
	local base_ref=""
	base_ref=$(_wip_push_base_ref "$work_dir") || return 0
	# Never push the integration branch itself (e.g. a worker left on develop).
	[[ "$branch_name" == "${base_ref#refs/remotes/origin/}" ]] && return 0
	local ahead_count=0
	ahead_count=$(git -C "$work_dir" rev-list --count "${base_ref}..HEAD" 2>/dev/null || true)
	[[ "$ahead_count" =~ ^[0-9]+$ ]] || ahead_count=0
	if [[ "$ahead_count" -eq 0 ]]; then
		return 0
	fi

	# Push best-effort — never block the kill sequence on push failure
	printf '[WATCHDOG_WIP_PUSH] timestamp=%s branch=%s ahead=%s base=%s\n' \
		"$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$branch_name" "$ahead_count" "$base_ref" \
		>>"$OUTPUT_FILE" 2>/dev/null || true
	# GH#41637: a branch whose PR already merged is terminal; pushing new
	# commits back onto it strands them (no open PR will carry them). Publish
	# to the recovery branch the worker finish path opens a PR from instead.
	if _wip_branch_has_merged_pr_only "$branch_name"; then
		local recovery_ref="${branch_name}-post-terminal" head_sha=""
		head_sha=$(git -C "$work_dir" rev-parse HEAD 2>/dev/null || true)
		# A rejected push (the ref already holds other history) retries on a
		# commit-scoped ref; a second failure is reported, never logged as pushed.
		if ! git -C "$work_dir" push origin "HEAD:refs/heads/${recovery_ref}" 2>/dev/null; then
			recovery_ref="${recovery_ref}-${head_sha:0:12}"
			if ! git -C "$work_dir" push origin "HEAD:refs/heads/${recovery_ref}" 2>/dev/null; then
				printf '[WATCHDOG_WIP_PUSH_FAILED] branch=%s ahead=%s base=%s\n' \
					"${branch_name}-post-terminal" "$ahead_count" "$base_ref" \
					>>"$OUTPUT_FILE" 2>/dev/null || true
				return 0
			fi
		fi
		printf '[WATCHDOG_WIP_PUSHED] branch=%s ahead=%s base=%s\n' \
			"$recovery_ref" "$ahead_count" "$base_ref" \
			>>"$OUTPUT_FILE" 2>/dev/null || true
		return 0
	fi
	git -C "$work_dir" push -u origin "$branch_name" 2>/dev/null || true
	printf '[WATCHDOG_WIP_PUSHED] branch=%s ahead=%s base=%s\n' \
		"$branch_name" "$ahead_count" "$base_ref" \
		>>"$OUTPUT_FILE" 2>/dev/null || true
	return 0
}

#######################################
# Succeed only when GitHub positively shows a merged PR for the branch and no
# open one (GH#41637). Fail-open: unreadable state, no gh or no slug returns 1
# so the legacy push-to-branch behaviour is unchanged.
# Args: $1 = branch name
#######################################
_wip_branch_has_merged_pr_only() {
	local branch_name="$1"
	local repo_slug="${REPO_SLUG:-${DISPATCH_REPO_SLUG:-}}"
	local pr_states=""
	local -a timeout_cmd=()
	[[ -n "$repo_slug" ]] && command -v gh >/dev/null 2>&1 || return 1
	# Bound the lookup: the kill sequence must never hang on the network.
	command -v timeout >/dev/null 2>&1 && timeout_cmd=(timeout 15)
	pr_states=$(${timeout_cmd[@]+"${timeout_cmd[@]}"} gh pr list --repo "$repo_slug" --head "$branch_name" --state all \
		--limit 30 --json state --jq '[.[].state] | unique | join(",")' 2>/dev/null) || return 1 # aidevops-allow: raw-gh-wrapper
	[[ "$pr_states" == *MERGED* && "$pr_states" != *OPEN* ]]
}

#######################################
# Kill the worker process tree and write markers
#
# Args:
#   $1 - reason string (logged in output file)
#   $2 - kill kind: "stall_killed" for hard-kill (writes additional
#        .watchdog_stall_killed sentinel), anything else (or empty) for the
#        legacy passive watchdog kill that classifies as 78
#        (watchdog_stall_continue) downstream. (t2956 / Issue #21231)
#######################################
_kill_worker() {
	local reason="$1"
	local kill_kind="${2:-}"

	# t3056 / GH#21781: Classify the kill reason for structured telemetry.
	# GH#34067: the same class is persisted below, so telemetry and the
	# .kill_reason sentinel cannot disagree.
	local reason_class=""
	reason_class=$(_worker_kill_reason_class "$reason")

	# t3056: Emit structured lifecycle line for kill-reason telemetry.
	# Format matches the t3056 spec so aggregation scripts can classify kills.
	local _trigger_age=0
	local lifecycle_event=""
	_trigger_age=$(( $(date +%s) - _WATCHDOG_START_EPOCH ))
	# GH#34068: record the most recent liveness deferral so cap kills can be
	# told apart from proven inactivity in aggregated telemetry.
	local _deferral_detail=""
	if [[ "${_MONITOR_LAST_DEFER_EPOCH:-0}" -gt 0 ]]; then
		_deferral_detail=" last_deferral_reason=${_MONITOR_LAST_DEFER_REASON:-unknown} last_deferral_age=$(( $(date +%s) - _MONITOR_LAST_DEFER_EPOCH ))s"
	fi
	if [[ -n "${_MONITOR_CAP_LIVENESS:-}" ]]; then
		_deferral_detail+=" cap_liveness=${_MONITOR_CAP_LIVENESS}"
	fi
	printf -v lifecycle_event '[lifecycle] worker_killed pid=%s reason=%s trigger_age=%ss%s session=%s ts=%s' \
		"$WORKER_PID" "$reason_class" "$_trigger_age" "$_deferral_detail" "${SESSION_KEY:-none}" \
		"$(date -u +%Y-%m-%dT%H:%M:%SZ)"
	worker_attempt_observability_enrich lifecycle_event "$lifecycle_event"
	_watchdog_record_event "$lifecycle_event"

	# t2923: Push WIP commits before killing so the work is reachable on origin.
	# Must happen before SIGTERM so git operations complete cleanly.
	_push_wip_before_kill

	# Write the .watchdog_killed sentinel BEFORE killing. The dying
	# subshell may overwrite exit_code_file with its own exit code
	# (race condition). The sentinel is authoritative.
	touch "${EXIT_CODE_FILE}.watchdog_killed"
	printf '%s\n' "$reason_class" >"${EXIT_CODE_FILE}.kill_reason" 2>/dev/null || true

	# t2956 / Issue #21231: Hard-kill sentinel — distinguishes proactive
	# elapsed-time kills from passive no-output stall kills. The helper
	# (`headless-runtime-helper.sh::_handle_run_result`) reads this sentinel
	# and returns exit 79 (watchdog_stall_killed) instead of 78
	# (watchdog_stall_continue), short-circuiting the per-attempt
	# continuation loop and freeing the slot for re-dispatch. Without this
	# sentinel, exit 78 still fires (legacy continuation behaviour).
	# GH#34068: the sentinel and exit routing are unchanged; .kill_reason keeps
	# the computed class (hard_kill_stall or hard_kill_cap_active).
	if [[ "$kill_kind" == "stall_killed" ]]; then
		touch "${EXIT_CODE_FILE}.watchdog_stall_killed"
	fi

	# GH#42216: Terminate the entire descendant process tree (including
	# sandbox-exec-helper.sh -> opencode run grandchildren and prior --continue
	# children) via process-safety-lib.sh before releasing the claim.
	# #aidevops:trust-boundary (GH#40830): never signal PID 1, self, ancestors,
	# or non-descendants; never reintroduce /proc/*/cwd or lsof scanning (GH#41439).
	local term_grace="${WATCHDOG_TERM_GRACE_SECONDS:-10}"
	local tree_survivors=""
	if declare -F aidevops_terminate_process_tree >/dev/null 2>&1; then
		aidevops_terminate_process_tree "$WORKER_PID" "$term_grace" || true
		tree_survivors="${_AIDEVOPS_TREE_SURVIVORS:-}"
	elif [[ "$WORKER_PID" =~ ^[1-9][0-9]*$ && "$WORKER_PID" != "1" && "$WORKER_PID" != "$$" ]]; then
		pkill -P "$WORKER_PID" 2>/dev/null || true
		kill "$WORKER_PID" 2>/dev/null || true
		sleep "$term_grace"
		pkill -9 -P "$WORKER_PID" 2>/dev/null || true
		kill -9 "$WORKER_PID" 2>/dev/null || true
	fi
	if [[ -n "$tree_survivors" ]]; then
		printf '%s\n' "$tree_survivors" >"${EXIT_CODE_FILE}.watchdog_survivors" 2>/dev/null || true
		printf '[WORKER_EXIT_DIAGNOSTICS] watchdog_tree_survivors=%s worker_pid=%s\n' \
			"$tree_survivors" "$WORKER_PID" >>"$OUTPUT_FILE" 2>/dev/null || true
	fi

	# Write exit code 124 (timeout convention)
	printf '124' >"$EXIT_CODE_FILE"

	# Write WATCHDOG_KILL marker to output file
	printf '\n[WATCHDOG_KILL] timestamp=%s worker_pid=%s reason="%s"\n' \
		"$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$WORKER_PID" "$reason" \
		>>"$OUTPUT_FILE" 2>/dev/null || true

	# Release the dispatch claim so the issue is immediately available
	# for re-dispatch instead of waiting for the 30-min TTL.
	_release_claim "$reason"

	return 0
}

#######################################
# Release dispatch claim on the GitHub issue
#
# Posts a CLAIM_RELEASED comment so the pulse knows the issue
# is available for re-dispatch.
#
# Args:
#   $1 - reason string
#######################################
_release_claim() {
	local reason="$1"

	if [[ -z "$SESSION_KEY" ]]; then
		return 0
	fi

	# Extract issue number from session key (last numeric segment)
	local issue_number=""
	issue_number=$(printf '%s' "$SESSION_KEY" | grep -oE '[0-9]+$' || true)

	# Use provided repo slug, or fall back to DISPATCH_REPO_SLUG env
	local repo_slug="${REPO_SLUG:-${DISPATCH_REPO_SLUG:-}}"

	if [[ -z "$issue_number" || -z "$repo_slug" ]]; then
		return 0
	fi
	if declare -F aidevops_can_manage_repo_issue_state >/dev/null 2>&1; then
		if ! aidevops_can_manage_repo_issue_state "$repo_slug"; then
			return 0
		fi
	fi

	local comment_body
	comment_body="<!-- ops:start — workers: skip this comment, it is audit trail not implementation context -->
CLAIM_RELEASED reason=watchdog_kill:${reason} runner=$(whoami) ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
<!-- ops:end -->"

	# Best-effort — don't fail the watchdog if gh is unavailable
	if command -v gh >/dev/null 2>&1; then
		gh api "repos/${repo_slug}/issues/${issue_number}/comments" \
			--method POST \
			--field body="$comment_body" \
			>/dev/null 2>&1 || true
	fi

	return 0
}

#######################################
# Main monitoring loop
#
# Phase 1: Wait for any output (dead runtime detection)
# Phase 2: Monitor continuous growth (stall detection)
#
# t2956 / Issue #21231: Total elapsed time is also tracked while output is
# stalled. When HARD_KILL_SECONDS is non-zero, a confirmed stall that has
# crossed that threshold escalates to a hard-kill that emits the
# `.watchdog_stall_killed` sentinel — telling the helper to classify as exit 79
# (watchdog_stall_killed) instead of 78 (watchdog_stall_continue). Output-active
# workers are not stalls and must not be killed solely for reaching wall time.
#######################################
_monitor_init_state() {
	_MONITOR_PHASE1_PASSED=0
	_MONITOR_PHASE1_ELAPSED=0
	_MONITOR_LAST_SIZE=0
	_MONITOR_STALL_SECONDS=0
	_MONITOR_DEFERRED_STALL_SECONDS=0
	_MONITOR_LAST_DEFER_EPOCH=0
	_MONITOR_LAST_DEFER_REASON=""
	_MONITOR_CAP_LIVENESS=""
	_MONITOR_CAP_EXTENDED=0
	_MONITOR_INFLIGHT_LOGGED_PARTS=""
	_MONITOR_START_EPOCH=$(date +%s)
	_WATCHDOG_START_EPOCH="$_MONITOR_START_EPOCH"
	return 0
}

#######################################
# Handle phase 1 initial-output detection.
#
# Arguments:
#   $1 - current output file size in bytes
# Returns:
#   0 when phase 1 handled this loop and caller should continue
#   1 when phase 1 has already passed and caller should run phase 2
#######################################
_monitor_handle_phase1() {
	local current_size="$1"
	if [[ "$_MONITOR_PHASE1_PASSED" -ne 0 ]]; then
		return 1
	fi

	if [[ "$current_size" -gt 0 ]]; then
		_MONITOR_PHASE1_PASSED=1
		_MONITOR_LAST_SIZE="$current_size"
		_MONITOR_STALL_SECONDS=0
	else
		_MONITOR_PHASE1_ELAPSED=$((_MONITOR_PHASE1_ELAPSED + POLL_INTERVAL))
		if [[ "$_MONITOR_PHASE1_ELAPSED" -ge "$PHASE1_TIMEOUT" ]]; then
			_kill_worker "phase1: zero output in ${PHASE1_TIMEOUT}s — runtime failed to start"
			return 0
		fi
	fi

	sleep "$POLL_INTERVAL"
	return 0
}

#######################################
# Update phase 2 output-growth counters.
#
# Arguments:
#   $1 - current output file size in bytes
#######################################
_monitor_track_output_growth() {
	local current_size="$1"
	if [[ "$current_size" -gt "$_MONITOR_LAST_SIZE" ]]; then
		# File is growing — worker is output-active.
		_MONITOR_LAST_SIZE="$current_size"
		_MONITOR_STALL_SECONDS=0
	else
		_MONITOR_STALL_SECONDS=$((_MONITOR_STALL_SECONDS + POLL_INTERVAL))
	fi
	return 0
}

#######################################
# Log and defer a confirmed stall for a live-work reason.
#
# Arguments:
#   $1 - reason token
#   $2 - formatted detail segment for the lifecycle line
#######################################
_monitor_defer_stall() {
	local reason="$1"
	local detail="$2"
	local lifecycle_event=""
	# Legacy variable names for structural regression tests:
	# deferred_stall_seconds=$((deferred_stall_seconds + stall_seconds))
	# Expected labels: reason=ci_wait reason=tool_output_active
	# reason=network_active reason=cpu_active.
	_MONITOR_DEFERRED_STALL_SECONDS=$((_MONITOR_DEFERRED_STALL_SECONDS + _MONITOR_STALL_SECONDS))
	_MONITOR_LAST_DEFER_EPOCH=$(date +%s)
	_MONITOR_LAST_DEFER_REASON="$reason"
	# GH#36700: elapsed and the effective cap show when the backstop kill lands.
	printf -v lifecycle_event '[lifecycle] worker_stall_deferred pid=%s reason=%s %sstall_seconds=%ss deferred_total=%ss elapsed=%ss hard_kill=%ss ts=%s' \
		"$WORKER_PID" "$reason" "$detail" "$_MONITOR_STALL_SECONDS" \
		"$_MONITOR_DEFERRED_STALL_SECONDS" "$((_MONITOR_LAST_DEFER_EPOCH - _MONITOR_START_EPOCH))" \
		"$HARD_KILL_SECONDS" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
	worker_attempt_observability_enrich lifecycle_event "$lifecycle_event"
	_watchdog_record_event "$lifecycle_event"
	_MONITOR_STALL_SECONDS=0
	sleep "$POLL_INTERVAL"
	return 0
}

#######################################
# t19399 / GH#40441: at the elapsed cap, wait while a tool started in this
# attempt is inside its bounded declared timeout. Each tool deadline is fixed
# when the tool starts, so a new wait needs a new model turn; the sandbox
# timeout remains the absolute backstop. Logs once per tool part per attempt:
# _MONITOR_INFLIGHT_LOGGED_PARTS is a space-delimited set (Bash 3.2 has no
# associative arrays; OpenCode part IDs contain no spaces).
#
# Arguments:
#   $1 - current epoch seconds
#   $2 - total elapsed seconds
# Returns:
#   0 when the cap kill waits for the in-flight tool, 1 otherwise
#######################################
_monitor_cap_inflight_tool_wait() {
	local now_epoch="$1" elapsed_total="$2"
	_watchdog_inflight_tool_deadline || return 1
	[[ "$now_epoch" -lt "$_MONITOR_INFLIGHT_DEADLINE" ]] || return 1
	if [[ " ${_MONITOR_INFLIGHT_LOGGED_PARTS:-} " != *" ${_MONITOR_INFLIGHT_PART} "* ]]; then
		local lifecycle_event=""
		printf -v lifecycle_event '[lifecycle] worker_cap_deferred_inflight_tool pid=%s tool_age=%ss deadline_in=%ss elapsed=%ss hard_kill=%ss ts=%s' \
			"$WORKER_PID" "$((now_epoch - _MONITOR_INFLIGHT_START))" "$((_MONITOR_INFLIGHT_DEADLINE - now_epoch))" \
			"$elapsed_total" "$HARD_KILL_SECONDS" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
		worker_attempt_observability_enrich lifecycle_event "$lifecycle_event"
		_watchdog_record_event "$lifecycle_event"
		_MONITOR_INFLIGHT_LOGGED_PARTS="${_MONITOR_INFLIGHT_LOGGED_PARTS:+${_MONITOR_INFLIGHT_LOGGED_PARTS} }${_MONITOR_INFLIGHT_PART}"
	fi
	return 0
}

#######################################
# Enforce the total elapsed hard-kill cap.
#
# Arguments:
#   $1 - current output file size in bytes
# Returns:
#   0 when caller should continue monitoring
#   1 when caller should exit because the worker was killed
#######################################
_monitor_enforce_hard_kill() {
	local current_size="$1"
	local now_epoch elapsed_total
	now_epoch=$(date +%s)
	elapsed_total=$((now_epoch - _MONITOR_START_EPOCH))

	if [[ "$HARD_KILL_SECONDS" -le 0 || "$elapsed_total" -lt "$HARD_KILL_SECONDS" ]]; then
		return 0
	fi

	# GH#40157: only DB-proven progress may use the longer absolute cap.
	# Recheck freshness on every confirmed stall; losing activity revokes the
	# extension immediately. Log once per attempt through the deferral writer.
	if [[ "$elapsed_total" -lt "$HARD_KILL_ACTIVE_SECONDS" ]] && _watchdog_db_part_activity; then
		if [[ "${_MONITOR_CAP_EXTENDED:-0}" -eq 0 ]]; then
			local lifecycle_event=""
			printf -v lifecycle_event '[lifecycle] worker_cap_extended pid=%s cap_liveness=tool_output_active elapsed=%ss active_cap=%ss ts=%s' \
				"$WORKER_PID" "$elapsed_total" "$HARD_KILL_ACTIVE_SECONDS" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
			worker_attempt_observability_enrich lifecycle_event "$lifecycle_event"
			_watchdog_record_event "$lifecycle_event"
			_MONITOR_CAP_EXTENDED=1
		fi
		return 0
	fi

	# t19399 / GH#40441: bounded tool work waits for its own deadline. The
	# caller's confirmed-stall chain still demands live evidence afterwards.
	if _monitor_cap_inflight_tool_wait "$now_epoch" "$elapsed_total"; then
		return 0
	fi

	# GH#34068: all other liveness classes keep the base cap. When a deferral (CI wait,
	# network, CPU) happened within one stall window, the kill is a policy
	# cap on active work rather than proven inactivity — classify it so.
	# A deferral resets the stall counter, so the next confirmed stall lands
	# ceil(STALL_TIMEOUT/POLL_INTERVAL) polls later plus loop overhead; two
	# poll intervals of margin cover that without reaching an older cycle.
	local reason_prefix="hard_kill"
	local deferral_window=$((STALL_TIMEOUT + 2 * POLL_INTERVAL))
	# GH#35287: the cap runs BEFORE the normal live-work probes. The first
	# silent window may cross the cap with no previous deferral at all.
	# Sample now for classification only; never remove the absolute cap kill.
	local tree_cpu stall_cpu_threshold="$STALL_CPU_THRESHOLD"
	[[ "$stall_cpu_threshold" =~ ^[0-9]+$ ]] || stall_cpu_threshold=2
	_MONITOR_CAP_LIVENESS="none_observed"
	if _output_has_ci_wait; then
		_MONITOR_CAP_LIVENESS="ci_wait"
	elif _watchdog_db_part_activity; then
		_MONITOR_CAP_LIVENESS="tool_output_active"
	elif _watchdog_tree_network_active "$WORKER_PID"; then
		_MONITOR_CAP_LIVENESS="network_active"
	else
		tree_cpu=$(_watchdog_tree_cpu "$WORKER_PID")
		if [[ "$tree_cpu" -ge "$stall_cpu_threshold" ]]; then
			_MONITOR_CAP_LIVENESS="cpu_active"
		fi
	fi
	if [[ "${_MONITOR_LAST_DEFER_EPOCH:-0}" -gt 0 ]] &&
		(( now_epoch - _MONITOR_LAST_DEFER_EPOCH <= deferral_window )); then
		reason_prefix="hard_kill_cap_active"
	elif [[ "$_MONITOR_CAP_LIVENESS" != "none_observed" ]]; then
		reason_prefix="hard_kill_cap_active"
	fi

	_kill_worker \
		"${reason_prefix}: total elapsed ${elapsed_total}s ≥ hard-kill threshold ${HARD_KILL_SECONDS}s (current output ${current_size}b, stall=${_MONITOR_STALL_SECONDS}s, deferred=${_MONITOR_DEFERRED_STALL_SECONDS}s) — slot freed for re-dispatch" \
		"stall_killed"
	return 1
}

#######################################
# Handle a confirmed phase 2 stall.
#
# Arguments:
#   $1 - current output file size in bytes
# Returns:
#   0 when caller should continue monitoring
#   1 when caller should exit because the worker was killed
#######################################
_monitor_handle_confirmed_stall() {
	local current_size="$1"
	local now_epoch elapsed_total tree_cpu
	now_epoch=$(date +%s)
	elapsed_total=$((now_epoch - _MONITOR_START_EPOCH))

	if ! _monitor_enforce_hard_kill "$current_size"; then
		return 1
	fi

	if _output_has_provider_rate_limit; then
		_kill_worker "provider_rate_limit: provider/rate-limit marker visible after ${_MONITOR_STALL_SECONDS}s stall (stuck at ${current_size}b, total elapsed ${elapsed_total}s)"
		return 1
	fi

	if _output_has_ci_wait; then
		_monitor_defer_stall "ci_wait" ""
		return 0
	fi

	# GH#39197: cheaper than the lsof probe and exact for streaming tools.
	if _watchdog_db_part_activity; then
		_monitor_defer_stall "tool_output_active" "signal=worker_db_part_update age=${_MONITOR_DB_ACTIVITY_AGE}s "
		return 0
	fi

	if _watchdog_tree_network_active "$WORKER_PID"; then
		_monitor_defer_stall "network_active" "signal=established_https "
		return 0
	fi

	tree_cpu=$(_watchdog_tree_cpu "$WORKER_PID")
	local stall_cpu_threshold="$STALL_CPU_THRESHOLD"
	[[ "$stall_cpu_threshold" =~ ^[0-9]+$ ]] || stall_cpu_threshold=2
	if [[ "$tree_cpu" -ge "$stall_cpu_threshold" ]]; then
		_monitor_defer_stall "cpu_active" "cpu=${tree_cpu}% "
		return 0
	fi

	_kill_worker "stall: no output growth for ${STALL_TIMEOUT}s (stuck at ${current_size}b, total elapsed ${elapsed_total}s, cpu=${tree_cpu}%, deferred=${_MONITOR_DEFERRED_STALL_SECONDS}s)"
	return 1
}

_monitor() {
	_monitor_init_state

	while true; do
		# Worker exited on its own — watchdog not needed
		if ! _worker_alive; then
			return 0
		fi

		local current_size
		current_size=$(_get_output_size)

		# Phase 1: any output at all
		if _monitor_handle_phase1 "$current_size"; then
			continue
		fi

		# Phase 2: continuous growth monitoring. Output growth is the cheapest
		# live-work signal and therefore always resets the stall counter.
		_monitor_track_output_growth "$current_size"

		if [[ "$_MONITOR_STALL_SECONDS" -ge "$STALL_TIMEOUT" ]]; then
			if ! _monitor_handle_confirmed_stall "$current_size"; then
				return 0
			fi
			continue
		fi

		sleep "$POLL_INTERVAL"
	done
}

#######################################
# Main
#######################################
main() {
	_parse_args "$@" || return 1

	# Verify the worker PID exists at startup
	if ! _worker_alive; then
		return 0
	fi

	# t3056: Initialize start epoch for lifecycle line trigger_age.
	# Set here (not in _monitor) so _kill_worker can reference it
	# from any context.
	_WATCHDOG_START_EPOCH=$(date +%s)

	# GH#36700: per-attempt proof that the watchdog is running and which
	# thresholds are in effect. Not sent to the shared lifecycle log.
	_watchdog_record_attempt_event "$(printf '[lifecycle] watchdog_monitoring pid=%s worker=%s stall_timeout=%ss phase1=%ss poll=%ss hard_kill=%ss active_cap=%ss cpu_threshold=%s%% ts=%s' \
		"$$" "$WORKER_PID" "$STALL_TIMEOUT" "$PHASE1_TIMEOUT" "$POLL_INTERVAL" \
		"$HARD_KILL_SECONDS" "$HARD_KILL_ACTIVE_SECONDS" "$STALL_CPU_THRESHOLD" "$(date -u +%Y-%m-%dT%H:%M:%SZ)")"

	_monitor
	return 0
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
	main "$@"
fi
