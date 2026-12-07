#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# test-complexity-scan-runner-standalone.sh — standalone runner bootstrap guard.

set -uo pipefail

SCRIPT_DIR_TEST="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
SCRIPTS_DIR="$(cd "${SCRIPT_DIR_TEST}/.." && pwd)" || exit 1

RUNNER_FILE="${SCRIPTS_DIR}/complexity-scan-runner.sh"
SHARED_CONSTANTS_FILE="${SCRIPTS_DIR}/shared-constants.sh"

if [[ -t 1 ]]; then
	TEST_GREEN=$'\033[0;32m'
	TEST_RED=$'\033[0;31m'
	TEST_NC=$'\033[0m'
else
	TEST_GREEN="" TEST_RED="" TEST_NC=""
fi

TESTS_RUN=0
TESTS_FAILED=0

pass() {
	local name="$1"
	TESTS_RUN=$((TESTS_RUN + 1))
	printf '  %sPASS%s %s\n' "$TEST_GREEN" "$TEST_NC" "$name"
	return 0
}

fail() {
	local name="$1"
	local detail="${2:-}"
	TESTS_RUN=$((TESTS_RUN + 1))
	TESTS_FAILED=$((TESTS_FAILED + 1))
	printf '  %sFAIL%s %s\n' "$TEST_RED" "$TEST_NC" "$name"
	if [[ -n "$detail" ]]; then
		printf '       %s\n' "$detail"
	fi
	return 0
}

if [[ ! -f "$RUNNER_FILE" ]]; then
	printf '%sFATAL%s complexity-scan-runner.sh not found at %s\n' \
		"$TEST_RED" "$TEST_NC" "$RUNNER_FILE"
	exit 1
fi

printf '%sRunning complexity-scan-runner standalone tests%s\n' \
	"$TEST_GREEN" "$TEST_NC"

unset PULSE_START_EPOCH

test_home=""
test_home=$(mktemp -d)

help_stderr=$(HOME="$test_home" LC_ALL=C timeout 30 "$RUNNER_FILE" help 2>&1 >/dev/null) || true
help_exit=$(HOME="$test_home" LC_ALL=C timeout 30 "$RUNNER_FILE" help >/dev/null 2>&1; printf '%s' "$?")

if [[ "$help_exit" == "0" ]]; then
	pass "1: help exits 0 with PULSE_START_EPOCH unset"
else
	fail "1: help exits 0 with PULSE_START_EPOCH unset" \
		"exit=$help_exit, stderr=$help_stderr"
fi

if grep -q 'unbound variable' <<<"$help_stderr"; then
	fail "2: no unbound variable during standalone bootstrap" \
		"stderr=$help_stderr"
else
	pass "2: no unbound variable during standalone bootstrap"
fi

if grep -qE '^aidevops_ensure_pulse_start_epoch\(\) \{' "$SHARED_CONSTANTS_FILE"; then
	pass "3: shared PULSE_START_EPOCH bootstrap helper exists"
else
	fail "3: shared PULSE_START_EPOCH bootstrap helper exists" \
		"missing aidevops_ensure_pulse_start_epoch definition"
fi

if grep -qE '^aidevops_ensure_pulse_start_epoch$' "$RUNNER_FILE"; then
	pass "4: complexity runner calls shared PULSE_START_EPOCH bootstrap"
else
	fail "4: complexity runner calls shared PULSE_START_EPOCH bootstrap" \
		"missing aidevops_ensure_pulse_start_epoch call"
fi

# Pick a bash >= 4 so shared-constants.sh's re-exec guard does not restart the
# runner (and drop this inline fixture) on macOS /bin/bash 3.2.
TEST_BASH=""
for _cand in "$BASH" /opt/homebrew/bin/bash /usr/local/bin/bash; do
	# shellcheck disable=SC2016  # expands in the candidate shell
	if [[ -x "$_cand" ]] && [[ "$("$_cand" -c 'echo "${BASH_VERSINFO[0]}"' 2>/dev/null)" -ge 4 ]] 2>/dev/null; then
		TEST_BASH="$_cand"
		break
	fi
done
if [[ -z "$TEST_BASH" ]]; then
	printf '  SKIP 5-9: no bash >= 4 available\n'
	rm -rf "$test_home"
	printf '\nRan %s tests, %s failed\n' "$TESTS_RUN" "$TESTS_FAILED"
	[[ "$TESTS_FAILED" -eq 0 ]]
	exit $?
fi

# Timeout / normal-completion tests: source the runner (function-only mode),
# stub the scan, and run cmd_run in a subshell.
run_stubbed() {
	local mode="$1" timeout_secs="$2"
	# shellcheck disable=SC2016  # inner script intentionally expands in the child shell
	HOME="$test_home" COMPLEXITY_SCAN_RUNNER_SOURCE_ONLY=1 \
		COMPLEXITY_SCAN_RUNNER_TIMEOUT_SECS="$timeout_secs" COMPLEXITY_SCAN_KILL_GRACE_SECS=3 \
		MODE="$mode" RUNNER_FILE="$RUNNER_FILE" CHILD_PIDFILE="$test_home/child.pid" LC_ALL=C timeout 60 "$TEST_BASH" -c '
		source "$RUNNER_FILE"
		run_weekly_complexity_scan() {
			if [[ "$MODE" == "hang" ]]; then
				sleep 297 &
				printf "%s\n" "$!" >"$CHILD_PIDFILE"
				wait "$!"
			else return 0; fi
		}
		cmd_run
	' >/dev/null 2>&1
	return $?
}

t_log="$test_home/.aidevops/logs/complexity-scan-runner.log"
t_lock="$test_home/.aidevops/.agent-workspace/locks/complexity-scan.lock"

t_start=$(date +%s)
run_stubbed hang 2
t_exit=$?
t_elapsed=$(($(date +%s) - t_start))
if [[ "$t_exit" == "124" && "$t_elapsed" -lt 30 ]]; then
	pass "5: stalled scan terminated with exit 124"
else
	fail "5: stalled scan terminated with exit 124" "exit=$t_exit elapsed=${t_elapsed}s"
fi
if grep -q 'Complexity scan timed out after 2s' "$t_log" 2>/dev/null; then
	pass "6: timeout warning logged"
else
	fail "6: timeout warning logged" "log missing timeout line"
fi
if [[ ! -d "$t_lock" ]]; then
	pass "7: lock released after timeout"
else
	fail "7: lock released after timeout"
fi
t_child=$(cat "$test_home/child.pid" 2>/dev/null || true)
if [[ -z "$t_child" ]]; then
	fail "8: stalled child terminated" "child pid not recorded"
elif kill -0 "$t_child" 2>/dev/null; then
	fail "8: stalled child terminated" "child pid $t_child still running"
else
	pass "8: stalled child terminated"
fi

run_stubbed ok 30
t_exit=$?
if [[ "$t_exit" == "0" && ! -d "$t_lock" ]]; then
	pass "9: normal run exits 0 and releases lock"
else
	fail "9: normal run exits 0 and releases lock" "exit=$t_exit"
fi

rm -rf "$test_home"

printf '\nRan %s tests, %s failed\n' "$TESTS_RUN" "$TESTS_FAILED"
if [[ "$TESTS_FAILED" -ne 0 ]]; then
	exit 1
fi

exit 0
