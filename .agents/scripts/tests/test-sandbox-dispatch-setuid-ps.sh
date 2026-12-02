#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# GH#41059: the macOS dispatch Seatbelt profile (GH#41037) must still let a
# worker run the setuid /bin/ps, which the OpenCode plugin uses to prove its
# runtime owner, while denying signals to processes outside the sandbox.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit
HELPER="${SCRIPT_DIR}/../sandbox-exec-helper.sh"
TEST_ROOT="$(mktemp -d)"
TESTS_RUN=0
TESTS_FAILED=0
OUTSIDE_PID=""

cleanup() {
	if [[ -n "$OUTSIDE_PID" ]]; then
		kill -KILL "$OUTSIDE_PID" 2>/dev/null || true
	fi
	rm -rf "$TEST_ROOT"
	return 0
}

record_result() {
	local test_name="$1"
	local test_status="$2"
	local detail="${3:-}"
	TESTS_RUN=$((TESTS_RUN + 1))
	if [[ "$test_status" -eq 0 ]]; then
		printf 'PASS %s\n' "$test_name"
		return 0
	fi
	printf 'FAIL %s: %s\n' "$test_name" "$detail" >&2
	TESTS_FAILED=$((TESTS_FAILED + 1))
	return 0
}

# Fixtures are files so the sandboxed argv carries no shell expansion.
write_fixtures() {
	cat >"${TEST_ROOT}/own-start.sh" <<'FIXTURE'
#!/bin/sh
# Same lookup as process-start-identity.mjs, resolved through PATH.
exec ps -p "$$" -o lstart=
FIXTURE
	cat >"${TEST_ROOT}/probe-signal.sh" <<'FIXTURE'
#!/bin/sh
kill -0 "$1"
FIXTURE
	chmod +x "${TEST_ROOT}/own-start.sh" "${TEST_ROOT}/probe-signal.sh"
	return 0
}

test_ps_start_identity_inside_dispatch() {
	local ps_output=""
	local ps_status=0
	ps_output="$("$HELPER" run --timeout 30 -- "${TEST_ROOT}/own-start.sh" 2>&1)" || ps_status=$?
	if [[ "$ps_status" -eq 0 && "$ps_output" =~ [0-9]{2}:[0-9]{2}:[0-9]{2} ]]; then
		record_result "sandboxed dispatch can read its own start identity with ps" 0
	else
		record_result "sandboxed dispatch can read its own start identity with ps" 1 \
			"status=${ps_status} output=${ps_output}"
	fi
	return 0
}

test_signal_outside_sandbox_still_denied() {
	local control_status=0
	local signal_status=0
	sleep 30 &
	OUTSIDE_PID=$!
	# Positive control: the same probe succeeds without the sandbox.
	"${TEST_ROOT}/probe-signal.sh" "$OUTSIDE_PID" >/dev/null 2>&1 || control_status=$?
	"$HELPER" run --timeout 30 -- "${TEST_ROOT}/probe-signal.sh" "$OUTSIDE_PID" >/dev/null 2>&1 || signal_status=$?
	if [[ "$control_status" -eq 0 && "$signal_status" -ne 0 ]] && kill -0 "$OUTSIDE_PID" 2>/dev/null; then
		record_result "sandboxed dispatch cannot signal a same-user process outside it" 0
	else
		record_result "sandboxed dispatch cannot signal a same-user process outside it" 1 \
			"control=${control_status} sandboxed=${signal_status} pid=${OUTSIDE_PID}"
	fi
	return 0
}

main() {
	trap cleanup EXIT
	if ! command -v sandbox-exec >/dev/null 2>&1; then
		printf 'SKIP sandbox-exec is macOS-only\n'
		return 0
	fi
	if ! sandbox-exec -p '(version 1)(allow default)' true >/dev/null 2>&1; then
		printf 'SKIP already inside a Seatbelt sandbox; profiles cannot nest\n'
		return 0
	fi
	write_fixtures
	test_ps_start_identity_inside_dispatch
	test_signal_outside_sandbox_still_denied
	printf 'Tests run: %d\nFailures: %d\n' "$TESTS_RUN" "$TESTS_FAILED"
	[[ "$TESTS_FAILED" -eq 0 ]]
}

main "$@"
