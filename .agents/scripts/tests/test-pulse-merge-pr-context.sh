#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
# Rebase, routing and native auto-merge helpers moved out of
# pulse-merge-process.sh (GH#27171).
UPDATE_BRANCH_SCRIPT="${SCRIPT_DIR}/../pulse-merge-process-update-branch.sh"
ROUTING_SCRIPT="${SCRIPT_DIR}/../pulse-merge-process-routing.sh"
AUTO_MERGE_SCRIPT="${SCRIPT_DIR}/../pulse-merge-process-auto-merge.sh"

TESTS_RUN=0
TESTS_FAILED=0
TEST_ROOT=""

pass() {
	local name="$1"
	TESTS_RUN=$((TESTS_RUN + 1))
	printf 'PASS %s\n' "$name"
	return 0
}

fail() {
	local name="$1"
	local detail="${2:-}"
	TESTS_RUN=$((TESTS_RUN + 1))
	TESTS_FAILED=$((TESTS_FAILED + 1))
	printf 'FAIL %s\n' "$name"
	[[ -n "$detail" ]] && printf '     %s\n' "$detail"
	return 0
}

setup_test_env() {
	TEST_ROOT=$(mktemp -d)
	export PULSE_T2449_BLOCK_STATE_DIR="${TEST_ROOT}/t2449-blocks"
	export LOGFILE="${TEST_ROOT}/pulse.log"
	export GH_CALL_LOG="${TEST_ROOT}/gh-calls.log"
	: >"$LOGFILE"
	: >"$GH_CALL_LOG"
	return 0
}

teardown_test_env() {
	if [[ -n "$TEST_ROOT" && -d "$TEST_ROOT" ]]; then
		rm -rf "$TEST_ROOT"
	fi
	return 0
}

define_functions_under_test() {
	local fn_src=""
	fn_src=$(awk '
		/^_attempt_pr_ci_rebase_retry\(\) \{/,/^}$/ { print }
		/^_dispatch_pr_repair_by_kind\(\) \{/,/^}$/ { print }
		/^_route_issue_origin_is_trusted\(\) \{/,/^}$/ { print }
		/^_route_pr_issue_supplies_worker_origin\(\) \{/,/^}$/ { print }
		/^_route_pr_log_unroutable\(\) \{/,/^}$/ { print }
		/^_route_pr_has_linked_issue\(\) \{/,/^}$/ { print }
		/^_recover_interactive_pr_work_issue\(\) \{/,/^}$/ { print }
		/^_route_pr_resolve_work_issue\(\) \{/,/^}$/ { print }
		/^_route_pr_issue_labels_for_dispatch\(\) \{/,/^}$/ { print }
		/^_route_pr_feedback_terminal_guard\(\) \{/,/^}$/ { print }
		/^_route_pr_preserve_deferred_retry\(\) \{/,/^}$/ { print }
		/^_route_pr_issue_labels_with_retry\(\) \{/,/^}$/ { print }
		/^_route_pr_guard_and_dispatch_with_retry\(\) \{/,/^}$/ { print }
		/^_route_pr_to_fix_worker\(\) \{/,/^}$/ { print }
	' "$UPDATE_BRANCH_SCRIPT" "$ROUTING_SCRIPT")
	if [[ -z "$fn_src" ]]; then
		printf 'ERROR: could not extract functions from %s\n' "$ROUTING_SCRIPT" >&2
		return 1
	fi
	_OW_LABEL_PAT=',origin:worker,'
	_PMP_ORIGIN_INTERACTIVE_PATTERN=',origin:interactive,'
	_PMP_ORIGIN_WORKER_PATTERN=',origin:worker,'
	_PMP_ORIGIN_TAKEOVER_PATTERN=',origin:worker-takeover,'
	eval "$fn_src"
	fn_src=$(awk '
		/^_interactive_pr_auto_merge_allowed\(\) \{/,/^}$/ { print }
		/^_interactive_draft_handover_refused\(\) \{/,/^}$/ { print }
	' "${SCRIPT_DIR}/../pulse-merge-author-checks.sh")
	eval "$fn_src"
	return 0
}

install_stubs() {
	ISSUE_LABELS="origin:worker,status:in-review"
	ISSUE_METADATA_FAIL=0
	PR_AUTHOR="maintainer"
	SET_ORIGIN_RC=0
	RECONCILED_PR_LABELS="origin:worker"
	ROUTE_GUARD_RC=0
	DISPATCH_RC=0
	COMPARE_FAIL=0
	COMPARE_BEHIND=1
	TERMINAL_CHECK_RC=0
	PENDING_CHECK_RC=1
	ADMIN_SAFETY_RC=0
	UPDATE_BRANCH_RC=0
	# The closed-issue guard has its own isolated runtime regression suite.
	_feedback_route_guard_closed_issue() { return 0; }
	# Conflict routing resolves the work issue separately from PR label context.
	_extract_pr_work_issue() { printf '456\n'; return 0; }
	gh() {
		local arg1="${1:-}"
		local arg2="${2:-}"
		local args="$*"
		printf 'gh %s\n' "$args" >>"$GH_CALL_LOG"
		if [[ "$arg1" == "api" && "$args" == *"/compare/"* ]]; then
			[[ "${COMPARE_FAIL:-0}" == "1" ]] && return 1
			printf '%s\n' "${COMPARE_BEHIND:-1}"
			return 0
		fi
		if [[ "$arg1" == "api" && "$args" == *"repos/owner/repo/issues/456"* ]]; then
			[[ "${ISSUE_METADATA_FAIL:-0}" == "1" ]] && return 1
			jq -cn --arg labels "${ISSUE_LABELS-origin:worker,status:in-review}" \
				'{labels: ($labels | split(",") | map(select(length > 0) | {name: .}))}'
			return 0
		fi
		if [[ "$arg1" == "pr" && "$arg2" == "update-branch" ]]; then
			return 1
		fi
		return 0
	}
	gh_pr_view() {
		local args="$*"
		printf 'gh_pr_view %s\n' "$args" >>"$GH_CALL_LOG"
		if [[ "$args" == *"baseRefName,headRefOid"* ]]; then
			printf 'main abc123\n'
			return 0
		fi
		if [[ "$args" == *"labels"* ]]; then
			printf '%s\n' "${RECONCILED_PR_LABELS:-origin:worker}"
			return 0
		fi
		if [[ "$args" == *"author"* ]]; then
			printf '%s\n' "${PR_AUTHOR:-maintainer}"
			return 0
		fi
		return 0
	}
	_dispatch_ci_fix_worker() { local pr_number="$1"; local repo_slug="$2"; local linked_issue="$3"; printf 'dispatch-ci %s %s %s\n' "$pr_number" "$repo_slug" "$linked_issue" >>"$GH_CALL_LOG"; return "$DISPATCH_RC"; }
	_dispatch_pr_fix_worker() { local pr_number="$1"; local repo_slug="$2"; local linked_issue="$3"; printf 'dispatch-review %s %s %s\n' "$pr_number" "$repo_slug" "$linked_issue" >>"$GH_CALL_LOG"; return "$DISPATCH_RC"; }
	_dispatch_conflict_fix_worker() { local pr_number="$1"; local repo_slug="$2"; local linked_issue="$3"; printf 'dispatch-conflict %s %s %s\n' "$pr_number" "$repo_slug" "$linked_issue" >>"$GH_CALL_LOG"; return "$DISPATCH_RC"; }
	_pulse_merge_queue_enqueue() { local repo_slug="$1"; local pr_number="$2"; printf 'retry-hint %s %s\n' "$repo_slug" "$pr_number" >>"$GH_CALL_LOG"; printf 'coalesced\n'; return 0; }
	_pulse_merge_queue_defer() { local repo_slug="$1"; local pr_number="$2"; printf 'retry-hint %s %s\n' "$repo_slug" "$pr_number" >>"$GH_CALL_LOG"; printf 'coalesced\n'; return 0; }
	_pulse_merge_queue_finish() { local result="$1"; printf 'retry-finish %s\n' "$result" >>"$GH_CALL_LOG"; return 0; }
	_check_required_checks_has_terminal_failure() { local repo_slug="$1"; local pr_number="$2"; local expected_head_sha="${3:-}"; printf 'terminal-check %s %s %s\n' "$repo_slug" "$pr_number" "$expected_head_sha" >>"$GH_CALL_LOG"; return "$TERMINAL_CHECK_RC"; }
	_check_required_checks_have_pending_or_in_progress() { local repo_slug="$1"; local pr_number="$2"; local expected_head_sha="${3:-}"; printf 'pending-check %s %s %s\n' "$repo_slug" "$pr_number" "$expected_head_sha" >>"$GH_CALL_LOG"; return "$PENDING_CHECK_RC"; }
	_pulse_merge_admin_safety_check() { local pr_number="$1"; local repo_slug="$2"; local expected_head_sha="${3:-}"; local mode="${4:-merge}"; printf 'admin-safety %s %s %s %s\n' "$pr_number" "$repo_slug" "$expected_head_sha" "$mode" >>"$GH_CALL_LOG"; return "$ADMIN_SAFETY_RC"; }
	_pmp_update_branch_rest() { local pr_number="$1"; local repo_slug="$2"; local head_oid="$3"; printf 'update-branch %s %s %s\n' "$pr_number" "$repo_slug" "$head_oid" >>"$GH_CALL_LOG"; return "$UPDATE_BRANCH_RC"; }
	_feedback_route_guard_existing_terminal_label() { local pr_number="$1"; local repo_slug="$2"; local linked_issue="$3"; local kind="$4"; printf 'route-guard %s %s %s %s\n' "$pr_number" "$repo_slug" "$linked_issue" "$kind" >>"$GH_CALL_LOG"; return "$ROUTE_GUARD_RC"; }
	set_origin_label() { local pr_number="$1"; local repo_slug="$2"; local origin_name="$3"; local mode="${4:-}"; printf 'set-origin %s %s %s %s\n' "$pr_number" "$repo_slug" "$origin_name" "$mode" >>"$GH_CALL_LOG"; return "$SET_ORIGIN_RC"; }
	_interactive_pr_is_stale() { return 1; }
	_is_collaborator_author() { local author="$1"; [[ "$author" == "maintainer" ]]; return $?; }
	return 0
}

test_ci_rebase_uses_provided_context() {
	: >"$GH_CALL_LOG"
	export COMPARE_BEHIND=0
	_attempt_pr_ci_rebase_retry "123" "owner/repo" "main" "deadbeef" || true

	if grep -q "gh_pr_view" "$GH_CALL_LOG"; then
		fail "CI rebase uses provided PR context" "Unexpected gh_pr_view call: $(cat "$GH_CALL_LOG")"
		return 0
	fi
	if ! grep -q "compare/main...deadbeef" "$GH_CALL_LOG"; then
		fail "CI rebase uses provided PR context" "Expected compare to use provided refs: $(cat "$GH_CALL_LOG")"
		return 0
	fi
	pass "CI rebase uses provided PR context"
	return 0
}

test_ci_rebase_fetches_when_context_missing() {
	: >"$GH_CALL_LOG"
	export COMPARE_BEHIND=0
	_attempt_pr_ci_rebase_retry "123" "owner/repo" || true

	if ! grep -q "gh_pr_view 123" "$GH_CALL_LOG"; then
		fail "CI rebase falls back to volatile refetch" "Expected fallback gh_pr_view: $(cat "$GH_CALL_LOG")"
		return 0
	fi
	pass "CI rebase falls back to volatile refetch"
	return 0
}

test_review_repair_rebase_requires_explicit_behind_evidence() {
	install_stubs
	: >"$GH_CALL_LOG"
	COMPARE_FAIL=1
	local rc=0
	_attempt_pr_ci_rebase_retry "123" "owner/repo" "main" "deadbeef" "review-repair" || rc=$?

	if [[ "$rc" -ne 1 ]] || grep -q '^update-branch ' "$GH_CALL_LOG"; then
		fail "review-repair rebase requires explicit behind evidence" "rc=${rc}; calls=$(tr '\n' ';' <"$GH_CALL_LOG")"
		return 0
	fi
	pass "review-repair rebase fails closed without explicit behind evidence"
	return 0
}

test_review_repair_rebase_waits_for_active_checks() {
	install_stubs
	: >"$GH_CALL_LOG"
	COMPARE_BEHIND=1
	PENDING_CHECK_RC=0
	local rc=0
	_attempt_pr_ci_rebase_retry "123" "owner/repo" "main" "deadbeef" "review-repair" || rc=$?

	if [[ "$rc" -ne 1 ]] || grep -q '^update-branch ' "$GH_CALL_LOG"; then
		fail "review-repair rebase waits for active checks" "rc=${rc}; calls=$(tr '\n' ';' <"$GH_CALL_LOG")"
		return 0
	fi
	pass "review-repair rebase does not restart active required checks"
	return 0
}

test_review_repair_rebase_revalidates_live_pr_authority() {
	install_stubs
	: >"$GH_CALL_LOG"
	COMPARE_BEHIND=1
	TERMINAL_CHECK_RC=0
	PENDING_CHECK_RC=1
	ADMIN_SAFETY_RC=1
	local rc=0
	_attempt_pr_ci_rebase_retry "123" "owner/repo" "main" "deadbeef" "review-repair" || rc=$?

	if [[ "$rc" -ne 1 ]] || grep -q '^update-branch ' "$GH_CALL_LOG" \
		|| ! grep -qF 'admin-safety 123 owner/repo deadbeef' "$GH_CALL_LOG"; then
		fail "review-repair rebase revalidates live PR authority" "rc=${rc}; calls=$(tr '\n' ';' <"$GH_CALL_LOG")"
		return 0
	fi
	pass "review-repair rebase preserves PR-level maintainer holds before update"
	return 0
}

test_review_repair_rebase_updates_when_strictly_eligible() {
	install_stubs
	: >"$GH_CALL_LOG"
	COMPARE_BEHIND=1
	TERMINAL_CHECK_RC=0
	PENDING_CHECK_RC=1
	UPDATE_BRANCH_RC=0
	local rc=0
	_attempt_pr_ci_rebase_retry "123" "owner/repo" "main" "deadbeef" "review-repair" || rc=$?

	if [[ "$rc" -ne 0 ]] || ! grep -q '^update-branch 123 owner/repo deadbeef$' "$GH_CALL_LOG" \
		|| ! grep -qF 'terminal-check owner/repo 123 deadbeef' "$GH_CALL_LOG" \
		|| ! grep -qF 'pending-check owner/repo 123 deadbeef' "$GH_CALL_LOG" \
		|| ! grep -q '^admin-safety 123 owner/repo deadbeef review-repair$' "$GH_CALL_LOG"; then
		fail "review-repair rebase updates when strictly eligible" "rc=${rc}; calls=$(tr '\n' ';' <"$GH_CALL_LOG")"
		return 0
	fi
	pass "review-repair rebase updates only after settled terminal failure and behind evidence"
	return 0
}

test_route_uses_provided_labels() {
	: >"$GH_CALL_LOG"
	_route_pr_to_fix_worker "123" "owner/repo" "456" "ci" "origin:worker" || true

	if grep -q "gh_pr_view" "$GH_CALL_LOG"; then
		fail "fix-worker route uses provided labels" "Unexpected label refetch: $(cat "$GH_CALL_LOG")"
		return 0
	fi
	if ! grep -q "dispatch-ci 123 owner/repo 456" "$GH_CALL_LOG"; then
		fail "fix-worker route uses provided labels" "Expected CI dispatch: $(cat "$GH_CALL_LOG")"
		return 0
	fi
	pass "fix-worker route uses provided labels"
	return 0
}

# t19244: the runtime-pending module routes a held worker PR here with
# hold-for-review in its labels; CI repair must still reach dispatch.
test_held_worker_pr_reaches_ci_dispatch() {
	: >"$GH_CALL_LOG"
	_route_pr_to_fix_worker "124" "owner/repo" "456" "ci" "origin:worker,hold-for-review,status:in-review" || true

	if ! grep -q "dispatch-ci 124 owner/repo 456" "$GH_CALL_LOG"; then
		fail "held worker PR reaches CI repair dispatch" "Expected CI dispatch: $(cat "$GH_CALL_LOG")"
		return 0
	fi
	pass "held worker PR reaches CI repair dispatch"
	return 0
}

test_route_falls_back_to_linked_worker_issue_for_ci() {
	: >"$GH_CALL_LOG"
	export ISSUE_LABELS="origin:worker,status:in-review"
	export PR_AUTHOR="maintainer"
	_route_pr_to_fix_worker "8614" "owner/repo" "456" "ci" "status:in-review" || true

	if ! grep -q "dispatch-ci 8614 owner/repo 456" "$GH_CALL_LOG" \
		|| ! grep -q "set-origin 8614 owner/repo worker --pr" "$GH_CALL_LOG"; then
		fail "fix-worker route falls back to linked worker issue for CI" "Expected CI dispatch: $(cat "$GH_CALL_LOG")"
		return 0
	fi
	if ! grep -q "repos/owner/repo/issues/456" "$GH_CALL_LOG"; then
		fail "fix-worker route falls back to linked worker issue for CI" "Expected linked issue label fetch: $(cat "$GH_CALL_LOG")"
		return 0
	fi
	pass "fix-worker route falls back to linked worker issue for CI"
	return 0
}

test_route_falls_back_to_linked_worker_issue_for_conflict() {
	: >"$GH_CALL_LOG"
	export ISSUE_LABELS="origin:worker,status:in-review"
	export PR_AUTHOR="maintainer"
	_route_pr_to_fix_worker "8592" "owner/repo" "456" "conflict" "status:in-review" "dirty PR" || true

	if ! grep -q "dispatch-conflict 8592 owner/repo 456" "$GH_CALL_LOG"; then
		fail "fix-worker route falls back to linked worker issue for conflict" "Expected conflict dispatch: $(cat "$GH_CALL_LOG")"
		return 0
	fi
	pass "fix-worker route falls back to linked worker issue for conflict"
	return 0
}

test_issue_origin_fallback_requires_collaborator_pr_author() {
	: >"$GH_CALL_LOG"
	export ISSUE_LABELS="origin:worker,status:in-review"
	export PR_AUTHOR="external"
	_route_pr_to_fix_worker "8613" "owner/repo" "456" "conflict" "status:in-review" "dirty PR" || true

	if grep -q "dispatch-conflict" "$GH_CALL_LOG"; then
		fail "issue-origin fallback requires collaborator PR author" "Unexpected dispatch: $(cat "$GH_CALL_LOG")"
		return 0
	fi
	pass "issue-origin fallback requires collaborator PR author"
	return 0
}

test_issue_origin_reconciliation_failure_is_retryable() {
	install_stubs
	SET_ORIGIN_RC=1
	: >"$GH_CALL_LOG"
	local route_rc=0
	_route_pr_to_fix_worker "8615" "owner/repo" "456" "ci" "status:in-review" || route_rc=$?
	if [[ "$route_rc" -ne 75 ]] || grep -q "dispatch-ci" "$GH_CALL_LOG" \
		|| ! grep -q "set-origin 8615 owner/repo worker --pr" "$GH_CALL_LOG"; then
		fail "issue-origin reconciliation failure is retryable" \
			"rc=${route_rc}; calls=$(tr '\n' ';' <"$GH_CALL_LOG")"
		return 0
	fi
	if ! grep -q "origin reconciliation failed — deferring routing" "$LOGFILE"; then
		fail "issue-origin reconciliation failure is retryable" "missing bounded diagnostic"
		return 0
	fi
	pass "issue-origin reconciliation failure defers without dispatch"
	return 0
}

test_missing_origin_has_terminal_diagnostic() {
	install_stubs
	ISSUE_LABELS="status:in-review"
	: >"$LOGFILE"
	: >"$GH_CALL_LOG"
	local route_rc=0
	_route_pr_to_fix_worker "8616" "owner/repo" "456" "review" "status:in-review" || route_rc=$?
	if [[ "$route_rc" -ne 1 ]] || grep -q "dispatch-review" "$GH_CALL_LOG" \
		|| ! grep -q "have no trusted origin metadata for review repair routing" "$LOGFILE"; then
		fail "missing origin has terminal diagnostic" \
			"rc=${route_rc}; calls=$(tr '\n' ';' <"$GH_CALL_LOG"); log=$(tr '\n' ';' <"$LOGFILE")"
		return 0
	fi
	pass "missing PR and issue origin emits bounded routing diagnostic"
	return 0
}

test_fresh_interactive_pr_is_not_routed() {
	install_stubs
	: >"$GH_CALL_LOG"
	_route_pr_to_fix_worker "9001" "owner/repo" "456" "review" "origin:interactive" || true
	if grep -q "dispatch-" "$GH_CALL_LOG"; then
		fail "fresh interactive PR is not routed" "Unexpected dispatch: $(cat "$GH_CALL_LOG")"
		return 0
	fi
	pass "fresh interactive PR is not routed"
	return 0
}

test_interactive_route_requires_confirmed_handover() {
	install_stubs
	_interactive_pr_is_stale() { return 0; }
	_interactive_pr_trigger_handover() { return 1; }
	: >"$GH_CALL_LOG"
	_route_pr_to_fix_worker "9002" "owner/repo" "456" "review" "origin:interactive" || true
	if grep -q "dispatch-" "$GH_CALL_LOG"; then
		fail "interactive route requires confirmed handover" "Unexpected dispatch: $(cat "$GH_CALL_LOG")"
		return 0
	fi
	pass "interactive route requires confirmed handover"
	return 0
}

test_interactive_route_dispatches_after_confirmed_takeover() {
	install_stubs
	_interactive_pr_is_stale() { return 0; }
	_interactive_pr_trigger_handover() { return 0; }
	gh_pr_view() {
		printf 'origin:interactive,origin:worker-takeover\n'
		return 0
	}
	: >"$GH_CALL_LOG"
	_route_pr_to_fix_worker "9003" "owner/repo" "456" "review" "origin:interactive" || true
	if ! grep -q "dispatch-review 9003 owner/repo 456" "$GH_CALL_LOG"; then
		fail "interactive route dispatches after confirmed takeover" "Expected dispatch: $(cat "$GH_CALL_LOG")"
		return 0
	fi
	pass "interactive route dispatches after confirmed takeover"
	return 0
}

test_missing_pr_label_metadata_fails_closed() {
	install_stubs
	gh_pr_view() { return 1; }
	: >"$GH_CALL_LOG"
	_route_pr_to_fix_worker "9004" "owner/repo" "456" "review" "" || true
	if grep -q "dispatch-" "$GH_CALL_LOG"; then
		fail "missing PR label metadata fails closed" "Unexpected dispatch: $(cat "$GH_CALL_LOG")"
		return 0
	fi
	pass "missing PR label metadata fails closed"
	return 0
}

test_explicit_ownership_labels_block_route_recovery() {
	local labels=""
	for labels in "origin:worker,no-takeover,review-routed-to-issue" \
		"origin:worker,external-contributor,review-routed-to-issue" \
		"origin:worker,needs-maintainer-review,review-routed-to-issue"; do
		install_stubs
		: >"$GH_CALL_LOG"
		_route_pr_to_fix_worker "9010" "owner/repo" "456" "review" "$labels" || true
		if grep -Eq 'route-guard|dispatch-' "$GH_CALL_LOG"; then
			fail "explicit ownership labels block route recovery" \
				"labels=${labels}; calls=$(tr '\n' ';' <"$GH_CALL_LOG")"
			return 0
		fi
	done
	pass "no-takeover, external, and maintainer holds precede route recovery"
	return 0
}

test_linked_issue_maintainer_hold_blocks_route_recovery() {
	install_stubs
	ISSUE_LABELS="origin:worker,status:in-review,needs-maintainer-review"
	: >"$GH_CALL_LOG"
	_route_pr_to_fix_worker "9011" "owner/repo" "456" "ci" \
		"origin:worker,ci-feedback-routed" || true
	if grep -Eq 'route-guard|dispatch-' "$GH_CALL_LOG"; then
		fail "linked issue maintainer hold blocks route recovery" \
			"calls=$(tr '\n' ';' <"$GH_CALL_LOG")"
		return 0
	fi
	pass "linked issue maintainer hold blocks route recovery"
	return 0
}

test_linked_issue_metadata_failure_is_retryable() {
	install_stubs
	ISSUE_METADATA_FAIL=1
	: >"$GH_CALL_LOG"
	local route_rc=0
	_route_pr_to_fix_worker "9014" "owner/repo" "456" "conflict" \
		"origin:worker" || route_rc=$?
	if [[ "$route_rc" -ne 75 ]] || grep -Eq 'route-guard|dispatch-' "$GH_CALL_LOG" \
		|| ! grep -qF 'retry-hint owner/repo 9014' "$GH_CALL_LOG"; then
		fail "linked issue metadata failure is retryable" \
			"rc=${route_rc}; calls=$(tr '\n' ';' <"$GH_CALL_LOG")"
		return 0
	fi
	pass "linked issue metadata failure preserves destructive routes for retry"
	return 0
}

test_fresh_interactive_route_does_not_enter_terminal_guard() {
	install_stubs
	: >"$GH_CALL_LOG"
	_route_pr_to_fix_worker "9012" "owner/repo" "456" "review" \
		"origin:interactive,review-routed-to-issue" || true
	if grep -Eq 'route-guard|dispatch-' "$GH_CALL_LOG"; then
		fail "fresh interactive route does not enter terminal guard" \
			"calls=$(tr '\n' ';' <"$GH_CALL_LOG")"
		return 0
	fi
	pass "fresh interactive ownership is checked before route recovery"
	return 0
}

test_review_terminal_label_rechecks_current_evidence() {
	install_stubs
	: >"$GH_CALL_LOG"
	local route_rc=0
	_route_pr_to_fix_worker "9015" "owner/repo" "456" "review" \
		"origin:worker,review-routed-to-issue" || route_rc=$?
	if [[ "$route_rc" -ne 0 ]] \
		|| ! grep -qF 'dispatch-review 9015 owner/repo 456' "$GH_CALL_LOG" \
		|| grep -qF 'route-guard 9015 owner/repo 456 review' "$GH_CALL_LOG"; then
		fail "review terminal label delegates to evidence-aware dispatcher" \
			"rc=${route_rc}; calls=$(tr '\n' ';' <"$GH_CALL_LOG")"
		return 0
	fi
	pass "review terminal label delegates to evidence-aware dispatcher"
	return 0
}

test_trusted_worker_terminal_guard_outcome_propagates() {
	install_stubs
	ROUTE_GUARD_RC=75
	: >"$GH_CALL_LOG"
	local route_rc=0
	_route_pr_to_fix_worker "9013" "owner/repo" "456" "ci" \
		"origin:worker,ci-feedback-routed" || route_rc=$?
	if [[ "$route_rc" -ne 75 ]] || ! grep -qF 'route-guard 9013 owner/repo 456 ci' "$GH_CALL_LOG" \
		|| ! grep -qF 'retry-hint owner/repo 9013' "$GH_CALL_LOG" \
		|| grep -qF 'dispatch-ci' "$GH_CALL_LOG"; then
		fail "trusted worker terminal guard outcome propagates" \
			"rc=${route_rc}; calls=$(tr '\n' ';' <"$GH_CALL_LOG")"
		return 0
	fi
	pass "trusted worker partial-route outcome propagates without dispatch"
	return 0
}

test_deferred_finalizer_dispatch_persists_retry_hint() {
	install_stubs
	DISPATCH_RC=75
	: >"$GH_CALL_LOG"
	local route_rc=0
	_route_pr_to_fix_worker "9016" "owner/repo" "456" "conflict" \
		"origin:worker" || route_rc=$?
	if [[ "$route_rc" -ne 75 ]] \
		|| ! grep -qF 'dispatch-conflict 9016 owner/repo 456' "$GH_CALL_LOG" \
		|| ! grep -qF 'retry-hint owner/repo 9016' "$GH_CALL_LOG"; then
		fail "deferred finalizer dispatch persists retry hint" \
			"rc=${route_rc}; calls=$(tr '\n' ';' <"$GH_CALL_LOG")"
		return 0
	fi
	pass "deferred finalizer dispatch persists retry hint"
	return 0
}

test_successful_finalizer_dispatch_retires_retry_hint() {
	install_stubs
	: >"$GH_CALL_LOG"
	_route_pr_to_fix_worker "9017" "owner/repo" "456" "review" "origin:worker" || true
	if ! grep -qF 'dispatch-review 9017 owner/repo 456' "$GH_CALL_LOG" \
		|| ! grep -qF 'retry-finish 2' "$GH_CALL_LOG" \
		|| grep -qF 'retry-hint owner/repo 9017' "$GH_CALL_LOG"; then
		fail "successful finalizer dispatch retires retry hint" \
			"calls=$(tr '\n' ';' <"$GH_CALL_LOG")"
		return 0
	fi
	pass "successful finalizer dispatch retires retry hint"
	return 0
}

orphan_tracking_gh() {
	local scenario="$1"
	shift
	local args="$*" label="origin:interactive" author="maintainer"
	printf 'gh %s\n' "$args" >>"$GH_CALL_LOG"
	case "$args" in
	'pr view '*)
		[[ "$scenario" != untrusted ]] || author=outsider
		if [[ "$scenario" == concurrent-edit && "$(grep -c '^gh pr view' "$GH_CALL_LOG")" -gt 1 ]]; then author=changed; fi
		case "$scenario" in no-takeover | hold-for-review | needs-maintainer-review | external-contributor) label="$scenario" ;; esac
		jq -n --arg label "$label" --arg author "$author" '{state:"OPEN",author:{login:$author},labels:[{name:"origin:interactive"},{name:$label}],body:"Original body\nRef #987",url:"source-pr"}'
		;;
	*search/issues*)
		[[ "$scenario" != search-failure ]] || return 1
		if [[ "$scenario" == reuse || "$scenario" == closed ]]; then
			printf '{"incomplete_results":false,"items":[{"title":"Track interactive PR #123","number":456}]}'
		else
			printf '{"incomplete_results":false,"items":[]}'
		fi
		;;
	*issues/456*)
		local state=open
		[[ "$scenario" != closed ]] || state=closed
		jq -n --arg state "$state" '{state:$state,body:"<!-- pulse-interactive-tracking:123 -->",user:{login:"maintainer"}}'
		;;
	*issues/987*)
		case "$scenario" in
		target-unavailable) return 1 ;;
		merged-pr) printf '{"state":"closed","pull_request":{}}' ;;
		open-pr) printf '{"state":"open","pull_request":{}}' ;;
		closed-issue) printf '{"state":"closed"}' ;;
		open-issue) printf '{"state":"open"}' ;;
		parent-task) printf '{"state":"open","labels":[{"name":"parent-task"}]}' ;;
		esac
		;;
	*pulls/123/files*) printf 'src/existing.sh\n' ;;
	*) return 1 ;;
	esac
	return 0
}

test_orphan_tracking_recovery() {
	local scenario="" rc=0
	for scenario in create reuse merged-pr open-pr closed-issue open-issue parent-task target-unavailable edit-failure create-failure verify-failure untrusted fresh no-takeover hold-for-review needs-maintainer-review external-contributor off detect dry-run search-failure closed concurrent-edit; do
		rc=0
		(
			install_stubs
			: >"$GH_CALL_LOG"
			: >"${TEST_ROOT}/linked-body"
			: >"$LOGFILE"
			export AIDEVOPS_MERGE_VERDICT_DIR="${TEST_ROOT}/verdicts"
			export AIDEVOPS_MERGE_VERDICT_TTL_S=0
			export AIDEVOPS_INTERACTIVE_PR_HANDOVER_MODE=enforce
			export DRY_RUN=0
			[[ "$scenario" != dry-run ]] || export DRY_RUN=1
			[[ "$scenario" != off && "$scenario" != detect ]] || export AIDEVOPS_INTERACTIVE_PR_HANDOVER_MODE="$scenario"
			_extract_pr_work_issue() {
				case "$scenario" in merged-pr | open-pr | closed-issue | open-issue | parent-task | target-unavailable) printf '987' ;; esac
				return 0
			}
			_extract_linked_issue() {
				[[ "$scenario" != verify-failure ]] || return 1
				[[ ! -s "${TEST_ROOT}/linked-body" ]] || printf '456'
				return 0
			}
			_interactive_pr_is_stale() { [[ "$scenario" != fresh ]]; return $?; }
			gh() {
				orphan_tracking_gh "$scenario" "$@"
				return $?
			}
			gh_create_issue() {
				local body_file="${10}"
				printf 'create %s\n' "$*" >>"$GH_CALL_LOG"
				[[ "$*" == *"--label status:blocked"* ]] || return 1
				[[ "$scenario" != create-failure ]] || return 1
				grep -q '### Files Scope' "$body_file" || return 1
				grep -q 'src/existing.sh' "$body_file" || return 1
				printf '456'
				return 0
			}
			gh_pr_edit_safe() {
				printf 'edit %s\n' "$*" >>"$GH_CALL_LOG"
				[[ "$scenario" != edit-failure ]] || return 1
				local body_file="${5}"
				cp "$body_file" "${TEST_ROOT}/linked-body"
				return 0
			}
			if [[ "$scenario" == open-issue ]]; then
				_extract_linked_issue() {
					[[ ! -s "${TEST_ROOT}/linked-body" ]] || printf '987'
					return 0
				}
			fi
			local result="" result_rc=0
			result=$(_recover_interactive_pr_work_issue 123 owner/repo) || result_rc=$?
			case "$scenario" in
			create | reuse | merged-pr | open-pr | closed-issue | parent-task)
				[[ "$result_rc" -eq 0 && "$result" == 456 ]] || exit 1
				grep -q 'Original body' "${TEST_ROOT}/linked-body" || exit 1
				grep -q 'Resolves #456' "${TEST_ROOT}/linked-body" || exit 1
				grep -q 'Ref #987' "${TEST_ROOT}/linked-body" || exit 1
				[[ "$scenario" != reuse ]] || ! grep -q '^create ' "$GH_CALL_LOG" || exit 1
				! grep -q 'auto-dispatch' "$GH_CALL_LOG" || exit 1
				;;
			open-issue)
				[[ "$result_rc" -eq 0 && "$result" == 987 ]] || exit 1
				grep -q 'Resolves #987' "${TEST_ROOT}/linked-body" || exit 1
				! grep -qE '^create |search/issues' "$GH_CALL_LOG" || exit 1
				;;
			*)
				[[ "$result_rc" -ne 0 && -z "$result" ]] || exit 1
				grep -q 'interactive-draft-handover: PR #123 refused:' "$LOGFILE" || exit 1
				;;
			esac
			case "$scenario" in
			untrusted | fresh | no-takeover | hold-for-review | needs-maintainer-review | external-contributor | off | detect | dry-run | search-failure | closed)
				! grep -qE '^(create|edit) ' "$GH_CALL_LOG" || exit 1 ;;
			concurrent-edit) ! grep -q '^edit ' "$GH_CALL_LOG" || exit 1 ;;
			esac
		) || rc=$?
		if [[ "$rc" -eq 0 ]]; then pass "orphan tracking: ${scenario}"; else fail "orphan tracking: ${scenario}"; fi
	done
	return 0
}

test_orphan_tracking_recovery_idempotent_closing_link() {
	local keyword="" rc=0
	for keyword in "Resolves #456" "closes #456" "Fixes #456"; do
		rc=0
		(
			install_stubs
			: >"$GH_CALL_LOG"
			: >"$LOGFILE"
			export AIDEVOPS_MERGE_VERDICT_DIR="${TEST_ROOT}/verdicts"
			export AIDEVOPS_MERGE_VERDICT_TTL_S=0
			export AIDEVOPS_INTERACTIVE_PR_HANDOVER_MODE=enforce
			export DRY_RUN=0
			local fn_src=""
			fn_src=$(awk '/^_gh_pr_body_closing_issues\(\) \{/,/^}$/ { print }' "${SCRIPT_DIR}/../gh-closing-reference-lib.sh")
			eval "$fn_src"
			fn_src=$(awk '/^_extract_linked_issue\(\) \{/,/^}$/ { print }' "${SCRIPT_DIR}/../pulse-merge.sh")
			eval "$fn_src"
			local current_body="Original body"$'\n\n'"${keyword}"
			_extract_pr_work_issue() { printf '456'; return 0; }
			_interactive_pr_is_stale() { return 0; }
			gh() {
				local args="$*"
				printf 'gh %s\n' "$args" >>"$GH_CALL_LOG"
				case "$args" in
				'pr view '*)
					jq -n --arg body "$current_body" '{state:"OPEN",author:{login:"maintainer"},labels:[{name:"origin:interactive"}],body:$body,url:"source-pr",headRefOid:"abc123"}'
					;;
				*issues/456*)
					jq -n '{state:"open",body:"<!-- pulse-interactive-tracking:123 -->",user:{login:"maintainer"}}'
					;;
				*) return 1 ;;
				esac
			}
			gh_pr_edit_safe() {
				printf 'edit %s\n' "$*" >>"$GH_CALL_LOG"
				return 0
			}
			local result="" result_rc=0
			result=$(_recover_interactive_pr_work_issue 123 owner/repo) || result_rc=$?
			[[ "$result_rc" -eq 0 && "$result" == 456 ]] || exit 1
			! grep -q '^edit ' "$GH_CALL_LOG" || exit 1
		) || rc=$?
		if [[ "$rc" -eq 0 ]]; then pass "orphan tracking idempotent: ${keyword}"; else fail "orphan tracking idempotent: ${keyword}"; fi
	done

	rc=0
	(
		install_stubs
		: >"$GH_CALL_LOG"
		: >"$LOGFILE"
		export AIDEVOPS_MERGE_VERDICT_DIR="${TEST_ROOT}/verdicts"
		export AIDEVOPS_MERGE_VERDICT_TTL_S=0
		export AIDEVOPS_INTERACTIVE_PR_HANDOVER_MODE=enforce
		export DRY_RUN=0
		local fn_src=""
		fn_src=$(awk '/^_gh_pr_body_closing_issues\(\) \{/,/^}$/ { print }' "${SCRIPT_DIR}/../gh-closing-reference-lib.sh")
		eval "$fn_src"
		fn_src=$(awk '/^_extract_linked_issue\(\) \{/,/^}$/ { print }' "${SCRIPT_DIR}/../pulse-merge.sh")
		eval "$fn_src"
		local body_store="${TEST_ROOT}/idempotent-pr-body"
		printf 'Original body\n' >"$body_store"
		gh_pr_view() { cat "$body_store"; return 0; }
		_extract_pr_work_issue() { _extract_linked_issue 123 owner/repo "$(cat "$body_store")"; return $?; }
		_interactive_pr_is_stale() { return 0; }
		gh() {
			local args="$*"
			printf 'gh %s\n' "$args" >>"$GH_CALL_LOG"
			case "$args" in
			'pr view '*)
				jq -n --arg body "$(cat "$body_store")" '{state:"OPEN",author:{login:"maintainer"},labels:[{name:"origin:interactive"}],body:$body,url:"source-pr",headRefOid:"abc123"}'
				;;
			*search/issues*)
				printf '{"incomplete_results":false,"items":[{"title":"Track interactive PR #123","number":456}]}'
				;;
			*issues/456*)
				jq -n '{state:"open",body:"<!-- pulse-interactive-tracking:123 -->",user:{login:"maintainer"}}'
				;;
			*) return 1 ;;
			esac
		}
		gh_pr_edit_safe() {
			printf 'edit %s\n' "$*" >>"$GH_CALL_LOG"
			cp "$5" "$body_store"
			return 0
		}
		local first="" second=""
		first=$(_recover_interactive_pr_work_issue 123 owner/repo) || exit 1
		second=$(_recover_interactive_pr_work_issue 123 owner/repo) || exit 1
		[[ "$first" == 456 && "$second" == 456 ]] || exit 1
		[[ "$(grep -c '^edit ' "$GH_CALL_LOG")" -eq 1 ]] || exit 1
		[[ "$(grep -c 'Resolves #456' "$body_store")" -eq 1 ]] || exit 1
	) || rc=$?
	if [[ "$rc" -eq 0 ]]; then pass "orphan tracking idempotent: repeated calls append once"; else fail "orphan tracking idempotent: repeated calls append once"; fi
	return 0
}

test_orphan_default_policy_integration() {
	local scenario="" rc=0
	for scenario in recovered recovery-failed active-claim explicit-manual; do
		rc=0
		(
			: >"$GH_CALL_LOG"
			unset AIDEVOPS_INTERACTIVE_PR_AUTO_MERGE
			[[ "$scenario" != explicit-manual ]] || export AIDEVOPS_INTERACTIVE_PR_AUTO_MERGE=false
			_interactive_pr_repo_auto_merge_setting() { return 0; }
			_interactive_pr_global_auto_merge_setting() { printf 'false'; return 0; }
			_interactive_pr_bool_enabled() { local value="$1"; [[ "$value" == true ]]; return $?; }
			_interactive_pr_is_stale() {
				[[ "$scenario" != active-claim && -s "$GH_CALL_LOG" ]]
				return $?
			}
			_recover_interactive_pr_work_issue() {
				printf 'recover\n' >>"$GH_CALL_LOG"
				[[ "$scenario" != recovery-failed ]]
				return $?
			}
			local policy_rc=0
			_interactive_pr_auto_merge_allowed 123 owner/repo origin:interactive || policy_rc=$?
			if [[ "$scenario" == recovered ]]; then
				[[ "$policy_rc" -eq 0 && -s "$GH_CALL_LOG" ]] || exit 1
			else
				[[ "$policy_rc" -eq 1 ]] || exit 1
			fi
			[[ "$scenario" != explicit-manual || ! -s "$GH_CALL_LOG" ]] || exit 1
		) || rc=$?
		if [[ "$rc" -eq 0 ]]; then pass "default interactive policy: ${scenario}"; else fail "default interactive policy: ${scenario}"; fi
	done
	return 0
}

test_final_gate_blocks_merge_transports() {
	local transport="" rc=0
	for transport in admin direct native ruleset-auto native-reclassified ruleset-reclassified; do
		rc=0
		(
			install_stubs
			: >"$GH_CALL_LOG"
			local fn_src="" pr_number=123 repo_slug=owner/repo pr_head_ref_oid=deadbeef timing_prefix=""
			local _merge_exit=1 merge_output='Repository rule violations found' merge_failure_context=""
			local _PULSE_FINAL_REQUIRES_SYNCHRONOUS_MERGE=0
			fn_src=$(awk '
				/^_pmp_admin_final_gate_or_route\(\) \{/,/^}$/ { print }
				/^_pmp_gh_squash_merge\(\) \{/,/^}$/ { print }
				/^_pmp_stage_admin_merge\(\) \{/,/^}$/ { print }
				/^_pmp_stage_ruleset_fallback\(\) \{/,/^}$/ { print }
			' "${SCRIPT_DIR}/../pulse-merge.sh")
			eval "$fn_src"
			fn_src=$(awk '/^_enable_native_auto_merge_for_head\(\) \{/,/^}$/ { print }' "$AUTO_MERGE_SCRIPT")
			eval "$fn_src"
			_pulse_merge_final_trust_gate() {
				local number="$1" repo="$2" head="$3"
				printf 'final-gate %s %s %s\n' "$number" "$repo" "$head" >>"$GH_CALL_LOG"
				if [[ "$transport" == *-reclassified ]]; then
					_PULSE_FINAL_REQUIRES_SYNCHRONOUS_MERGE=1
					return 0
				fi
				return 1
			}
			_pulse_merge_maybe_dispatch_preflight_remediation() { return 0; }
			_repo_allows_auto_merge() { [[ "$transport" == ruleset-* ]]; return $?; }
			local result=0
			case "$transport" in
			admin) _pmp_stage_admin_merge || result=$? ;;
			direct | ruleset-*) _pmp_stage_ruleset_fallback || result=$? ;;
			native*) _enable_native_auto_merge_for_head 123 owner/repo deadbeef 0 || result=$? ;;
			esac
			[[ "$result" -eq 1 ]] || exit 1
			grep -q '^final-gate 123 owner/repo deadbeef$' "$GH_CALL_LOG" || exit 1
			! grep -q '^gh pr merge ' "$GH_CALL_LOG" || exit 1
		) || rc=$?
		if [[ "$rc" -eq 0 ]]; then
			pass "final gate refusal prevents ${transport} mutation"
		else
			fail "final gate refusal prevents ${transport} mutation"
		fi
	done
	return 0
}

test_selection_holds_for_all_origins() {
	local origin="" scenario="" rc=0
	for origin in origin:worker origin:worker-takeover origin:interactive origin:other unlabeled; do
		for scenario in hold draft cleared malformed hold-auto draft-auto disable-failure hold-failure dry-run; do
			rc=0
			(
				local fn_src="" result=0
				: >"$GH_CALL_LOG"
				: >"$LOGFILE"
				fn_src=$(awk '/^_pm_gate_origin_authority\(\) \{/,/^}$/ { print }' "${SCRIPT_DIR}/../pulse-merge.sh")
				eval "$fn_src"
				fn_src=$(awk '/^_pm_gate_unlabeled_worker_branch\(\) \{/,/^}$/ { print }' "${SCRIPT_DIR}/../pulse-merge-partial-continuation.sh")
				eval "$fn_src"
				fn_src=$(awk '/^_stop_external_native_auto_merge\(\) \{/,/^}$/ { print }' "$AUTO_MERGE_SCRIPT")
				eval "$fn_src"
				DRY_RUN=0
				[[ "$scenario" != dry-run ]] || DRY_RUN=1
				gh() {
					local args="$*"
					printf 'gh %s\n' "$args" >>"$GH_CALL_LOG"
					[[ "$scenario" != hold-failure ]] || return 1
					[[ "$scenario" != disable-failure || "$args" != *--disable-auto* ]] || return 1
					return 0
				}
				gh_pr_view() {
					[[ "$scenario" != malformed ]] || { printf '{}'; return 0; }
					[[ "${AIDEVOPS_GH_PR_VIEW_CACHE_DISABLE:-}" == 1 ]] || return 1
					jq -cn --arg origin "$origin" --arg scenario "$scenario" '{isDraft:($scenario | startswith("draft")),labels:([{name:$origin}] + (if ($scenario != "cleared" and ($scenario | startswith("draft") | not)) then [{name:"hold-for-review"}] else [] end)),autoMergeRequest:(if (["hold-auto","draft-auto","disable-failure","hold-failure","dry-run"] | index($scenario)) != null then {enabledAt:"2026-01-01T00:00:00Z"} else null end)}'
					return 0
				}
				_check_interactive_pr_gates() { return 0; }
				_attempt_worker_briefed_auto_merge() { return 0; }
				_pm_gate_origin_authority 123 owner/repo 456 maintainer 0 write || result=$?
				if [[ "$scenario" == cleared ]]; then [[ "$result" -eq 0 ]] || exit 1; else [[ "$result" -eq 1 ]] || exit 1; fi
				case "$scenario" in
				hold-auto | draft-auto | disable-failure | hold-failure)
					grep -q -- '--disable-auto' "$GH_CALL_LOG" || exit 1 ;;
				*) [[ ! -s "$GH_CALL_LOG" ]] || exit 1 ;;
				esac
				case "$scenario" in
				disable-failure | hold-failure) grep -q -- '--undo' "$GH_CALL_LOG" || exit 1 ;;
				*) ! grep -q -- '--undo' "$GH_CALL_LOG" || exit 1 ;;
				esac
				[[ "$scenario" != hold-failure ]] || grep -q 'SECURITY HOLD FAILED' "$LOGFILE" || exit 1
			) || rc=$?
			if [[ "$rc" -eq 0 ]]; then pass "selection ${origin}: ${scenario}"; else fail "selection ${origin}: ${scenario}"; fi
		done
	done
	return 0
}

main() {
	trap teardown_test_env EXIT
	setup_test_env
	define_functions_under_test
	install_stubs
	test_ci_rebase_uses_provided_context
	test_ci_rebase_fetches_when_context_missing
	test_review_repair_rebase_requires_explicit_behind_evidence
	test_review_repair_rebase_waits_for_active_checks
	test_review_repair_rebase_revalidates_live_pr_authority
	test_review_repair_rebase_updates_when_strictly_eligible
	test_route_uses_provided_labels
	test_held_worker_pr_reaches_ci_dispatch
	test_route_falls_back_to_linked_worker_issue_for_ci
	test_route_falls_back_to_linked_worker_issue_for_conflict
	test_issue_origin_fallback_requires_collaborator_pr_author
	test_issue_origin_reconciliation_failure_is_retryable
	test_missing_origin_has_terminal_diagnostic
	test_fresh_interactive_pr_is_not_routed
	test_interactive_route_requires_confirmed_handover
	test_interactive_route_dispatches_after_confirmed_takeover
	test_missing_pr_label_metadata_fails_closed
	test_explicit_ownership_labels_block_route_recovery
	test_linked_issue_maintainer_hold_blocks_route_recovery
	test_linked_issue_metadata_failure_is_retryable
	test_fresh_interactive_route_does_not_enter_terminal_guard
	test_review_terminal_label_rechecks_current_evidence
	test_trusted_worker_terminal_guard_outcome_propagates
	test_deferred_finalizer_dispatch_persists_retry_hint
	test_successful_finalizer_dispatch_retires_retry_hint
	test_orphan_tracking_recovery
	test_orphan_tracking_recovery_idempotent_closing_link
	test_orphan_default_policy_integration
	test_final_gate_blocks_merge_transports
	test_selection_holds_for_all_origins
	printf '\nRan %s tests, %s failed.\n' "$TESTS_RUN" "$TESTS_FAILED"
	[[ "$TESTS_FAILED" -eq 0 ]]
	return $?
}

main "$@"
