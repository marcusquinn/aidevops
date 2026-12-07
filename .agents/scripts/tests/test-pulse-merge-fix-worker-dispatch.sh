#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# Isolated feedback-routing tests. Keep the original entry point and test order;
# the sourced modules only define the stateful gh fixture and test cases.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit
MERGE_SCRIPT="${SCRIPT_DIR}/../pulse-merge-feedback.sh"

# shellcheck source=./test-pulse-merge-fix-worker-dispatch-mocks.sh
# shellcheck disable=SC1091 # Sibling module resolved through SCRIPT_DIR at runtime
source "${SCRIPT_DIR}/test-pulse-merge-fix-worker-dispatch-mocks.sh"
# shellcheck source=./test-pulse-merge-fix-worker-dispatch-cases.sh
# shellcheck disable=SC1091 # Sibling module resolved through SCRIPT_DIR at runtime
source "${SCRIPT_DIR}/test-pulse-merge-fix-worker-dispatch-cases.sh"

_fix_dispatch_batches() {
	cat <<'BATCHES'
test_build_section_includes_marker_and_citations test_build_section_bounds_total_output test_build_section_empty_when_no_content test_dispatch_preserves_ready_changed_head_and_rerequests_reviewer test_dispatch_routes_when_review_threads_remain_unresolved test_dispatch_routes_when_required_checks_fail test_dispatch_routes_body_only_with_unrelated_missing_commit_id
test_dispatch_defers_while_required_checks_are_pending test_dispatch_defers_when_required_checks_are_cancelled test_dispatch_requests_only_missing_trusted_reviewers test_dispatch_defers_head_drift_before_reviewer_mutation test_dispatch_preserves_when_threads_converge_at_preclose test_dispatch_preserves_ready_pr_without_required_checks test_dispatch_defers_unverified_reviewer_mutation
test_dispatch_defers_multilabel_ownership_blocker test_dispatch_defers_when_worker_origin_disappears test_dispatch_preserves_nonclosing_replacement_linkage test_dispatch_appends_to_issue_body_and_closes_pr test_dispatch_wraps_paginated_feedback_reads test_paginated_feedback_pages_are_merged test_dispatch_timeout_fails_open_without_routing_empty_feedback
test_dispatch_preserves_ambiguous_legacy_marker test_dispatch_retries_after_transition_failure test_dispatch_preserves_maintainer_hold_racing_transition test_dispatch_retries_after_close_failure test_dispatch_reopens_when_close_verification_fails test_dispatch_keeps_closed_after_completion_write_deferral test_dispatch_reopens_after_nontransient_completion_write_failure
test_dispatch_recovers_terminal_label_failure test_dispatch_preserves_human_readded_hold_generation test_dispatch_restores_hold_when_generation_changes_before_transition test_terminal_label_cleanup_restores_changed_hold_generation test_dispatch_restores_hold_readded_during_clear test_dispatch_restores_hold_after_clear_transition_failure test_feedback_route_accepts_bot_actor_identity
test_dispatch_holds_on_head_drift test_dispatch_holds_when_ownership_changes_during_transition test_dispatch_defers_when_issue_interactively_claimed test_dispatch_holds_incomplete_prior_ci_head_evidence test_dispatch_supersedes_completed_automation_ci_head_evidence test_dispatch_does_not_transition_started_merged_route test_terminal_guard_rechecks_current_label
test_dispatch_holds_reopened_completed_route test_dispatch_skips_identical_evidence_on_same_head test_dispatch_skips_identical_evidence_on_changed_head test_dispatch_routes_edited_evidence_on_same_head test_dispatch_dry_run_has_no_writes test_conflict_dispatch_uses_shared_finalizer
test_dispatch_noop_when_no_substantive_feedback test_dispatch_noop_on_invalid_inputs test_dispatch_clears_in_progress_labels_as_fallback test_ci_dispatch_dedupes_by_pr_head_marker test_feedback_release_reconciles_cross_runner_duplicates test_dispatch_skips_body_edit_on_issue_view_failure
BATCHES
	return 0
}

_fix_dispatch_worker_count() {
	local requested="${AIDEVOPS_TEST_JOBS:-}" detected=""
	if [[ "$requested" =~ ^[1-9][0-9]*$ ]]; then
		printf '%s\n' "$requested"
		return 0
	fi
	if command -v nproc >/dev/null 2>&1; then
		detected=$(nproc 2>/dev/null || true)
	elif command -v sysctl >/dev/null 2>&1; then
		detected=$(sysctl -n hw.ncpu 2>/dev/null || true)
	fi
	if [[ ! "$detected" =~ ^[1-9][0-9]*$ ]]; then
		detected=4
	fi
	if [[ "$detected" -gt 8 ]]; then
		detected=8
	fi
	printf '%s\n' "$detected"
	return 0
}

_run_fix_dispatch_batch() {
	local result_dir="$1"
	local batch_spec="$2"
	local rc=0 orig_home="$HOME" orig_tmpdir="${TMPDIR:-}" fn=""
	local -a fns=()
	mkdir -p "${result_dir}/home" "${result_dir}/tmp" || return 1
	export HOME="${result_dir}/home"
	export TMPDIR="${result_dir}/tmp"
	TESTS_RUN=0
	TESTS_FAILED=0
	setup_test_env
	if ! define_helpers_under_test; then
		printf 'FATAL: helper extraction failed\n' >"${result_dir}/output.log"
		rc=1
	else
		read -r -a fns <<<"$batch_spec"
		{
			for fn in "${fns[@]}"; do
				"$fn"
			done
		} >"${result_dir}/output.log" 2>&1 || rc=$?
	fi
	teardown_test_env
	export HOME="$orig_home"
	if [[ -n "$orig_tmpdir" ]]; then
		export TMPDIR="$orig_tmpdir"
	else
		unset TMPDIR
	fi
	printf '%s %s\n' "$TESTS_RUN" "$TESTS_FAILED" >"${result_dir}/counts"
	printf '%s\n' "$rc" >"${result_dir}/rc"
	return 0
}

_aggregate_fix_dispatch_batches() {
	local suite_root="$1"
	local batches_file="$2"
	local batch_count="$3"
	local idx=0 batch_dir="" spec="" rc="" c_run=0 c_fail=0
	while [[ "$idx" -lt "$batch_count" ]]; do
		idx=$((idx + 1))
		batch_dir="${suite_root}/batch-${idx}"
		spec=$(sed -n "${idx}p" "$batches_file")
		if [[ -f "${batch_dir}/output.log" ]]; then
			cat "${batch_dir}/output.log"
		fi
		rc=$(cat "${batch_dir}/rc" 2>/dev/null || echo "missing")
		if [[ "$rc" != "0" || ! -f "${batch_dir}/counts" ]]; then
			print_result "batch-${idx} (${spec%% *}..., runner exit=${rc})" 1 "batch subprocess did not complete cleanly"
			continue
		fi
		read -r c_run c_fail <"${batch_dir}/counts"
		if [[ ! "$c_run" =~ ^[1-9][0-9]*$ || ! "$c_fail" =~ ^[0-9]+$ ]]; then
			print_result "batch-${idx} (invalid counts)" 1 "expected positive test count"
			continue
		fi
		TESTS_RUN=$((TESTS_RUN + c_run))
		TESTS_FAILED=$((TESTS_FAILED + c_fail))
	done
	return 0
}

SUITE_ROOT=""

main() {
	if [[ "${1:-}" == "--run-batch" ]]; then
		_run_fix_dispatch_batch "${2:-}" "${3:-}"
		return $?
	fi
	if [[ $# -gt 0 ]]; then
		trap teardown_test_env EXIT
		setup_test_env
		if ! define_helpers_under_test; then
			printf 'FATAL: helper extraction failed\n' >&2
			return 1
		fi
		run_selected_tests "$@"
		return $?
	fi

	local batches_file="" ids_file="" batch_count=0 workers=1 idx=0 spec=""
	SUITE_ROOT=$(mktemp -d) || return 1
	trap 'rm -rf -- "${SUITE_ROOT:-}"' EXIT
	batches_file="${SUITE_ROOT}/batches.txt"
	ids_file="${SUITE_ROOT}/batches.ids"
	_fix_dispatch_batches >"$batches_file"
	batch_count=$(wc -l <"$batches_file" | tr -d ' ')
	workers=$(_fix_dispatch_worker_count)
	if [[ "$workers" -gt "$batch_count" ]]; then
		workers="$batch_count"
	fi
	if [[ "$workers" -le 1 ]]; then
		while [[ "$idx" -lt "$batch_count" ]]; do
			idx=$((idx + 1))
			spec=$(sed -n "${idx}p" "$batches_file")
			_run_fix_dispatch_batch "${SUITE_ROOT}/batch-${idx}" "$spec"
		done
	else
		while [[ "$idx" -lt "$batch_count" ]]; do
			idx=$((idx + 1))
			printf '%s\n' "$idx"
		done >"$ids_file"
		FIX_DISPATCH_BATCHES_FILE="$batches_file" \
			FIX_DISPATCH_SELF_SCRIPT="${SCRIPT_DIR}/test-pulse-merge-fix-worker-dispatch.sh" \
			FIX_DISPATCH_SUITE_ROOT="$SUITE_ROOT" \
			xargs -P "$workers" -n 1 bash -c \
			'idx="$1"; spec=$(sed -n "${idx}p" "$FIX_DISPATCH_BATCHES_FILE"); bash "$FIX_DISPATCH_SELF_SCRIPT" --run-batch "${FIX_DISPATCH_SUITE_ROOT}/batch-${idx}" "$spec" </dev/null' \
			_ <"$ids_file" || true
	fi
	_aggregate_fix_dispatch_batches "$SUITE_ROOT" "$batches_file" "$batch_count"

	printf '\nRan %s tests, %s failed.\n' "$TESTS_RUN" "$TESTS_FAILED"
	if [[ "$TESTS_FAILED" -gt 0 ]]; then
		return 1
	fi
	return 0
}

main "$@"
