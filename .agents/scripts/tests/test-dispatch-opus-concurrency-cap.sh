#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# GH#33976 regression tests for the opus concurrency cap: in-flight opus
# workers are counted once per worker process chain (sandbox wrapper,
# opencode launcher, native binary), not once per OS process.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit
LIB_SCRIPT="${SCRIPT_DIR}/../pulse-dispatch-lib-candidates.sh"

readonly TEST_RED='\033[0;31m'
readonly TEST_GREEN='\033[0;32m'
readonly TEST_RESET='\033[0m'

TESTS_RUN=0
TESTS_FAILED=0
PS_FIXTURE=""
DEBUG_LOG=""
LOGFILE=""

print_result() {
	local test_name="$1"
	local passed="$2"
	local message="${3:-}"
	TESTS_RUN=$((TESTS_RUN + 1))

	if [[ "$passed" -eq 0 ]]; then
		printf '%bPASS%b %s\n' "$TEST_GREEN" "$TEST_RESET" "$test_name"
		return 0
	fi

	printf '%bFAIL%b %s\n' "$TEST_RED" "$TEST_RESET" "$test_name"
	if [[ -n "$message" ]]; then
		printf '       %s\n' "$message"
	fi
	TESTS_FAILED=$((TESTS_FAILED + 1))
	return 0
}

define_function_under_test() {
	local fn_name="$1"
	local fn_src
	fn_src=$(awk -v fn="$fn_name" '
		$0 ~ "^" fn "\\(\\) \\{" { capture = 1 }
		capture { print }
		capture && /^}$/ { exit }
	' "$LIB_SCRIPT")
	if [[ -z "$fn_src" ]]; then
		printf 'ERROR: could not extract %s from %s\n' "$fn_name" "$LIB_SCRIPT" >&2
		return 1
	fi
	eval "$fn_src"
	return 0
}

# Stubs for the dispatch environment.
ps() {
	printf '%s\n' "$PS_FIXTURE"
	return 0
}
id() {
	printf '501\n'
	return 0
}
pulse_dispatch_debug_log() {
	DEBUG_LOG="$1"
	return 0
}
_dispatch_stats_increment() {
	return 0
}

readonly SANDBOX='bash /Users/u/.aidevops/agents/scripts/sandbox-exec-helper.sh run --timeout 3600 --allow-secret-io --'
readonly PROMPT='/full-loop Implement issue #1 --session-key issue-1'

# Worker A: native install behind the sandbox wrapper (2 matching processes).
# Worker B: npm install — wrapper, node launcher, native .opencode (3).
# Worker C: unsandboxed v2 profile binary with a model#variant suffix (1).
three_worker_fixture() {
	printf '%s\n' \
		"501 100 50 S ${SANDBOX} /opt/homebrew/bin/opencode run ${PROMPT} -m anthropic/claude-opus-5-5 --title Issue #1 --format json --dir /w/a" \
		"501 101 100 S /opt/homebrew/bin/opencode run ${PROMPT} -m anthropic/claude-opus-5-5 --title Issue #1 --format json --dir /w/a" \
		"501 105 100 S bash --norc --noprofile -c source sandbox-watchdog /Users/u/.aidevops/agents/scripts/sandbox-exec-helper.sh 3600 101" \
		"501 200 60 S ${SANDBOX} opencode run ${PROMPT} -m anthropic/claude-opus-4-7 --dir /w/b" \
		"501 201 200 S node /usr/local/bin/opencode run ${PROMPT} -m anthropic/claude-opus-4-7 --dir /w/b" \
		"501 202 201 S /usr/local/lib/node_modules/opencode-ai/bin/.opencode run ${PROMPT} -m anthropic/claude-opus-4-7 --dir /w/b" \
		"501 300 70 S opencode2 run ${PROMPT} -m anthropic/claude-opus-5-5#high --standalone" \
		"501 400 80 S ${SANDBOX} opencode run ${PROMPT} -m anthropic/claude-sonnet-5-5 --dir /w/s" \
		"501 401 400 S opencode run ${PROMPT} -m anthropic/claude-sonnet-5-5 --dir /w/s" \
		"502 500 1 S /opt/homebrew/bin/opencode run ${PROMPT} -m anthropic/claude-opus-5-5 --dir /w/foreign" \
		"501 600 1 Z opencode run ${PROMPT} -m anthropic/claude-opus-5-5 --dir /w/zombie" \
		"501 700 1 S rg opencode.*-m anthropic/claude-opus" \
		"501 701 1 S pgrep -f opencode.*-m anthropic/claude-opus" \
		"501 800 1 S opencode -m anthropic/claude-opus-5-5"
	return 0
}

test_counts_worker_chains_not_processes() {
	local count
	count=$(three_worker_fixture | _dispatch_count_opus_worker_roots 501)
	if [[ "$count" == "3" ]]; then
		print_result "counts one per opus worker chain" 0
		return 0
	fi
	print_result "counts one per opus worker chain" 1 "expected 3, got '${count}'"
	return 0
}

test_empty_snapshot_counts_zero() {
	local count
	count=$(printf '' | _dispatch_count_opus_worker_roots 501)
	if [[ "$count" == "0" ]]; then
		print_result "empty snapshot counts zero" 0
		return 0
	fi
	print_result "empty snapshot counts zero" 1 "expected 0, got '${count}'"
	return 0
}

test_cap_admits_fourth_worker() {
	local state_dir
	state_dir=$(mktemp -d)
	PS_FIXTURE=$(three_worker_fixture)
	DEBUG_LOG=""
	if PULSE_OPUS_CAP_STATE_DIR="$state_dir" AIDEVOPS_OPUS_CONCURRENCY_CAP=4 _dispatch_check_model_concurrency_cap 9 owner/repo anthropic/claude-opus-5-5 &&
		[[ "$DEBUG_LOG" == *"inflight=3 cap=4"* ]]; then
		rm -rf "$state_dir"
		print_result "cap 4 with 3 workers admits a 4th" 0
		return 0
	fi
	rm -rf "$state_dir"
	print_result "cap 4 with 3 workers admits a 4th" 1 "debug log: ${DEBUG_LOG}"
	return 0
}

test_cap_defers_at_limit() {
	local state_dir
	state_dir=$(mktemp -d)
	PS_FIXTURE="$(three_worker_fixture)
501 900 90 S ${SANDBOX} opencode run ${PROMPT} -m anthropic/claude-opus-5-5 --dir /w/d
501 901 900 S opencode run ${PROMPT} -m anthropic/claude-opus-5-5 --dir /w/d"
	: >"$LOGFILE"
	if ! PULSE_OPUS_CAP_STATE_DIR="$state_dir" AIDEVOPS_OPUS_CONCURRENCY_CAP=4 _dispatch_check_model_concurrency_cap 9 owner/repo anthropic/claude-opus-5-5 &&
		grep -q 'inflight=4 cap=4' "$LOGFILE"; then
		rm -rf "$state_dir"
		print_result "cap 4 with 4 workers defers" 0
		return 0
	fi
	rm -rf "$state_dir"
	print_result "cap 4 with 4 workers defers" 1 "log: $(cat "$LOGFILE")"
	return 0
}

test_parallel_admission_respects_cap() {
	local state_dir results_file admitted=0 deferred=0 pids=() issue=0
	state_dir=$(mktemp -d)
	results_file=$(mktemp)
	# Two live opus workers + cap 4 -> at most 2 of 6 parallel candidates admitted.
	PS_FIXTURE=$(printf '%s\n' \
		"501 100 50 S ${SANDBOX} opencode run /full-loop Implement issue #1 --session-key issue-1 -m anthropic/claude-opus-5-5 --dir /w/repo-a" \
		"501 200 60 S ${SANDBOX} opencode run /full-loop Implement issue #2 --session-key issue-2 -m anthropic/claude-opus-5-5 --dir /w/repo-b")
	: >"$LOGFILE"
	for issue in 11 12 13 14 15 16; do
		local slug="owner/repo-a"
		((issue % 2 == 0)) && slug="owner/repo-b"
		(
			if PULSE_OPUS_CAP_STATE_DIR="$state_dir" AIDEVOPS_OPUS_CONCURRENCY_CAP=4 \
				_dispatch_check_model_concurrency_cap "$issue" "$slug" anthropic/claude-opus-5-5; then
				printf 'ADMIT %s\n' "$issue" >>"$results_file"
			else
				printf 'DEFER %s\n' "$issue" >>"$results_file"
			fi
		) &
		pids+=($!)
	done
	for pid in "${pids[@]}"; do
		wait "$pid" || true
	done
	admitted=$(grep -c '^ADMIT ' "$results_file" || true)
	deferred=$(grep -c '^DEFER ' "$results_file" || true)
	rm -rf "$state_dir" "$results_file"
	if [[ "$admitted" -eq 2 && "$deferred" -eq 4 ]]; then
		print_result "6 parallel candidates with 2 live and cap 4 admit exactly 2 (GH#43205)" 0
		return 0
	fi
	print_result "6 parallel candidates with 2 live and cap 4 admit exactly 2 (GH#43205)" 1 "admitted=${admitted} deferred=${deferred}"
	return 0
}

test_release_and_live_handoff_avoid_starvation() {
	local state_dir
	state_dir=$(mktemp -d)
	PS_FIXTURE=$(printf '%s\n' \
		"501 100 50 S ${SANDBOX} opencode run /full-loop Implement issue #1 --session-key issue-1 -m anthropic/claude-opus-5-5 --dir /w/repo-a" \
		"501 200 60 S ${SANDBOX} opencode run /full-loop Implement issue #2 --session-key issue-2 -m anthropic/claude-opus-5-5 --dir /w/repo-a")
	: >"$LOGFILE"
	PULSE_OPUS_CAP_STATE_DIR="$state_dir" AIDEVOPS_OPUS_CONCURRENCY_CAP=4 \
		_dispatch_check_model_concurrency_cap 21 owner/repo-a anthropic/claude-opus-5-5 || {
		rm -rf "$state_dir"
		print_result "release and live handoff free reserved opus slots (GH#43205)" 1 "failed to reserve #21"
		return 0
	}
	PULSE_OPUS_CAP_STATE_DIR="$state_dir" AIDEVOPS_OPUS_CONCURRENCY_CAP=4 \
		_dispatch_check_model_concurrency_cap 22 owner/repo-a anthropic/claude-opus-5-5 || {
		rm -rf "$state_dir"
		print_result "release and live handoff free reserved opus slots (GH#43205)" 1 "failed to reserve #22"
		return 0
	}
	# Both slots reserved: #23 must defer.
	if PULSE_OPUS_CAP_STATE_DIR="$state_dir" AIDEVOPS_OPUS_CONCURRENCY_CAP=4 \
		_dispatch_check_model_concurrency_cap 23 owner/repo-a anthropic/claude-opus-5-5; then
		rm -rf "$state_dir"
		print_result "release and live handoff free reserved opus slots (GH#43205)" 1 "#23 admitted while cap full"
		return 0
	fi
	# Release #22 (failed attempt): #23 must now admit.
	_DISPATCH_MODEL_CAP_RESERVED=1
	PULSE_OPUS_CAP_STATE_DIR="$state_dir" _dispatch_model_cap_release_reservation owner/repo-a 22
	if ! PULSE_OPUS_CAP_STATE_DIR="$state_dir" AIDEVOPS_OPUS_CONCURRENCY_CAP=4 \
		_dispatch_check_model_concurrency_cap 23 owner/repo-a anthropic/claude-opus-5-5; then
		rm -rf "$state_dir"
		print_result "release and live handoff free reserved opus slots (GH#43205)" 1 "#23 still deferred after #22 release"
		return 0
	fi
	# Live handoff: #21 appears in ps -> marker retired, not double-counted (2 live + #21 live + #23 pending = 4, release #23 -> #24 admits).
	PS_FIXTURE="${PS_FIXTURE}
501 300 70 S ${SANDBOX} opencode run /full-loop Implement issue #21 --session-key issue-21 -m anthropic/claude-opus-5-5 --dir /w/repo-a"
	_DISPATCH_MODEL_CAP_RESERVED=1
	PULSE_OPUS_CAP_STATE_DIR="$state_dir" _dispatch_model_cap_release_reservation owner/repo-a 23
	if PULSE_OPUS_CAP_STATE_DIR="$state_dir" AIDEVOPS_OPUS_CONCURRENCY_CAP=4 \
		_dispatch_check_model_concurrency_cap 24 owner/repo-a anthropic/claude-opus-5-5 &&
		[[ ! -f "${state_dir}/owner_repo-a__21" ]]; then
		rm -rf "$state_dir"
		print_result "release and live handoff free reserved opus slots (GH#43205)" 0
		return 0
	fi
	rm -rf "$state_dir"
	print_result "release and live handoff free reserved opus slots (GH#43205)" 1 "handoff double-counted or marker retained"
	return 0
}

main() {
	define_function_under_test _dispatch_count_opus_worker_roots || return 1
	define_function_under_test _dispatch_opus_cap_state_dir || return 1
	define_function_under_test _dispatch_opus_cap_marker_name || return 1
	define_function_under_test _dispatch_opus_ps_has_live_issue || return 1
	define_function_under_test _dispatch_opus_cap_pending_count || return 1
	define_function_under_test _dispatch_opus_cap_lock || return 1
	define_function_under_test _dispatch_model_cap_release_reservation || return 1
	define_function_under_test _dispatch_check_model_concurrency_cap || return 1
	LOGFILE=$(mktemp)
	trap 'rm -f "$LOGFILE"' EXIT

	test_counts_worker_chains_not_processes
	test_empty_snapshot_counts_zero
	test_cap_admits_fourth_worker
	test_cap_defers_at_limit
	test_parallel_admission_respects_cap
	test_release_and_live_handoff_avoid_starvation

	printf '\nRan %s tests, %s failed.\n' "$TESTS_RUN" "$TESTS_FAILED"
	if [[ "$TESTS_FAILED" -gt 0 ]]; then
		return 1
	fi
	return 0
}

main "$@"
