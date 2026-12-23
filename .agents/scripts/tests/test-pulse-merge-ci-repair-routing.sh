#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# Regression coverage for CI repair routing from the deterministic merge pass.
# A red/pending trusted PR must pass the normal merge gates first, then route
# exactly one repair action for the same PR/head SHA instead of silently
# accumulating in the open PR backlog.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit
MERGE_SCRIPT="${SCRIPT_DIR}/../pulse-merge.sh"
# _handle_review_blocked_ci_repair moved to pulse-merge-process-routing.sh (GH#27171).
PROCESS_SCRIPT="${SCRIPT_DIR}/../pulse-merge-process-routing.sh"
FINALIZER_SCRIPT="${SCRIPT_DIR}/../pulse-merge-feedback-finalizer.sh"
FEEDBACK_REVIEW_SCRIPT="${SCRIPT_DIR}/../pulse-merge-feedback-review.sh"
FEEDBACK_CI_REPAIR_SCRIPT="${SCRIPT_DIR}/../pulse-merge-feedback-ci-repair.sh"

readonly TEST_RED='\033[0;31m'
readonly TEST_GREEN='\033[0;32m'
readonly TEST_RESET='\033[0m'

TESTS_RUN=0
TESTS_FAILED=0
TEST_ROOT=""
GH_LOG=""
TEST_PR_HEAD_SHA=""

# shellcheck source=./test-pulse-merge-ci-repair-routing-mocks.sh
# shellcheck disable=SC1091 # Sibling module resolved at runtime via SCRIPT_DIR.
source "${SCRIPT_DIR}/test-pulse-merge-ci-repair-routing-mocks.sh"
# shellcheck source=./test-pulse-merge-ci-repair-routing-cases.sh
# shellcheck disable=SC1091 # Sibling module resolved at runtime via SCRIPT_DIR.
source "${SCRIPT_DIR}/test-pulse-merge-ci-repair-routing-cases.sh"
# GH#38259: extracted merge stages run through the timing wrapper.
# shellcheck source=../pulse-merge-timing.sh
source "${SCRIPT_DIR}/../pulse-merge-timing.sh"

_ci_repair_case_specs() {
	# Longest-processing-time (LPT) order: slowest sleep/git-worktree cases first
	# so parallel workers do not hit a long tail at the end of the suite.
	printf '%s\n' \
		test_ci_repair_waits_for_prelock_startup_before_retry \
		test_ci_repair_recovers_one_stale_lease_then_exhausts \
		test_ci_repair_fetches_absent_head_through_scratch_context \
		test_ci_repair_fetches_absent_head_through_sibling_worktree \
		test_ci_repair_rejects_head_superseded_by_descendant \
		test_ci_repair_dedupes_identical_evidence_for_same_head \
		test_ci_repair_dedupes_changed_evidence_for_same_head \
		test_runtime_verify_launch_publishes_verifier_lease \
		test_ci_repair_consumes_abandoned_append_only_claim \
		test_ci_repair_preserves_pr_until_launch_retries_exhausted \
		test_red_pr_passes_gates_before_repair_route \
		test_rebase_success_defers_ci_repair_route \
		test_ci_drift_ledger_routing \
		test_ci_drift_unavailable_classification \
		test_ci_drift_context_names \
		test_converged_changes_requested_prefers_strict_rebase_before_ci_repair \
		test_converged_changes_requested_routes_terminal_ci_after_rebase_noop \
		test_converged_changes_requested_never_falls_through_to_merge \
		test_ci_rebase_only_gate_stops_before_review_bot_boundary \
		test_ci_repair_only_gate_requires_review_bot_boundary \
		test_preflight_terminal_blocker_routes_supplied_evidence \
		test_changes_requested_unknown_routes_before_mergeable_skip \
		test_rest_missing_review_decision_refreshes_before_ci_route \
		test_review_routing_deferred_when_blocking_review_predates_head \
		test_coderabbit_nits_ok_dismissed_once_before_late_gate \
		test_changes_requested_empty_labels_refresh_current_metadata \
		test_ci_repair_resolves_authenticated_runner_identity \
		test_ci_repair_respects_live_legacy_lease \
		test_ci_repair_session_keys_are_repository_scoped \
		test_ci_repair_worktree_paths_are_repository_scoped \
		test_ci_feedback_skips_pending_only_checks \
		test_ci_feedback_skips_mixed_pending_pass_checks \
		test_ci_feedback_classifies_qlty_evidence_roles \
		test_ci_feedback_filters_qlty_billing_only \
		test_ci_repair_archives_trusted_terminal_outcome \
		test_ci_feedback_emits_terminal_failure_with_conclusion_and_url \
		test_ci_repair_uses_merge_required_contexts \
		test_ci_feedback_preserves_supplied_nonrequired_baseline_evidence \
		test_ci_feedback_defers_when_head_changes_during_collection \
		test_ci_feedback_defers_without_initial_head_snapshot \
		test_ci_feedback_refuses_ownership_label_added_before_launch \
		test_ci_feedback_skips_infra_timeout_checks \
		test_ci_feedback_skips_failed_check_with_exit_143_log \
		test_ci_feedback_skips_registry_rate_limit_failure \
		test_ci_feedback_skips_registry_data_limit_failure \
		test_ci_feedback_skips_dockerhub_pull_rate_limit_failure \
		test_ci_feedback_skips_github_api_rate_limit_failure \
		test_ci_feedback_skips_billing_blocked_check \
		test_ci_feedback_keeps_zero_step_check_without_billing_annotation \
		test_ci_feedback_owner_arrives_during_routing \
		test_ci_repair_capacity_refusals_do_not_consume_budget \
		test_ci_repair_fallback_preserves_non_closing_linkage \
		test_ci_feedback_skips_advisory_failure_when_required_clean \
		test_missing_merge_gate_dependency_fails_harness
	return 0
}

_ci_repair_worker_count() {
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

_run_single_ci_repair_case() {
	local result_dir="$1"
	local case_fn="$2"
	local rc=0 orig_home="$HOME" orig_tmpdir="${TMPDIR:-}"
	mkdir -p "${result_dir}/home" "${result_dir}/tmp" || return 1
	export HOME="${result_dir}/home"
	export TMPDIR="${result_dir}/tmp"
	TESTS_RUN=0
	TESTS_FAILED=0
	"$case_fn" >"${result_dir}/output.log" 2>&1 || rc=$?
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

_aggregate_ci_repair_cases() {
	local suite_root="$1"
	local cases_file="$2"
	local case_count="$3"
	local idx=0 case_dir="" spec="" rc="" c_run=0 c_fail=0
	while [[ "$idx" -lt "$case_count" ]]; do
		idx=$((idx + 1))
		case_dir="${suite_root}/case-${idx}"
		spec=$(sed -n "${idx}p" "$cases_file")
		if [[ -f "${case_dir}/output.log" ]]; then
			cat "${case_dir}/output.log"
		fi
		rc=$(cat "${case_dir}/rc" 2>/dev/null || echo "missing")
		if [[ "$rc" != "0" || ! -f "${case_dir}/counts" ]]; then
			print_result "${spec} (runner exit=${rc})" 1 "case subprocess did not complete cleanly"
			continue
		fi
		read -r c_run c_fail <"${case_dir}/counts"
		if [[ ! "$c_run" =~ ^[1-9][0-9]*$ || ! "$c_fail" =~ ^[0-9]+$ ]]; then
			print_result "${spec} (invalid counts)" 1 "expected positive test count"
			continue
		fi
		TESTS_RUN=$((TESTS_RUN + c_run))
		TESTS_FAILED=$((TESTS_FAILED + c_fail))
	done
	return 0
}

SUITE_ROOT=""

main() {
	if [[ "${1:-}" == "--run-case" ]]; then
		_run_single_ci_repair_case "${2:-}" "${3:-}"
		return $?
	fi

	local cases_file="" ids_file="" case_count=0 workers=1 idx=0 spec=""
	SUITE_ROOT=$(mktemp -d) || return 1
	trap 'rm -rf -- "${SUITE_ROOT:-}"' EXIT
	cases_file="${SUITE_ROOT}/cases.txt"
	ids_file="${SUITE_ROOT}/cases.ids"
	_ci_repair_case_specs >"$cases_file"
	case_count=$(wc -l <"$cases_file" | tr -d ' ')
	workers=$(_ci_repair_worker_count)
	if [[ "$workers" -gt "$case_count" ]]; then
		workers="$case_count"
	fi
	if [[ "$workers" -le 1 ]]; then
		while [[ "$idx" -lt "$case_count" ]]; do
			idx=$((idx + 1))
			spec=$(sed -n "${idx}p" "$cases_file")
			_run_single_ci_repair_case "${SUITE_ROOT}/case-${idx}" "$spec"
		done
	else
		while [[ "$idx" -lt "$case_count" ]]; do
			idx=$((idx + 1))
			printf '%s\n' "$idx"
		done >"$ids_file"
		CI_REPAIR_CASES_FILE="$cases_file" \
			CI_REPAIR_SELF_SCRIPT="${SCRIPT_DIR}/test-pulse-merge-ci-repair-routing.sh" \
			CI_REPAIR_SUITE_ROOT="$SUITE_ROOT" \
			xargs -P "$workers" -n 1 bash -c \
			'idx="$1"; spec=$(sed -n "${idx}p" "$CI_REPAIR_CASES_FILE"); bash "$CI_REPAIR_SELF_SCRIPT" --run-case "${CI_REPAIR_SUITE_ROOT}/case-${idx}" "$spec" </dev/null' \
			_ <"$ids_file" || true
	fi
	_aggregate_ci_repair_cases "$SUITE_ROOT" "$cases_file" "$case_count"

	printf '\nTests run: %d, failed: %d\n' "$TESTS_RUN" "$TESTS_FAILED"
	if [[ "$TESTS_FAILED" -ne 0 ]]; then
		return 1
	fi
	return 0
}

main "$@"
