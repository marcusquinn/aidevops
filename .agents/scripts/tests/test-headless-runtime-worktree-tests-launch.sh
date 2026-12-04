#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Worker worktree launch tests; sourced by test-headless-runtime-worktree-tests.sh.

[[ -n "${_TEST_HEADLESS_RUNTIME_WORKTREE_LAUNCH_LOADED:-}" ]] && return 0
_TEST_HEADLESS_RUNTIME_WORKTREE_LAUNCH_LOADED=1

test_runtime_launch_marker_precedes_invocation() {
	local marker_file="${TEST_ROOT}/runtime-launch-marker.log"
	_WORKER_RUNTIME_LAUNCH_STARTED=0
	_hrw_mark_runtime_launch_started "issue-28060" "opencode" >"$marker_file" 2>&1
	local output=""
	output=$(<"$marker_file")

	local ownership_line="" marker_line="" invoke_line=""
	# shellcheck disable=SC2016 # Match the literal caller variables in source.
	ownership_line=$(grep -n '"$role" == "worker".*_hrw_verify_dispatch_ownership' "$HELPER_SCRIPT" | cut -d: -f1)
	# shellcheck disable=SC2016 # Match the literal caller variables in source.
	marker_line=$(grep -n '_hrw_mark_runtime_launch_started "$session_key" "$runtime"' "$HELPER_SCRIPT" | cut -d: -f1)
	invoke_line=$(grep -n 'claude) _invoke_claude' "$HELPER_SCRIPT" | cut -d: -f1)
	if [[ "$_WORKER_RUNTIME_LAUNCH_STARTED" -eq 1 && "$output" == *"pre_runtime_launch session=issue-28060 runtime=opencode"* &&
		"$ownership_line" =~ ^[0-9]+$ && "$marker_line" =~ ^[0-9]+$ && "$invoke_line" =~ ^[0-9]+$ &&
		"$ownership_line" -lt "$marker_line" && "$marker_line" -lt "$invoke_line" ]]; then
		print_result "runtime launch marker is emitted immediately before invocation" 0
	else
		print_result "runtime launch marker is emitted immediately before invocation" 1 \
			"started=$_WORKER_RUNTIME_LAUNCH_STARTED ownership_line=$ownership_line marker_line=$marker_line invoke_line=$invoke_line output=$output"
	fi
	_WORKER_RUNTIME_LAUNCH_STARTED=0
	return 0
}

test_clean_prelaunch_exit_is_precise_nonzero_failure() {
	local output="" status=0 original_status=0 expected_status=0
	for original_status in 0 29 85; do
		status=0
		expected_status="$original_status"
		[[ "$expected_status" -ne 0 ]] || expected_status=1
		set +e
		output=$(
			local session_key="issue-28060"
			print_info() {
				printf '%s\n' "$*"
				return 0
			}
			print_warning() {
				printf '%s\n' "$*"
				return 0
			}
			worker_attempt_observability_last_stage() { return 1; }
			worker_attempt_observability_last_completed_stage() { return 0; }
			_push_wip_commits_on_exit() { return 0; }
			_hrff_write_external_outcome() { return 0; }
			_emit_worker_runtime_event() { return 0; }
			_hrw_record_terminal_outcome() { return 0; }
			_cleanup_headless_runtime_temp_paths() { return 0; }
			_release_dispatch_claim() {
				local release_status="$3"
				printf 'release_status=%s\n' "$release_status"
				return 0
			}
			_release_session_lock() { return 0; }
			_update_dispatch_ledger() { return 0; }
			_WORKER_RUNTIME_LAUNCH_STARTED=0
			_WORKER_START_EPOCH_MS=0
			_WORKER_PRELAUNCH_FAILURE_REASON=""
			_WORKER_EXIT_CODE_FILE=""
			_WORKER_LAST_EXIT_CODE_FILE=""
			_record_run_attempt_stage post_attempt_context_configure
			_record_run_attempt_stage pre_attempt_ownership_verify
			AIDEVOPS_DISPATCH_LEASE_TOKEN=""
			trap "_exit_trap_handler 'issue-28060'" EXIT
			exit "$original_status"
		) || status=$?
		set -e

		if [[ "$status" -eq "$expected_status" && "$output" == *"reason=worker_runtime_not_invoked"* &&
			"$output" == *"exit=$expected_status "* && "$output" == *"release_status=$expected_status"* &&
			"$output" == *"last_stage=pre_attempt_ownership_verify last_completed_stage=post_attempt_context_configure"* &&
			"$output" != *"worker_noop_zero_output"* ]] &&
			_worker_failure_reason_is_launch_preflight "worker_runtime_not_invoked"; then
			print_result "prelaunch exit $original_status retains precise status, stages and release" 0
		else
			print_result "prelaunch exit $original_status retains precise status, stages and release" 1 \
				"status=$status output=$output"
		fi
	done
	return 0
}

test_deleted_cwd_recovery_uses_worker_worktree() {
	local worktree_dir="${TEST_ROOT}/deleted-cwd-worktree"
	local stale_dir="${TEST_ROOT}/deleted-cwd-stale"
	local output=""
	local status=0
	mkdir -p "$worktree_dir" "$stale_dir"
	export WORKER_WORKTREE_PATH="$worktree_dir"

	set +e
	output=$(
		cd "$stale_dir" || exit 20
		rmdir "$stale_dir" || exit 21
		_recover_deleted_cwd_before_launch "$TEST_ROOT" "test" 2>&1 || exit $?
		pwd -P
	)
	status=$?
	set -e

	unset WORKER_WORKTREE_PATH 2>/dev/null || true
	if [[ "$status" -eq 0 && "$output" == *"recovered_deleted_cwd"* && "$output" == *"$worktree_dir"* ]]; then
		print_result "deleted cwd recovery cd's to worker worktree before launch" 0
		return 0
	fi

	print_result "deleted cwd recovery cd's to worker worktree before launch" 1 \
		"status=$status output=${output:-<empty>}"
	return 0
}

test_cmd_run_aborts_issue_worker_before_canary_when_env_missing() {
	unset WORKER_ISSUE_NUMBER WORKER_WORKTREE_PATH 2>/dev/null || true
	local canary_called=0
	_run_canary_test() { canary_called=1; return 0; }

	local output=""
	local status=0
	output=$(cmd_run \
		--role worker \
		--session-key issue-22438 \
		--dir "$TEST_ROOT" \
		--title "Issue #22438: env contract" \
		--prompt "/full-loop Implement issue #22438" 2>&1) || status=$?

	unset -f _run_canary_test 2>/dev/null || true
	if [[ "$status" -ne 0 && "$canary_called" -eq 0 && "$output" == *"WORKER_ISSUE_NUMBER unset"* ]]; then
		print_result "cmd_run aborts issue worker before canary when env missing" 0
		return 0
	fi

	print_result "cmd_run aborts issue worker before canary when env missing" 1 \
		"status=$status canary_called=$canary_called output=${output:-<empty>}"
	return 0
}

test_cmd_run_preserves_worker_origin_overrides_before_canary() {
	local worktree_dir="${TEST_ROOT}/origin-override-worktree"
	local AIDEVOPS_DISPATCH_LEASE_TOKEN=""
	mkdir -p "$worktree_dir"
	init_git_worktree "$worktree_dir"
	export WORKER_ISSUE_NUMBER=23558
	export WORKER_REPO_SLUG="owner/repo"
	export WORKER_WORKTREE_PATH="$worktree_dir"
	export AIDEVOPS_SESSION_ORIGIN=interactive
	export AIDEVOPS_HEADLESS=already-set

	choose_model() { printf '%s' 'openai/gpt-5.5'; return 0; }
	_enforce_opencode_version_pin() { return 0; }
	_run_canary_test() {
		if [[ "${AIDEVOPS_SESSION_ORIGIN:-}" == "interactive" && "${AIDEVOPS_HEADLESS:-}" == "already-set" ]]; then
			printf '%s\n' 'canary_saw_origin_overrides'
		fi
		return 1
	}

	local output=""
	local status=0
	output=$(cmd_run \
		--role worker \
		--session-key issue-23558 \
		--dir "$worktree_dir" \
		--title "Issue #23558: origin overrides" \
		--prompt "/full-loop Implement issue #23558" 2>&1) || status=$?

	unset WORKER_ISSUE_NUMBER WORKER_REPO_SLUG WORKER_WORKTREE_PATH AIDEVOPS_SESSION_ORIGIN AIDEVOPS_HEADLESS 2>/dev/null || true
	unset -f choose_model _enforce_opencode_version_pin _run_canary_test 2>/dev/null || true
	if [[ "$status" -eq 1 && "$output" == *"canary_saw_origin_overrides"* && "$output" == *"Canary failed"* ]]; then
		print_result "cmd_run preserves worker origin env overrides before canary" 0
		return 0
	fi

	print_result "cmd_run preserves worker origin env overrides before canary" 1 \
		"status=$status output=${output:-<empty>}"
	return 0
}

test_worker_canary_accepts_exact_dispatcher_soft_bypass() {
	local reason_file="${STATE_DIR}/canary-last-fail.reason"
	local AIDEVOPS_WORKER_CANARY_SOFT_BYPASS_REASON="inconclusive"
	local output=""
	local status=0
	mkdir -p "$STATE_DIR"
	printf '%s\n' "inconclusive" >"$reason_file"
	_run_canary_test() { return 1; }

	output=$(_run_role_safe_canary "$HEADLESS_ROLE_WORKER" "openai/gpt-5.5" 2>&1) || status=$?
	if [[ "$status" -eq 0 && "$output" == *"worker_canary_soft_bypass reason=inconclusive"* ]]; then
		print_result "worker canary accepts the dispatcher's exact soft bypass" 0
	else
		print_result "worker canary accepts the dispatcher's exact soft bypass" 1 \
			"status=$status output=${output:-<empty>}"
	fi

	status=0
	printf '%s\n' "local_error" >"$reason_file"
	output=$(_run_role_safe_canary "$HEADLESS_ROLE_WORKER" "openai/gpt-5.5" 2>&1) || status=$?
	unset -f _run_canary_test 2>/dev/null || true
	rm -f "$reason_file"
	if [[ "$status" -ne 0 && "$output" != *"worker_canary_soft_bypass"* ]]; then
		print_result "worker canary rejects a stale or mismatched soft bypass" 0
	else
		print_result "worker canary rejects a stale or mismatched soft bypass" 1 \
			"status=$status output=${output:-<empty>}"
	fi
	return 0
}

test_cmd_run_aborts_before_canary_when_opencode_pin_repair_fails() {
	local worktree_dir="${TEST_ROOT}/pin-repair-failure-worktree"
	local canary_marker="${TEST_ROOT}/pin-repair-failure-canary"
	local outcome_file="${TEST_ROOT}/pin-repair-failure.outcome"
	local AIDEVOPS_DISPATCH_LEASE_TOKEN=""
	local output=""
	local status=0
	mkdir -p "$worktree_dir"
	init_git_worktree "$worktree_dir"
	export WORKER_ISSUE_NUMBER=28847
	export WORKER_REPO_SLUG="owner/repo"
	export WORKER_WORKTREE_PATH="$worktree_dir"
	export AIDEVOPS_HEADLESS_OUTCOME_FILE="$outcome_file"
	export AIDEVOPS_HEADLESS_OUTCOME_ID="dispatch-pin-repair-failure"

	choose_model() { printf '%s' 'openai/gpt-5.5'; return 0; }
	_enforce_opencode_version_pin() {
		printf '%s\n' 'pin_repair_failed'
		return 1
	}
	_run_canary_test() {
		: >"$canary_marker"
		return 0
	}

	output=$(cmd_run \
		--role worker \
		--session-key issue-28847 \
		--dir "$worktree_dir" \
		--title "Issue #28847: OpenCode pin repair" \
		--prompt "/full-loop Implement issue #28847" 2>&1) || status=$?

	unset WORKER_ISSUE_NUMBER WORKER_REPO_SLUG WORKER_WORKTREE_PATH 2>/dev/null || true
	unset AIDEVOPS_HEADLESS_OUTCOME_FILE AIDEVOPS_HEADLESS_OUTCOME_ID 2>/dev/null || true
	unset _WORKER_EXTERNAL_OUTCOME_FILE _WORKER_EXTERNAL_OUTCOME_ID _WORKER_EXTERNAL_OUTCOME_WRITTEN 2>/dev/null || true
	unset -f choose_model _enforce_opencode_version_pin _run_canary_test 2>/dev/null || true
	if [[ "$status" -eq 1 && "$output" == *"pin_repair_failed"* && \
		"$output" == *"version pin enforcement failed"* && ! -e "$canary_marker" ]] &&
		grep -q '^outcome_id=dispatch-pin-repair-failure$' "$outcome_file" 2>/dev/null &&
		grep -q '^reason=opencode_version_pin_failed$' "$outcome_file" 2>/dev/null &&
		grep -q '^retry_class=retryable_infrastructure$' "$outcome_file" 2>/dev/null; then
		print_result "cmd_run fails closed before canary when OpenCode pin repair fails" 0
		return 0
	fi

	print_result "cmd_run fails closed before canary when OpenCode pin repair fails" 1 \
		"status=$status canary_called=$([[ -e "$canary_marker" ]] && printf y || printf n) output=${output:-<empty>}"
	return 0
}

test_cmd_canary_propagates_opencode_pin_repair_failure() {
	local canary_marker="${TEST_ROOT}/pin-repair-failure-direct-canary"
	local output=""
	local status=0
	choose_model() { printf '%s' 'openai/gpt-5.5'; return 0; }
	_enforce_opencode_version_pin() {
		printf '%s\n' 'direct_pin_repair_failed'
		return 7
	}
	_run_canary_test() {
		: >"$canary_marker"
		return 0
	}

	output=$(cmd_canary --role worker --model openai/gpt-5.5 2>&1) || status=$?
	unset -f choose_model _enforce_opencode_version_pin _run_canary_test 2>/dev/null || true
	if [[ "$status" -eq 7 && "$output" == *"direct_pin_repair_failed"* && ! -e "$canary_marker" ]]; then
		print_result "cmd_canary propagates OpenCode pin repair failure" 0
		return 0
	fi

	print_result "cmd_canary propagates OpenCode pin repair failure" 1 \
		"status=$status canary_called=$([[ -e "$canary_marker" ]] && printf y || printf n) output=${output:-<empty>}"
	return 0
}

test_cmd_run_clears_triage_worker_authority_and_skips_generic_canary() {
	local worktree_dir="${TEST_ROOT}/triage-authority-order"
	local authority_log="${TEST_ROOT}/triage-authority-order.log"
	mkdir -p "$worktree_dir"
	init_git_worktree "$worktree_dir"
	: >"$authority_log"
	export WORKER_ISSUE_NUMBER="28705"
	export WORKER_REPO_SLUG="owner/repo"
	export WORKER_WORKTREE_PATH="$worktree_dir"
	export WORKER_GITHUB_LOGIN="stale-runner"
	export DISPATCH_REPO_SLUG="owner/repo"
	export AIDEVOPS_DISPATCH_LEASE_TOKEN="stale-lease"
	export AIDEVOPS_WORKER_ID="stale-worker"
	export AIDEVOPS_SESSION_ORIGIN="ai-research"
	export AIDEVOPS_AI_RESEARCH_TOOL_CEILING=1

	choose_model() {
		printf 'model=%s|%s|%s|%s|%s|%s|%s|%s\n' \
			"${WORKER_ISSUE_NUMBER:-}" "${WORKER_REPO_SLUG:-}" \
			"${WORKER_WORKTREE_PATH:-}" "${WORKER_GITHUB_LOGIN:-}" \
			"${DISPATCH_REPO_SLUG:-}" "${AIDEVOPS_DISPATCH_LEASE_TOKEN:-}" \
			"${AIDEVOPS_WORKER_ID:-}" "${AIDEVOPS_SESSION_ORIGIN:-}" >>"$authority_log"
		printf '%s' 'openai/gpt-5.5'
		return 0
	}
	_enforce_opencode_version_pin() { return 0; }
	_run_canary_test() {
		printf 'canary=%s|%s|%s|%s|%s|%s|%s\n' \
			"${WORKER_ISSUE_NUMBER:-}" "${WORKER_REPO_SLUG:-}" \
			"${WORKER_WORKTREE_PATH:-}" "${WORKER_GITHUB_LOGIN:-}" \
			"${DISPATCH_REPO_SLUG:-}" "${AIDEVOPS_DISPATCH_LEASE_TOKEN:-}" \
			"${AIDEVOPS_WORKER_ID:-}" >>"$authority_log"
		return 1
	}
	_prepare_triage_runtime_directory() {
		local result_var="$1"
		: "$result_var"
		printf '%s\n' 'triage_runtime_prepare_called' >>"$authority_log"
		return 1
	}

	local output=""
	local status=0
	output=$(cmd_run \
		--role triage \
		--session-key triage-review-28705 \
		--dir "$worktree_dir" \
		--title "Sandboxed triage review: Issue #28705" \
		--prompt "Review prefetched issue context" 2>&1) || status=$?

	unset WORKER_ISSUE_NUMBER WORKER_REPO_SLUG WORKER_WORKTREE_PATH \
		WORKER_GITHUB_LOGIN DISPATCH_REPO_SLUG AIDEVOPS_DISPATCH_LEASE_TOKEN \
		AIDEVOPS_WORKER_ID AIDEVOPS_SESSION_ORIGIN \
		AIDEVOPS_AI_RESEARCH_TOOL_CEILING 2>/dev/null || true
	unset -f choose_model _enforce_opencode_version_pin _run_canary_test \
		_prepare_triage_runtime_directory 2>/dev/null || true
	if [[ "$status" -eq 1 ]] && \
		grep -qx 'model=|||||||triage' "$authority_log" && \
		! grep -q '^canary=' "$authority_log" && \
		grep -qx 'triage_runtime_prepare_called' "$authority_log" && \
		[[ "$output" == *"generic_canary_skipped"* ]] && \
		[[ "$output" == *"Public triage runtime isolation setup failed"* ]]; then
		print_result "cmd_run clears triage worker authority and skips generic canary" 0
		return 0
	fi

	print_result "cmd_run clears triage worker authority and skips generic canary" 1 \
		"status=$status observations=$(<"$authority_log") output=${output:-<empty>}"
	return 0
}

test_cmd_run_preserves_validated_ai_research_origin() {
	local worktree_dir="${TEST_ROOT}/ai-research-origin"
	local origin_log="${TEST_ROOT}/ai-research-origin.log"
	mkdir -p "$worktree_dir"
	init_git_worktree "$worktree_dir"
	: >"$origin_log"
	export AIDEVOPS_SESSION_ORIGIN="ai-research"
	export AIDEVOPS_AI_RESEARCH_TOOL_CEILING=1

	choose_model() {
		printf '%s|%s\n' \
			"${AIDEVOPS_SESSION_ORIGIN:-}" \
			"${AIDEVOPS_AI_RESEARCH_TOOL_CEILING:-}" >>"$origin_log"
		printf '%s' 'openai/gpt-5.6-luna'
		return 0
	}
	_enforce_opencode_version_pin() { return 0; }
	_prepare_triage_runtime_directory() { return 1; }

	local output=""
	local status=0
	output=$(cmd_run \
		--role triage \
		--session-key ai-research-contract \
		--dir "$worktree_dir" \
		--title "Focused AI research" \
		--prompt "Use attached research context" \
		--tier simple \
		--agent research-only 2>&1) || status=$?

	unset AIDEVOPS_SESSION_ORIGIN AIDEVOPS_AI_RESEARCH_TOOL_CEILING 2>/dev/null || true
	unset -f choose_model _enforce_opencode_version_pin \
		_prepare_triage_runtime_directory 2>/dev/null || true
	if [[ "$status" -eq 1 ]] && \
		grep -qx 'ai-research|1' "$origin_log" && \
		[[ "$output" == *"generic_canary_skipped"* ]] && \
		[[ "$output" == *"Public triage runtime isolation setup failed"* ]]; then
		print_result "cmd_run preserves validated inference-only ai-research origin" 0
		return 0
	fi

	print_result "cmd_run preserves validated inference-only ai-research origin" 1 \
		"status=$status observations=$(<"$origin_log") output=${output:-<empty>}"
	return 0
}

test_cmd_run_attempt_loop_preserves_attempt_exit() {
	local result="" status=0
	result=$(
		_headless_run_is_ephemeral() { return 0; }
		_execute_run_attempt() { return 80; }
		_handle_cmd_run_terminal_attempt() {
			# shellcheck disable=SC2154  # dynamically scoped by _cmd_run_attempt_loop
			printf '%s' "$attempt_exit"
			_cmd_run_disposition="return"
			_cmd_run_return_status=0
			return 0
		}
		local role="worker" session_key="issue-29125" work_dir="$TEST_ROOT"
		local title="attempt status" prompt="test" selected_model="openai/test"
		local variant_override="" agent_name="" model_override="" tier_override=""
		local -a extra_args=()
		_cmd_run_attempt_loop
	) || status=$?

	if [[ "$status" -eq 0 && "$result" == "80" ]]; then
		print_result "cmd_run attempt loop preserves nonzero attempt status" 0
		return 0
	fi
	print_result "cmd_run attempt loop preserves nonzero attempt status" 1 \
		"status=$status attempt_status=${result:-<empty>}"
	return 0
}

test_deleted_launch_cwd_recovers_to_work_dir() {
	local stale_dir="${TEST_ROOT}/stale-cwd"
	local worktree_dir="${TEST_ROOT}/worker-worktree"
	mkdir -p "$stale_dir" "$worktree_dir"

	local output=""
	local status=0
	output=$(
		cd "$stale_dir" || exit 1
		rmdir "$stale_dir" || exit 1
		_ensure_valid_launch_cwd "$worktree_dir" || exit $?
		pwd -P
	) 2>&1 || status=$?

	if [[ "$status" -eq 0 && "$output" == *"$worktree_dir"* ]]; then
		print_result "deleted launch cwd recovers to worker worktree before runtime startup" 0
		return 0
	fi

	print_result "deleted launch cwd recovers to worker worktree before runtime startup" 1 \
		"status=$status output=${output:-<empty>}"
	return 0
}
