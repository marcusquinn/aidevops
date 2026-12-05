#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Worker worktree authority tests; sourced by test-headless-runtime-worktree-tests.sh.

[[ -n "${_TEST_HEADLESS_RUNTIME_WORKTREE_AUTHORITY_LOADED:-}" ]] && return 0
_TEST_HEADLESS_RUNTIME_WORKTREE_AUTHORITY_LOADED=1

test_worker_runtime_ownership_fence_rejects_takeover() {
	local ownership_helper="${TEST_ROOT}/runtime-ownership-helper.sh"
	local calls_file="${TEST_ROOT}/runtime-ownership-calls"
	cat >"$ownership_helper" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >"${RUNTIME_OWNERSHIP_CALLS:?}"
printf 'WORKER_OWNERSHIP_LOST: interactive takeover\n'
exit 1
EOF
	chmod +x "$ownership_helper"
	export HEADLESS_RUNTIME_OWNERSHIP_HELPER="$ownership_helper"
	export RUNTIME_OWNERSHIP_CALLS="$calls_file"
	export WORKER_ISSUE_NUMBER="22438"
	export WORKER_REPO_SLUG="owner/repo"
	export WORKER_GITHUB_LOGIN="expected-runner"
	unset DISPATCH_REPO_SLUG 2>/dev/null || true

	local output=""
	local status=0
	output=$(_hrw_verify_dispatch_ownership 2>&1) || status=$?
	local calls=""
	calls=$(<"$calls_file")
	unset HEADLESS_RUNTIME_OWNERSHIP_HELPER RUNTIME_OWNERSHIP_CALLS \
		WORKER_ISSUE_NUMBER WORKER_REPO_SLUG WORKER_GITHUB_LOGIN 2>/dev/null || true

	if [[ "$status" -eq 1 && "$calls" == "verify-worker-ownership 22438 owner/repo expected-runner" && \
		"$output" == *"worker ownership unavailable"* ]]; then
		print_result "worker runtime ownership fence rejects interactive takeover" 0
		return 0
	fi
	print_result "worker runtime ownership fence rejects interactive takeover" 1 \
		"status=$status calls=${calls:-<empty>} output=${output:-<empty>}"
	return 0
}

# GH#41376: drive the plain-issue fence with a scripted sequence of helper
# return codes. Prints "status=<rc> calls=<n> outcome=<class> reason=<reason>".
_run_scripted_ownership_fence() {
	local case_name="$1"
	local sequence="$2"
	local seq_file="${TEST_ROOT}/fence-seq-${case_name}"
	local calls_file="${TEST_ROOT}/fence-calls-${case_name}"
	local helper="${TEST_ROOT}/fence-helper-${case_name}.sh"
	printf '%s\n' "$sequence" | tr ' ' '\n' >"$seq_file"
	: >"$calls_file"
	cat >"$helper" <<'EOF'
#!/usr/bin/env bash
seq_file="${FENCE_SEQ:?}"
printf 'call\n' >>"${FENCE_CALLS:?}"
rc=$(head -n 1 "$seq_file")
if [[ -z "$rc" ]]; then rc=$(<"${seq_file}.last"); else
	tail -n +2 "$seq_file" >"${seq_file}.next" && mv "${seq_file}.next" "$seq_file"
	printf '%s\n' "$rc" >"${seq_file}.last"
fi
case "$rc" in
0) printf 'WORKER_OWNERSHIP_VALID: issue=#1 repo=o/r runner=r\n' ;;
1) printf 'WORKER_OWNERSHIP_LOST: issue=#1 repo=o/r runner=r state={"state":"OPEN","labels":["status:in-review"],"assignees":["other"]}\n' ;;
3) printf 'WORKER_OWNERSHIP_LOST: issue=#1 repo=o/r runner=r state=unparseable\n'; rc=1 ;;
*) printf 'WORKER_OWNERSHIP_UNKNOWN: issue=#1 repo=o/r runner=r\n' ;;
esac
exit "$rc"
EOF
	chmod +x "$helper"
	(
		export HEADLESS_RUNTIME_OWNERSHIP_HELPER="$helper" FENCE_SEQ="$seq_file" FENCE_CALLS="$calls_file"
		export WORKER_ISSUE_NUMBER="41376" WORKER_REPO_SLUG="owner/repo" WORKER_GITHUB_LOGIN="expected-runner"
		export AIDEVOPS_OWNERSHIP_FENCE_RETRY_DELAY=0 LOGFILE="${TEST_ROOT}/fence-pulse-${case_name}.log"
		unset DISPATCH_REPO_SLUG AIDEVOPS_PR_REPAIR_NUMBER AIDEVOPS_PR_REPAIR_LINKED_ISSUE AIDEVOPS_PR_REPAIR_OWNERSHIP_MODE 2>/dev/null || true
		local fence_status=0
		_HRW_OWNERSHIP_FENCE_OUTCOME=""
		_hrw_verify_dispatch_ownership >/dev/null 2>&1 || fence_status=$?
		printf 'status=%s calls=%s outcome=%s reason=%s\n' "$fence_status" \
			"$(wc -l <"$calls_file" | tr -d ' ')" "${_HRW_OWNERSHIP_FENCE_OUTCOME:-none}" \
			"$(_hrw_ownership_failure_reason)"
	)
	return 0
}

test_worker_runtime_ownership_fence_retries_unknown_then_proceeds() {
	local result=""
	result=$(_run_scripted_ownership_fence unknown-then-valid "2 0")
	if [[ "$result" == "status=0 calls=2 outcome=none reason=worker_ownership_lost" ]]; then
		print_result "ownership fence proceeds after one unknown read then valid" 0
		return 0
	fi
	print_result "ownership fence proceeds after one unknown read then valid" 1 "result=$result"
	return 0
}

test_worker_runtime_ownership_fence_classifies_persistent_unknown() {
	local result="" log_file="${TEST_ROOT}/fence-pulse-unknown-persistent.log" log_text=""
	result=$(_run_scripted_ownership_fence unknown-persistent "2")
	log_text=$(<"$log_file")
	if [[ "$result" == "status=1 calls=3 outcome=unknown reason=worker_ownership_unknown" &&
		"$log_text" == *"[ownership-fence] issue=#41376 read=3 rc=2: WORKER_OWNERSHIP_UNKNOWN"* ]]; then
		print_result "ownership fence classifies persistent unknown reads distinctly and retains the fence line" 0
		return 0
	fi
	print_result "ownership fence classifies persistent unknown reads distinctly and retains the fence line" 1 \
		"result=$result log=${log_text:-<empty>}"
	return 0
}

test_worker_runtime_ownership_fence_rereads_loss_once() {
	local result="" recovered="" log_file="${TEST_ROOT}/fence-pulse-lost-persistent.log" log_text=""
	recovered=$(_run_scripted_ownership_fence lost-then-valid "1 0")
	result=$(_run_scripted_ownership_fence lost-persistent "1")
	log_text=$(<"$log_file")
	if [[ "$recovered" == "status=0 calls=2 outcome=none reason=worker_ownership_lost" &&
		"$result" == "status=1 calls=2 outcome=lost reason=worker_ownership_lost" &&
		"$log_text" == *"read=2 rc=1: WORKER_OWNERSHIP_LOST"*"assignees"* ]]; then
		print_result "ownership fence re-reads a loss once and retains the summary JSON" 0
		return 0
	fi
	print_result "ownership fence re-reads a loss once and retains the summary JSON" 1 \
		"recovered=$recovered result=$result log=${log_text:-<empty>}"
	return 0
}

test_worker_runtime_ownership_fence_unparseable_state_is_unknown() {
	local result=""
	result=$(_run_scripted_ownership_fence unparseable "3")
	if [[ "$result" == "status=1 calls=3 outcome=unknown reason=worker_ownership_unknown" ]]; then
		print_result "ownership fence treats an unparseable ownership read as unknown, not lost" 0
		return 0
	fi
	print_result "ownership fence treats an unparseable ownership read as unknown, not lost" 1 "result=$result"
	return 0
}

test_worker_runtime_ownership_unknown_reason_is_classified_at_rc85() {
	local output=""
	output=$(
		local attempt_exit=85 session_key="issue-41376" work_dir="$TEST_ROOT"
		local _run_failure_reason="" _run_result_label="" _cmd_run_disposition="" _cmd_run_return_status=""
		_hrw_record_terminal_outcome() { printf 'terminal=%s\n' "$3"; return 0; }
		_cmd_run_finish() { printf 'finish=%s\n' "$2"; return 0; }
		_WORKER_PRELAUNCH_FAILURE_REASON="$_HRW_REASON_OWNERSHIP_UNKNOWN"
		_handle_cmd_run_terminal_attempt
		printf 'unknown_reason=%s label=%s\n' "$_run_failure_reason" "$_run_result_label"
		_WORKER_PRELAUNCH_FAILURE_REASON="$_HRW_REASON_OWNERSHIP_LOST"
		_handle_cmd_run_terminal_attempt
		printf 'lost_reason=%s label=%s\n' "$_run_failure_reason" "$_run_result_label"
	)
	if [[ "$output" == *"terminal=worker_ownership_unknown"* &&
		"$output" == *"unknown_reason=worker_ownership_unknown label=worker_ownership_unknown"* &&
		"$output" == *"lost_reason=worker_ownership_lost label=worker_ownership_lost"* ]]; then
		print_result "rc 85 classification carries worker_ownership_unknown distinctly from loss" 0
		return 0
	fi
	print_result "rc 85 classification carries worker_ownership_unknown distinctly from loss" 1 "output=$output"
	return 0
}

test_direct_pr_runtime_target_fence_uses_exact_head_without_runner() {
	local ownership_helper="${TEST_ROOT}/direct-pr-target-helper.sh"
	local calls_file="${TEST_ROOT}/direct-pr-target-calls"
	local expected_sha="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	cat >"$ownership_helper" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >"${DIRECT_PR_TARGET_CALLS:?}"
printf 'PR_REPAIR_TARGET_VALID: exact open head\n'
exit 0
EOF
	chmod +x "$ownership_helper"
	export HEADLESS_RUNTIME_OWNERSHIP_HELPER="$ownership_helper"
	export DIRECT_PR_TARGET_CALLS="$calls_file"
	export WORKER_ISSUE_NUMBER="77"
	export WORKER_REPO_SLUG="owner/repo"
	export AIDEVOPS_PR_REPAIR_NUMBER="77"
	export AIDEVOPS_PR_REPAIR_HEAD_SHA="$expected_sha"
	export AIDEVOPS_PR_REPAIR_HEAD_REF="feature/review"
	unset DISPATCH_REPO_SLUG WORKER_GITHUB_LOGIN AIDEVOPS_WORKER_GITHUB_LOGIN 2>/dev/null || true

	local output=""
	local status=0
	output=$(_hrw_verify_dispatch_ownership 2>&1) || status=$?
	local calls=""
	calls=$(<"$calls_file")
	unset HEADLESS_RUNTIME_OWNERSHIP_HELPER DIRECT_PR_TARGET_CALLS \
		WORKER_ISSUE_NUMBER WORKER_REPO_SLUG AIDEVOPS_PR_REPAIR_NUMBER \
		AIDEVOPS_PR_REPAIR_HEAD_SHA AIDEVOPS_PR_REPAIR_HEAD_REF 2>/dev/null || true

	if [[ "$status" -eq 0 && "$calls" == "verify-pr-repair-target 77 owner/repo ${expected_sha} feature/review" && \
		"$output" == *"PR_REPAIR_TARGET_VALID"* ]]; then
		print_result "direct PR runtime fence uses exact head without issue runner" 0
		return 0
	fi
	print_result "direct PR runtime fence uses exact head without issue runner" 1 \
		"status=$status calls=${calls:-<empty>} output=${output:-<empty>}"
	return 0
}

test_direct_pr_runtime_target_fence_fails_closed() {
	local ownership_helper="${TEST_ROOT}/drifted-pr-target-helper.sh"
	local calls_file="${TEST_ROOT}/drifted-pr-target-calls"
	cat >"$ownership_helper" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >"${DRIFTED_PR_TARGET_CALLS:?}"
printf 'PR_REPAIR_TARGET_LOST: head drift\n'
exit 1
EOF
	chmod +x "$ownership_helper"
	export HEADLESS_RUNTIME_OWNERSHIP_HELPER="$ownership_helper"
	export DRIFTED_PR_TARGET_CALLS="$calls_file"
	export WORKER_ISSUE_NUMBER="77"
	export WORKER_REPO_SLUG="owner/repo"
	export AIDEVOPS_PR_REPAIR_NUMBER="77"
	export AIDEVOPS_PR_REPAIR_HEAD_SHA="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	export AIDEVOPS_PR_REPAIR_HEAD_REF="feature/review"
	unset DISPATCH_REPO_SLUG WORKER_GITHUB_LOGIN AIDEVOPS_WORKER_GITHUB_LOGIN 2>/dev/null || true

	local output=""
	local status=0
	output=$(_hrw_verify_dispatch_ownership 2>&1) || status=$?
	unset HEADLESS_RUNTIME_OWNERSHIP_HELPER DRIFTED_PR_TARGET_CALLS \
		WORKER_ISSUE_NUMBER WORKER_REPO_SLUG AIDEVOPS_PR_REPAIR_NUMBER \
		AIDEVOPS_PR_REPAIR_HEAD_SHA AIDEVOPS_PR_REPAIR_HEAD_REF 2>/dev/null || true

	if [[ "$status" -eq 1 && "$output" == *"direct PR repair target unavailable"* && \
		"$output" == *"PR_REPAIR_TARGET_LOST"* ]]; then
		print_result "direct PR runtime fence fails closed on target drift" 0
		return 0
	fi
	print_result "direct PR runtime fence fails closed on target drift" 1 \
		"status=$status output=${output:-<empty>}"
	return 0
}

test_triage_prepare_drops_worker_authority_and_skips_ownership_fence() {
	local worktree_dir="${TEST_ROOT}/triage-prepare"
	mkdir -p "$worktree_dir"
	init_git_worktree "$worktree_dir"

	local output=""
	output=$(
		export WORKER_ISSUE_NUMBER="22438"
		export WORKER_REPO_SLUG="owner/repo"
		export WORKER_WORKTREE_PATH="$worktree_dir"
		export WORKER_GITHUB_LOGIN="expected-runner"
		export AIDEVOPS_WORKER_GITHUB_LOGIN="fallback-runner"
		export AIDEVOPS_DISPATCH_LEASE_TOKEN="stale-lease"
		export AIDEVOPS_WORKER_ID="stale-worker-id"
		export AIDEVOPS_WORKTREE_OWNER_PID="999"
		export _WORKER_WORKTREE_PATH="stale-internal-path"
		export WORKER_TARGET_BRANCH="stale-worker-branch"
		_headless_private_workload_enabled() { return 1; }
		_hrw_permission_pending_path() { return 1; }
		_acquire_session_lock() { return 0; }
		_hrw_verify_dispatch_ownership() { printf 'ownership-called\n'; return 1; }
		_hrw_claim_worker_worktree() { printf 'claim-called\n'; return 1; }
		_register_dispatch_ledger() {
			printf 'ledger-called\n'
			return 0
		}

		local prepare_status=0
		_cmd_run_prepare "triage-review-22438" "$worktree_dir" "triage" || prepare_status=$?
		trap - EXIT
		printf 'status=%s vars=%s|%s|%s|%s|%s|%s|%s dispatch=%s\n' "$prepare_status" \
			"${WORKER_ISSUE_NUMBER:-}" "${WORKER_REPO_SLUG:-}" \
			"${WORKER_WORKTREE_PATH:-}" "${WORKER_GITHUB_LOGIN:-}" \
			"${AIDEVOPS_WORKER_GITHUB_LOGIN:-}" "${_WORKER_WORKTREE_PATH:-}" \
			"${WORKER_TARGET_BRANCH:-}" "${DISPATCH_REPO_SLUG:-}"
	)

	if [[ "$output" == *"status=0 vars=|||||| dispatch="* && \
		"$output" != *"ledger-called"* && \
		"$output" != *"ownership-called"* && "$output" != *"claim-called"* ]]; then
		print_result "triage preparation drops worker authority and worker ledger writes" 0
		return 0
	fi
	print_result "triage preparation drops worker authority and worker ledger writes" 1 \
		"output=${output:-<empty>}"
	return 0
}

test_triage_prepare_arms_non_worker_exit_cleanup() {
	local worktree_dir="${TEST_ROOT}/triage-exit-trap"
	mkdir -p "$worktree_dir"
	init_git_worktree "$worktree_dir"

	local output=""
	local status=0
	output=$(
		_headless_private_workload_enabled() { return 1; }
		_hrw_permission_pending_path() { return 1; }
		_acquire_session_lock() { return 0; }
		_register_dispatch_ledger() { return 0; }
		_hrw_non_worker_exit_trap() {
			local session_key="$1"
			printf 'non-worker-exit=%s\n' "$session_key"
			trap - EXIT
			return 0
		}
		_exit_trap_handler() {
			printf 'worker-exit-called\n'
			trap - EXIT
			return 0
		}
		_cmd_run_prepare "triage-review-22438" "$worktree_dir" "triage"
		exit 9
	) || status=$?

	if [[ "$status" -eq 9 && "$output" == *"non-worker-exit=triage-review-22438"* && \
		"$output" != *"worker-exit-called"* ]]; then
		print_result "triage preparation arms non-worker abnormal-exit cleanup" 0
		return 0
	fi
	print_result "triage preparation arms non-worker abnormal-exit cleanup" 1 \
		"status=$status output=${output:-<empty>}"
	return 0
}

test_pr_checkpoint_runtime_fence_uses_exact_envelope() {
	local ownership_helper="${TEST_ROOT}/linked-issue-ownership-helper.sh"
	local calls_file="${TEST_ROOT}/linked-issue-ownership-calls"
	cat >"$ownership_helper" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${LINKED_ISSUE_OWNERSHIP_CALLS:?}"
case "${1:-}" in
verify-pr-checkpoint-target) printf 'PR_CHECKPOINT_TARGET_VALID: exact draft envelope\n'; exit 0 ;;
esac
exit 1
EOF
	chmod +x "$ownership_helper"
	export HEADLESS_RUNTIME_OWNERSHIP_HELPER="$ownership_helper"
	export LINKED_ISSUE_OWNERSHIP_CALLS="$calls_file"
	export WORKER_ISSUE_NUMBER="42"
	export WORKER_REPO_SLUG="owner/repo"
	export WORKER_GITHUB_LOGIN="expected-runner"
	export AIDEVOPS_PR_REPAIR_NUMBER="77"
	export AIDEVOPS_PR_REPAIR_LINKED_ISSUE="42"
	export AIDEVOPS_PR_REPAIR_ISSUE_ASSIGNEE="expected-runner"
	export AIDEVOPS_PR_REPAIR_HEAD_SHA="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	export AIDEVOPS_PR_REPAIR_HEAD_REF="feature/review"
	unset DISPATCH_REPO_SLUG 2>/dev/null || true

	local output=""
	local status=0
	if _hrw_verify_dispatch_ownership >/dev/null 2>&1; then
		print_result "checkpoint runtime rejects missing admission claim context" 1
	else
		print_result "checkpoint runtime rejects missing admission claim context" 0
	fi
	export AIDEVOPS_PR_CHECKPOINT_ADMISSION_MODE=automatic
	export AIDEVOPS_DISPATCH_LEASE_TOKEN=checkpoint-fixture-lease AIDEVOPS_PR_CHECKPOINT_SESSION=checkpoint-fixture
	output=$(_hrw_verify_dispatch_ownership 2>&1) || status=$?
	local calls=""
	calls=$(<"$calls_file")
	unset HEADLESS_RUNTIME_OWNERSHIP_HELPER LINKED_ISSUE_OWNERSHIP_CALLS \
		WORKER_ISSUE_NUMBER WORKER_REPO_SLUG WORKER_GITHUB_LOGIN \
		AIDEVOPS_PR_REPAIR_NUMBER AIDEVOPS_PR_REPAIR_LINKED_ISSUE AIDEVOPS_PR_REPAIR_ISSUE_ASSIGNEE AIDEVOPS_PR_REPAIR_HEAD_SHA \
		AIDEVOPS_PR_REPAIR_HEAD_REF AIDEVOPS_PR_CHECKPOINT_ADMISSION_MODE \
		AIDEVOPS_DISPATCH_LEASE_TOKEN AIDEVOPS_PR_CHECKPOINT_SESSION 2>/dev/null || true

	if [[ "$status" -eq 0 ]] &&
		grep -Fxq 'verify-pr-checkpoint-target 77 owner/repo aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa feature/review 42 expected-runner' "$calls_file" &&
		[[ "$output" == *"PR_CHECKPOINT_TARGET_VALID"* ]]; then
		print_result "linked-issue PR repair fences exact PR and assignee metadata" 0
		return 0
	fi
	print_result "linked-issue PR repair fences exact PR and assignee metadata" 1 \
		"status=$status calls=${calls:-<empty>} output=${output:-<empty>}"
	return 0
}

test_linked_issue_pr_repair_allows_trusted_peer_runner() {
	local ownership_helper="${TEST_ROOT}/linked-issue-ownership-helper.sh"
	local calls_file="${TEST_ROOT}/linked-issue-ownership-calls"
	cat >"$ownership_helper" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${LINKED_ISSUE_OWNERSHIP_CALLS:?}"
case "${1:-}" in
verify-pr-repair-target) printf 'PR_REPAIR_TARGET_VALID: exact open head\n'; exit 0 ;;
esac
exit 1
EOF
	chmod +x "$ownership_helper"
	export HEADLESS_RUNTIME_OWNERSHIP_HELPER="$ownership_helper"
	export LINKED_ISSUE_OWNERSHIP_CALLS="$calls_file"
	export WORKER_ISSUE_NUMBER="42"
	export WORKER_REPO_SLUG="owner/repo"
	export WORKER_GITHUB_LOGIN="expected-runner"
	export AIDEVOPS_PR_REPAIR_NUMBER="77"
	export AIDEVOPS_PR_REPAIR_HEAD_SHA="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	export AIDEVOPS_PR_REPAIR_HEAD_REF="feature/review"
	export AIDEVOPS_PR_REPAIR_OWNERSHIP_MODE="linked-issue"
	unset DISPATCH_REPO_SLUG AIDEVOPS_PR_REPAIR_LINKED_ISSUE 2>/dev/null || true

	local output=""
	local status=0
	output=$(_hrw_verify_dispatch_ownership 2>&1) || status=$?
	unset HEADLESS_RUNTIME_OWNERSHIP_HELPER LINKED_ISSUE_OWNERSHIP_CALLS \
		WORKER_ISSUE_NUMBER WORKER_REPO_SLUG WORKER_GITHUB_LOGIN \
		AIDEVOPS_PR_REPAIR_NUMBER AIDEVOPS_PR_REPAIR_HEAD_SHA AIDEVOPS_PR_REPAIR_HEAD_REF \
		AIDEVOPS_PR_REPAIR_OWNERSHIP_MODE 2>/dev/null || true

	if [[ "$status" -eq 0 ]] &&
		grep -Fxq 'verify-pr-repair-target 77 owner/repo aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa feature/review 42' "$calls_file" &&
		! grep -q 'verify-worker-ownership' "$calls_file" &&
		[[ "$output" == *"PR_REPAIR_TARGET_VALID"* ]]; then
		print_result "linked-issue PR repair allows trusted peer runner after exact target fence" 0
		return 0
	fi
	print_result "linked-issue PR repair allows trusted peer runner after exact target fence" 1 \
		"status=$status output=${output:-<empty>}"
	return 0
}

test_mismatched_pr_repair_contract_fails_closed() {
	local ownership_helper="${TEST_ROOT}/mismatched-pr-ownership-helper.sh"
	local calls_file="${TEST_ROOT}/mismatched-pr-ownership-calls"
	cat >"$ownership_helper" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${MISMATCHED_PR_OWNERSHIP_CALLS:?}"
exit 0
EOF
	chmod +x "$ownership_helper"
	export HEADLESS_RUNTIME_OWNERSHIP_HELPER="$ownership_helper"
	export MISMATCHED_PR_OWNERSHIP_CALLS="$calls_file"
	export WORKER_ISSUE_NUMBER="42"
	export WORKER_REPO_SLUG="owner/repo"
	export WORKER_GITHUB_LOGIN="expected-runner"
	export AIDEVOPS_PR_REPAIR_NUMBER="77"
	export AIDEVOPS_PR_REPAIR_HEAD_SHA="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	export AIDEVOPS_PR_REPAIR_HEAD_REF="feature/review"
	unset DISPATCH_REPO_SLUG AIDEVOPS_PR_REPAIR_LINKED_ISSUE \
		AIDEVOPS_PR_REPAIR_OWNERSHIP_MODE 2>/dev/null || true

	local output=""
	local status=0
	output=$(_hrw_verify_dispatch_ownership 2>&1) || status=$?
	unset HEADLESS_RUNTIME_OWNERSHIP_HELPER MISMATCHED_PR_OWNERSHIP_CALLS \
		WORKER_ISSUE_NUMBER WORKER_REPO_SLUG WORKER_GITHUB_LOGIN \
		AIDEVOPS_PR_REPAIR_NUMBER AIDEVOPS_PR_REPAIR_HEAD_SHA \
		AIDEVOPS_PR_REPAIR_HEAD_REF 2>/dev/null || true

	if [[ "$status" -eq 1 && ! -e "$calls_file" &&
		"$output" == *"unclassified PR repair ownership contract"* ]]; then
		print_result "mismatched PR repair contract cannot fall through to issue ownership" 0
		return 0
	fi
	print_result "mismatched PR repair contract cannot fall through to issue ownership" 1 \
		"status=$status output=${output:-<empty>}"
	return 0
}

write_permission_pending_marker() {
	local worktree_dir="$1"
	local marker_json="$2"
	local git_dir=""
	git_dir=$(git -C "$worktree_dir" rev-parse --absolute-git-dir) || return 1
	printf '%s\n' "$marker_json" >"${git_dir}/aidevops-permission-pending"
	return 0
}

test_worker_role_context_inherits_matching_pending_permission() {
	local worktree_dir="${TEST_ROOT}/matching-permission-marker"
	mkdir -p "$worktree_dir"
	init_git_worktree "$worktree_dir"
	write_permission_pending_marker "$worktree_dir" \
		'{"request_id":"perm-matching","issue":22438,"session":"issue-22438"}'

	local output=""
	output=$(
		export WORKER_ISSUE_NUMBER="22438"
		export WORKER_SESSION_KEY="issue-22438"
		export AIDEVOPS_PERMISSION_GRANT_FILE="/stale/grant.json"
		export AIDEVOPS_PERMISSION_REQUEST_ID="perm-stale"
		_hrw_prepare_role_context "worker" "$worktree_dir"
		printf 'request=%s grant=%s\n' \
			"${AIDEVOPS_PERMISSION_REQUEST_ID:-}" "${AIDEVOPS_PERMISSION_GRANT_FILE:-}"
	)

	if [[ "$output" == "request=perm-matching grant=" ]]; then
		print_result "worker role inherits only its matching pending permission request" 0
		return 0
	fi
	print_result "worker role inherits only its matching pending permission request" 1 \
		"output=${output:-<empty>}"
	return 0
}

test_worker_prepare_clears_cross_issue_pending_permission() {
	local worktree_dir="${TEST_ROOT}/cross-issue-permission-marker"
	mkdir -p "$worktree_dir"
	init_git_worktree "$worktree_dir"
	write_permission_pending_marker "$worktree_dir" \
		'{"request_id":"perm-old-issue","issue":3203,"session":"issue-3203"}'

	local output=""
	output=$(
		export WORKER_ISSUE_NUMBER="3277"
		export WORKER_SESSION_KEY="pr-review-thread-response-owner-repo-3277"
		export WORKER_WORKTREE_PATH="$worktree_dir"
		export DISPATCH_REPO_SLUG="owner/repo"
		export AIDEVOPS_PERMISSION_GRANT_FILE="/stale/grant.json"
		export AIDEVOPS_PERMISSION_REQUEST_ID="perm-stale"
		_headless_private_workload_enabled() { return 1; }
		_acquire_session_lock() { return 0; }
		aidevops_sensitive_temp_root() { return 0; }
		_hrw_verify_dispatch_ownership() { return 0; }
		_hrw_claim_worker_worktree() { return 0; }
		_register_dispatch_ledger() { return 0; }
		_cmd_run_prepare "$WORKER_SESSION_KEY" "$worktree_dir" "worker"
		trap - EXIT
		local marker_state="missing"
		local git_dir=""
		git_dir=$(git -C "$worktree_dir" rev-parse --absolute-git-dir)
		[[ -f "${git_dir}/aidevops-permission-pending" ]] && marker_state="retained"
		printf 'request=%s grant=%s marker=%s\n' \
			"${AIDEVOPS_PERMISSION_REQUEST_ID:-}" "${AIDEVOPS_PERMISSION_GRANT_FILE:-}" "$marker_state"
	)

	if [[ "$output" == "request= grant= marker=retained" ]]; then
		print_result "worker preparation rejects a pending permission owned by another issue" 0
		return 0
	fi
	print_result "worker preparation rejects a pending permission owned by another issue" 1 \
		"output=${output:-<empty>}"
	return 0
}

test_worker_role_context_clears_cross_session_pending_permission() {
	local worktree_dir="${TEST_ROOT}/cross-session-permission-marker"
	mkdir -p "$worktree_dir"
	init_git_worktree "$worktree_dir"
	write_permission_pending_marker "$worktree_dir" \
		'{"request_id":"perm-old-session","issue":22438,"session":"issue-22438-attempt-1"}'

	local output=""
	output=$(
		export WORKER_ISSUE_NUMBER="22438"
		export WORKER_SESSION_KEY="issue-22438-attempt-2"
		export AIDEVOPS_PERMISSION_GRANT_FILE="/stale/grant.json"
		export AIDEVOPS_PERMISSION_REQUEST_ID="perm-stale"
		_hrw_prepare_role_context "worker" "$worktree_dir"
		printf 'request=%s grant=%s\n' \
			"${AIDEVOPS_PERMISSION_REQUEST_ID:-}" "${AIDEVOPS_PERMISSION_GRANT_FILE:-}"
	)

	if [[ "$output" == "request= grant=" ]]; then
		print_result "worker role rejects a pending permission owned by another session" 0
		return 0
	fi
	print_result "worker role rejects a pending permission owned by another session" 1 \
		"output=${output:-<empty>}"
	return 0
}

test_worker_role_context_rejects_legacy_pending_permission() {
	local worktree_dir="${TEST_ROOT}/legacy-permission-marker"
	mkdir -p "$worktree_dir"
	init_git_worktree "$worktree_dir"
	write_permission_pending_marker "$worktree_dir" \
		'{"request_id":"perm-legacy","issue":22438}'

	local output=""
	output=$(
		export WORKER_ISSUE_NUMBER="22438"
		export WORKER_SESSION_KEY="issue-22438"
		export AIDEVOPS_PERMISSION_GRANT_FILE="/stale/grant.json"
		export AIDEVOPS_PERMISSION_REQUEST_ID="perm-stale"
		_hrw_prepare_role_context "worker" "$worktree_dir"
		printf 'request=%s grant=%s\n' \
			"${AIDEVOPS_PERMISSION_REQUEST_ID:-}" "${AIDEVOPS_PERMISSION_GRANT_FILE:-}"
	)

	if [[ "$output" == "request= grant=" ]]; then
		print_result "worker role fails closed for a legacy unowned pending permission" 0
		return 0
	fi
	print_result "worker role fails closed for a legacy unowned pending permission" 1 \
		"output=${output:-<empty>}"
	return 0
}

test_triage_finish_skips_worker_claim_and_worktree_release() {
	local output=""
	output=$(
		local _CMD_RUN_ROLE="triage"
		_headless_private_workload_enabled() { return 1; }
		_update_dispatch_ledger() { printf 'ledger-called\n'; return 0; }
		_release_session_lock() { printf 'session-lock-released\n'; return 0; }
		_cleanup_headless_runtime_temp_paths() { printf 'temp-cleaned\n'; return 0; }
		aidevops_runtime_bundle_lease_release() { printf 'bundle-released\n'; return 0; }
		_hrw_release_worker_worktree() { printf 'worker-worktree-release-called\n'; return 0; }
		_hrw_release_dispatch_claim() { printf 'worker-claim-release-called\n'; return 0; }
		_worker_produced_output() { printf 'worker-output-classifier-called\n'; return 0; }
		_cmd_run_finish "triage-review-22438" "complete" "${TEST_ROOT}/triage-finish"
	)

	if [[ "$output" == *"session-lock-released"* && "$output" == *"temp-cleaned"* && \
		"$output" == *"bundle-released"* && "$output" != *"worker-"* && \
		"$output" != *"ledger-called"* ]]; then
		print_result "triage finish skips implementation-worker ledger, claim, and worktree writes" 0
		return 0
	fi
	print_result "triage finish skips implementation-worker ledger, claim, and worktree writes" 1 \
		"output=${output:-<empty>}"
	return 0
}

test_triage_finish_propagates_temp_cleanup_failure() {
	local output=""
	local status=0
	output=$(
		local _CMD_RUN_ROLE="triage"
		_headless_private_workload_enabled() { return 1; }
		_release_session_lock() { printf 'session-lock-released\n'; return 0; }
		_cleanup_headless_runtime_temp_paths() { printf 'temp-cleanup-failed\n'; return 1; }
		aidevops_runtime_bundle_lease_release() { printf 'bundle-released\n'; return 0; }
		_cmd_run_finish "triage-review-28705" "complete" "${TEST_ROOT}/triage-finish"
	) || status=$?

	if [[ "$status" -eq 1 && "$output" == *"temp-cleanup-failed"* && \
		"$output" == *"bundle-released"* ]]; then
		print_result "triage finish propagates temp cleanup failure" 0
		return 0
	fi
	print_result "triage finish propagates temp cleanup failure" 1 \
		"status=$status output=${output:-<empty>}"
	return 0
}

test_triage_exit_trap_terminalizes_temp_cleanup_failure() {
	local output=""
	local status=0
	output=$(
		(
			_release_session_lock() { return 0; }
			_cleanup_headless_runtime_temp_paths() { return 1; }
			aidevops_runtime_bundle_lease_release() { return 0; }
			print_warning() {
				local message="$1"
				printf '%s\n' "$message"
				return 0
			}
			trap "_hrw_non_worker_exit_trap 'triage-review-28705'" EXIT
			exit 0
		)
	) || status=$?

	if [[ "$status" -eq 86 && \
		"$output" == *"non_worker_runtime_temp_cleanup_failed"* ]]; then
		print_result "triage exit trap terminalizes temp cleanup failure" 0
		return 0
	fi
	print_result "triage exit trap terminalizes temp cleanup failure" 1 \
		"status=$status output=${output:-<empty>}"
	return 0
}

test_worker_prepare_retains_ownership_fence() {
	local worktree_dir="${TEST_ROOT}/worker-prepare-fence"
	mkdir -p "$worktree_dir"
	init_git_worktree "$worktree_dir"

	local output=""
	output=$(
		export WORKER_ISSUE_NUMBER="22438"
		export WORKER_REPO_SLUG="owner/repo"
		export WORKER_WORKTREE_PATH="$worktree_dir"
		export WORKER_GITHUB_LOGIN="expected-runner"
		_headless_private_workload_enabled() { return 1; }
		_hrw_permission_pending_path() { return 1; }
		_acquire_session_lock() { return 0; }
		_hrw_verify_dispatch_ownership() { printf 'ownership-called\n'; return 1; }
		_register_dispatch_ledger() { return 0; }

		local prepare_status=0
		_cmd_run_prepare "issue-22438" "$worktree_dir" "worker" || prepare_status=$?
		trap - EXIT
		printf 'status=%s reason=%s issue=%s\n' "$prepare_status" \
			"${_WORKER_PRELAUNCH_FAILURE_REASON:-}" "${WORKER_ISSUE_NUMBER:-}"
	)

	if [[ "$output" == *"ownership-called"* && \
		"$output" == *"status=1 reason=${_HRW_REASON_OWNERSHIP_LOST} issue=22438"* ]]; then
		print_result "worker preparation retains ownership fence" 0
		return 0
	fi
	print_result "worker preparation retains ownership fence" 1 \
		"output=${output:-<empty>}"
	return 0
}

test_worker_ownership_loss_terminalizes_without_recovery() {
	local output=""
	output=$(
		_headless_private_workload_enabled() { return 1; }
		_hrw_release_dispatch_claim() { printf 'release=%s\n' "$2"; return 0; }
		_hrw_finish_failed_run() { printf 'unexpected-recovery\n'; return 0; }
		_hrw_record_terminal_outcome() { printf 'outcome=%s:%s\n' "$2" "$3"; return 0; }
		_emit_worker_runtime_event() { return 0; }
		_hrw_record_reconciled_outcome() { return 0; }
		_hrw_finish_cleanup() { printf 'cleanup=%s\n' "$2"; return 0; }
		_run_failure_reason="$_HRW_REASON_OWNERSHIP_LOST"
		_run_result_label="$_HRW_REASON_OWNERSHIP_LOST"
		_cmd_run_finish "issue-22438" "$_HRW_STATUS_FAIL" "${TEST_ROOT}/ownership-worktree"
	)

	if [[ "$output" == *"release=${_HRW_REASON_OWNERSHIP_LOST}"* && \
		"$output" == *"outcome=${_HRW_TELEMETRY_FAILED}:${_HRW_REASON_OWNERSHIP_LOST}"* && \
		"$output" == *"cleanup=${_HRW_STATUS_FAIL}"* && "$output" != *"unexpected-recovery"* ]]; then
		print_result "ownership loss terminalizes lease without worker recovery" 0
		return 0
	fi
	print_result "ownership loss terminalizes lease without worker recovery" 1 "output=${output:-<empty>}"
	return 0
}

