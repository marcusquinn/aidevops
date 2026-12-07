#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Worker worktree ownership, continuation, and launch-path tests.

# This file is sourced by test-headless-runtime-harness.sh after the shared test
# harness and headless runtime helper have been initialized.
[[ -n "${_TEST_HEADLESS_RUNTIME_WORKTREE_TESTS_LOADED:-}" ]] && return 0
_TEST_HEADLESS_RUNTIME_WORKTREE_TESTS_LOADED=1

# Match the harness directory when sourced without an initialized SCRIPT_DIR.
if [[ -z "${SCRIPT_DIR:-}" ]]; then
	SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fi

# GH#41376: the ownership fence re-reads unknown/lost results with a backoff;
# keep the pause out of these tests (the fence cases drive the retries directly).
export AIDEVOPS_OWNERSHIP_FENCE_RETRY_DELAY=0

# shellcheck source=./test-headless-runtime-worktree-tests-claims.sh
# shellcheck disable=SC1091  # test module resolved at runtime via $SCRIPT_DIR
source "${SCRIPT_DIR}/test-headless-runtime-worktree-tests-claims.sh"

# shellcheck source=./test-headless-runtime-worktree-tests-continuation.sh
# shellcheck disable=SC1091  # test module resolved at runtime via $SCRIPT_DIR
source "${SCRIPT_DIR}/test-headless-runtime-worktree-tests-continuation.sh"

# shellcheck source=./test-headless-runtime-worktree-tests-lockfile.sh
# shellcheck disable=SC1091  # test module resolved at runtime via $SCRIPT_DIR
source "${SCRIPT_DIR}/test-headless-runtime-worktree-tests-lockfile.sh"

# shellcheck source=./test-headless-runtime-worktree-tests-authority.sh
# shellcheck disable=SC1091  # test module resolved at runtime via $SCRIPT_DIR
source "${SCRIPT_DIR}/test-headless-runtime-worktree-tests-authority.sh"

# shellcheck source=./test-headless-runtime-worktree-tests-launch.sh
# shellcheck disable=SC1091  # test module resolved at runtime via $SCRIPT_DIR
source "${SCRIPT_DIR}/test-headless-runtime-worktree-tests-launch.sh"

# GH#41835: child test/build concurrency caps exported for headless workers.
_WORKER_TOOL_CONCURRENCY_NAMES="VITEST_MAX_WORKERS TURBO_CONCURRENCY RAYON_NUM_THREADS UV_THREADPOOL_SIZE"

# Print NAME=value (or NAME=<unset>) for each cap, space-separated.
_worker_tool_concurrency_snapshot() {
	local name=""
	local out=""
	for name in $_WORKER_TOOL_CONCURRENCY_NAMES; do
		if [[ -n "${!name+x}" ]]; then
			out+="${name}=${!name} "
		else
			out+="${name}=<unset> "
		fi
	done
	printf '%s' "${out% }"
	return 0
}

# Return 0 when none of the cap names appears in the passthrough CSV.
_worker_tool_concurrency_csv_has_none() {
	local csv="$1"
	local name=""
	for name in $_WORKER_TOOL_CONCURRENCY_NAMES; do
		[[ ",$csv," != *",${name},"* ]] || return 1
	done
	return 0
}

test_worker_tool_concurrency_defaults_reach_sandbox_passthrough() {
	local result=""
	# The runner executing this suite may itself be a worker with caps set.
	result=$(
		unset VITEST_MAX_WORKERS TURBO_CONCURRENCY RAYON_NUM_THREADS UV_THREADPOOL_SIZE \
			AIDEVOPS_WORKER_TOOL_CONCURRENCY AIDEVOPS_PRIVATE_WORKLOAD
		_headless_configure_worker_tool_concurrency worker
		printf '%s|%s' "$(_worker_tool_concurrency_snapshot)" \
			"$(build_sandbox_passthrough_csv "openai" "worker")"
	)
	local snapshot="${result%%|*}"
	local csv="${result#*|}"
	local name=""
	local missing=""
	for name in $_WORKER_TOOL_CONCURRENCY_NAMES; do
		[[ ",$csv," == *",${name},"* ]] || missing+="${name} "
	done
	if [[ "$snapshot" == "VITEST_MAX_WORKERS=2 TURBO_CONCURRENCY=2 RAYON_NUM_THREADS=2 UV_THREADPOOL_SIZE=4" &&
		-z "$missing" ]]; then
		print_result "worker tool concurrency defaults reach the sandbox passthrough" 0
		return 0
	fi
	print_result "worker tool concurrency defaults reach the sandbox passthrough" 1 \
		"snapshot=${snapshot} missing=${missing:-none} csv=${csv}"
	return 0
}

test_worker_tool_concurrency_honors_overrides_and_opt_out() {
	local override="" opt_out="" invalid=""
	override=$(
		unset TURBO_CONCURRENCY RAYON_NUM_THREADS UV_THREADPOOL_SIZE AIDEVOPS_PRIVATE_WORKLOAD
		export VITEST_MAX_WORKERS=6 AIDEVOPS_WORKER_TOOL_CONCURRENCY=3
		_headless_configure_worker_tool_concurrency worker
		_worker_tool_concurrency_snapshot
	)
	opt_out=$(
		unset VITEST_MAX_WORKERS TURBO_CONCURRENCY RAYON_NUM_THREADS UV_THREADPOOL_SIZE \
			AIDEVOPS_PRIVATE_WORKLOAD
		export AIDEVOPS_WORKER_TOOL_CONCURRENCY=0
		_headless_configure_worker_tool_concurrency worker
		_worker_tool_concurrency_snapshot
	)
	invalid=$(
		unset VITEST_MAX_WORKERS TURBO_CONCURRENCY RAYON_NUM_THREADS UV_THREADPOOL_SIZE \
			AIDEVOPS_PRIVATE_WORKLOAD
		export AIDEVOPS_WORKER_TOOL_CONCURRENCY='many'
		_headless_configure_worker_tool_concurrency worker
		_worker_tool_concurrency_snapshot
	)
	local unset_all="VITEST_MAX_WORKERS=<unset> TURBO_CONCURRENCY=<unset> RAYON_NUM_THREADS=<unset> UV_THREADPOOL_SIZE=<unset>"
	if [[ "$override" == "VITEST_MAX_WORKERS=6 TURBO_CONCURRENCY=3 RAYON_NUM_THREADS=3 UV_THREADPOOL_SIZE=4" &&
		"$opt_out" == "$unset_all" &&
		"$invalid" == "VITEST_MAX_WORKERS=2 TURBO_CONCURRENCY=2 RAYON_NUM_THREADS=2 UV_THREADPOOL_SIZE=4" ]]; then
		print_result "worker tool concurrency honors caller overrides, opt-out and invalid caps" 0
		return 0
	fi
	print_result "worker tool concurrency honors caller overrides, opt-out and invalid caps" 1 \
		"override=${override} opt_out=${opt_out} invalid=${invalid}"
	return 0
}

test_worker_tool_concurrency_excludes_triage_replay_and_private() {
	local unset_all="VITEST_MAX_WORKERS=<unset> TURBO_CONCURRENCY=<unset> RAYON_NUM_THREADS=<unset> UV_THREADPOOL_SIZE=<unset>"
	local role="" result="" failures=""
	for role in triage model-replay pulse; do
		result=$(
			unset VITEST_MAX_WORKERS TURBO_CONCURRENCY RAYON_NUM_THREADS UV_THREADPOOL_SIZE \
				AIDEVOPS_WORKER_TOOL_CONCURRENCY AIDEVOPS_PRIVATE_WORKLOAD
			_headless_configure_worker_tool_concurrency "$role"
			_worker_tool_concurrency_snapshot
		)
		[[ "$result" == "$unset_all" ]] || failures+="configure:${role}=${result}; "
	done
	result=$(
		unset VITEST_MAX_WORKERS TURBO_CONCURRENCY RAYON_NUM_THREADS UV_THREADPOOL_SIZE \
			AIDEVOPS_WORKER_TOOL_CONCURRENCY
		export AIDEVOPS_PRIVATE_WORKLOAD=1
		_headless_configure_worker_tool_concurrency worker
		_worker_tool_concurrency_snapshot
	)
	[[ "$result" == "$unset_all" ]] || failures+="configure:private=${result}; "
	# Even caller-set caps never cross the reviewed triage/replay/private allowlists.
	local csv=""
	for role in triage model-replay; do
		csv=$(
			unset AIDEVOPS_PRIVATE_WORKLOAD
			export VITEST_MAX_WORKERS=2 TURBO_CONCURRENCY=2 RAYON_NUM_THREADS=2 UV_THREADPOOL_SIZE=4
			build_sandbox_passthrough_csv "openai" "$role" 1
		)
		_worker_tool_concurrency_csv_has_none "$csv" || failures+="csv:${role}=${csv}; "
	done
	csv=$(
		export AIDEVOPS_PRIVATE_WORKLOAD=1
		export VITEST_MAX_WORKERS=2 TURBO_CONCURRENCY=2 RAYON_NUM_THREADS=2 UV_THREADPOOL_SIZE=4
		build_sandbox_passthrough_csv "openai" "worker"
	)
	_worker_tool_concurrency_csv_has_none "$csv" || failures+="csv:private=${csv}; "
	if [[ -z "$failures" ]]; then
		print_result "worker tool concurrency excludes triage, model-replay and private workloads" 0
		return 0
	fi
	print_result "worker tool concurrency excludes triage, model-replay and private workloads" 1 "$failures"
	return 0
}

# The production cmd_run worker path applies the defaults before launch.
test_cmd_run_worker_exports_tool_concurrency_defaults() {
	local worktree_dir="${TEST_ROOT}/tool-concurrency-worktree"
	local AIDEVOPS_DISPATCH_LEASE_TOKEN=""
	mkdir -p "$worktree_dir"
	init_git_worktree "$worktree_dir"
	local output=""
	local status=0
	output=$(
		unset VITEST_MAX_WORKERS TURBO_CONCURRENCY RAYON_NUM_THREADS UV_THREADPOOL_SIZE \
			AIDEVOPS_WORKER_TOOL_CONCURRENCY AIDEVOPS_PRIVATE_WORKLOAD
		export TURBO_CONCURRENCY=5
		export WORKER_ISSUE_NUMBER=41835
		export WORKER_REPO_SLUG="owner/repo"
		export WORKER_WORKTREE_PATH="$worktree_dir"
		choose_model() {
			printf '%s' 'openai/gpt-5.5'
			return 0
		}
		_enforce_opencode_version_pin() { return 0; }
		_run_canary_test() {
			printf 'canary_env=%s\n' "$(_worker_tool_concurrency_snapshot)"
			return 1
		}
		cmd_run \
			--role worker \
			--session-key issue-41835 \
			--dir "$worktree_dir" \
			--title "Issue #41835: tool concurrency" \
			--prompt "/full-loop Implement issue #41835" 2>&1
	) || status=$?
	local expected="canary_env=VITEST_MAX_WORKERS=2 TURBO_CONCURRENCY=5 RAYON_NUM_THREADS=2 UV_THREADPOOL_SIZE=4"
	if [[ "$status" -eq 1 && "$output" == *"$expected"* ]]; then
		print_result "cmd_run worker path exports tool concurrency defaults before launch" 0
		return 0
	fi
	print_result "cmd_run worker path exports tool concurrency defaults before launch" 1 \
		"status=$status output=${output:-<empty>}"
	return 0
}

run_worker_tool_concurrency_tests() {
	test_worker_tool_concurrency_defaults_reach_sandbox_passthrough
	test_worker_tool_concurrency_honors_overrides_and_opt_out
	test_worker_tool_concurrency_excludes_triage_replay_and_private
	test_cmd_run_worker_exports_tool_concurrency_defaults
	return 0
}

# Dual-use entry: run this module's own cases when executed directly; root
# suites source it through test-headless-runtime-harness.sh instead.
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
	set -euo pipefail
	# shellcheck source=./test-headless-runtime-harness.sh
	# shellcheck disable=SC1091  # test module resolved at runtime via $SCRIPT_DIR
	source "${SCRIPT_DIR}/test-headless-runtime-harness.sh"
	setup_test_env
	run_worker_tool_concurrency_tests
	finish_test_run || exit 1
	exit 0
fi
