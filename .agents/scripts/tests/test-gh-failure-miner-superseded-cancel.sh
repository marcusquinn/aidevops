#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Replay fixtures for superseded cancel-in-progress runs (GH#40329).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
HELPER="${SCRIPT_DIR}/../gh-failure-miner-helper.sh"
EVENTS_LIB="${SCRIPT_DIR}/../gh-failure-miner-events.sh"
SIGNATURE_LIB="${SCRIPT_DIR}/../gh-failure-miner-signature.sh"

# shellcheck disable=SC1090
source <(sed -n '/^filter_failed_check_runs()/,/^}/p' "$SIGNATURE_LIB")

fail=0
check_count() {
	local label="$1" fixture="$2" expected="$3"
	local got
	got=$(filter_failed_check_runs "$fixture" | jq 'length')
	if [[ "$got" == "$expected" ]]; then
		printf 'PASS %s\n' "$label"
	else
		printf 'FAIL %s: expected %s got %s\n' "$label" "$expected" "$got"
		fail=1
	fi
	return 0
}

check_count "superseded cancelled then success -> 0" \
	'{"check_runs":[{"name":"x","conclusion":"cancelled","completed_at":"2026-01-01T01"},{"name":"x","conclusion":"cancelled","completed_at":"2026-01-01T02"},{"name":"x","conclusion":"success","completed_at":"2026-01-01T03"}]}' 0
check_count "cancelled-only, no newer run -> 1" \
	'{"check_runs":[{"name":"x","conclusion":"cancelled","completed_at":"2026-01-01T01"}]}' 1
check_count "cancelled mixed with failure -> 2" \
	'{"check_runs":[{"name":"x","conclusion":"cancelled","completed_at":"2026-01-01T01"},{"name":"x","conclusion":"failure","completed_at":"2026-01-01T02"},{"name":"x","conclusion":"success","completed_at":"2026-01-01T03"}]}' 2
check_count "success older than cancelled -> 1" \
	'{"check_runs":[{"name":"x","conclusion":"success","completed_at":"2026-01-01T01"},{"name":"x","conclusion":"cancelled","completed_at":"2026-01-01T02"}]}' 1

# Cross-event supersession of workflow-run failures (GH#41163).
# shellcheck disable=SC1090
source <(sed -n '/^later_cross_event_success_run_id()/,/^}/p' "$EVENTS_LIB")
# shellcheck disable=SC1090
source <(sed -n '/^workflow_failure_superseded_cross_event()/,/^}/p' "$EVENTS_LIB")

# Stub: the later run's jobs API, already reduced by --jq in production to
# {name, conclusion}. Fixtures list the job names that concluded success; a
# skipped job is added so name-only matching would be caught.
LATER_OK_JOBS='[]'
gh() {
	printf '%s\n' "$LATER_OK_JOBS" | jq -c '[(.[] | {name: ., conclusion: "success"}), {name: "scan-daily", conclusion: "skipped"}]'
	return 0
}

wf_run() {
	printf '{"id":%s,"workflow_id":7,"event":"%s","head_branch":"%s","status":"completed","conclusion":"%s","created_at":"%s"}' "$1" "$2" "$3" "$4" "$5"
	return 0
}

check_superseded() {
	local label="$1" runs="$2" failed_run="$3" failed_jobs="$4" ok_jobs="$5" expected_rc="$6"
	local rc=0
	LATER_OK_JOBS="$ok_jobs"
	workflow_failure_superseded_cross_event "o/r" "$runs" "$failed_run" main "$failed_jobs" || rc=$?
	if [[ "$rc" == "$expected_rc" ]]; then
		printf 'PASS %s\n' "$label"
	else
		printf 'FAIL %s: expected rc %s got %s\n' "$label" "$expected_rc" "$rc"
		fail=1
	fi
	return 0
}

sched_fail=$(wf_run 1 schedule main failure 2026-12-02T03:00:00Z)
push_ok=$(wf_run 2 push main success 2026-12-02T05:00:00Z)
push_ok_early=$(wf_run 3 push main success 2026-12-02T02:00:00Z)
push_fail=$(wf_run 4 push main failure 2026-12-02T06:00:00Z)

check_superseded "schedule fail then push success with the same job green -> dropped" \
	"{\"workflow_runs\":[${sched_fail},${push_ok}]}" "$sched_fail" '["lint"]' '["lint","test"]' 0
check_superseded "schedule fail then push success with the job skipped -> kept" \
	"{\"workflow_runs\":[${sched_fail},${push_ok}]}" "$sched_fail" '["scan-daily"]' '["lint","test"]' 1
check_superseded "push success older than the failure -> kept" \
	"{\"workflow_runs\":[${push_ok_early},${sched_fail}]}" "$sched_fail" '["lint"]' '["lint"]' 1
check_superseded "genuine repeated failure, no later success -> kept" \
	"{\"workflow_runs\":[${sched_fail},${push_fail}]}" "$sched_fail" '["lint"]' '["lint"]' 1
check_superseded "no failed job names (startup_failure) -> kept" \
	"{\"workflow_runs\":[${sched_fail},${push_ok}]}" "$sched_fail" '[]' '["lint"]' 1
check_superseded "workflow_dispatch on a feature branch -> kept" \
	"{\"workflow_runs\":[${push_ok}]}" "$(wf_run 5 workflow_dispatch feature/x failure 2026-12-02T03:00:00Z)" '["lint"]' '["lint"]' 1

exit "$fail"
