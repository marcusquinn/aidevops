#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# Exercise the production retry wrapper with deterministic transport and clock.
set -euo pipefail
SCRIPT_DIR="${BASH_SOURCE[0]%/*}/.."
# shellcheck source=../dispatch-preflight-read.sh
source "${SCRIPT_DIR}/dispatch-preflight-read.sh"
TEST_ROOT=$(mktemp -d)
trap 'rm -rf "$TEST_ROOT"' EXIT

_now_epoch() {
	printf '1000\n'
	return 0
}
sleep() {
	local duration="$1"
	printf '%s\n' "$duration" >>"${TEST_ROOT}/waits"
	SECONDS=$((SECONDS + duration))
	return 0
}
fixture_read() {
	local scenario="$1" count=0
	[[ ! -f "${TEST_ROOT}/count" ]] || read -r count <"${TEST_ROOT}/count"
	count=$((count + 1))
	printf '%s\n' "$count" >"${TEST_ROOT}/count"
	if [[ "$scenario" == recover && "$count" -gt 1 ]]; then
		printf 'verified\n'
		return 0
	fi
	# Partial paginated stdout must not survive a failed attempt.
	printf 'partial\n'
	case "$scenario" in
	recover|capped) printf '%s\n' '[gh-transport] error_kind=github-api-read-deferred attempted=false deferred_by=local_admission retry_at=1001.25' >&2 ;;
	budget) printf '%s\n' '[gh-transport] error_kind=github-api-read-deferred attempted=false deferred_by=local_admission retry_at=1008' >&2 ;;
	far) printf '%s\n' '[gh-transport] error_kind=github-api-read-deferred attempted=false deferred_by=local_admission retry_at=1016' >&2 ;;
	primary) printf '%s\n' '[gh-transport] error_kind=github-api-read-deferred attempted=false deferred_by=primary_cooldown retry_at=1001' >&2 ;;
	sent) printf '%s\n' '[gh-transport] error_kind=github-api-read-deferred attempted=true deferred_by=local_admission retry_at=1001' >&2 ;;
	error) printf 'API failure\n' >&2; return 1 ;;
	esac
	return 75
}

run_case() {
	local scenario="$1" expected_rc="$2" expected_calls="$3" rc=0 output="" calls=0
	rm -f "${TEST_ROOT}/count" "${TEST_ROOT}/waits"
	output=$(_dispatch_preflight_read fixture_read "$scenario" 2>"${TEST_ROOT}/error") || rc=$?
	read -r calls <"${TEST_ROOT}/count"
	[[ "$rc" == "$expected_rc" && "$calls" == "$expected_calls" ]]
	if [[ "$rc" == 0 ]]; then
		[[ "$output" == verified ]]
		[[ "$(<"${TEST_ROOT}/waits")" == 2 ]]
	else
		[[ -z "$output" ]]
	fi
	if [[ "$scenario" == far ]]; then
		[[ "$(<"${TEST_ROOT}/error")" == *'deferred_by=local_admission retry_at=1016'* ]]
	fi
	printf 'PASS preflight %s: rc=%s calls=%s\n' "$scenario" "$rc" "$calls"
	return 0
}
run_case recover 0 2
run_case capped 75 3
run_case far 75 1
run_case primary 75 1
run_case sent 75 1
run_case error 1 1
run_case budget 75 2

# The authoritative quota probe uses delivery without changing its caller's
# class, arguments, or exit status. No live GitHub request is made.
# shellcheck source=../pulse-rate-limit-circuit-breaker.sh
source "${SCRIPT_DIR}/pulse-rate-limit-circuit-breaker.sh"
_cb_gh_read() {
	printf '%s %s\n' "${AIDEVOPS_GH_ADMISSION_CLASS:-}" "$*"
	return 75
}
AIDEVOPS_GH_ADMISSION_CLASS=background
probe_rc=0
probe_output=$(_cb_rest_core_probe) || probe_rc=$?
[[ "$probe_rc" == 75 && "$probe_output" == 'delivery gh api -i user' ]]
[[ "$AIDEVOPS_GH_ADMISSION_CLASS" == background ]]
printf 'PASS authoritative quota probe retains delivery class and failure status\n'
