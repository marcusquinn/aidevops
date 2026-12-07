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
COMPLEXITY_SCAN_KILL_GRACE_SECS=$(_validate_int COMPLEXITY_SCAN_KILL_GRACE_SECS "${COMPLEXITY_SCAN_KILL_GRACE_SECS:-10}" 10 1)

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
	# Owner's own timeout, so inspecting runners with other config don't misjudge it.
	printf '%s\n' "$COMPLEXITY_SCAN_RUNNER_TIMEOUT_SECS" >"${LOCK_DIR}/timeout_secs"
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
	# Use the lock owner's recorded timeout; locks without one keep skip behaviour
	# unless our own timeout is the only known value (legacy locks return 1 above
	# only when started_at is missing).
	local owner_timeout=""
	if [[ -f "${LOCK_DIR}/timeout_secs" ]]; then
		owner_timeout=$(cat "${LOCK_DIR}/timeout_secs" 2>/dev/null || true)
	fi
	if [[ ! "$owner_timeout" =~ ^[0-9]+$ ]]; then
		# Legacy lock: owner's timeout unknown. Warn when overdue by our own
		# threshold, but never signal the owner.
		if [[ "$age" -gt $((COMPLEXITY_SCAN_RUNNER_TIMEOUT_SECS + COMPLEXITY_SCAN_HUNG_GRACE_SECS)) ]]; then
			_runner_log WARN "Lock owner pid=${owner_pid} is overdue (age=${age}s) but its timeout is unknown; not signalling"
		fi
		return 1
	fi
	local ceiling=$((owner_timeout + COMPLEXITY_SCAN_HUNG_GRACE_SECS))
	[[ "$age" -gt "$ceiling" ]] || return 1
	_runner_log WARN "Lock owner pid=${owner_pid} exceeded timeout ceiling (age=${age}s > ${ceiling}s)"
	[[ "$owner_pid" =~ ^[0-9]+$ && "$owner_pid" -gt 1 ]] || return 1
	local owner_args
	owner_args=$(ps -o args= -p "$owner_pid" 2>/dev/null || true)
	# Match the executable or the interpreter's script operand (first two words)
	# by basename — never a substring anywhere in args (an editor with the
	# script open must not match). Process incarnation: a live process younger
	# than the lock's recorded start cannot be the owner (PID reuse).
	local w1 w2 rest
	read -r w1 w2 rest <<<"$owner_args"
	local b1="${w1##*/}" b2="${w2##*/}"
	local is_runner=0
	if [[ "$b1" == complexity-scan-runner.sh ]]; then
		is_runner=1
	elif [[ "$b1" =~ ^(bash|sh|zsh)$ && "$b2" == complexity-scan-runner.sh ]]; then
		is_runner=1
	fi
	if [[ "$is_runner" -ne 1 ]]; then
		_runner_log WARN "Not signalling pid=${owner_pid}: command is not the complexity-scan-runner executable"
		return 1
	fi
	local proc_age
	proc_age=$(ps -o etime= -p "$owner_pid" 2>/dev/null | tr -d ' ' || true)
	if [[ -n "$proc_age" ]]; then
		local secs=0 days=0 hms="$proc_age"
		if [[ "$hms" == *-* ]]; then
			days="${hms%%-*}"
			hms="${hms#*-}"
		fi
		local part
		for part in ${hms//:/ }; do
			secs=$((secs * 60 + 10#$part))
		done
		secs=$((secs + 10#$days * 86400))
		if [[ "$secs" -lt $((age - 120)) ]]; then
			_runner_log WARN "Not signalling pid=${owner_pid}: process is younger than lock (pid reuse)"
			return 1
		fi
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
	# Reclaim by atomic rename (not rm -rf of the shared path), then verify the
	# renamed dir still belongs to the observed owner; if a successor took the
	# lock in between, restore it and skip.
	local grave="${LOCK_DIR}.reclaim.$$"
	if mv "$LOCK_DIR" "$grave" 2>/dev/null; then
		local moved_pid=""
		[[ -f "${grave}/pid" ]] && moved_pid=$(cat "${grave}/pid" 2>/dev/null || true)
		if [[ "$moved_pid" != "$owner_pid" ]]; then
			if mv "$grave" "$LOCK_DIR" 2>/dev/null; then
				_runner_log INFO "Skipping: lock changed owner during reclaim (pid=${moved_pid:-unknown})"
				return 1
			fi
		fi
		rm -rf "$grave" 2>/dev/null || true
	fi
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
	local pids=" ${scan_pid} "
	local p alive waited=0 new
	while :; do
		# Re-collect descendants each round so processes forked after the first
		# snapshot are also signalled; TERM only PIDs not yet seen.
		new=0
		for p in $(_descendant_pids "$scan_pid"); do
			case "$pids" in *" ${p} "*) ;; *)
				pids="${pids}${p} "
				kill -TERM "$p" 2>/dev/null || true
				new=1
				;;
			esac
		done
		if [[ "$waited" -eq 0 ]]; then
			kill -TERM "$scan_pid" 2>/dev/null || true
		fi
		# Keep the grace period open while ANY collected process is alive (the
		# scan's inner subshell may still be running its temp-tree cleanup).
		alive=0
		for p in $pids; do
			if kill -0 "$p" 2>/dev/null; then
				alive=1
				break
			fi
		done
		if [[ "$alive" -eq 0 && "$new" -eq 0 ]]; then
			break
		fi
		[[ "$waited" -lt "$COMPLEXITY_SCAN_KILL_GRACE_SECS" ]] || break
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

_RUNNER_SCAN_PID=""
_RUNNER_SCAN_TMP=""

# Remove the per-run temp base after the scan has been reaped.
_cleanup_scan_tmp() {
	if [[ -n "$_RUNNER_SCAN_TMP" && -d "$_RUNNER_SCAN_TMP" ]]; then
		rm -rf "$_RUNNER_SCAN_TMP" 2>/dev/null || true
	fi
	_RUNNER_SCAN_TMP=""
	return 0
}

# Signal handler: terminate and reap the owned scan, release the lock, exit.
_on_runner_signal() {
	local code="${1:-143}"
	if [[ -n "$_RUNNER_SCAN_PID" ]]; then
		_terminate_scan_tree "$_RUNNER_SCAN_PID" || true
		wait "$_RUNNER_SCAN_PID" 2>/dev/null || true
		_RUNNER_SCAN_PID=""
		_cleanup_scan_tmp
		rm -f "${COMPLEXITY_SCAN_TREE_HASH_FILE:-}" 2>/dev/null || true
	fi
	_release_lock
	exit "$code"
}

# Run the scan in a child subshell bounded by a wall-clock timeout. Polls from
# the foreground, so no background watchdog process exists to leak.
# Returns the scan's exit code, or 124 on timeout.
_run_scan_with_timeout() {
	local timeout_secs="$COMPLEXITY_SCAN_RUNNER_TIMEOUT_SECS"
	# Per-run temp base: the scan's complexity-scan-tree.* lives under it, so the
	# runner can remove it even when KILL prevents the scan's own EXIT trap.
	local tmp_parent="${AIDEVOPS_TEMP_DIR:-${HOME}/.aidevops/.agent-workspace/tmp}"
	mkdir -p "$tmp_parent" 2>/dev/null || true
	_RUNNER_SCAN_TMP=$(mktemp -d "${tmp_parent}/complexity-scan-run.XXXXXX" 2>/dev/null) || _RUNNER_SCAN_TMP=""
	if [[ -n "$_RUNNER_SCAN_TMP" ]]; then
		(
			export AIDEVOPS_TEMP_DIR="$_RUNNER_SCAN_TMP"
			run_weekly_complexity_scan
		) &
	else
		(run_weekly_complexity_scan) &
	fi
	local scan_pid=$!
	_RUNNER_SCAN_PID="$scan_pid"
	# TERM/INT: stop and reap the owned scan BEFORE releasing the lock and exiting.
	trap '_on_runner_signal 143' TERM
	trap '_on_runner_signal 130' INT
	local start now
	start=$(date +%s)
	while kill -0 "$scan_pid" 2>/dev/null; do
		now=$(date +%s)
		if [[ $((now - start)) -ge "$timeout_secs" ]]; then
			_runner_log WARN "Complexity scan timed out after ${timeout_secs}s (pid=${scan_pid}); terminating"
			_terminate_scan_tree "$scan_pid"
			wait "$scan_pid" 2>/dev/null || true
			_RUNNER_SCAN_PID=""
			_cleanup_scan_tmp
			# The scan cached the tree hash before running; invalidate it so the
			# interrupted scan is retried instead of skipped as "unchanged".
			rm -f "${COMPLEXITY_SCAN_TREE_HASH_FILE:-}" 2>/dev/null || true
			return 124
		fi
		sleep 1
	done
	local rc=0
	wait "$scan_pid" || rc=$?
	_RUNNER_SCAN_PID=""
	_cleanup_scan_tmp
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
