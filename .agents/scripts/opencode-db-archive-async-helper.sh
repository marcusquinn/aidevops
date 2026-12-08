#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# shellcheck source=mkdir-exclusive.sh
source "${BASH_SOURCE[0]%/*}/mkdir-exclusive.sh"
# shellcheck source=portable-stat.sh
source "${BASH_SOURCE[0]%/*}/portable-stat.sh"

# opencode-db-archive-async-helper.sh — Async background OpenCode DB archive runner (GH#21105).
#
# Designed to be invoked by the dedicated opencode-db-archive scheduler
# installed by setup_opencode_db_archive, so archive/VACUUM work stays outside
# the pulse dispatch preflight path.
#
# Background (GH#21105):
#   The synchronous call `opencode-db-archive.sh archive --max-duration-seconds 30`
#   was consuming its full 30s time budget every preflight cycle, contributing
#   ~30s to the parent stage's 60-133s total. GH#25136 moved the async trigger
#   out of pulse preflight entirely. Archiving is catch-up work, not dispatch
#   work; this helper preserves the single-runner lock for the dedicated
#   scheduler while leaving cadence control to systemd/launchd/cron.
#
# Lifecycle:
#   1. Acquire a mkdir-based single-runner lock (~/.aidevops/logs/opencode-db-archive.lock).
#   2. Invoke opencode-db-archive.sh archive-all with the configured per-DB budget.
#   3. Update ~/.aidevops/logs/opencode-db-archive.last-run on success.
#   4. Release lock on EXIT/INT/TERM (trap).
#
# Usage (normally installed by setup.sh):
#   opencode-db-archive-async-helper.sh
#
# Environment:
#   OPENCODE_DB_ARCHIVE_ASYNC_BUDGET_SEC  — seconds per DB (default 60)
#   OPENCODE_DB_ARCHIVE_FORCE             — 1 = run even after a complete pass today
#
# Observability (for pulse-diagnose-helper.sh):
#   ~/.aidevops/logs/opencode-db-archive.log      — progress log
#   ~/.aidevops/logs/opencode-db-archive.last-run — epoch of last successful run
#   ~/.aidevops/logs/opencode-db-archive.lock/    — lock dir (present = running)
#   ~/.aidevops/logs/opencode-db-archive.lock/pid — PID of holder

set -euo pipefail

# ============================================================
# PATHS
# ============================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly LOG_DIR="${HOME}/.aidevops/logs"
readonly LOGFILE="${LOG_DIR}/opencode-db-archive.log"
readonly LOCK_DIR="${LOG_DIR}/opencode-db-archive.lock"
readonly PID_FILE="${LOCK_DIR}/pid"
readonly LAST_RUN_FILE="${LOG_DIR}/opencode-db-archive.last-run"
readonly DEFERRALS_FILE="${LOG_DIR}/opencode-db-archive.deferrals"
readonly BLOCKED_NOTICE_FILE="${LOG_DIR}/opencode-db-archive.blocked-notice"
readonly ARCHIVE_HELPER="${SCRIPT_DIR}/opencode-db-archive.sh"

# Per-DB time budget. Larger than the inline 30s default — async runs are not
# on the critical path, so we let each invocation make more progress.
OPENCODE_DB_ARCHIVE_ASYNC_BUDGET_SEC="${OPENCODE_DB_ARCHIVE_ASYNC_BUDGET_SEC:-60}"
OPENCODE_DB_ARCHIVE_ASYNC_BUDGET_SEC="${OPENCODE_DB_ARCHIVE_ASYNC_BUDGET_SEC//[!0-9]/}"
[[ -n "$OPENCODE_DB_ARCHIVE_ASYNC_BUDGET_SEC" ]] || OPENCODE_DB_ARCHIVE_ASYNC_BUDGET_SEC=60

# GH#41712: idle-event expiry frees overflow-page chains, so its cost scales with
# payload bytes. On DBs at or above the threshold (default 50 GiB), the
# worker-events pass gets a larger per-DB budget so scheduled capacity keeps up
# with event inflow. Smaller DBs keep the base budget.
OPENCODE_DB_ARCHIVE_EVENT_BUDGET_SEC="${OPENCODE_DB_ARCHIVE_EVENT_BUDGET_SEC:-300}"
OPENCODE_DB_ARCHIVE_EVENT_BUDGET_SEC="${OPENCODE_DB_ARCHIVE_EVENT_BUDGET_SEC//[!0-9]/}"
[[ -n "$OPENCODE_DB_ARCHIVE_EVENT_BUDGET_SEC" ]] || OPENCODE_DB_ARCHIVE_EVENT_BUDGET_SEC=300
OPENCODE_DB_ARCHIVE_LARGE_DB_BYTES="${OPENCODE_DB_ARCHIVE_LARGE_DB_BYTES:-53687091200}"
[[ "$OPENCODE_DB_ARCHIVE_LARGE_DB_BYTES" =~ ^[0-9]+$ ]] || OPENCODE_DB_ARCHIVE_LARGE_DB_BYTES=53687091200

mkdir -p "$LOG_DIR"

# ============================================================
# LOCK MANAGEMENT (mkdir-based — POSIX atomic, macOS-safe)
# ============================================================

_lock_release() {
	rm -rf "$LOCK_DIR" 2>/dev/null || true
	return 0
}

_lock_signal_exit() {
	local exit_code="$1"
	trap '' INT TERM
	if [[ -n "${_ARCHIVE_CHILD_PID:-}" ]]; then
		kill -TERM "$_ARCHIVE_CHILD_PID" 2>/dev/null || true
		wait "$_ARCHIVE_CHILD_PID" 2>/dev/null || true
	fi
	exit "$exit_code"
	return 1
}

_async_exit() {
	local exit_code="$1"
	echo "[opencode-db-archive-async] Terminal: PID=$$ rc=${exit_code} at $(date -u '+%Y-%m-%dT%H:%M:%SZ')" >>"$LOGFILE"
	if [[ "${_ARCHIVE_LOCK_OWNED:-0}" == 1 ]]; then
		_lock_release
	fi
	return 0
}

_lock_install_traps() {
	trap '_async_exit "$?"' EXIT
	trap '_lock_signal_exit 130' INT
	trap '_lock_signal_exit 143' TERM
	return 0
}

# Check whether the PID that holds the lock is still alive.
# Uses kill -0 (existence) + ps comm= (command-aware, guards against PID reuse).
# Returns 0 if alive, 1 if dead or indeterminate.
_is_pid_alive() {
	local pid="$1"
	[[ -z "$pid" ]] && return 1
	[[ "$pid" =~ ^[0-9]+$ ]] || return 1

	if ! kill -0 "$pid" 2>/dev/null; then
		return 1
	fi

	local comm
	comm=$(ps -p "$pid" -o comm= 2>/dev/null || true)
	if [[ -z "$comm" ]]; then
		return 1
	fi

	return 0
}

# Finish acquisition only after recording the owner successfully.
_lock_finish_acquire() {
	if ! printf '%s\n' "$$" >"$PID_FILE"; then
		rm -f "$PID_FILE" 2>/dev/null || true
		rmdir "$LOCK_DIR" 2>/dev/null || true
		return 1
	fi
	_ARCHIVE_LOCK_OWNED=1
	_lock_install_traps
	return 0
}

_lock_acquire() {
	_LOCK_SKIP_REASON="Lock unavailable"
	if mkdir "$LOCK_DIR" 2>/dev/null; then
		_lock_finish_acquire
		return $?
	fi

	local lock_pid=""
	if [[ -f "$PID_FILE" ]]; then
		lock_pid=$(<"$PID_FILE")
	fi
	if [[ "$lock_pid" =~ ^[1-9][0-9]*$ ]]; then
		_LOCK_SKIP_REASON="Lock held by live instance (PID ${lock_pid})"
		_is_pid_alive "$lock_pid" && return 1
		echo "[opencode-db-archive-async] Reclaiming stale lock (PID ${lock_pid} no longer alive)" >>"$LOGFILE"
	else
		local grace="${AIDEVOPS_LOCK_OWNERLESS_GRACE_SECONDS:-300}"
		local mtime="" now="" age=""
		[[ "$grace" =~ ^[0-9]+$ && ${#grace} -le 9 ]] || grace=300
		_LOCK_SKIP_REASON="Ownerless lock age unavailable"
		case "$(uname)" in
		Darwin* | FreeBSD*)
			mtime=$(stat -f %m "$LOCK_DIR" 2>/dev/null) || return 1
			;;
		*)
			mtime=$(stat -c %Y "$LOCK_DIR" 2>/dev/null) || return 1
			;;
		esac
		[[ "$mtime" =~ ^[0-9]+$ ]] || return 1
		now=$(date +%s) || return 1
		age=$((now - mtime))
		_LOCK_SKIP_REASON="Young ownerless lock (age ${age}s, grace ${grace}s)"
		((age > 10#$grace)) || return 1
		# Re-read the owner: a live acquirer may have written it during stat.
		if [[ -f "$PID_FILE" ]]; then
			lock_pid=$(<"$PID_FILE")
			[[ "$lock_pid" =~ ^[1-9][0-9]*$ ]] && return 1
		fi
		echo "[opencode-db-archive-async] Reclaiming ownerless lock (age ${age}s)" >>"$LOGFILE"
	fi
	rm -rf "$LOCK_DIR" 2>/dev/null || true
	if mkdir "$LOCK_DIR" 2>/dev/null; then
		_lock_finish_acquire
		return $?
	fi

	return 1
}

_update_last_run() {
	date +%s >"$LAST_RUN_FILE" 2>/dev/null || true
	return 0
}

# GH#35517: the scheduler fires hourly overnight so DBs held by OpenCode get
# several idle-gated attempts. After one complete fleet pass today, later
# invocations are no-ops unless OPENCODE_DB_ARCHIVE_FORCE=1.
_epoch_local_day() {
	local epoch="$1"
	date -r "$epoch" +%Y-%m-%d 2>/dev/null || date -d "@${epoch}" +%Y-%m-%d 2>/dev/null || true
	return 0
}

_completed_today() {
	local last_run=""
	[[ "${OPENCODE_DB_ARCHIVE_FORCE:-0}" != 1 ]] || return 1
	[[ -f "$LAST_RUN_FILE" ]] || return 1
	last_run=$(tr -cd '0-9' <"$LAST_RUN_FILE" 2>/dev/null || true)
	[[ -n "$last_run" ]] || return 1
	[[ "$(_epoch_local_day "$last_run")" == "$(date +%Y-%m-%d)" ]]
	return $?
}

# GH#37656: escalation. Count consecutive deferrals; after N deferrals or more
# than OPENCODE_DB_ARCHIVE_STALE_HOURS since the last rc=0, write one notice
# naming the blocking holder (PID, command, age). Never kills holders.
_blocking_holder_summary() {
	local db="${OPENCODE_DB_PATH:-${OPENCODE_DB:-${XDG_DATA_HOME:-${HOME}/.local/share}/opencode/opencode.db}}"
	local pid="" comm="" age=""
	command -v lsof >/dev/null 2>&1 || return 0
	pid=$(lsof -t "$db" 2>/dev/null || true)
	pid="${pid%%$'\n'*}"
	[[ "$pid" =~ ^[0-9]+$ ]] || return 0
	comm=$(ps -o args= -p "$pid" 2>/dev/null | cut -c1-80 || true)
	age=$(ps -o etime= -p "$pid" 2>/dev/null | tr -d ' ' || true)
	printf 'PID %s (%s, up %s)' "$pid" "${comm:-unknown}" "${age:-unknown}"
	return 0
}

# List every DB holder with no activity heartbeat (TUIs that predate the
# heartbeat plugin): PID, age and tmux pane when known. Never prints pane text.
_heartbeat_less_holders_summary() {
	local db="${OPENCODE_DB_PATH:-${OPENCODE_DB:-${XDG_DATA_HOME:-${HOME}/.local/share}/opencode/opencode.db}}"
	local dir="${OPENCODE_DB_ACTIVITY_DIR:-${HOME:-}/.aidevops/.agent-workspace/state/opencode-activity}"
	local pids pid age pane out file
	local count=0 found=0
	command -v lsof >/dev/null 2>&1 || return 0
	local targets=("$db") sidecar
	for sidecar in "${db}-wal" "${db}-shm"; do
		[[ -e "$sidecar" ]] && targets+=("$sidecar")
	done
	pids=$(lsof -t "${targets[@]}" 2>/dev/null | sort -u || true)
	while IFS= read -r pid; do
		[[ "$pid" =~ ^[0-9]+$ ]] || continue
		found=0
		for file in "$dir/${pid}"-*.json; do
			[[ -f "$file" ]] && found=1
		done
		[[ "$found" -eq 0 ]] || continue
		age=$(ps -o etime= -p "$pid" 2>/dev/null | tr -d ' ' || true)
		[[ -n "$age" ]] || age=unknown
		pane=""
		if [[ -r "/proc/${pid}/environ" ]]; then
			pane=$(tr '\0' '\n' <"/proc/${pid}/environ" 2>/dev/null | awk -F= '$1 == "TMUX_PANE" && $2 ~ /^%[0-9]+$/ { print $2; exit }' || true)
		fi
		out+="${out:+, }PID ${pid} (up ${age:-unknown}${pane:+, tmux pane ${pane}})"
		count=$((count + 1))
	done <<<"$pids"
	[[ "$count" -gt 0 ]] || return 0
	printf '%s heartbeat-less holder(s): %s' "$count" "$out"
	return 0
}

_record_deferral() {
	local max_deferrals="${OPENCODE_DB_ARCHIVE_ESCALATE_DEFERRALS:-24}"
	local stale_hours="${OPENCODE_DB_ARCHIVE_STALE_HOURS:-72}"
	local count=0 last_run="" now="" stale=0 holder="" hbless=""
	[[ "$max_deferrals" =~ ^[0-9]+$ ]] || max_deferrals=24
	[[ "$stale_hours" =~ ^[0-9]+$ ]] || stale_hours=72
	if [[ -f "$DEFERRALS_FILE" ]]; then
		count=$(tr -cd '0-9' <"$DEFERRALS_FILE" 2>/dev/null || true)
	fi
	[[ "$count" =~ ^[0-9]+$ ]] || count=0
	count=$((10#$count + 1))
	printf '%s\n' "$count" >"$DEFERRALS_FILE" 2>/dev/null || true
	if [[ -f "$LAST_RUN_FILE" ]]; then
		last_run=$(tr -cd '0-9' <"$LAST_RUN_FILE" 2>/dev/null || true)
		now=$(date +%s)
		if [[ "$last_run" =~ ^[0-9]+$ ]] && ((now - 10#$last_run > stale_hours * 3600)); then
			stale=1
		fi
	fi
	if ((count < max_deferrals && stale == 0)); then
		return 0
	fi
	holder=$(_blocking_holder_summary)
	hbless=$(_heartbeat_less_holders_summary)
	local rdb="${OPENCODE_DB_PATH:-${OPENCODE_DB:-${XDG_DATA_HOME:-${HOME}/.local/share}/opencode/opencode.db}}"
	# Always rewrite so holder changes and the recovery command stay current.
	printf 'OpenCode DB archive has not completed after %s consecutive deferral(s)%s. Blocking holder: %s.%s Safe action: close or restart those OpenCode sessions (OPENCODE_DB_PATH=%q opencode-session-restart-helper.sh stop --yes covers heartbeat-less tmux TUIs). Holders are never killed automatically.\n' \
		"$count" "$([[ "$stale" == 1 ]] && printf ' (>%sh since last success)' "$stale_hours")" "${holder:-not identified}" "${hbless:+ Also: ${hbless}.}" "$rdb" >"$BLOCKED_NOTICE_FILE" 2>/dev/null || true
	echo "[opencode-db-archive-async] NOTICE: $(<"$BLOCKED_NOTICE_FILE")" >>"$LOGFILE"
	return 0
}

# GH#38491: after today's full pass, the hourly timer still expires event rows
# of terminated worker sessions (one 10 GiB worker took under a day), so dead
# worker events never wait for the next day or the 7-day worker retention.
# Deferrals here are expected and do not count toward the full-pass escalation.
# Print the worker-events per-DB budget: the larger event budget when any
# inventoried DB is at or above the large-DB threshold, else the base budget.
_event_pass_budget() {
	local base="$OPENCODE_DB_ARCHIVE_ASYNC_BUDGET_SEC"
	local selected="${OPENCODE_DB_PATH:-${OPENCODE_DB:-${XDG_DATA_HOME:-${HOME}/.local/share}/opencode/opencode.db}}"
	local inventory_lib="${SCRIPT_DIR}/opencode-db-inventory-lib.sh"
	local db size
	if ((OPENCODE_DB_ARCHIVE_EVENT_BUDGET_SEC > base)) && [[ -f "$inventory_lib" ]]; then
		# shellcheck source=opencode-db-inventory-lib.sh
		source "$inventory_lib"
		while IFS= read -r -d '' db; do
			size=$(_file_size_bytes "$db" || true)
			[[ "$size" =~ ^[0-9]+$ ]] || continue
			if ((size >= OPENCODE_DB_ARCHIVE_LARGE_DB_BYTES)); then
				base="$OPENCODE_DB_ARCHIVE_EVENT_BUDGET_SEC"
				break
			fi
		done < <(opencode_db_inventory "$selected")
	fi
	printf '%s\n' "$base"
	return 0
}

_run_worker_event_pass() {
	local mode="${1:-only}"
	local rc=0
	local event_budget
	event_budget=$(_event_pass_budget)
	if [[ "$mode" == "only" ]]; then
		echo "[opencode-db-archive-async] Full pass already completed today — running worker event expiry only (OPENCODE_DB_ARCHIVE_FORCE=1 forces a full pass)" >>"$LOGFILE"
	else
		# GH#38630: expiry of idle-session events needs no idle holders, so it
		# runs first and still frees space when the full pass defers (rc=2).
		echo "[opencode-db-archive-async] Running idle-session event expiry before the full pass (independent of holders)" >>"$LOGFILE"
	fi
	"$ARCHIVE_HELPER" archive-all --worker-events-only --max-duration-seconds "$event_budget" >>"$LOGFILE" 2>&1 &
	_ARCHIVE_CHILD_PID=$!
	wait "$_ARCHIVE_CHILD_PID" || rc=$?
	_ARCHIVE_CHILD_PID=""
	echo "[opencode-db-archive-async] Worker event expiry finished rc=${rc} (0=complete, 2=deferred)" >>"$LOGFILE"
	return 0
}

# ============================================================
# MAIN
# ============================================================

main() {
	_lock_install_traps
	echo "[opencode-db-archive-async] PID=$$ starting at $(date -u '+%Y-%m-%dT%H:%M:%SZ')" >>"$LOGFILE"

	if [[ ! -x "$ARCHIVE_HELPER" ]]; then
		echo "[opencode-db-archive-async] ERROR: $ARCHIVE_HELPER not found or not executable — skipping" >>"$LOGFILE"
		return 0
	fi

	local completed=0
	_completed_today && completed=1

	if ! _lock_acquire; then
		echo "[opencode-db-archive-async] ${_LOCK_SKIP_REASON:-Lock unavailable} — skipping this invocation" >>"$LOGFILE"
		return 0
	fi

	if [[ "$completed" -eq 1 ]]; then
		_run_worker_event_pass
		return 0
	fi

	_run_worker_event_pass before-full

	echo "[opencode-db-archive-async] Starting archive (budget=${OPENCODE_DB_ARCHIVE_ASYNC_BUDGET_SEC}s)" >>"$LOGFILE"

	local rc=0
	"$ARCHIVE_HELPER" archive-all --max-duration-seconds "$OPENCODE_DB_ARCHIVE_ASYNC_BUDGET_SEC" >>"$LOGFILE" 2>&1 &
	_ARCHIVE_CHILD_PID=$!
	wait "$_ARCHIVE_CHILD_PID" || rc=$?
	_ARCHIVE_CHILD_PID=""

	if [[ "$rc" -eq 0 ]]; then
		rm -f "$DEFERRALS_FILE" "$BLOCKED_NOTICE_FILE" 2>/dev/null || true
		_update_last_run
		echo "[opencode-db-archive-async] Completed successfully at $(date -u '+%Y-%m-%dT%H:%M:%SZ'). last-run updated." >>"$LOGFILE"
	elif [[ "$rc" -eq 2 ]]; then
		echo "[opencode-db-archive-async] Protected skip/deferred: active holder, changing WAL, incomplete checkpoint evidence, or per-DB deadline — last-run NOT updated" >>"$LOGFILE"
		_record_deferral
		# GH#37656: a protected deferral is an expected outcome, not a failed
		# scheduler unit (same mapping as opencode-db-maintenance-helper.sh).
		return 0
	elif [[ "$rc" -eq 3 ]]; then
		echo "[opencode-db-archive-async] Unsupported OpenCode schema — active data left untouched and last-run NOT updated" >>"$LOGFILE"
	else
		echo "[opencode-db-archive-async] archive exited with rc=${rc} — last-run NOT updated" >>"$LOGFILE"
	fi

	return "$rc"
}

main "$@"
