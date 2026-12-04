#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
SCRIPTS_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)" || exit 1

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
		printf 'PASS %s\n' "$test_name"
		return 0
	fi
	printf 'FAIL %s\n' "$test_name"
	[[ -n "$message" ]] && printf '     %s\n' "$message"
	TESTS_FAILED=$((TESTS_FAILED + 1))
	return 0
}

setup_test_env() {
	TEST_ROOT=$(mktemp -d)
	export HOME="${TEST_ROOT}/home"
	export LOGFILE="${HOME}/.aidevops/logs/pulse.log"
	export OPENCODE_AUTH_FILE="${HOME}/.local/share/opencode/auth.json"
	unset OPENAI_API_KEY ANTHROPIC_API_KEY
	mkdir -p "${HOME}/.aidevops/logs" "${HOME}/.local/share/opencode"
	# shellcheck source=/dev/null
	source "${SCRIPTS_DIR}/shared-constants.sh"
	# shellcheck source=/dev/null
	source "${SCRIPTS_DIR}/worker-lifecycle-common.sh"
	# shellcheck source=/dev/null
	source "${SCRIPTS_DIR}/stats-health-dashboard-data.sh"
	return 0
}

teardown_test_env() {
	export HOME="$ORIGINAL_HOME"
	unset OPENCODE_AUTH_FILE
	[[ -n "$TEST_ROOT" && -d "$TEST_ROOT" ]] && rm -rf "$TEST_ROOT"
	return 0
}

test_zero_worker_diagnostics_show_auth_and_launch_failure() {
	printf '{"openai":{"type":"oauth","access":"test-openai"}}\n' >"${HOME}/.local/share/opencode/auth.json"
	printf '{"role":"worker","model":"openai/gpt-5.5","exit_code":1}\n' >"${HOME}/.aidevops/logs/headless-runtime-metrics.jsonl"
	printf '2026-05-02T00:00:00Z\tdispatch_max\tcompleted\n' >"${HOME}/.aidevops/logs/dispatch-stages.tsv"
	printf '[pulse-wrapper] Launch validation failed for issue #1 (owner/repo) — no active worker process within 35s\n' >"$LOGFILE"

	local output
	output=$(_gather_worker_zero_diagnostics 0 6 2 10 20 "low (8192MB free)")
	if [[ "$output" == *"worker launch failure"* && "$output" == *"| Model access | available |"* && "$output" == *"launch validation failed for #1"* ]]; then
		print_result "zero-worker diagnostics include launch and model-access signals" 0
	else
		print_result "zero-worker diagnostics include launch and model-access signals" 1 "$output"
	fi

	# GH#32730: public dashboards must not publish credential posture or raw
	# telemetry records (models, providers, session/worker identifiers).
	if [[ "$output" != *"OpenAI: oauth"* && "$output" != *"auth file"* && "$output" != *"openai/gpt-5.5"* && "$output" != *'"role":"worker"'* ]]; then
		print_result "zero-worker diagnostics omit auth posture and raw telemetry" 0
	else
		print_result "zero-worker diagnostics omit auth posture and raw telemetry" 1 "$output"
	fi
	return 0
}

test_zero_worker_diagnostics_scope_to_dashboard_repo() {
	printf '{"role":"worker","repo_slug":"owner/private","issue_number":7,"result":"blocked","ts":1790557720,"duration_ms":120000}\n{"role":"worker","repo_slug":"owner/repo","issue_number":5,"result":"post_pr_handoff","ts":1790557000,"duration_ms":600000,"session_id":"ses_secret"}\n' >"${HOME}/.aidevops/logs/headless-runtime-metrics.jsonl"
	printf '[pulse-wrapper] Launch validation failed for issue #9 (owner/private) — no active worker process within 35s\n' >"$LOGFILE"

	local output
	output=$(_gather_worker_zero_diagnostics 0 6 2 10 20 "low (8192MB free)" "owner/repo")
	if [[ "$output" == *"#5 · post_pr_handoff · 10m"* && "$output" != *"#7"* && "$output" != *"#9"* && "$output" != *"owner/private"* && "$output" != *"ses_secret"* ]]; then
		print_result "zero-worker diagnostics scope evidence to the dashboard repository" 0
		return 0
	fi
	print_result "zero-worker diagnostics scope evidence to the dashboard repository" 1 "$output"
	return 0
}

test_nonzero_workers_skip_zero_diagnostics() {
	local output
	output=$(_gather_worker_zero_diagnostics 2 6 2 10 20 "low (8192MB free)")
	if [[ "$output" == "_Workers are active; zero-worker diagnostics not needed._" ]]; then
		print_result "active workers suppress zero-worker diagnostics" 0
		return 0
	fi
	print_result "active workers suppress zero-worker diagnostics" 1 "$output"
	return 0
}

test_pool_access_uses_fresh_capacity() {
	local snapshot="${HOME}/.aidevops/cache/pulse-underfill-capacity.json" output="" now=""
	export OPENCODE_AUTH_FILE="${HOME}/missing-auth.json"
	mkdir -p "${HOME}/.aidevops/cache"
	: >"$LOGFILE"
	now=$(date +%s)
	printf '{"timestamp":%s,"pool_available":1}\n' "$now" >"$snapshot"
	output=$(_gather_worker_zero_diagnostics 0 6 1 2 20 low)
	if [[ "$output" == *'| Model access | available |'* && "$output" != *'auth/model unavailable'* ]]; then
		print_result "fresh OAuth capacity prevents false auth diagnosis" 0
	else
		print_result "fresh OAuth capacity prevents false auth diagnosis" 1 "$output"
	fi
	printf '{"timestamp":%s,"pool_available":0}\n' "$now" >"$snapshot"
	output=$(_gather_worker_zero_diagnostics 0 6 1 2 20 low)
	if [[ "$output" == *'| Model access | unavailable |'* && "$output" == *'auth/model unavailable'* ]]; then
		print_result "zero fresh capacity and no direct credentials agree" 0
	else
		print_result "zero fresh capacity and no direct credentials agree" 1 "$output"
	fi
	printf '{"timestamp":%s,"pool_available":1}\n' "$((now - 901))" >"$snapshot"
	output=$(_gather_worker_zero_diagnostics 0 6 1 2 20 low)
	if [[ "$output" == *'| Model access | unknown |'* && "$output" != *'auth/model unavailable'* ]]; then
		print_result "stale OAuth capacity is unknown" 0
	else
		print_result "stale OAuth capacity is unknown" 1 "$output"
	fi
	return 0
}

test_runtime_hold_display() {
	local head=0123456789abcdef0123456789abcdef01234567 output="" prs=""
	prs=$(jq -nc --arg head "$head" '[range(1;6) | {number: ., headRefOid: $head, labels: [{name:"hold-for-review"}]}]')
	output=$(
		timeout_sec() {
			local pr="$4" repo="$5" verifier="interactive" reply_repo="$5"
			[[ "$repo" == owner/repo ]] || return 1
			if [[ "$pr" == 2 ]]; then
				verifier="worker-eligible"
			elif [[ "$pr" == 3 ]]; then
				reply_repo="owner/private"
			fi
			jq -nc --argjson pr "$pr" --arg repo "$reply_repo" --arg head "$head" --arg verifier "$verifier" \
				'{pr:$pr,repo:$repo,head:$head,verifier:$verifier,level:"runtime-pending",reason:"private detail"}'
			return 0
		}
		_dashboard_runtime_pending_section owner/repo "$prs"
	)
	if [[ "$output" == *'verification:** #1'* && "$output" == *'Additional held PRs'* && "$output" != *'#2'* && "$output" != *'#3'* && "$output" != *'#4'* && "$output" != *private* ]]; then
		print_result "runtime holds are bounded, repository-scoped and omit raw evidence" 0
	else
		print_result "runtime holds are bounded, repository-scoped and omit raw evidence" 1 "$output"
	fi
	return 0
}

main() {
	setup_test_env
	test_zero_worker_diagnostics_show_auth_and_launch_failure
	test_zero_worker_diagnostics_scope_to_dashboard_repo
	test_nonzero_workers_skip_zero_diagnostics
	test_pool_access_uses_fresh_capacity
	test_runtime_hold_display
	teardown_test_env
	printf '\nRan %s tests, %s failed.\n' "$TESTS_RUN" "$TESTS_FAILED"
	[[ "$TESTS_FAILED" -eq 0 ]]
	return $?
}

main "$@"
