#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
#
# opencode-v2-restart-recovery-lib.sh — GH#43709: shared shell wrapper for
# pre-restart interrupted-session snapshot capture and post-restart health
# verification + TUI toast / durable advisory reporting across all managed
# OpenCode V2 service restart callers.

[[ -n "${_OPENCODE_V2_RESTART_RECOVERY_LIB_LOADED:-}" ]] && return 0
_OPENCODE_V2_RESTART_RECOVERY_LIB_LOADED=1

_OV2RR_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_OV2RR_HELPER="${_OV2RR_SCRIPT_DIR}/lib/opencode_v2_restart_recovery.py"
_OV2RR_UINT_RE='^[1-9][0-9]*$'

_opencode_v2_rr_default_state_home() {
	local state_home="${1:-}"
	if [[ -z "$state_home" ]]; then
		local v2_root="${AIDEVOPS_OPENCODE_V2_ROOT:-${HOME}/.aidevops/runtimes/opencode-v2}"
		state_home="${AIDEVOPS_OPENCODE_V2_STATE_HOME:-${v2_root}/state}"
	fi
	printf '%s\n' "$state_home"
	return 0
}

# Capture interrupted and keepalive sessions before stopping/restarting V2.
# Prints the generated restart_id on stdout when written; best-effort (never
# aborts the caller's restart sequence if python3 is unavailable).
opencode_v2_restart_capture_snapshot() {
	local old_pid="${1:-}"
	local reason="${2:-service_restart}"
	local state_home=""
	state_home=$(_opencode_v2_rr_default_state_home "${3:-}")
	[[ "$old_pid" =~ $_OV2RR_UINT_RE ]] || return 0
	[[ -r "$_OV2RR_HELPER" ]] || return 0
	command -v python3 >/dev/null 2>&1 || return 0
	local start_raw="" start_token=""
	start_raw=$(LC_ALL=C TZ=UTC ps -o lstart= -p "$old_pid" 2>/dev/null | awk '{$1=$1; print}' || true)
	if [[ -n "$start_raw" ]]; then
		start_token="ps:${start_raw}"
	fi
	python3 "$_OV2RR_HELPER" capture \
		--state-home "$state_home" \
		--old-pid "$old_pid" \
		--old-start-token "$start_token" \
		--reason "$reason" 2>/dev/null || true
	return 0
}

# Clear an unconsumed snapshot when service stop failed before restarting.
opencode_v2_restart_clear_snapshot() {
	local restart_id="${1:-}"
	local state_home=""
	state_home=$(_opencode_v2_rr_default_state_home "${2:-}")
	[[ -n "$restart_id" && -r "$_OV2RR_HELPER" ]] || return 0
	command -v python3 >/dev/null 2>&1 || return 0
	python3 "$_OV2RR_HELPER" clear-snapshot \
		--state-home "$state_home" \
		--restart-id "$restart_id" 2>/dev/null || true
	return 0
}

# Verify that the V2 service came back healthy after a restart/start attempt.
# Emits a V2 TUI toast and durable advisory on failure; clears prior failure
# advisory on success. Returns 0 when healthy, 1 when failed/unhealthy.
opencode_v2_restart_verify_health() {
	local state_home=""
	state_home=$(_opencode_v2_rr_default_state_home "${1:-}")
	local restart_rc="${2:-1}"
	local reason="${3:-service_restart}"
	if [[ ! -r "$_OV2RR_HELPER" ]] || ! command -v python3 >/dev/null 2>&1; then
		[[ "$restart_rc" -eq 0 ]]
		return $?
	fi
	python3 "$_OV2RR_HELPER" verify-health \
		--state-home "$state_home" \
		--restart-rc "$restart_rc" \
		--reason "$reason" 2>/dev/null
	return $?
}

# Emit a failure toast and durable advisory when restart cannot be verified.
opencode_v2_restart_record_failure() {
	local reason="${1:-service_restart}"
	local detail="${2:-OpenCode V2 service restart failed}"
	[[ -r "$_OV2RR_HELPER" ]] || return 0
	command -v python3 >/dev/null 2>&1 || return 0
	python3 "$_OV2RR_HELPER" record-failure \
		--reason "$reason" \
		--detail "$detail" 2>/dev/null || true
	return 0
}
