#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# complexity-scan-runner.sh — Standalone runner for the weekly complexity scan (t2903)
#
# Decouples the simplification/complexity scan from the pulse dispatch cycle.
# Previously invoked from `_run_preflight_stages` in pulse-dispatch-engine.sh,
# where it could consume 200-470s of the preflight budget per cycle (26%+ of
# the 1800s pulse stale ceiling) and starve downstream scanners.
#
# This wrapper sources the minimal set of pulse libraries needed to call
# `run_weekly_complexity_scan` (defined in pulse-simplification.sh) and runs
# under its own launchd schedule (sh.aidevops.complexity-scan, hourly).
#
# Architecture: identical to the contribution-watch-helper.sh + worker-watchdog.sh
# pattern — independent file-based lock so the scan never blocks dispatch and
# never overlaps itself, with a runner-level log for invocation visibility.
#
# Usage:
#   complexity-scan-runner.sh [run]    Run the scan (default; called by launchd)
#   complexity-scan-runner.sh help     Show usage
#
# Lock:    ~/.aidevops/.agent-workspace/locks/complexity-scan.lock
# Runner log: ~/.aidevops/logs/complexity-scan-runner.log
# Scan log: ~/.aidevops/logs/pulse.log (the underlying function writes here)
# Last-run: ~/.aidevops/logs/complexity-scan-last-run (touched by the scan itself)
#
# Part of aidevops framework: https://aidevops.sh

set -euo pipefail

# PATH normalisation for launchd/cron environments where PATH is minimal.
AIDEVOPS_PATH_PROFILE=daemon _aidevops_self="${BASH_SOURCE[0]:-$0}"
[[ "$_aidevops_self" == */* ]] || _aidevops_self="./${_aidevops_self}"
# shellcheck source=runtime-env.sh
[[ ! -f "${_aidevops_self%/*}/runtime-env.sh" ]] || source "${_aidevops_self%/*}/runtime-env.sh"

# SCRIPT_DIR resolution — uses BASH_SOURCE[0]:-$0 for zsh portability (GH#3931).
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"

# =============================================================================
# Source pulse libraries
# =============================================================================
# Order matters:
#   1. shared-constants.sh  — bash 4+ re-exec guard fires here at depth 1; also
#                             auto-sources shared-gh-wrappers.sh for gh_issue_list.
#   2. config-helper.sh     — provides config_get used by pulse-wrapper-config.sh
#                             (sourced with || true to match pulse-wrapper.sh).
#   3. worker-lifecycle-common.sh — provides _validate_int used by pulse-wrapper-config.sh.
#   4. credentials.sh       — picks up gh tokens / API keys before the scan calls gh.
#   5. pulse-wrapper-config.sh — defines LOGFILE, REPOS_JSON, COMPLEXITY_*, etc.
#   6. pulse-repo-meta.sh   — get_repo_role_by_slug, get_repo_path_by_slug.
#   7. pulse-simplification.sh — run_weekly_complexity_scan + helpers.
#   8. pulse-simplification-state.sh — _simplification_state_* helpers (called
#                                       transitively from the scan flow).
# Sourcing the lock acquisition AFTER these means the bash-4+ re-exec guard
# (which exec's the calling script) cannot orphan the lock.

# shellcheck source=/dev/null
source "${SCRIPT_DIR}/shared-constants.sh"
# shellcheck source=/dev/null
source "${SCRIPT_DIR}/config-helper.sh" 2>/dev/null || true
# shellcheck source=/dev/null
source "${SCRIPT_DIR}/worker-lifecycle-common.sh"

if [[ -f "${HOME}/.config/aidevops/credentials.sh" ]]; then
	# shellcheck source=/dev/null
	. "${HOME}/.config/aidevops/credentials.sh" 2>/dev/null || true
fi

# shellcheck source=/dev/null
source "${SCRIPT_DIR}/pulse-wrapper-config.sh"
# shellcheck source=/dev/null
source "${SCRIPT_DIR}/pulse-repo-meta.sh"

# Standalone launchd/cron runs do not enter through pulse-wrapper.sh, but the
# simplification issue builders use PULSE_START_EPOCH for signature footers.
# Centralise the bootstrap with pulse-merge-routine.sh so new standalone pulse
# runners do not need to duplicate the same set-u guard.
aidevops_ensure_pulse_start_epoch

# shellcheck source=/dev/null
source "${SCRIPT_DIR}/pulse-simplification.sh"
# shellcheck source=/dev/null
source "${SCRIPT_DIR}/pulse-simplification-state.sh"

# =============================================================================
# Runner-level state files
# =============================================================================

RUNNER_LOG_DIR=$(_resolve_log_dir)
RUNNER_LOG_FILE="${RUNNER_LOG_DIR}/complexity-scan-runner.log"
LOCK_DIR="${HOME}/.aidevops/.agent-workspace/locks/complexity-scan.lock"

# Wall-clock ceiling for one scan. A hung scan previously ran 12h+ burning CPU
# and blocking every later hourly run. Override via env (tests use small values).
COMPLEXITY_SCAN_RUNNER_TIMEOUT_SECS=$(_validate_int COMPLEXITY_SCAN_RUNNER_TIMEOUT_SECS "${COMPLEXITY_SCAN_RUNNER_TIMEOUT_SECS:-1800}" 1800 1)
# Extra seconds past the timeout before a live lock owner is considered hung.
COMPLEXITY_SCAN_HUNG_GRACE_SECS=300
# Seconds between TERM and KILL when terminating a timed-out scan.
COMPLEXITY_SCAN_KILL_GRACE_SECS="${COMPLEXITY_SCAN_KILL_GRACE_SECS:-10}"

mkdir -p "$(dirname "$RUNNER_LOG_FILE")" "$(dirname "$LOCK_DIR")"

# =============================================================================
# Logging
# =============================================================================

_runner_log() {
	local level="$1"
	shift
	local timestamp
	timestamp=$(date -u +%Y-%m-%dT%H:%M:%SZ)
	printf '[%s] [%s] %s\n' "$timestamp" "$level" "$*" >>"$RUNNER_LOG_FILE"
	return 0
}

# =============================================================================
# File-based lock (mkdir-based for bash 3.2 + macOS portability)
# =============================================================================
# mkdir is atomic on POSIX filesystems and works without flock (Linux-only) or
# any FD-inheritance gotchas. PID-based stale detection lets the next runner
# reclaim the lock if the previous instance crashed.

_release_lock() {
	rm -rf "$LOCK_DIR" 2>/dev/null || true
	return 0
}

_write_lock_owner() {
	printf '%s\n' "$$" >"${LOCK_DIR}/pid"
	date +%s >"${LOCK_DIR}/started_at"
	return 0
}

# Detect a live lock owner that has exceeded timeout + grace. Logs a WARN and,
# only when the PID is verified to be a complexity-scan-runner process, sends
# TERM so the lock can be reclaimed. Returns 0 if the owner is gone afterwards.
# Missing started_at (older lock dirs) returns 1 = keep live-PID skip behaviour.
# #aidevops:trust-boundary — never signal unverified, 0 or 1 PIDs.
_handle_hung_owner() {
	local owner_pid="$1"
	local started_at=""
	if [[ -f "${LOCK_DIR}/started_at" ]]; then
		started_at=$(cat "${LOCK_DIR}/started_at" 2>/dev/null || true)
	fi
	[[ "$started_at" =~ ^[0-9]+$ ]] || return 1
	local age=$(($(date +%s) - started_at))
	local ceiling=$((COMPLEXITY_SCAN_RUNNER_TIMEOUT_SECS + COMPLEXITY_SCAN_HUNG_GRACE_SECS))
	[[ "$age" -gt "$ceiling" ]] || return 1
	_runner_log WARN "Lock owner pid=${owner_pid} exceeded timeout ceiling (age=${age}s > ${ceiling}s)"
	[[ "$owner_pid" =~ ^[0-9]+$ && "$owner_pid" -gt 1 ]] || return 1
	local owner_args
	owner_args=$(ps -o args= -p "$owner_pid" 2>/dev/null || true)
	if [[ "$owner_args" != *complexity-scan-runner* ]]; then
		_runner_log WARN "Not signalling pid=${owner_pid}: command does not match complexity-scan-runner"
		return 1
	fi
	kill -TERM "$owner_pid" 2>/dev/null || true
	local i
	for i in 1 2 3 4 5; do
		kill -0 "$owner_pid" 2>/dev/null || return 0
		sleep 1
	done
	if kill -0 "$owner_pid" 2>/dev/null; then
		return 1
	fi
	return 0
}

_acquire_lock() {
	if mkdir "$LOCK_DIR" 2>/dev/null; then
		_write_lock_owner
		trap '_release_lock' EXIT INT TERM
		return 0
	fi

	# Lock dir exists — check if owner is alive.
	local owner_pid=""
	if [[ -f "${LOCK_DIR}/pid" ]]; then
		owner_pid=$(cat "${LOCK_DIR}/pid" 2>/dev/null || true)
	fi
	if [[ -n "$owner_pid" ]] && kill -0 "$owner_pid" 2>/dev/null; then
		if ! _handle_hung_owner "$owner_pid"; then
			_runner_log INFO "Skipping: previous instance still running (pid=${owner_pid})"
			return 1
		fi
	fi

	# Stale lock — reclaim. mkdir again after rm to confirm we won the race.
	# Best-effort rm: if removal fails (permissions/IO), the mkdir below will
	# still fail and we'll skip cleanly. Never let a failed cleanup brick the
	# scheduled job under `set -e`.
	rm -rf "$LOCK_DIR" 2>/dev/null || true
	if mkdir "$LOCK_DIR" 2>/dev/null; then
		_write_lock_owner
		trap '_release_lock' EXIT INT TERM
		_runner_log WARN "Reclaimed stale lock (was pid=${owner_pid:-unknown})"
		return 0
	fi
	_runner_log WARN "Could not acquire lock after stale-reclaim attempt"
	return 1
}

# =============================================================================
# Commands
# =============================================================================

# List all descendant PIDs of $1 (depth-first).
_descendant_pids() {
	local parent="$1"
	local child
	for child in $(pgrep -P "$parent" 2>/dev/null || true); do
		printf '%s\n' "$child"
		_descendant_pids "$child"
	done
	return 0
}

# Terminate the scan subshell and its descendants: TERM first (so the scan's own
# EXIT/TERM trap removes its complexity-scan-tree.* temp dir), then KILL
# survivors after a grace period. Only PIDs descended from $1 are signalled.
# #aidevops:trust-boundary — never signal 0, 1 or non-numeric PIDs.
_terminate_scan_tree() {
	local scan_pid="$1"
	[[ "$scan_pid" =~ ^[0-9]+$ && "$scan_pid" -gt 1 ]] || return 1
	local pids
	pids="$(_descendant_pids "$scan_pid" | tr '\n' ' ') ${scan_pid}"
	local p
	for p in $pids; do
		kill -TERM "$p" 2>/dev/null || true
	done
	local waited=0
	while [[ "$waited" -lt "$COMPLEXITY_SCAN_KILL_GRACE_SECS" ]]; do
		kill -0 "$scan_pid" 2>/dev/null || break
		sleep 1
		waited=$((waited + 1))
	done
	for p in $pids; do
		if kill -0 "$p" 2>/dev/null; then
			kill -KILL "$p" 2>/dev/null || true
		fi
	done
	return 0
}

# Run the scan in a child subshell bounded by a wall-clock timeout. Polls from
# the foreground, so no background watchdog process exists to leak.
# Returns the scan's exit code, or 124 on timeout.
_run_scan_with_timeout() {
	local timeout_secs="$COMPLEXITY_SCAN_RUNNER_TIMEOUT_SECS"
	(run_weekly_complexity_scan) &
	local scan_pid=$!
	local start now
	start=$(date +%s)
	while kill -0 "$scan_pid" 2>/dev/null; do
		now=$(date +%s)
		if [[ $((now - start)) -ge "$timeout_secs" ]]; then
			_runner_log WARN "Complexity scan timed out after ${timeout_secs}s (pid=${scan_pid}); terminating"
			_terminate_scan_tree "$scan_pid"
			wait "$scan_pid" 2>/dev/null || true
			return 124
		fi
		sleep 1
	done
	local rc=0
	wait "$scan_pid" || rc=$?
	return "$rc"
}

cmd_run() {
	_runner_log INFO "Starting complexity scan (pid=$$)"
	if ! _acquire_lock; then
		exit 0
	fi

	local scan_exit=0
	_run_scan_with_timeout || scan_exit=$?
	_runner_log INFO "Complexity scan completed (exit=${scan_exit})"
	return "$scan_exit"
}

cmd_help() {
	cat <<EOF
complexity-scan-runner.sh — Standalone runner for the weekly complexity scan (t2903)

Usage:
  complexity-scan-runner.sh [run]    Run the scan (default; called by launchd)
  complexity-scan-runner.sh help     Show this help

Scheduled via launchd: sh.aidevops.complexity-scan (hourly, RunAtLoad=true).
Install via setup.sh / setup_complexity_scan in .agents/scripts/setup/modules/schedulers.sh.

Paths:
  Lock dir:    ${LOCK_DIR}
  Runner log:  ${RUNNER_LOG_FILE}
  Scan log:    ${LOGFILE:-~/.aidevops/logs/pulse.log}
  Last-run:    ${COMPLEXITY_SCAN_LAST_RUN:-~/.aidevops/logs/complexity-scan-last-run}

The underlying scan (run_weekly_complexity_scan in pulse-simplification.sh)
performs its own internal interval check (COMPLEXITY_SCAN_INTERVAL, 15 min)
so hourly runner invocations are always safe.
EOF
	return 0
}

# =============================================================================
# Entry point
# =============================================================================

# Allow tests to source this file for its functions without running a command.
if [[ "${COMPLEXITY_SCAN_RUNNER_SOURCE_ONLY:-0}" == "1" ]]; then
	return 0 2>/dev/null || exit 0
fi

_subcommand="${1:-run}"
case "$_subcommand" in
run | --run | "")
	cmd_run
	;;
help | -h | --help)
	cmd_help
	;;
*)
	echo "Unknown command: $_subcommand" >&2
	echo "Run '$0 help' for usage." >&2
	exit 2
	;;
esac
