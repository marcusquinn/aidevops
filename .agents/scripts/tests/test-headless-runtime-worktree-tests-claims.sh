#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Worker worktree claims tests; sourced by test-headless-runtime-worktree-tests.sh.

[[ -n "${_TEST_HEADLESS_RUNTIME_WORKTREE_CLAIMS_LOADED:-}" ]] && return 0
_TEST_HEADLESS_RUNTIME_WORKTREE_CLAIMS_LOADED=1

test_issue_worker_env_contract_rejects_missing_env() {
	unset WORKER_ISSUE_NUMBER WORKER_WORKTREE_PATH 2>/dev/null || true
	local output=""
	local status=0
	output=$(_validate_issue_worker_env_contract \
		"worker" "issue-22438" "$TEST_ROOT" "Issue #22438: env contract" \
		"/full-loop Implement issue #22438" 2>&1) || status=$?

	if [[ "$status" -ne 0 && "$output" == *"WORKER_ISSUE_NUMBER unset"* ]]; then
		print_result "issue worker env contract rejects missing WORKER_ISSUE_NUMBER" 0
		return 0
	fi

	print_result "issue worker env contract rejects missing WORKER_ISSUE_NUMBER" 1 \
		"status=$status output=${output:-<empty>}"
	return 0
}

test_issue_worker_env_contract_rejects_invalid_or_mismatched_issue() {
	local output=""
	local status=0
	export WORKER_ISSUE_NUMBER="not-an-issue"
	output=$(_validate_issue_worker_env_contract \
		"worker" "issue-22438" "$TEST_ROOT" "Issue #22438: env contract" \
		"/full-loop Implement issue #22438" 2>&1) || status=$?
	if [[ "$status" -ne 0 && "$output" == *"WORKER_ISSUE_NUMBER invalid"* ]]; then
		print_result "issue worker env contract rejects a non-numeric issue" 0
	else
		print_result "issue worker env contract rejects a non-numeric issue" 1 \
			"status=$status output=${output:-<empty>}"
	fi

	status=0
	export WORKER_ISSUE_NUMBER="99999"
	output=$(_validate_issue_worker_env_contract \
		"worker" "issue-22438" "$TEST_ROOT" "Issue #22438: env contract" \
		"/full-loop Implement issue #22438" 2>&1) || status=$?
	if [[ "$status" -ne 0 && "$output" == *"does not match session issue identity"* ]]; then
		print_result "issue worker env contract rejects mismatched session identity" 0
	else
		print_result "issue worker env contract rejects mismatched session identity" 1 \
			"status=$status output=${output:-<empty>}"
	fi

	status=0
	export WORKER_ISSUE_NUMBER="4"
	output=$(_validate_issue_worker_env_contract \
		"worker" "issue-0004" "$TEST_ROOT" "Issue #4: env contract" \
		"/full-loop Implement issue #4" 2>&1) || status=$?
	if [[ "$status" -ne 0 && "$output" == *"does not match session issue identity"* ]]; then
		print_result "issue worker env contract rejects leading-zero session identity" 0
	else
		print_result "issue worker env contract rejects leading-zero session identity" 1 \
			"status=$status output=${output:-<empty>}"
	fi

	status=0
	export WORKER_ISSUE_NUMBER="1"
	output=$(_validate_issue_worker_env_contract \
		"worker" "issue-0" "$TEST_ROOT" "Issue #1: env contract" \
		"/full-loop Implement issue #1" 2>&1) || status=$?
	if [[ "$status" -ne 0 && "$output" == *"does not match session issue identity"* ]]; then
		print_result "issue worker env contract rejects zero session identity" 0
	else
		print_result "issue worker env contract rejects zero session identity" 1 \
			"status=$status output=${output:-<empty>}"
	fi
	unset WORKER_ISSUE_NUMBER 2>/dev/null || true
	return 0
}

test_issue_worker_env_contract_rejects_missing_worktree() {
	export WORKER_ISSUE_NUMBER="22438"
	export WORKER_REPO_SLUG="owner/repo"
	unset WORKER_WORKTREE_PATH 2>/dev/null || true
	local output=""
	local status=0
	output=$(_validate_issue_worker_env_contract \
		"worker" "issue-22438" "$TEST_ROOT" "Issue #22438: env contract" \
		"/full-loop Implement issue #22438" 2>&1) || status=$?

	if [[ "$status" -ne 0 && "$output" == *"WORKER_WORKTREE_PATH unset"* ]]; then
		print_result "issue worker env contract rejects missing WORKER_WORKTREE_PATH" 0
		unset WORKER_ISSUE_NUMBER WORKER_REPO_SLUG 2>/dev/null || true
		return 0
	fi

	print_result "issue worker env contract rejects missing WORKER_WORKTREE_PATH" 1 \
		"status=$status output=${output:-<empty>}"
	unset WORKER_ISSUE_NUMBER WORKER_REPO_SLUG 2>/dev/null || true
	return 0
}

test_issue_worker_env_contract_accepts_valid_precreated_worktree() {
	local worktree_dir="${TEST_ROOT}/precreated-worktree"
	mkdir -p "$worktree_dir"
	init_git_worktree "$worktree_dir"
	export WORKER_ISSUE_NUMBER="22438"
	export WORKER_REPO_SLUG="owner/repo"
	export WORKER_WORKTREE_PATH="$worktree_dir"

	if _validate_issue_worker_env_contract \
		"worker" "issue-22438" "$worktree_dir" "Issue #22438: env contract" \
		"/full-loop Implement issue #22438"; then
		print_result "issue worker env contract accepts valid precreated worktree" 0
		unset WORKER_ISSUE_NUMBER WORKER_REPO_SLUG WORKER_WORKTREE_PATH 2>/dev/null || true
		return 0
	fi

	print_result "issue worker env contract accepts valid precreated worktree" 1
	unset WORKER_ISSUE_NUMBER WORKER_REPO_SLUG WORKER_WORKTREE_PATH 2>/dev/null || true
	return 0
}

test_standalone_prompt_skips_only_prose_issue_classification() {
	unset WORKER_ISSUE_NUMBER WORKER_REPO_SLUG WORKER_WORKTREE_PATH 2>/dev/null || true
	local prose="Review completion evidence for issue #34250; report only."
	local standalone_output="" standalone_status=0
	local default_output="" default_status=0
	local key_output="" key_status=0
	local title_output="" title_status=0
	standalone_output=$(_validate_issue_worker_env_contract \
		"worker" "deferred-dj-1" "$TEST_ROOT" "Deferred job: report" "$prose" 1 2>&1) || standalone_status=$?
	default_output=$(_validate_issue_worker_env_contract \
		"worker" "deferred-dj-1" "$TEST_ROOT" "Deferred job: report" "$prose" 2>&1) || default_status=$?
	key_output=$(_validate_issue_worker_env_contract \
		"worker" "issue-34250" "$TEST_ROOT" "Deferred job: report" "$prose" 1 2>&1) || key_status=$?
	title_output=$(_validate_issue_worker_env_contract \
		"worker" "deferred-dj-1" "$TEST_ROOT" "Issue #34250: report" "$prose" 1 2>&1) || title_status=$?

	if [[ "$standalone_status" -eq 0 && -z "$standalone_output" &&
		"$default_status" -ne 0 && "$default_output" == *"WORKER_ISSUE_NUMBER unset"* &&
		"$key_status" -ne 0 && "$key_output" == *"WORKER_ISSUE_NUMBER unset"* &&
		"$title_status" -ne 0 && "$title_output" == *"WORKER_ISSUE_NUMBER unset"* ]]; then
		print_result "standalone prompt skips only prose issue classification" 0
		return 0
	fi
	print_result "standalone prompt skips only prose issue classification" 1 \
		"standalone=$standalone_status default=$default_status key=$key_status title=$title_status"
	return 0
}

test_standalone_prompt_args_refuse_issue_identity() {
	unset WORKER_ISSUE_NUMBER WORKER_REPO_SLUG WORKER_WORKTREE_PATH 2>/dev/null || true
	local standalone_prompt=1 role="worker" session_key="deferred-dj-1" title="Deferred job: report"
	local valid_status=0 triage_status=0 key_status=0 title_status=0 env_status=0
	_validate_standalone_prompt_args >/dev/null 2>&1 || valid_status=$?
	role="triage"
	_validate_standalone_prompt_args >/dev/null 2>&1 || triage_status=$?
	role="worker"
	session_key="issue-34250"
	_validate_standalone_prompt_args >/dev/null 2>&1 || key_status=$?
	session_key="deferred-dj-1"
	title="Review Issue #34250"
	_validate_standalone_prompt_args >/dev/null 2>&1 || title_status=$?
	title="Deferred job: report"
	export WORKER_ISSUE_NUMBER="34250"
	_validate_standalone_prompt_args >/dev/null 2>&1 || env_status=$?
	unset WORKER_ISSUE_NUMBER 2>/dev/null || true

	if [[ "$valid_status" -eq 0 && "$triage_status" -ne 0 && "$key_status" -ne 0 &&
		"$title_status" -ne 0 && "$env_status" -ne 0 ]]; then
		print_result "standalone prompt flag refuses issue identity and non-worker roles" 0
		return 0
	fi
	print_result "standalone prompt flag refuses issue identity and non-worker roles" 1 \
		"valid=$valid_status triage=$triage_status key=$key_status title=$title_status env=$env_status"
	return 0
}

test_triage_env_contract_does_not_require_worker_authority() {
	unset WORKER_ISSUE_NUMBER WORKER_REPO_SLUG WORKER_WORKTREE_PATH 2>/dev/null || true
	local output=""
	local status=0
	output=$(_validate_issue_worker_env_contract \
		"triage" "triage-review-22438" "$TEST_ROOT" \
		"Sandboxed triage review: Issue #22438" \
		"Review issue #22438 from prefetched context" 2>&1) || status=$?

	if [[ "$status" -eq 0 && -z "$output" ]]; then
		print_result "triage correlation bypasses implementation-worker env contract" 0
		return 0
	fi
	print_result "triage correlation bypasses implementation-worker env contract" 1 \
		"status=$status output=${output:-<empty>}"
	return 0
}

test_worker_worktree_claim_transfers_to_runtime_pid() {
	local worktree_dir="${TEST_ROOT}/claim-worktree"
	mkdir -p "$worktree_dir"
	export WORKER_ISSUE_NUMBER="22438"

	local claimed_path="" claimed_branch="" claimed_session="" claimed_task="" claimed_pid=""
	claim_worktree_ownership() {
		claimed_path="$1"
		claimed_branch="$2"
		shift 2
		while [[ $# -gt 0 ]]; do
			case "$1" in
			--session)
				claimed_session="${2:-}"
				shift 2
				;;
			--task)
				claimed_task="${2:-}"
				shift 2
				;;
			--owner-pid)
				claimed_pid="${2:-}"
				shift 2
				;;
			*) shift ;;
			esac
		done
		return 0
	}

	_hrw_claim_worker_worktree "issue-22438" "$worktree_dir" >/dev/null
	local proof_pid="${AIDEVOPS_WORKTREE_OWNER_PID:-}"
	local proof_session="${AIDEVOPS_WORKTREE_OWNER_SESSION:-}"
	local proof_task="${AIDEVOPS_WORKTREE_OWNER_TASK:-}"
	local proof_path="${AIDEVOPS_WORKTREE_OWNER_PATH:-}"
	local expected_proof_path=""
	expected_proof_path=$(cd "$worktree_dir" 2>/dev/null && pwd -P)

	unset -f claim_worktree_ownership 2>/dev/null || true
	unset WORKER_ISSUE_NUMBER AIDEVOPS_WORKTREE_OWNER_PID \
		AIDEVOPS_WORKTREE_OWNER_SESSION AIDEVOPS_WORKTREE_OWNER_TASK \
		AIDEVOPS_WORKTREE_OWNER_PATH 2>/dev/null || true

	if [[ "$claimed_path" == "$worktree_dir" ]] &&
		[[ "$claimed_branch" == "detached" ]] &&
		[[ "$claimed_session" == "issue-22438" ]] &&
		[[ "$claimed_task" == "22438" ]] &&
		[[ "$claimed_pid" == "$$" ]] &&
		[[ "$proof_pid" == "$$" ]] &&
		[[ "$proof_session" == "issue-22438" ]] &&
		[[ "$proof_task" == "22438" ]] &&
		[[ "$proof_path" == "$expected_proof_path" ]]; then
		print_result "worker worktree claim exports exact wrapper ownership proof" 0
		return 0
	fi

	print_result "worker worktree claim exports exact wrapper ownership proof" 1 \
		"path=$claimed_path branch=$claimed_branch session=$claimed_session task=$claimed_task pid=$claimed_pid proof=${proof_pid}|${proof_session}|${proof_task}|${proof_path}"
	return 0
}

test_worker_worktree_claim_reclaims_stale_live_same_task_owner() {
	local worktree_dir="${TEST_ROOT}/claim-stale-live-owner"
	mkdir -p "$worktree_dir"
	init_git_worktree "$worktree_dir"
	export WORKER_ISSUE_NUMBER="22438"
	export AIDEVOPS_WORKER_WORKTREE_OWNER_RECLAIM_AGE_SECONDS="1"
	local claim_calls=0 transfer_called=0 unregister_called=0
	local live_pid="$$"

	claim_worktree_ownership() {
		local claim_path="$1"
		local claim_branch="$2"
		shift 2
		claim_calls=$((claim_calls + 1))
		[[ -n "$claim_path" && -n "$claim_branch" ]] || return 1
		[[ "$claim_calls" -gt 1 ]] && return 0
		return 1
	}
	check_worktree_owner_snapshot() {
		local check_path="$1"
		[[ -n "$check_path" ]] || return 1
		printf '%s|%s|%s|%s|%s|%s\n' "$live_pid" "old-session" "" "22438" "2000-01-01T00:00:00Z" "process-start-1"
		return 0
	}
	unregister_worktree() {
		local unregister_path="$1"
		[[ -n "$unregister_path" ]] || return 1
		unregister_called=$((unregister_called + 1))
		return 0
	}
	transfer_worktree_ownership_if_expected() {
		local transfer_path="$1"
		local transfer_branch="$2"
		[[ -n "$transfer_path" && -n "$transfer_branch" ]] || return 1
		transfer_called=$((transfer_called + 1))
		return 0
	}

	local status=0
	_hrw_claim_worker_worktree "issue-22438" "$worktree_dir" >/dev/null || status=$?

	unset -f claim_worktree_ownership check_worktree_owner_snapshot unregister_worktree \
		transfer_worktree_ownership_if_expected 2>/dev/null || true
	unset WORKER_ISSUE_NUMBER AIDEVOPS_WORKER_WORKTREE_OWNER_RECLAIM_AGE_SECONDS _WORKER_PRELAUNCH_FAILURE_REASON 2>/dev/null || true

	if [[ "$status" -eq 0 && "$claim_calls" -eq 1 && "$transfer_called" -eq 1 && "$unregister_called" -eq 0 ]]; then
		print_result "worker worktree claim reclaims stale live same-task owner" 0
		return 0
	fi

	print_result "worker worktree claim reclaims stale live same-task owner" 1 \
		"status=$status calls=$claim_calls transfer=$transfer_called unregister=$unregister_called"
	return 0
}

test_worker_worktree_claim_claims_after_dead_owner_vacated() {
	local worktree_dir="${TEST_ROOT}/claim-dead-owner-vacated"
	mkdir -p "$worktree_dir"
	init_git_worktree "$worktree_dir"
	export WORKER_ISSUE_NUMBER="22438"
	local claim_calls=0 unregister_called=0 status=0
	local owner_pid="2147483647"

	claim_worktree_ownership() {
		local claim_path="$1"
		local claim_branch="$2"
		shift 2
		claim_calls=$((claim_calls + 1))
		[[ -n "$claim_path" && -n "$claim_branch" ]] || return 1
		[[ "$claim_calls" -gt 1 ]]
		return $?
	}
	check_worktree_owner_snapshot() {
		local check_path="$1"
		[[ -n "$check_path" ]] || return 1
		printf '%s|%s|%s|%s|%s|%s\n' "$owner_pid" "dead-session" "" "22438" "2000-01-01T00:00:00Z" "process-start-1"
		return 0
	}
	_wt_pid_is_definitely_absent() {
		return 0
	}
	_wt_unregister_owner_if_generation_matches() {
		unregister_called=$((unregister_called + 1))
		return 0
	}

	_hrw_claim_worker_worktree "issue-22438" "$worktree_dir" >/dev/null || status=$?

	unset -f claim_worktree_ownership check_worktree_owner_snapshot \
		_wt_pid_is_definitely_absent _wt_unregister_owner_if_generation_matches 2>/dev/null || true
	unset WORKER_ISSUE_NUMBER _WORKER_PRELAUNCH_FAILURE_REASON 2>/dev/null || true

	if [[ "$status" -eq 0 && "$claim_calls" -eq 2 && "$unregister_called" -eq 1 &&
		"$_HRW_WORKTREE_RECLAIM_OUTCOME" == "$_HRW_WORKTREE_RECLAIM_VACATED" ]]; then
		print_result "worker worktree claim claims once after a dead owner is vacated" 0
		return 0
	fi

	print_result "worker worktree claim claims once after a dead owner is vacated" 1 \
		"status=$status claims=$claim_calls unregisters=$unregister_called outcome=${_HRW_WORKTREE_RECLAIM_OUTCOME:-<empty>}"
	return 0
}

test_worker_worktree_claim_reclaims_dispatch_precreate_owner() {
	local worktree_dir="${TEST_ROOT}/claim-dispatch-precreate-owner"
	mkdir -p "$worktree_dir"
	init_git_worktree "$worktree_dir"
	export WORKER_ISSUE_NUMBER="22438"
	export AIDEVOPS_WORKER_WORKTREE_OWNER_RECLAIM_AGE_SECONDS="900"
	local claim_calls=0 transfer_called=0 unregister_called=0
	local live_pid="$$"

	claim_worktree_ownership() {
		local claim_path="$1"
		local claim_branch="$2"
		shift 2
		claim_calls=$((claim_calls + 1))
		[[ -n "$claim_path" && -n "$claim_branch" ]] || return 1
		[[ "$claim_calls" -gt 1 ]] && return 0
		return 1
	}
	check_worktree_owner_snapshot() {
		local check_path="$1"
		[[ -n "$check_path" ]] || return 1
		printf '%s|%s|%s|%s|%s|%s\n' "$live_pid" "dispatch-precreate-22438" "" "22438" "2099-01-01T00:00:00Z" "process-start-1"
		return 0
	}
	unregister_worktree() {
		local unregister_path="$1"
		[[ -n "$unregister_path" ]] || return 1
		unregister_called=$((unregister_called + 1))
		return 0
	}
	transfer_worktree_ownership_if_expected() {
		local transfer_path="$1"
		local transfer_branch="$2"
		[[ -n "$transfer_path" && -n "$transfer_branch" ]] || return 1
		transfer_called=$((transfer_called + 1))
		return 0
	}

	local status=0
	_hrw_claim_worker_worktree "issue-22438" "$worktree_dir" >/dev/null || status=$?

	unset -f claim_worktree_ownership check_worktree_owner_snapshot unregister_worktree \
		transfer_worktree_ownership_if_expected 2>/dev/null || true
	unset WORKER_ISSUE_NUMBER AIDEVOPS_WORKER_WORKTREE_OWNER_RECLAIM_AGE_SECONDS _WORKER_PRELAUNCH_FAILURE_REASON 2>/dev/null || true

	if [[ "$status" -eq 0 && "$claim_calls" -eq 1 && "$transfer_called" -eq 1 && "$unregister_called" -eq 0 ]]; then
		print_result "worker worktree claim reclaims dispatch precreate owner" 0
		return 0
	fi

	print_result "worker worktree claim reclaims dispatch precreate owner" 1 \
		"status=$status calls=$claim_calls transfer=$transfer_called unregister=$unregister_called"
	return 0
}

test_worker_worktree_claim_transfers_dispatch_precreate_task_state() {
	local state_kind="" worktree_dir="" expected_head="" actual_head=""
	local preserved_status="" ahead_count="" owner_created_at="" transfer_args=""
	local live_pid="$$" claim_calls=0 transfer_calls=0 unregister_calls=0 status=0

	claim_worktree_ownership() {
		local claim_path="$1"
		local claim_branch="$2"
		shift 2
		claim_calls=$((claim_calls + 1))
		[[ -n "$claim_path" && -n "$claim_branch" ]] || return 1
		[[ "$claim_calls" -gt 1 ]] && return 0
		return 1
	}
	check_worktree_owner_snapshot() {
		local check_path="$1"
		[[ -n "$check_path" ]] || return 1
		printf '%s|%s|%s|%s|%s|%s\n' "$live_pid" "dispatch-precreate-22438" "batch-7" "22438" "$owner_created_at" "process-start-1"
		return 0
	}
	unregister_worktree() {
		local unregister_path="$1"
		[[ -n "$unregister_path" ]] || return 1
		unregister_calls=$((unregister_calls + 1))
		return 0
	}
	transfer_worktree_ownership_if_expected() {
		local transfer_path="$1"
		local transfer_branch="$2"
		shift 2
		[[ -n "$transfer_path" && -n "$transfer_branch" ]] || return 1
		transfer_calls=$((transfer_calls + 1))
		transfer_args="$*"
		return 0
	}

	for state_kind in dirty ahead; do
		worktree_dir="${TEST_ROOT}/claim-dispatch-precreate-${state_kind}"
		mkdir -p "$worktree_dir"
		init_git_worktree "$worktree_dir"
		expected_head=$(git -C "$worktree_dir" rev-parse HEAD)
		if [[ "$state_kind" == "dirty" ]]; then
			printf 'preserve me\n' >"${worktree_dir}/precreate-task-state.txt"
			owner_created_at="2026-07-18T00:00:05Z"
		else
			git -C "$worktree_dir" -c user.name="aidevops-test" -c user.email="aidevops-test@example.invalid" \
				commit --allow-empty -q -m "precreate checkpoint"
			expected_head=$(git -C "$worktree_dir" rev-parse HEAD)
			owner_created_at="2026-07-18T00:00:06Z"
		fi

		export WORKER_ISSUE_NUMBER="22438"
		claim_calls=0
		transfer_calls=0
		unregister_calls=0
		transfer_args=""
		status=0
		_hrw_claim_worker_worktree "issue-22438" "$worktree_dir" >/dev/null || status=$?
		preserved_status=$(git -C "$worktree_dir" status --porcelain 2>/dev/null || true)
		actual_head=$(git -C "$worktree_dir" rev-parse HEAD 2>/dev/null || true)
		ahead_count=$(git -C "$worktree_dir" rev-list --count origin/main..HEAD 2>/dev/null || true)

		local state_preserved=0
		if [[ "$state_kind" == "dirty" && "$preserved_status" == *"precreate-task-state.txt"* &&
			"$actual_head" == "$expected_head" && "$ahead_count" == "0" ]]; then
			state_preserved=1
		elif [[ "$state_kind" == "ahead" && -z "$preserved_status" &&
			"$actual_head" == "$expected_head" && "$ahead_count" == "1" ]]; then
			state_preserved=1
		fi

		if [[ "$status" -eq 0 && "$claim_calls" -eq 1 && "$transfer_calls" -eq 1 &&
			"$unregister_calls" -eq 0 && "$state_preserved" -eq 1 &&
			"$transfer_args" == *"--expected-session dispatch-precreate-22438"* &&
			"$transfer_args" == *"--expected-batch batch-7"* &&
			"$transfer_args" == *"--expected-task 22438"* &&
			"$transfer_args" == *"--expected-process-start process-start-1"* ]]; then
			print_result "${state_kind} dispatch-precreate state transfers atomically without data loss" 0
		else
			print_result "${state_kind} dispatch-precreate state transfers atomically without data loss" 1 \
				"status=$status claims=$claim_calls transfers=$transfer_calls unregisters=$unregister_calls preserved=$state_preserved args=${transfer_args:-<empty>}"
		fi
	done

	unset -f claim_worktree_ownership check_worktree_owner_snapshot unregister_worktree \
		transfer_worktree_ownership_if_expected 2>/dev/null || true
	unset WORKER_ISSUE_NUMBER _WORKER_PRELAUNCH_FAILURE_REASON 2>/dev/null || true
	return 0
}

test_worker_worktree_claim_rejects_dispatch_precreate_task_mismatch() {
	local worktree_dir="${TEST_ROOT}/claim-dispatch-precreate-task-mismatch"
	mkdir -p "$worktree_dir"
	export WORKER_ISSUE_NUMBER="22438"
	local live_pid="$$" transfer_calls=0

	claim_worktree_ownership() {
		return 1
	}
	check_worktree_owner_snapshot() {
		local check_path="$1"
		[[ -n "$check_path" ]] || return 1
		printf '%s|%s|%s|%s|%s|%s\n' "$live_pid" "dispatch-precreate-99999" "batch-7" "99999" "2026-07-18T00:00:10Z" "process-start-1"
		return 0
	}
	transfer_worktree_ownership_if_expected() {
		transfer_calls=$((transfer_calls + 1))
		return 0
	}

	local status=0 reason=""
	_hrw_claim_worker_worktree "issue-22438" "$worktree_dir" >/dev/null 2>&1 || status=$?
	reason="${_WORKER_PRELAUNCH_FAILURE_REASON:-}"
	unset -f claim_worktree_ownership check_worktree_owner_snapshot transfer_worktree_ownership_if_expected 2>/dev/null || true
	unset WORKER_ISSUE_NUMBER _WORKER_PRELAUNCH_FAILURE_REASON 2>/dev/null || true

	if [[ "$status" -ne 0 && "$transfer_calls" -eq 0 && "$reason" == "worker_worktree_live_owner" ]]; then
		print_result "dispatch-precreate transfer rejects a different task owner" 0
		return 0
	fi
	print_result "dispatch-precreate transfer rejects a different task owner" 1 \
		"status=$status transfer_calls=$transfer_calls reason=${reason:-<empty>}"
	return 0
}

test_worker_worktree_claim_classifies_dispatch_precreate_concurrent_mutation() {
	local worktree_dir="${TEST_ROOT}/claim-dispatch-precreate-concurrent-mutation"
	mkdir -p "$worktree_dir"
	export WORKER_ISSUE_NUMBER="22438"
	local live_pid="$$" transfer_calls=0

	claim_worktree_ownership() {
		return 1
	}
	check_worktree_owner_snapshot() {
		local check_path="$1"
		[[ -n "$check_path" ]] || return 1
		printf '%s|%s|%s|%s|%s|%s\n' "$live_pid" "dispatch-precreate-22438" "batch-7" "22438" "2026-07-18T00:00:11Z" "process-start-1"
		return 0
	}
	transfer_worktree_ownership_if_expected() {
		transfer_calls=$((transfer_calls + 1))
		return 1
	}

	local status=0 reason=""
	_hrw_claim_worker_worktree "issue-22438" "$worktree_dir" >/dev/null 2>&1 || status=$?
	reason="${_WORKER_PRELAUNCH_FAILURE_REASON:-}"
	unset -f claim_worktree_ownership check_worktree_owner_snapshot transfer_worktree_ownership_if_expected 2>/dev/null || true
	unset WORKER_ISSUE_NUMBER _WORKER_PRELAUNCH_FAILURE_REASON 2>/dev/null || true

	if [[ "$status" -ne 0 && "$transfer_calls" -eq 1 &&
		"$reason" == "worker_worktree_owner_concurrent_mutation" ]]; then
		print_result "dispatch-precreate transfer rejects concurrent owner mutation" 0
		return 0
	fi
	print_result "dispatch-precreate transfer rejects concurrent owner mutation" 1 \
		"status=$status transfer_calls=$transfer_calls reason=${reason:-<empty>}"
	return 0
}

test_worker_worktree_claim_classifies_unreclaimed_live_owner() {
	local worktree_dir="${TEST_ROOT}/claim-live-owner-blocked"
	mkdir -p "$worktree_dir"
	export WORKER_ISSUE_NUMBER="22438"
	local live_pid="$$"

	claim_worktree_ownership() {
		local claim_path="$1"
		local claim_branch="$2"
		shift 2
		[[ -n "$claim_path" && -n "$claim_branch" ]] || return 1
		return 1
	}
	check_worktree_owner_snapshot() {
		local check_path="$1"
		[[ -n "$check_path" ]] || return 1
		printf '%s|%s|%s|%s|%s|%s\n' "$live_pid" "active-session" "" "99999" "2000-01-01T00:00:00Z" "process-start-1"
		return 0
	}
	unregister_worktree() { local unregister_path="$1"; [[ -n "$unregister_path" ]] || return 1; return 0; }

	local status=0
	_hrw_claim_worker_worktree "issue-22438" "$worktree_dir" >/dev/null 2>&1 || status=$?
	local reason="${_WORKER_PRELAUNCH_FAILURE_REASON:-}"

	unset -f claim_worktree_ownership check_worktree_owner_snapshot unregister_worktree 2>/dev/null || true
	unset WORKER_ISSUE_NUMBER _WORKER_PRELAUNCH_FAILURE_REASON 2>/dev/null || true

	if [[ "$status" -ne 0 && "$reason" == "worker_worktree_live_owner" ]]; then
		print_result "worker worktree claim classifies unreclaimed live owner" 0
		return 0
	fi

	print_result "worker worktree claim classifies unreclaimed live owner" 1 \
		"status=$status reason=${reason:-<empty>}"
	return 0
}

test_worker_worktree_release_uses_generation_contract() {
	export WORKER_ISSUE_NUMBER="22438"
	local contract_args=""
	local unrestricted_calls=0
	unregister_worktree_if_owner_contract() {
		contract_args="$*"
		return 0
	}
	unregister_worktree() {
		unrestricted_calls=$((unrestricted_calls + 1))
		return 0
	}

	local status=0
	_hrw_release_worker_worktree "/example/worker-worktree" "issue-22438" || status=$?
	unset -f unregister_worktree_if_owner_contract unregister_worktree 2>/dev/null || true
	unset WORKER_ISSUE_NUMBER 2>/dev/null || true

	if [[ "$status" -eq 0 && "$contract_args" == "/example/worker-worktree $$ issue-22438 22438" &&
		"$unrestricted_calls" -eq 0 ]]; then
		print_result "worker worktree release uses the process-generation owner contract" 0
		return 0
	fi
	print_result "worker worktree release uses the process-generation owner contract" 1 \
		"status=$status contract=${contract_args:-<empty>} unrestricted=$unrestricted_calls"
	return 0
}

