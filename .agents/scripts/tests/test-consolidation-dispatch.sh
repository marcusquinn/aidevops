#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# test-consolidation-dispatch.sh — regression tests for t1982
#
# Covers the fix for the half-built consolidation flow:
#   1. _dispatch_issue_consolidation creates a self-contained child issue
#   2. Child body contains parent title, body, and substantive comments inline
#   3. Child body includes a @-mention cc line for all unique comment authors
#   4. Dedup: calling twice on the same parent does not create a second child
#   5. _issue_needs_consolidation returns 1 when a child already exists
#   6. _consolidation_child_exists correctly detects existing children
#
# Strategy: source pulse-triage.sh with a stubbed `gh` binary on PATH that
# records every invocation and returns canned responses driven by the test.

set -euo pipefail

TEST_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
REPO_ROOT="$(cd "${TEST_SCRIPT_DIR}/../../.." && pwd)" || exit 1

# Modules hold the harness and test functions; this file orchestrates them.
# shellcheck source=test-consolidation-dispatch-lib.sh
source "${TEST_SCRIPT_DIR}/test-consolidation-dispatch-lib.sh"
# shellcheck source=test-consolidation-dispatch-dispatch.sh
source "${TEST_SCRIPT_DIR}/test-consolidation-dispatch-dispatch.sh"
# shellcheck source=test-consolidation-dispatch-filters.sh
source "${TEST_SCRIPT_DIR}/test-consolidation-dispatch-filters.sh"
# shellcheck source=test-consolidation-dispatch-breaker.sh
source "${TEST_SCRIPT_DIR}/test-consolidation-dispatch-breaker.sh"
# shellcheck source=test-consolidation-dispatch-ownership.sh
source "${TEST_SCRIPT_DIR}/test-consolidation-dispatch-ownership.sh"

test_gate_owned_file_size_debt_is_protected() {
	setup_gh_stub
	local marker="<!-- aidevops:generator=large-file-""simplification-gate cited_file=a.sh -->"
	local failmsg="" reason="" rc=0
	GH_ISSUE_VIEW_BODY="${marker}"$'\n''## What'
	export GH_ISSUE_VIEW_BODY
	reason=$(_consolidation_protected_reason 123 "owner/repo" "bug,file-size-debt") || rc=$?
	[[ "$rc" -eq 0 && "$reason" == *gate-owned* ]] || failmsg="marked issue not protected (rc=${rc})"
	GH_ISSUE_VIEW_BODY="Ordinary body"
	export GH_ISSUE_VIEW_BODY
	GH_OPEN_ISSUES_JSON='[]'
	GH_GRAPH_JSON=$(jq -nc '{data:{repository:{issue:{blocking:{totalCount:0},blockedBy:{totalCount:0},subIssues:{totalCount:0},parent:null}}}}')
	export GH_OPEN_ISSUES_JSON GH_GRAPH_JSON
	rc=0
	_consolidation_protected_reason 123 "owner/repo" "bug,file-size-debt" >/dev/null || rc=$?
	[[ "$rc" -eq 1 ]] || failmsg="${failmsg} | unmarked debt issue protected (rc=${rc})"
	if [[ -z "$failmsg" ]]; then
		print_result "GH#41573: gate-owned file-size-debt issue is never consolidated" 0
	else
		print_result "GH#41573: gate-owned file-size-debt issue is never consolidated" 1 "$failmsg"
	fi
	teardown_gh_stub
	return 0
}

main() {
	test_gate_owned_file_size_debt_is_protected
	test_oversized_consolidation_packet
	test_creation_failure_retry_receipt
	test_non_consolidating_comment_call_budget
	test_dispatch_creates_child_issue
	test_child_body_contains_parent_content_and_authors
	test_child_body_neutralises_inlined_directives
	test_child_body_carries_blocked_status_to_successor
	test_dedup_skips_when_child_exists
	test_consolidation_child_exists_detects_existing
	test_consolidation_child_exists_detects_parent_dispatch_comment_on_later_page
	test_consolidation_child_exists_fails_closed_on_search_error
	test_idempotent_comment_reads_paginated_issue_comments
	test_idempotent_pr_comment_uses_paginated_rest_comments
	test_needs_consolidation_skips_with_child

	# t2144 regression suite
	test_paginated_comments_are_combined_for_consolidation
	test_worker_superseded_comments_are_filtered
	test_stale_recovery_tick_comments_are_filtered
	test_cost_circuit_breaker_comments_are_filtered
	test_structural_ops_marker_filters_unknown_comment_kind
	test_brief_hold_and_repair_comments_are_filtered
	test_operational_review_comments_are_filtered
	test_recovery_note_comments_are_filtered
	test_gate_cleared_and_fix_the_fixer_comments_are_filtered
	test_dependency_target_is_not_consolidated
	test_no_consolidation_label_exempts_issue
	test_protection_reads_complete_and_fail_closed
	test_protected_parent_preserves_child_deferral
	test_review_feedback_markers_are_filtered
	test_expired_dispatch_comment_releases_parent
	test_dispatch_comment_keeps_open_child_owner
	test_dispatch_comment_state_failure_fails_closed
	test_active_consolidation_lock_keeps_parent_owner
	test_recently_closed_child_blocks_redispatch_within_grace
	test_grace_zero_restores_open_only_semantics
	test_backfill_clears_stale_label_on_consolidated_parent

	# t2152 regression (GH#19415): single bot comment must not trigger
	test_single_bot_comment_does_not_trigger_consolidation
	test_terminal_breaker_bridge_delegates_to_dispatcher
	test_terminal_breaker_skips_automation_only_thread
	test_terminal_breaker_skips_permission_boundary
	test_terminal_breaker_retries_unavailable_permission_evidence
	test_terminal_breaker_skips_protected_issues
	test_terminal_breaker_stale_progress_skips
	test_worker_checkpoint_not_substantive
	test_checkpoint_variants_preserve_scope_threshold

	# t2161 regression suite
	test_resolving_pr_helper_detects_closing_keyword
	test_resolving_pr_helper_ignores_non_closing_reference
	test_resolving_pr_helper_detects_for_ref_keywords
	test_needs_consolidation_skips_with_inflight_resolving_pr
	test_dispatch_skips_with_inflight_resolving_pr
	test_live_interactive_claim_blocks_classification_and_clears_stale_label
	test_active_headless_ownership_blocks_classification_and_clears_stale_label
	test_active_label_without_assignee_does_not_hold_consolidation
	test_unreadable_ownership_blocks_classification
	test_live_interactive_claim_uses_newest_paginated_record
	test_claim_comment_is_not_substantive_without_live_metadata
	test_signature_footer_does_not_make_short_comment_substantive
	test_live_interactive_claim_appearing_after_classification_blocks_dispatch
	test_active_headless_ownership_appearing_after_classification_blocks_dispatch
	test_active_headless_ownership_appearing_before_lock_blocks_lock_mutation
	test_manual_hold_blocks_direct_consolidation
	test_consolidation_hold_reads_fail_closed
	test_hold_after_lock_prevents_successor

	echo
	echo "============================================"
	printf 'Tests run:    %d\n' "$TESTS_RUN"
	printf 'Tests failed: %d\n' "$TESTS_FAILED"
	echo "============================================"

	if [[ "$TESTS_FAILED" -gt 0 ]]; then
		exit 1
	fi
	exit 0
	return 0
}

main "$@"
