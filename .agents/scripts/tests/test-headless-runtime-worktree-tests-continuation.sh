#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Worker worktree continuation tests; sourced by test-headless-runtime-worktree-tests.sh.

[[ -n "${_TEST_HEADLESS_RUNTIME_WORKTREE_CONTINUATION_LOADED:-}" ]] && return 0
_TEST_HEADLESS_RUNTIME_WORKTREE_CONTINUATION_LOADED=1

set_continuation_transfer_env() {
	local owner_pid="$1"
	local owner_session="$2"
	local owner_batch="$3"
	local owner_task="$4"
	local owner_created_at="$5"
	local owner_process_start="${6:-process-start-1}"
	export AIDEVOPS_WORKTREE_OWNER_TRANSFER_MODE="continuation"
	export AIDEVOPS_WORKTREE_EXPECTED_OWNER_PID="$owner_pid"
	export AIDEVOPS_WORKTREE_EXPECTED_OWNER_SESSION="$owner_session"
	export AIDEVOPS_WORKTREE_EXPECTED_OWNER_BATCH="$owner_batch"
	export AIDEVOPS_WORKTREE_EXPECTED_OWNER_TASK="$owner_task"
	export AIDEVOPS_WORKTREE_EXPECTED_OWNER_CREATED_AT="$owner_created_at"
	export AIDEVOPS_WORKTREE_EXPECTED_OWNER_PROCESS_START="$owner_process_start"
	return 0
}

clear_continuation_transfer_env() {
	unset AIDEVOPS_WORKTREE_OWNER_TRANSFER_MODE \
		AIDEVOPS_WORKTREE_EXPECTED_OWNER_PID \
		AIDEVOPS_WORKTREE_EXPECTED_OWNER_SESSION \
		AIDEVOPS_WORKTREE_EXPECTED_OWNER_BATCH \
		AIDEVOPS_WORKTREE_EXPECTED_OWNER_TASK \
		AIDEVOPS_WORKTREE_EXPECTED_OWNER_CREATED_AT \
		AIDEVOPS_WORKTREE_EXPECTED_OWNER_PROCESS_START \
		WORKER_ISSUE_NUMBER _WORKER_PRELAUNCH_FAILURE_REASON 2>/dev/null || true
	return 0
}

test_worker_worktree_continuation_transfers_dirty_same_task_owner() {
	local worktree_dir="${TEST_ROOT}/continuation-dirty"
	mkdir -p "$worktree_dir"
	init_git_worktree "$worktree_dir"
	printf 'preserve me\n' >"${worktree_dir}/continuation.txt"
	export WORKER_ISSUE_NUMBER="22438"
	local live_pid="$$" owner_created_at="2026-07-18T00:00:00Z"
	set_continuation_transfer_env "$live_pid" "generation-7" "" "22438" "$owner_created_at"
	local claim_calls=0 transfer_calls=0 expected_batch_seen="missing"

	claim_worktree_ownership() {
		claim_calls=$((claim_calls + 1))
		return 1
	}
	check_worktree_owner_snapshot() {
		local check_path="$1"
		[[ -n "$check_path" ]] || return 1
		printf '%s|%s|%s|%s|%s|%s\n' "$live_pid" "generation-7" "" "22438" "$owner_created_at" "process-start-1"
		return 0
	}
	transfer_worktree_ownership_if_expected() {
		local transfer_path="$1"
		local transfer_branch="$2"
		shift 2
		[[ -n "$transfer_path" && -n "$transfer_branch" ]] || return 1
		while [[ $# -gt 0 ]]; do
			local option="$1"
			case "$option" in
			--expected-batch)
				[[ $# -ge 2 ]] || return 1
				expected_batch_seen="$2"
				shift 2
				;;
			*) shift ;;
			esac
		done
		transfer_calls=$((transfer_calls + 1))
		return 0
	}

	local status=0 preserved_status=""
	_hrw_claim_worker_worktree "issue-22438" "$worktree_dir" >/dev/null || status=$?
	preserved_status=$(git -C "$worktree_dir" status --porcelain 2>/dev/null || true)

	unset -f claim_worktree_ownership check_worktree_owner_snapshot transfer_worktree_ownership_if_expected 2>/dev/null || true
	clear_continuation_transfer_env

	if [[ "$status" -eq 0 && "$claim_calls" -eq 0 && "$transfer_calls" -eq 1 &&
		-z "$expected_batch_seen" &&
		"$preserved_status" == *"continuation.txt"* ]]; then
		print_result "empty-batch same-task continuation transfers without discarding edits" 0
		return 0
	fi
	print_result "empty-batch same-task continuation transfers without discarding edits" 1 \
		"status=$status claim_calls=$claim_calls transfer_calls=$transfer_calls expected_batch=${expected_batch_seen:-<empty>} git_status=${preserved_status:-<empty>}"
	return 0
}

test_worker_worktree_continuation_transfers_ahead_same_task_owner() {
	local worktree_dir="${TEST_ROOT}/continuation-ahead"
	mkdir -p "$worktree_dir"
	init_git_worktree "$worktree_dir"
	git -C "$worktree_dir" -c user.name="aidevops-test" -c user.email="aidevops-test@example.invalid" \
		commit --allow-empty -q -m "continuation checkpoint"
	local expected_head=""
	expected_head=$(git -C "$worktree_dir" rev-parse HEAD)
	export WORKER_ISSUE_NUMBER="22438"
	local live_pid="$$" owner_created_at="2026-07-18T00:00:01Z"
	set_continuation_transfer_env "$live_pid" "generation-7" "batch-7" "22438" "$owner_created_at"
	local claim_calls=0 transfer_calls=0

	claim_worktree_ownership() {
		claim_calls=$((claim_calls + 1))
		return 1
	}
	check_worktree_owner_snapshot() {
		local check_path="$1"
		[[ -n "$check_path" ]] || return 1
		printf '%s|%s|%s|%s|%s|%s\n' "$live_pid" "generation-7" "batch-7" "22438" "$owner_created_at" "process-start-1"
		return 0
	}
	transfer_worktree_ownership_if_expected() {
		local transfer_path="$1"
		local transfer_branch="$2"
		[[ -n "$transfer_path" && -n "$transfer_branch" ]] || return 1
		transfer_calls=$((transfer_calls + 1))
		return 0
	}

	local status=0 actual_head="" ahead_count=""
	_hrw_claim_worker_worktree "issue-22438" "$worktree_dir" >/dev/null || status=$?
	actual_head=$(git -C "$worktree_dir" rev-parse HEAD 2>/dev/null || true)
	ahead_count=$(git -C "$worktree_dir" rev-list --count origin/main..HEAD 2>/dev/null || true)

	unset -f claim_worktree_ownership check_worktree_owner_snapshot transfer_worktree_ownership_if_expected 2>/dev/null || true
	clear_continuation_transfer_env

	if [[ "$status" -eq 0 && "$claim_calls" -eq 0 && "$transfer_calls" -eq 1 &&
		"$actual_head" == "$expected_head" && "$ahead_count" == "1" ]]; then
		print_result "ahead same-task continuation transfers without discarding commits" 0
		return 0
	fi
	print_result "ahead same-task continuation transfers without discarding commits" 1 \
		"status=$status claim_calls=$claim_calls transfer_calls=$transfer_calls head=$actual_head ahead=$ahead_count"
	return 0
}

test_worker_worktree_continuation_claims_absent_expected_owner() {
	local worktree_dir="${TEST_ROOT}/continuation-owner-absent"
	mkdir -p "$worktree_dir"
	init_git_worktree "$worktree_dir"
	export WORKER_ISSUE_NUMBER="22438"
	local owner_created_at="2026-07-18T00:00:02Z"
	set_continuation_transfer_env "99999" "generation-7" "batch-7" "22438" "$owner_created_at"
	local claim_calls=0 transfer_calls=0

	claim_worktree_ownership() {
		claim_calls=$((claim_calls + 1))
		return 0
	}
	check_worktree_owner_snapshot() {
		local check_path="$1"
		[[ -n "$check_path" ]] || return 1
		return 1
	}
	transfer_worktree_ownership_if_expected() {
		transfer_calls=$((transfer_calls + 1))
		return 1
	}

	local status=0 reason="" proof_session=""
	_hrw_claim_worker_worktree "issue-22438" "$worktree_dir" >/dev/null || status=$?
	reason="${_WORKER_PRELAUNCH_FAILURE_REASON:-}"
	proof_session="${AIDEVOPS_WORKTREE_OWNER_SESSION:-}"
	unset -f claim_worktree_ownership check_worktree_owner_snapshot transfer_worktree_ownership_if_expected 2>/dev/null || true
	unset AIDEVOPS_WORKTREE_OWNER_PID AIDEVOPS_WORKTREE_OWNER_SESSION \
		AIDEVOPS_WORKTREE_OWNER_TASK AIDEVOPS_WORKTREE_OWNER_PATH 2>/dev/null || true
	clear_continuation_transfer_env

	if [[ "$status" -eq 0 && "$claim_calls" -eq 1 && "$transfer_calls" -eq 0 &&
		-z "$reason" && "$proof_session" == "issue-22438" ]]; then
		print_result "continuation atomically claims a worktree after the expected owner exits" 0
		return 0
	fi
	print_result "continuation atomically claims a worktree after the expected owner exits" 1 \
		"status=$status claim_calls=$claim_calls transfer_calls=$transfer_calls reason=${reason:-<empty>} proof=${proof_session:-<empty>}"
	return 0
}

test_worker_worktree_continuation_absent_owner_race_fails_closed() {
	local worktree_dir="${TEST_ROOT}/continuation-owner-absent-race"
	mkdir -p "$worktree_dir"
	init_git_worktree "$worktree_dir"
	export WORKER_ISSUE_NUMBER="22438"
	local owner_created_at="2026-07-18T00:00:03Z"
	set_continuation_transfer_env "99999" "generation-7" "batch-7" "22438" "$owner_created_at"
	local claim_calls=0 transfer_calls=0

	claim_worktree_ownership() {
		claim_calls=$((claim_calls + 1))
		return 1
	}
	check_worktree_owner_snapshot() {
		local check_path="$1"
		[[ -n "$check_path" ]] || return 1
		return 1
	}
	transfer_worktree_ownership_if_expected() {
		transfer_calls=$((transfer_calls + 1))
		return 1
	}

	local status=0 reason=""
	_hrw_claim_worker_worktree "issue-22438" "$worktree_dir" >/dev/null 2>&1 || status=$?
	reason="${_WORKER_PRELAUNCH_FAILURE_REASON:-}"
	unset -f claim_worktree_ownership check_worktree_owner_snapshot transfer_worktree_ownership_if_expected 2>/dev/null || true
	clear_continuation_transfer_env

	if [[ "$status" -ne 0 && "$claim_calls" -eq 1 && "$transfer_calls" -eq 0 &&
		"$reason" == "worker_worktree_owner_concurrent_mutation" ]]; then
		print_result "continuation absent-owner fallback rejects a concurrent replacement owner" 0
		return 0
	fi
	print_result "continuation absent-owner fallback rejects a concurrent replacement owner" 1 \
		"status=$status claim_calls=$claim_calls transfer_calls=$transfer_calls reason=${reason:-<empty>}"
	return 0
}

test_worker_worktree_continuation_rejects_unavailable_snapshot() {
	local worktree_dir="${TEST_ROOT}/continuation-owner-unavailable"
	mkdir -p "$worktree_dir"
	init_git_worktree "$worktree_dir"
	export WORKER_ISSUE_NUMBER="22438"
	set_continuation_transfer_env "99999" "generation-7" "batch-7" "22438" "2026-07-18T00:00:03Z"
	local claim_calls=0 transfer_calls=0 injected_snapshot_status=0
	claim_worktree_ownership() {
		claim_calls=$((claim_calls + 1))
		return 0
	}
	check_worktree_owner_snapshot() {
		return "$injected_snapshot_status"
	}
	transfer_worktree_ownership_if_expected() {
		transfer_calls=$((transfer_calls + 1))
		return 0
	}

	local status=0 reason=""
	for injected_snapshot_status in 2 0; do
		status=0
		_hrw_claim_worker_worktree "issue-22438" "$worktree_dir" >/dev/null 2>&1 || status=$?
		reason="${_WORKER_PRELAUNCH_FAILURE_REASON:-}"
		if [[ "$status" -ne 0 && "$claim_calls" -eq 0 && "$transfer_calls" -eq 0 &&
			"$reason" == "worker_worktree_owner_unavailable" ]]; then
			print_result "continuation rejects unavailable/empty snapshot (status=$injected_snapshot_status) without mutations" 0
		else
			print_result "continuation rejects unavailable/empty snapshot (status=$injected_snapshot_status) without mutations" 1 \
				"status=$status claim_calls=$claim_calls transfer_calls=$transfer_calls reason=$reason"
		fi
	done
	unset -f claim_worktree_ownership check_worktree_owner_snapshot transfer_worktree_ownership_if_expected 2>/dev/null || true
	clear_continuation_transfer_env
	return 0
}

test_worker_worktree_continuation_classifies_task_mismatch() {
	local worktree_dir="${TEST_ROOT}/continuation-task-mismatch"
	mkdir -p "$worktree_dir"
	export WORKER_ISSUE_NUMBER="22438"
	local live_pid="$$" owner_created_at="2026-07-18T00:00:02Z" transfer_calls=0
	set_continuation_transfer_env "$live_pid" "generation-7" "batch-7" "99999" "$owner_created_at"
	check_worktree_owner_snapshot() {
		local check_path="$1"
		[[ -n "$check_path" ]] || return 1
		printf '%s|%s|%s|%s|%s|%s\n' "$live_pid" "generation-7" "batch-7" "99999" "$owner_created_at" "process-start-1"
		return 0
	}
	transfer_worktree_ownership_if_expected() {
		transfer_calls=$((transfer_calls + 1))
		return 0
	}

	local status=0 reason=""
	_hrw_claim_worker_worktree "issue-22438" "$worktree_dir" >/dev/null 2>&1 || status=$?
	reason="${_WORKER_PRELAUNCH_FAILURE_REASON:-}"
	unset -f check_worktree_owner_snapshot transfer_worktree_ownership_if_expected 2>/dev/null || true
	clear_continuation_transfer_env

	if [[ "$status" -ne 0 && "$transfer_calls" -eq 0 && "$reason" == "worker_worktree_continuation_task_mismatch" ]]; then
		print_result "same-task continuation rejects registry task mismatch precisely" 0
		return 0
	fi
	print_result "same-task continuation rejects registry task mismatch precisely" 1 \
		"status=$status transfer_calls=$transfer_calls reason=${reason:-<empty>}"
	return 0
}

test_worker_worktree_continuation_classifies_owner_mismatch() {
	local worktree_dir="${TEST_ROOT}/continuation-owner-mismatch"
	mkdir -p "$worktree_dir"
	export WORKER_ISSUE_NUMBER="22438"
	local live_pid="$$" owner_created_at="2026-07-18T00:00:03Z" transfer_calls=0
	set_continuation_transfer_env "$live_pid" "generation-7" "batch-7" "22438" "$owner_created_at"
	check_worktree_owner_snapshot() {
		local check_path="$1"
		[[ -n "$check_path" ]] || return 1
		printf '%s|%s|%s|%s|%s|%s\n' "$live_pid" "generation-7" "batch-7" "22438" "$owner_created_at" "process-start-2"
		return 0
	}
	transfer_worktree_ownership_if_expected() {
		transfer_calls=$((transfer_calls + 1))
		return 0
	}

	local status=0 reason=""
	_hrw_claim_worker_worktree "issue-22438" "$worktree_dir" >/dev/null 2>&1 || status=$?
	reason="${_WORKER_PRELAUNCH_FAILURE_REASON:-}"
	unset -f check_worktree_owner_snapshot transfer_worktree_ownership_if_expected 2>/dev/null || true
	clear_continuation_transfer_env

	if [[ "$status" -ne 0 && "$transfer_calls" -eq 0 && "$reason" == "worker_worktree_continuation_owner_mismatch" ]]; then
		print_result "same-task continuation rejects expected process-generation mismatch precisely" 0
		return 0
	fi
	print_result "same-task continuation rejects expected process-generation mismatch precisely" 1 \
		"status=$status transfer_calls=$transfer_calls reason=${reason:-<empty>}"
	return 0
}

test_worker_worktree_continuation_classifies_concurrent_mutation() {
	local worktree_dir="${TEST_ROOT}/continuation-concurrent-mutation"
	mkdir -p "$worktree_dir"
	export WORKER_ISSUE_NUMBER="22438"
	local live_pid="$$" owner_created_at="2026-07-18T00:00:04Z" transfer_calls=0
	set_continuation_transfer_env "$live_pid" "generation-7" "batch-7" "22438" "$owner_created_at"
	check_worktree_owner_snapshot() {
		local check_path="$1"
		[[ -n "$check_path" ]] || return 1
		printf '%s|%s|%s|%s|%s|%s\n' "$live_pid" "generation-7" "batch-7" "22438" "$owner_created_at" "process-start-1"
		return 0
	}
	transfer_worktree_ownership_if_expected() {
		transfer_calls=$((transfer_calls + 1))
		return 1
	}

	local status=0 reason=""
	_hrw_claim_worker_worktree "issue-22438" "$worktree_dir" >/dev/null 2>&1 || status=$?
	reason="${_WORKER_PRELAUNCH_FAILURE_REASON:-}"
	unset -f check_worktree_owner_snapshot transfer_worktree_ownership_if_expected 2>/dev/null || true
	clear_continuation_transfer_env

	if [[ "$status" -ne 0 && "$transfer_calls" -eq 1 && "$reason" == "worker_worktree_continuation_concurrent_mutation" ]]; then
		print_result "same-task continuation rejects concurrent owner mutation precisely" 0
		return 0
	fi
	print_result "same-task continuation rejects concurrent owner mutation precisely" 1 \
		"status=$status transfer_calls=$transfer_calls reason=${reason:-<empty>}"
	return 0
}

test_worker_worktree_continuation_classifies_invalid_state() {
	local worktree_dir="${TEST_ROOT}/continuation-invalid-state"
	mkdir -p "$worktree_dir"
	export WORKER_ISSUE_NUMBER="22438"
	export AIDEVOPS_WORKTREE_OWNER_TRANSFER_MODE="continuation"
	unset AIDEVOPS_WORKTREE_EXPECTED_OWNER_PID AIDEVOPS_WORKTREE_EXPECTED_OWNER_SESSION \
		AIDEVOPS_WORKTREE_EXPECTED_OWNER_BATCH AIDEVOPS_WORKTREE_EXPECTED_OWNER_TASK \
		AIDEVOPS_WORKTREE_EXPECTED_OWNER_CREATED_AT \
		AIDEVOPS_WORKTREE_EXPECTED_OWNER_PROCESS_START 2>/dev/null || true

	local status=0 reason=""
	_hrw_claim_worker_worktree "issue-22438" "$worktree_dir" >/dev/null 2>&1 || status=$?
	reason="${_WORKER_PRELAUNCH_FAILURE_REASON:-}"
	clear_continuation_transfer_env

	if [[ "$status" -ne 0 && "$reason" == "worker_worktree_continuation_state_rejected" ]]; then
		print_result "same-task continuation rejects incomplete transfer state precisely" 0
		return 0
	fi
	print_result "same-task continuation rejects incomplete transfer state precisely" 1 \
		"status=$status reason=${reason:-<empty>}"
	return 0
}

test_worker_worktree_clean_without_upstream_blocks_local_commits() {
	local worktree_dir="${TEST_ROOT}/claim-local-commits"
	mkdir -p "$worktree_dir"
	init_git_worktree "$worktree_dir"
	git -C "$worktree_dir" config --unset branch.main.remote 2>/dev/null || true
	git -C "$worktree_dir" config --unset branch.main.merge 2>/dev/null || true
	git -C "$worktree_dir" -c user.name="aidevops-test" -c user.email="aidevops-test@example.invalid" \
		commit --allow-empty -q -m "local-only"

	local status=0
	_hrw_worktree_clean_for_owner_reclaim "$worktree_dir" >/dev/null || status=$?

	if [[ "$status" -ne 0 ]]; then
		print_result "worker worktree clean check blocks no-upstream local commits" 0
		return 0
	fi

	print_result "worker worktree clean check blocks no-upstream local commits" 1 "status=$status"
	return 0
}

