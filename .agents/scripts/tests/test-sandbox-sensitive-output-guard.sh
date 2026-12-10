#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit
HELPER="${SCRIPT_DIR}/../sandbox-exec-helper.sh"

readonly TEST_RED='\033[0;31m'
readonly TEST_GREEN='\033[0;32m'
readonly RESET='\033[0m'

TESTS_RUN=0
TESTS_FAILED=0
TEST_ROOT=""
ORIGINAL_HOME="${HOME}"

print_result() {
	local test_name="$1"
	local passed="$2"
	local message="${3:-}"

	TESTS_RUN=$((TESTS_RUN + 1))

	if [[ "$passed" -eq 0 ]]; then
		printf '%bPASS%b %s\n' "$TEST_GREEN" "$RESET" "$test_name"
		return 0
	fi

	printf '%bFAIL%b %s\n' "$TEST_RED" "$RESET" "$test_name"
	if [[ -n "$message" ]]; then
		printf '       %s\n' "$message"
	fi
	TESTS_FAILED=$((TESTS_FAILED + 1))
	return 0
}

setup_test_env() {
	TEST_ROOT="$(mktemp -d)"
	export HOME="${TEST_ROOT}/home"
	mkdir -p "$HOME" "${TEST_ROOT}/.ssh"
	printf 'private-fixture\n' >"${TEST_ROOT}/.ssh/id_ed25519"
	printf 'public-fixture\n' >"${TEST_ROOT}/.ssh/id_ed25519.pub"
	return 0
}

teardown_test_env() {
	export HOME="$ORIGINAL_HOME"
	if [[ -n "$TEST_ROOT" && -d "$TEST_ROOT" ]]; then
		rm -rf "$TEST_ROOT"
	fi
	return 0
}

test_blocks_risky_env_print_command() {
	local output
	local exit_code

	set +e
	output="$(timeout 10 "$HELPER" run "echo \$SHOPIFY_CLIENT_SECRET" 2>&1)"
	exit_code=$?
	set -e

	if [[ "$exit_code" -eq 126 ]] && [[ "$output" == *"Blocked command due to secret leak risk"* ]]; then
		print_result "blocks risky env var print command" 0
	else
		print_result "blocks risky env var print command" 1 "exit=$exit_code output=$output"
	fi
	return 0
}

test_allows_safe_command() {
	local output
	local exit_code

	set +e
	output="$(timeout 10 "$HELPER" run -- /bin/bash -lc 'printf safe' 2>&1)"
	exit_code=$?
	set -e

	if [[ "$exit_code" -eq 0 ]] && [[ "$output" == *"safe"* ]]; then
		print_result "allows safe command" 0
	else
		print_result "allows safe command" 1 "exit=$exit_code output=$output"
	fi
	return 0
}

test_blocks_private_key_file_read_command() {
	local output
	local exit_code

	set +e
	output="$(timeout 10 "$HELPER" run "cat ${TEST_ROOT}/.ssh/id_ed25519" 2>&1)"
	exit_code=$?
	set -e

	if [[ "$exit_code" -eq 126 ]] && [[ "$output" == *"Blocked command due to secret leak risk"* ]]; then
		print_result "blocks private key file read command" 0
	else
		print_result "blocks private key file read command" 1 "exit=$exit_code output=$output"
	fi
	return 0
}

test_allows_public_key_file_reference() {
	local output
	local exit_code

	set +e
	output="$(timeout 10 "$HELPER" run -- cat "${TEST_ROOT}/.ssh/id_ed25519.pub" 2>&1)"
	exit_code=$?
	set -e

	if [[ "$exit_code" -eq 0 ]] && [[ "$output" == *"public-fixture"* ]]; then
		print_result "allows harmless public key reference path" 0
	else
		print_result "allows harmless public key reference path" 1 "exit=$exit_code output=$output"
	fi
	return 0
}

test_stream_stdout_returns_after_child_exit() {
	local output
	local exit_code

	set +e
	output="$(timeout 10 "$HELPER" run --timeout 2 --stream-stdout -- /bin/bash -lc 'printf stream-safe' 2>&1)"
	exit_code=$?
	set -e

	if [[ "$exit_code" -eq 0 ]] && [[ "$output" == *"stream-safe"* ]]; then
		print_result "stream stdout returns after child exit" 0
	else
		print_result "stream stdout returns after child exit" 1 "exit=$exit_code output=$output"
	fi
	return 0
}

test_override_flag_allows_blocked_pattern() {
	local output
	local exit_code

	set +e
	output="$(timeout 10 "$HELPER" run --allow-secret-io -- cat "${TEST_ROOT}/.ssh/id_ed25519" 2>&1)"
	exit_code=$?
	set -e

	if [[ "$exit_code" -eq 0 ]] && [[ "$output" == *"private-fixture"* ]]; then
		print_result "allow-secret-io bypass works" 0
	else
		print_result "allow-secret-io bypass works" 1 "exit=$exit_code output=$output"
	fi
	return 0
}

test_attempt_identity_correlates_sandbox_output_and_audit() {
	local output=""
	local exit_code=0
	local audit_file="${HOME}/.aidevops/.agent-workspace/sandbox/executions.jsonl"

	set +e
	output="$(AIDEVOPS_ATTEMPT_ID="attempt:sandbox-test" timeout 10 \
		"$HELPER" run -- /bin/bash -lc 'printf correlated' 2>&1)"
	exit_code=$?
	set -e

	if [[ "$exit_code" -eq 0 && "$output" == *"[SANDBOX]"* &&
		"$output" == *"attempt_id=attempt:sandbox-test"* ]] &&
		jq -se '.[-1].attempt_id == "attempt:sandbox-test"' "$audit_file" >/dev/null 2>&1; then
		print_result "sandbox output and audit carry canonical attempt identity" 0
	else
		print_result "sandbox output and audit carry canonical attempt identity" 1 \
			"exit=${exit_code} output=${output}"
	fi
	return 0
}

test_redaction_handles_nonblocking_pipe_without_mutating_fd() {
	local log_lib="${SCRIPT_DIR}/../sandbox-exec-log.sh"
	local payload_file="${TEST_ROOT}/nonblocking-payload.log"
	local result=""
	local exit_code=0

	set +e
	result="$(python3 - "$log_lib" "$payload_file" <<'PY'
import os
import subprocess
import sys
import threading
import time

log_lib, payload_file = sys.argv[1], sys.argv[2]
with open(payload_file, "w", encoding="utf-8") as fh:
    fh.write("Authorization: Bearer supersecret-nonblock-token-12345\n")
    fh.write(("watcher line payload " * 10 + "\n") * 1200)
    fh.write("TAIL_SENTINEL_GH42433\n")

r_fd, w_fd = os.pipe()
os.set_blocking(w_fd, False)
chunks = []

def slow_reader():
    time.sleep(0.15)
    while True:
        chunk = os.read(r_fd, 4096)
        if not chunk:
            break
        chunks.append(chunk)
        time.sleep(0.005)
    os.close(r_fd)

reader = threading.Thread(target=slow_reader)
reader.start()
proc = subprocess.run(
    ["bash", "-c", 'source "$1" && _sandbox_redact_with_python "$2"', "_", log_lib, payload_file],
    stdout=w_fd,
    stderr=subprocess.PIPE,
    pass_fds=(w_fd,),
    check=False,
)
still_nonblocking = not os.get_blocking(w_fd)
os.close(w_fd)
reader.join(timeout=15)
output = b"".join(chunks).decode("utf-8", errors="replace")
ok = (
    proc.returncode == 0
    and b"BlockingIOError" not in proc.stderr
    and "supersecret-nonblock-token-12345" not in output
    and "[REDACTED_SECRET]" in output
    and "TAIL_SENTINEL_GH42433" in output
    and still_nonblocking
)
print(f"ok={ok} rc={proc.returncode} nonblock={still_nonblocking} len={len(output)} err={proc.stderr.decode('utf-8', 'replace')[:120]}")
sys.exit(0 if ok else 1)
PY
)"
	exit_code=$?
	set -e

	if [[ "$exit_code" -eq 0 ]]; then
		print_result "sandbox redaction handles non-blocking pipes without BlockingIOError or mutating FD (GH#42433)" 0
	else
		print_result "sandbox redaction handles non-blocking pipes without BlockingIOError or mutating FD (GH#42433)" 1 "$result"
	fi
	return 0
}

main() {
	setup_test_env
	trap teardown_test_env EXIT

	test_blocks_risky_env_print_command
	test_blocks_private_key_file_read_command
	test_allows_safe_command
	test_allows_public_key_file_reference
	test_stream_stdout_returns_after_child_exit
	test_override_flag_allows_blocked_pattern
	test_attempt_identity_correlates_sandbox_output_and_audit
	test_redaction_handles_nonblocking_pipe_without_mutating_fd

	echo ""
	printf 'Tests run: %d\n' "$TESTS_RUN"
	printf 'Failures:  %d\n' "$TESTS_FAILED"

	if [[ "$TESTS_FAILED" -gt 0 ]]; then
		return 1
	fi

	return 0
}

main "$@"
