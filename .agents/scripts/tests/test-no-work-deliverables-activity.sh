#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# GH#42767: absence of Git deliverables does not prove zero model activity.
set -euo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../headless-runtime-worker-finish.sh
source "${TEST_DIR}/../headless-runtime-worker-finish.sh"

_HRW_CRASH_NO_WORK="no_work"
_HRW_CRASH_OVERWHELMED="overwhelmed"
_HRW_STATUS_FAILED="failed"
_HRW_STATUS_BLOCKED="blocked"
_HRW_TELEMETRY_SUCCESS="success"
_HRW_TELEMETRY_FAILED="failed"
_HRW_EVENT_FAILED="worker.failed"
_WORKER_START_EPOCH_MS="1234567890000"
_WORKER_PERSISTED_SESSION_ID="continued-session"

print_info() { return 0; }
_hrw_runtime_launch_confirmed() { return 0; }
_hrw_terminal_objective_complete() { return 1; }
_worker_produced_output() {
	printf 'noop'
	return 0
}
_hrff_resolved_attempt_activity_count() {
	local start_ms="$1" session_id="$2"
	[[ "$start_ms" == "1234567890000" && "$session_id" == "continued-session" ]] || return 1
	[[ "$activity" != "query_failed" ]] || return 1
	printf '%s' "$activity"
	return 0
}
_hrw_release_dispatch_claim() {
	release="$2"
	return 0
}
_report_failure_to_fast_fail() {
	failure="$2"
	crash="$3"
	return 0
}
check_finish() {
	local activity="$1" expected_release="$2" expected_failure="$3" expected_crash="$4" expected_class="$5"
	local release="" failure="" crash=""
	local _HRW_TERMINAL_OUTCOME="success" _HRW_FINAL_RUNTIME_STATUS="" _HRW_FINAL_RUNTIME_CLASSIFICATION="" _HRW_FINAL_RUNTIME_EVENT=""
	_hrw_finish_success_run "issue-42767" "fixture-worktree"
	if [[ "$release" != "$expected_release" || "$failure" != "$expected_failure" ||
		"$crash" != "$expected_crash" || "$_HRW_FINAL_RUNTIME_STATUS" != "failed" ||
		"$_HRW_FINAL_RUNTIME_CLASSIFICATION" != "$expected_class" ||
		"$_HRW_FINAL_RUNTIME_EVENT" != "worker.failed" || "$_HRW_TERMINAL_OUTCOME" != "failed" ]]; then
		printf 'FAIL activity=%s release=%s failure=%s crash=%s status=%s classification=%s outcome=%s\n' \
			"$activity" "$release" "$failure" "$crash" "$_HRW_FINAL_RUNTIME_STATUS" "$_HRW_FINAL_RUNTIME_CLASSIFICATION" "$_HRW_TERMINAL_OUTCOME"
		return 1
	fi
	printf 'PASS activity=%s failure=%s crash=%s\n' "${activity:-unknown}" "$failure" "${crash:-unclassified}"
	return 0
}

check_finish 0 worker_noop worker_noop_zero_output no_work no_work
check_finish 7 premature_exit premature_exit overwhelmed premature_exit
check_finish '' worker_failed worker_failed '' worker_failed
check_finish invalid worker_failed worker_failed '' worker_failed
check_finish query_failed worker_failed worker_failed '' worker_failed
