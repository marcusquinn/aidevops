#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# Shared CI repair routing fixtures and regression cases.
# Sourced by test-pulse-merge-ci-repair-routing.sh after the mock routes module.
# The -cases.sh suffix excludes this sourced module from CI suite discovery.

[[ -n "${_PULSE_MERGE_CI_REPAIR_CASES_LOADED:-}" ]] && return 0
_PULSE_MERGE_CI_REPAIR_CASES_LOADED=1

if [[ -z "${SCRIPT_DIR:-}" ]]; then
	_lib_path="${BASH_SOURCE[0]%/*}"
	[[ "$_lib_path" == "${BASH_SOURCE[0]}" ]] && _lib_path="."
	SCRIPT_DIR="$(cd "$_lib_path" && pwd)"
	unset _lib_path
fi

print_result() {
	local test_name="$1"
	local passed="$2"
	local message="${3:-}"
	TESTS_RUN=$((TESTS_RUN + 1))
	if [[ "$passed" -eq 0 ]]; then
		printf '%bPASS%b %s\n' "$TEST_GREEN" "$TEST_RESET" "$test_name"
		return 0
	fi
	printf '%bFAIL%b %s\n' "$TEST_RED" "$TEST_RESET" "$test_name"
	[[ -n "$message" ]] && printf '       %s\n' "$message"
	TESTS_FAILED=$((TESTS_FAILED + 1))
	return 0
}

setup_test_env() {
	TEST_ROOT=$(mktemp -d)
	export PULSE_T2449_BLOCK_STATE_DIR="${TEST_ROOT}/t2449-blocks"
	mkdir -p "${TEST_ROOT}/bin"
	export PATH="${TEST_ROOT}/bin:${PATH}"
	export LOGFILE="${TEST_ROOT}/pulse.log"
	: >"$LOGFILE"
	GH_LOG="${TEST_ROOT}/gh-calls.log"
	: >"$GH_LOG"
	export TEST_ROOT GH_LOG
	export TEST_CHECK_SCENARIO="terminal_failure"
	export TEST_MERGE_REQUIRED_CONTEXTS=""
	export TEST_MERGE_REQUIRED_RC=0
	export TEST_ALL_CHECKS_RC=1
	export TEST_QLTY_METADATA='{"private":true,"owner":{"type":"User"}}'
	export TEST_WORKER_SLEEP_SECONDS="2"
	unset TEST_INITIAL_PR_HEAD_SHA
	unset TEST_INITIAL_PR_HEAD_EMPTY
	unset TEST_WORKTREE_ADD_FAIL
	unset TEST_GH_REST_FAIL
	unset TEST_GH_REST_LOGIN
	unset TEST_GH_GRAPHQL_FAIL
	unset TEST_GH_GRAPHQL_LOGIN
	unset AIDEVOPS_PULSE_RUNNER_LOGIN
	export AIDEVOPS_CI_REPAIR_STATE_DIR="${TEST_ROOT}/repair-state"
	export AIDEVOPS_CI_REPAIR_WORKTREE_BASE_DIR="${TEST_ROOT}/worktrees"
	export AIDEVOPS_HEADLESS_RUNTIME_DIR="${TEST_ROOT}/headless-runtime"
	export AIDEVOPS_PR_REVIEW_THREAD_RESPONSE_STATE_DIR="${TEST_ROOT}/review-state"
	export PULSE_CONFLICT_REPAIR_STATE_DIR="${TEST_ROOT}/conflict-state"
	unset PRRTS_REVIEW_THREAD_STATE_DIR AIDEVOPS_PULSE_CONFLICT_REPAIR_STATE_DIR
	export AIDEVOPS_CI_REPAIR_SESSION_LOCK_WAIT_STEPS="0"
	mkdir -p "${TEST_ROOT}/repo"
	TEST_PR_HEAD_SHA="abcdef0123456789abcdef0123456789abcdef01"
	export TEST_PR_HEAD_SHA
	printf 'OPEN\n' >"${TEST_ROOT}/pr-state.txt"
	printf 'origin:worker\n' >"${TEST_ROOT}/pr-labels.txt"
	printf 'status:in-review,origin:interactive\n' >"${TEST_ROOT}/issue-labels.txt"
	printf 'stale-owner\n' >"${TEST_ROOT}/issue-assignees.txt"
cat >"${TEST_ROOT}/bin/headless-runtime-helper.sh" <<'EOF'
#!/usr/bin/env bash
printf '%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s\n' "${AIDEVOPS_PR_REPAIR_NUMBER:-}" "${AIDEVOPS_PR_REPAIR_HEAD_SHA:-}" "${AIDEVOPS_PR_REPAIR_HEAD_REF:-}" "${AIDEVOPS_PR_REPAIR_FINGERPRINT:-}" "${AIDEVOPS_PR_REPAIR_OWNERSHIP_MODE:-}" "${WORKER_WORKTREE_PATH:-}" "${WORKER_NO_EXIT_PUSH:-}" "${WORKER_GITHUB_LOGIN:-}" "$*" "${AIDEVOPS_HEADLESS_OUTCOME_FILE:-}" "${AIDEVOPS_HEADLESS_OUTCOME_ID:-}" >>"${GH_LOG}"
printf '%s|%s|%s\n' "${AIDEVOPS_RUNTIME_VERIFY_KIND:-}" "${AIDEVOPS_RUNTIME_VERIFY_DISPATCH:-}" "${WORKER_REPO_SLUG:-}" >>"${GH_LOG}.verify-env"
if [[ "$*" == *"--detach"* ]]; then
	sleep "${TEST_WORKER_SLEEP_SECONDS:-2}" >/dev/null 2>&1 &
	printf 'Dispatched PID: %s\n' "$!"
	exit 0
fi
sleep "${TEST_WORKER_SLEEP_SECONDS:-2}"
EOF
	chmod +x "${TEST_ROOT}/bin/headless-runtime-helper.sh"
	export AIDEVOPS_HEADLESS_RUNTIME_HELPER="${TEST_ROOT}/bin/headless-runtime-helper.sh"
	cat >"${TEST_ROOT}/bin/worktree-helper.sh" <<'EOF'
#!/usr/bin/env bash
action="${1:-}"
shift || true
case "$action" in
add)
	branch="${1:-}"
	path="${2:-}"
	if [[ "${TEST_WORKTREE_ADD_FAIL:-0}" == "capacity" ]]; then
		printf 'Error: Refusing to create a worktree because filesystem capacity is unsafe\n' >&2
		exit 1
	fi
	if [[ "${TEST_WORKTREE_ADD_FAIL:-0}" == "1" ]]; then
		printf 'worktree add failed %s %s\n' "$branch" "$path" >>"${GH_LOG}"
		exit 1
	fi
	shift 2
	base=""
	while [[ $# -gt 0 ]]; do
		case "$1" in
		--base)
			base="${2:-}"
			shift 2
			;;
		*) shift ;;
		esac
	done
	printf 'worktree add %s %s %s %s\n' "$branch" "$path" "$base" "${AIDEVOPS_WORKTREE_BASE_DIR:-}" >>"${GH_LOG}"
	mkdir -p "$path"
	;;
remove)
	path="${1:-}"
	printf 'worktree remove %s\n' "$path" >>"${GH_LOG}"
	rm -rf "$path"
	;;
*) exit 1 ;;
esac
EOF
	chmod +x "${TEST_ROOT}/bin/worktree-helper.sh"
	export AIDEVOPS_WORKTREE_HELPER="${TEST_ROOT}/bin/worktree-helper.sh"
	printf 'Original issue body.\n' >"${TEST_ROOT}/issue-body.txt"
	write_gh_mock
	return 0
}


teardown_test_env() {
	if [[ -n "$TEST_ROOT" && -d "$TEST_ROOT" ]]; then
		local state_file="" worker_pid="" worker_start="" worker_status=""
		while IFS= read -r state_file; do
			worker_pid=$(jq -r '.pid // empty' "$state_file" 2>/dev/null) || worker_pid=""
			worker_start=$(jq -r '.pid_start // empty' "$state_file" 2>/dev/null) || worker_start=""
			worker_status=$(jq -r '.status // empty' "$state_file" 2>/dev/null) || worker_status=""
			if [[ "$worker_status" == "dispatched" && "$worker_pid" =~ ^[0-9]+$ && "$worker_pid" != "$$" ]] \
				&& declare -F _ci_repair_pid_is_live >/dev/null 2>&1 \
				&& _ci_repair_pid_is_live "$worker_pid" "$worker_start"; then
				kill "$worker_pid" 2>/dev/null || true
				wait "$worker_pid" 2>/dev/null || true
			fi
		done < <(find "${AIDEVOPS_CI_REPAIR_STATE_DIR:-$TEST_ROOT}" -name state.json -type f 2>/dev/null)
		rm -rf "$TEST_ROOT"
	fi
	return 0
}

extract_function() {
	local fn_name="$1"
	local source_file="$2"
	awk -v name="$fn_name" '
		$0 ~ "^" name "\\(\\) \\{" { capture = 1 }
		capture { print }
		capture && /^}$/ { capture = 0; exit }
	' "$source_file"
	return 0
}

extract_feedback_function() {
	local fn_name="$1"
	local fn_src=""
	fn_src=$(extract_function "$fn_name" "$FEEDBACK_CI_REPAIR_SCRIPT")
	[[ -n "$fn_src" ]] || fn_src=$(extract_function "$fn_name" "$FEEDBACK_REVIEW_SCRIPT")
	printf '%s' "$fn_src"
	return 0
}

extract_merge_gate_functions() {
	local source_file="$1"
	local fn_name=""
	for fn_name in _pm_gate_review_mode _pm_gate_author_trust \
		_pm_gate_route_ineligible_author _pm_gate_repository_and_issue \
		_pm_gate_origin_authority _pm_gate_review_bot _check_pr_merge_gates; do
		extract_function "$fn_name" "$source_file"
	done
	# GH#38042: _check_pr_merge_gates fails closed without the provenance gate.
	extract_function _pm_gate_unlabeled_worker_branch "${source_file%/*}/pulse-merge-partial-continuation.sh"
	return 0
}

extract_process_stage_functions() {
	local source_file="$1"
	local fn_name=""
	for fn_name in _pmp_stage_parse_and_validate _pmp_stage_handle_conflict \
		_pmp_stage_review_and_gates _pmp_stage_required_checks _pmp_stage_pre_merge \
		_pmp_route_preflight_ci_failures _pmp_active_checks_allow_native_defer \
		_pmp_admin_final_gate_or_route _pmp_stage_admin_merge _pmp_stage_ruleset_fallback _pmp_stage_finalize_merge; do
		extract_function "$fn_name" "$source_file"
	done
	return 0
}

define_ci_drift_helpers() {
	DRIFT_NAMES="Lint"
	DRIFT_NAMES_RC=0
	DRIFT_PENDING_RC=1
	# shellcheck source=../pulse-merge-ci-drift-ledger.sh
	source "${SCRIPT_DIR}/../pulse-merge-ci-drift-ledger.sh"
	_required_checks_terminal_failure_names() {
		printf '%s\n' "$DRIFT_NAMES"
		return "$DRIFT_NAMES_RC"
	}
	_check_required_checks_have_pending_or_in_progress() { return "$DRIFT_PENDING_RC"; }
	return 0
}

# Production dependencies of the extracted review gate since GH#35867.
define_review_gate_stubs() {
	# pulse-merge.sh load-time global read by the extracted review gate.
	_PULSE_MERGE_DIR="${SCRIPT_DIR}/.."
	# Latest state-changing reviews read by the review gate. Default: one trusted
	# human change request, so routing cases exercise the trust-gated route.
	# Bot-only cases override it and expect one advisory dismissal.
	ACTIVE_CHANGE_REQUESTS_JSON='[{"id":1,"state":"CHANGES_REQUESTED","submitted_at":"2026-08-03T00:00:00Z","user":{"login":"maintainer","type":"User"},"author_association":"OWNER"}]'
	# Stub the review reader, but fail closed if production renames or removes it.
	[[ -n "$(extract_function _review_feedback_active_change_requests "$FEEDBACK_REVIEW_SCRIPT")" ]] || return 1
	_review_feedback_active_change_requests() { local pr_number="$1" repo_slug="$2"; [[ -n "$pr_number$repo_slug" ]]; printf '%s\n' "$ACTIVE_CHANGE_REQUESTS_JSON"; return 0; }
	cat >"${TEST_ROOT}/bin/review-bot-gate-helper.sh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${TEST_ROOT}/advisory-dismiss.log"
EOF
	chmod +x "${TEST_ROOT}/bin/review-bot-gate-helper.sh"
	AIDEVOPS_REVIEW_BOT_GATE_HELPER="${TEST_ROOT}/bin/review-bot-gate-helper.sh"
	return 0
}

define_process_helper() {
	local fn_src="" process_stage_src="" repair_helper_src="" review_gate_src=""
	define_ci_drift_helpers
	define_review_gate_stubs || return 1
	review_gate_src=$(extract_function _review_routing_deferred_for_owner_or_head "$MERGE_SCRIPT"; extract_function _handle_changes_requested_review_gate "$MERGE_SCRIPT")
	repair_helper_src=$(extract_function _handle_review_blocked_ci_repair "$PROCESS_SCRIPT")
	process_stage_src=$(extract_process_stage_functions "$MERGE_SCRIPT")
	fn_src=$(extract_function _process_single_ready_pr "$MERGE_SCRIPT")
	[[ -n "$review_gate_src" && -n "$repair_helper_src" && -n "$process_stage_src" && -n "$fn_src" ]] || return 1

	_OW_LABEL_PAT=",origin:worker,"
	PULSE_MERGE_BOOL_TRUE="true"
	PULSE_REVIEW_EVIDENCE_SCHEMA="aidevops.review-gate-evidence/v1"
	PULSE_REVIEW_REMEDIATION_REPEAT_EXHAUSTED="repeat_exhausted"
	PULSE_REVIEW_REMEDIATION_DEFERRED="deferred"
	PULSE_UNKNOWN_STATE="UNKNOWN"
	PULSE_MERGE_CLOSE_CONFLICTING=false
	DRY_RUN=0
	GATE_CALLS=0
	GATE_REVIEW_ARG=""
	GATE_REVIEW_MODE=""
	RESOLVE_CALLS=0
	ROUTE_CALLS=0
	ROUTE_ARGS=""
	ROUTE_LABELS=""
	ROUTE_EVIDENCE=""
	PR_REQUIRED_CHECKS_RC=1
	REBASE_RETRY_RC=1
	REBASE_RETRY_CALLS=0
	REBASE_RETRY_POLICY=""
	DUPLICATE_CLOSE_RC=1
	DUPLICATE_CLOSE_CALLS=0
	PREFLIGHT_RC=0
	PREFLIGHT_EVIDENCE="[]"
	PREFLIGHT_KIND=""
	PMRC_BLOCKER_CHECKS_ACTIVE="checks_active"
	REQUIRED_PASSING_RC=1
	NATIVE_AUTO_RC=0
	REFRESHED_MERGEABLE="UNKNOWN"
	REFRESHED_REVIEW_DECISION="NONE"
	REVIEW_REFRESH_CALLS=0

	_resolve_pr_mergeable_status() { local pr_number="$1" repo_slug="$2" mergeable="$3"; [[ -n "$pr_number$repo_slug$mergeable" ]]; RESOLVE_CALLS=$((RESOLVE_CALLS + 1)); return 0; }
	_pmp_refresh_unknown_mergeable_state_into() { local dest_var="$1" pr_number="$2" repo_slug="$3" mergeable="$4"; [[ -n "$pr_number$repo_slug$mergeable" ]]; printf -v "$dest_var" '%s' "$REFRESHED_MERGEABLE"; return 0; }
	_pmp_normalize_pr_lifecycle_state_into() { local dest_var="$1"; local raw_state="$2"; local normalized_state=""; case "$raw_state" in [Oo][Pp][Ee][Nn]) normalized_state="OPEN" ;; [Cc][Ll][Oo][Ss][Ee][Dd]) normalized_state="CLOSED" ;; [Mm][Ee][Rr][Gg][Ee][Dd]) normalized_state="MERGED" ;; *) normalized_state="$raw_state" ;; esac; printf -v "$dest_var" '%s' "$normalized_state"; return 0; }
	_pmp_normalize_review_decision_into() { local dest_var="$1" raw_decision="$2" normalized_decision=""; case "$raw_decision" in CHANGES_REQUESTED|APPROVED|REVIEW_REQUIRED|NONE) normalized_decision="$raw_decision" ;; ''|null|NULL|UNKNOWN|unknown) normalized_decision="UNKNOWN" ;; *) normalized_decision="$raw_decision" ;; esac; printf -v "$dest_var" '%s' "$normalized_decision"; return 0; }
	_pmp_review_decision_is_unknown() { local raw_decision="$1" _test_normalized_decision=""; _pmp_normalize_review_decision_into _test_normalized_decision "$raw_decision"; [[ "$_test_normalized_decision" == "UNKNOWN" ]]; return $?; }
	_pmp_refresh_unknown_review_decision_into() { local dest_var="$1" pr_number="$2" repo_slug="$3" review_decision="$4"; [[ -n "$pr_number$repo_slug$review_decision" ]]; REVIEW_REFRESH_CALLS=$((REVIEW_REFRESH_CALLS + 1)); printf -v "$dest_var" '%s' "$REFRESHED_REVIEW_DECISION"; return 0; }
	_extract_linked_issue() { local pr_number="$1" repo_slug="$2"; [[ -n "$pr_number$repo_slug" ]]; printf '42\n'; return 0; }
	_check_pr_merge_gates() { local pr_number="$1" repo_slug="$2" pr_author="$3" pr_review="$4" linked_issue="$5" review_mode="${8:-merge}"; [[ -n "$pr_number$repo_slug$pr_author$pr_review$linked_issue" ]]; GATE_CALLS=$((GATE_CALLS + 1)); GATE_REVIEW_ARG="$pr_review"; GATE_REVIEW_MODE="$review_mode"; return 0; }
	_pr_required_checks_pass() { local pr_number="$1" repo_slug="$2"; [[ -n "$pr_number$repo_slug" ]]; if [[ "$PR_REQUIRED_CHECKS_RC" -eq 0 ]]; then return 0; fi; return 1; }
	manual_release_hold_check() { return 0; }
	cloudron_release_merge_guard() { return 0; }
	_check_required_checks_passing() { local repo_slug="$1" pr_number="$2"; [[ -n "$repo_slug$pr_number" ]]; return "$REQUIRED_PASSING_RC"; }
	_is_trusted_dependabot_update_pr() { local pr_number="$1" repo_slug="$2" pr_author="$3"; [[ -n "$pr_number$repo_slug$pr_author" ]]; return 1; }
	_trusted_dependabot_non_review_checks_green() { local pr_number="$1" repo_slug="$2" pr_obj="$3"; [[ -n "$pr_number$repo_slug$pr_obj" ]]; return 1; }
	_attempt_pr_ci_rebase_retry() { local pr_number="$1" repo_slug="$2" rebase_policy="${5:-standard}"; [[ -n "$pr_number$repo_slug" ]]; REBASE_RETRY_CALLS=$((REBASE_RETRY_CALLS + 1)); REBASE_RETRY_POLICY="$rebase_policy"; return "$REBASE_RETRY_RC"; }
	_pm_close_superseded_duplicate_pr_if_issue_solved() { local pr_number="$1" repo_slug="$2" linked_issue="$3" pr_labels="$4"; [[ -n "$pr_number$repo_slug$linked_issue$pr_labels" ]]; DUPLICATE_CLOSE_CALLS=$((DUPLICATE_CLOSE_CALLS + 1)); return "$DUPLICATE_CLOSE_RC"; }
	_route_pr_to_fix_worker() { local pr_number="$1" repo_slug="$2" linked_issue="$3" mode="$4" pr_labels="${5:-}" checks_json="${9:-}"; ROUTE_CALLS=$((ROUTE_CALLS + 1)); ROUTE_ARGS="${pr_number}|${repo_slug}|${linked_issue}|${mode}"; ROUTE_LABELS="$pr_labels"; ROUTE_EVIDENCE="$checks_json"; return 0; }
	_attempt_pr_update_branch() { return 1; }
	_attempt_existing_auto_merge_behind_update_branch() { return 1; }
	_attempt_green_behind_update_branch() { return 1; }
	approve_collaborator_pr() { return 0; }
	_check_ruleset_required_reviews_passing() { return 0; }
	_extract_merge_summary() { printf 'test summary'; return 0; }
	_retarget_stacked_children() { return 0; }
	_pulse_merge_admin_safety_check() { return 0; }
	_set_native_auto_merge_or_skip() { return "$NATIVE_AUTO_RC"; }
	_pulse_merge_changes_requested_thread_remediation_first_enabled() { return 1; }
	_pulse_merge_preflight_snapshot_gate() { _PULSE_MERGE_PREFLIGHT_BLOCKING_CHECKS_JSON="$PREFLIGHT_EVIDENCE"; _PULSE_MERGE_PREFLIGHT_BLOCKER_KIND="$PREFLIGHT_KIND"; return "$PREFLIGHT_RC"; }
	_pulse_merge_final_trust_gate() { _PULSE_FINAL_REQUIRES_SYNCHRONOUS_MERGE=0; _PULSE_MERGE_PREFLIGHT_BLOCKING_CHECKS_JSON="$PREFLIGHT_EVIDENCE"; return "$PREFLIGHT_RC"; }
	_pulse_is_trusted_issue_sync_pr() { return 1; }
	_pmp_approve_issue_sync_action_required_runs() { return 0; }
	# The extracted merge-gate function calls this shared fence directly. Keep
	# the harness deterministic while still validating that the dependency is
	# present rather than allowing a command-not-found false green.
	_interactive_claim_fence_blocks_merge() { return 1; }
	# Keep extracted-function tests fail-closed when a production dependency is
	# renamed, removed, or forgotten by the harness.
	_require_merge_gate_dependencies() {
		declare -F _interactive_claim_fence_blocks_merge >/dev/null 2>&1 || return 1
		return 0
	}
	_require_merge_gate_dependencies || return 1
	_pulse_merge_maybe_dispatch_preflight_remediation() { return 0; }
	_close_conflicting_pr() { return 0; }
	_pmp_is_protected_release_pr() { return 1; }
	_pmp_normalize_mergeable_state_into() { return 0; }
	gh_pr_view() { gh pr view "$@"; return $?; }
	printf -v PR_OBJECT '%s' '{"number":100,"state":"OPEN","mergeable":"MERGEABLE","reviewDecision":"","author":{"login":"worker-bot"},"title":"t1: fix"}'

	# shellcheck disable=SC1090
	eval "$review_gate_src"
	# shellcheck disable=SC1090
	eval "$repair_helper_src"
	# shellcheck disable=SC1090
	eval "$process_stage_src"
	# shellcheck disable=SC1090
	eval "$fn_src"
	return 0
}

define_feedback_helpers() {
	local fns=(
		_pmf_gh_read _build_ci_feedback_section
		_append_feedback_to_issue
		_transition_issue_for_redispatch
		_ci_repair_outcome_id
		_ci_repair_write_state
		_ci_repair_outcome_file
		_ci_repair_outcome_value
		_ci_repair_sanitize_outcome_value
		_ci_repair_project_state_failure
		_ci_repair_project_outcome
		_ci_repair_archive_attempt
		_ci_repair_attempt_summary
		_ci_repair_process_start
		_ci_repair_pid_is_live
		_ci_repair_publish_lock_owner
		_ci_repair_lock_is_stale
		_ci_repair_claim_dir_is_active
		_ci_repair_status_preparing
		_ci_repair_status_worktree_failed
		_ci_repair_reason_capacity
		_ci_repair_add_worktree
		_ci_repair_stale_next_attempt
		_ci_repair_record_launch_failure
		_ci_repair_status_dispatched
		_ci_repair_result_active
		_ci_repair_result_exhausted
		_ci_repair_result_retryable
		_ci_repair_claim_next_attempt
		_ci_repair_latest_archive
		_ci_repair_prepare_attempt
		_ci_repair_adopt_live_session
		_ci_repair_claim_lease _ci_repair_record_worktree_failure _ci_repair_fetch_pr_head
		_ci_repair_fetched_tip_is_head _ci_repair_create_worktree
		_ci_repair_session_identity
		_ci_repair_resolve_runner_login
		_ci_repair_launch_worker
		_ci_repair_write_prompt
		_ci_repair_legacy_lease_is_active
		_ci_repair_hash_text
		_ci_repair_session_key
		_ci_repair_pr_loop_lease_is_active
		_ci_repair_sibling_state_is_active
		_ci_repair_other_pr_worker_active
		_dispatch_ci_repair_session
		_review_feedback_preserve_linkage
		_route_ci_repair_fallback
	)
	local fn fn_src
	cat >"${TEST_ROOT}/bin/git" <<'EOF'
#!/usr/bin/env bash
if [[ "$*" == *"cat-file -e"* ]]; then
	exit 0
fi
if [[ "$*" == *"rev-parse HEAD"* ]]; then
	printf '%s\n' "${TEST_PR_HEAD_SHA}"
	exit 0
fi
exit 0
EOF
	chmod +x "${TEST_ROOT}/bin/git"
	gh_issue_edit_safe() { gh issue edit "$@"; return $?; }
	_pmrc_rerun_infrastructure_check() { local repo_slug="$1"; local pr_number="$2"; local check_name="$3"; local check_url="$4"; printf '%s|%s|%s|%s\n' "$repo_slug" "$pr_number" "$check_name" "$check_url" >>"${TEST_ROOT}/infra-rerun-calls.log"; return 0; }
	_emit_ci_failure_guidance_blocks() { return 0; }
	_classify_ci_failures_by_pattern() { local failing_names="$1"; printf '%s' "$failing_names" >"${TEST_ROOT}/classified-names.txt"; return 0; }
	_pulse_merge_repo_path_for_slug() { local repo_slug="$1"; [[ -n "$repo_slug" ]]; printf '%s\n' "${TEST_ROOT}/repo"; return 0; }
	_is_process_alive_and_matches() { local process_pid="$1"; local process_pattern="$2"; local stored_hash="$3"; [[ -n "$process_pattern" || -n "$stored_hash" ]]; kill -0 "$process_pid" 2>/dev/null; return $?; }
	_file_mtime_epoch() { local file_path="$1"; [[ -e "$file_path" ]] || return 1; date +%s; return 0; }
	define_required_check_mocks
	for fn in "${fns[@]}"; do
		fn_src=$(extract_feedback_function "$fn")
		[[ -n "$fn_src" ]] || return 1
		# shellcheck disable=SC1090
		eval "$fn_src"
	done
	define_ci_dispatch_helpers || return 1
	_load_feedback_finalizer
	return 0
}

define_required_check_mocks() {
	_required_contexts_for_default_branch() {
		local repo_slug="$1"
		[[ -n "$repo_slug" ]] || return 1
		printf '%s\n' "$TEST_MERGE_REQUIRED_CONTEXTS"
		return "$TEST_MERGE_REQUIRED_RC"
	}
	gh_pr_checks_exact_json() {
		local repo_slug="$1" pr_number="$2" selection_mode="$3"
		printf 'exact-checks %s %s %s\n' "$repo_slug" "$pr_number" "$selection_mode" >>"$GH_LOG"
		case "${TEST_CHECK_SCENARIO:-terminal_failure}" in
		merge_required_subset)
			if [[ "$selection_mode" == "all" ]]; then
				printf '%s\n' "$TEST_ALL_CHECKS"
				return "$TEST_ALL_CHECKS_RC"
			fi
			printf '%s\n' '[{"name":"maintainer-gate","bucket":"pass","state":"SUCCESS","link":""}]'
			return 0
			;;
		qlty_quota) printf '%s\n' "$TEST_QLTY_CHECKS"; return 1 ;;
		nonrequired_baseline)
			if [[ "$selection_mode" == "all" ]]; then
				printf '%s\n' '[{"name":"Qlty Smell Threshold","bucket":"fail","state":"FAILURE","link":"https://github.com/owner/repo/actions/runs/125/job/791"},{"name":"Qlty Smell Regression","bucket":"pass","state":"SUCCESS","conclusion":"success","link":"https://github.com/owner/repo/actions/runs/125/job/792"}]'
			else
				printf '%s\n' '[{"name":"Lint","bucket":"fail","state":"FAILURE","link":"https://github.com/owner/repo/actions/runs/123/job/456"}]'
			fi
			return 1
			;;
		pending_only)
			printf '%s\n' '[{"name":"Lint","bucket":"pending","state":"IN_PROGRESS","link":""}]'
			return 8
			;;
		mixed_pending_pass)
			printf '%s\n' '[{"name":"Lint","bucket":"pending","state":"QUEUED","link":""},{"name":"Unit","bucket":"pass","state":"SUCCESS","link":""}]'
			return 8
			;;
		advisory_failure)
			printf "%s\n" "no required checks reported on the 'feature/repair' branch" >&2
			return 1
			;;
		*)
			printf '%s\n' '[{"name":"Lint","bucket":"fail","state":"FAILURE","link":"https://github.com/owner/repo/actions/runs/123/job/456"}]'
			return 1
			;;
		esac
	}
	return 0
}

define_ci_dispatch_helpers() {
	local fns=(
		_ci_check_url_has_infra_failure_log
		_ci_check_url_has_billing_block
		_ci_actionable_failed_checks_markdown
		_ci_check_evidence_role
		_ci_filter_nonrequired_baseline_evidence
		_ci_filter_qlty_quota_evidence
		_ci_terminal_failed_check_results
		_ci_merge_check_sets
		_ci_repair_resolve_contexts
		_ci_repair_required_checks_json
		_ci_repair_checks_for_dispatch
		_ci_repair_launch_labels_refuse
		_dispatch_ci_fix_worker
	)
	local fn fn_src=""
	for fn in "${fns[@]}"; do
		fn_src=$(extract_function "$fn" "$FEEDBACK_CI_REPAIR_SCRIPT")
		[[ -n "$fn_src" ]] || return 1
		# shellcheck disable=SC1090
		eval "$fn_src"
	done
	fn_src=$(extract_function _pmrc_repo_has_qlty_credit_limit "${SCRIPT_DIR}/../pulse-merge-required-checks.sh")
	[[ -n "$fn_src" ]] || return 1
	eval "$fn_src"
	unset _CI_INFRA_SIGNATURE_LIB_LOADED
	# shellcheck source=../ci-infra-signature-lib.sh
	source "${FEEDBACK_CI_REPAIR_SCRIPT%/*}/ci-infra-signature-lib.sh" || return 1
	return 0
}

_load_feedback_finalizer() {
	unset _PULSE_MERGE_FEEDBACK_FINALIZER_LOADED
	# shellcheck disable=SC1090
	source "$FINALIZER_SCRIPT"
	# Local ownership is covered by test-integration-recovery.sh; this fixture
	# exercises real remote owner checks against the mock GitHub issue/comments.
	_interactive_claim_fence_blocks_dispatch() { return 1; }
	# No live worker dispatch lease on the linked issue (GH#35939).
	_feedback_route_worker_lease_allows() { return 0; }
	return 0
}

test_red_pr_passes_gates_before_repair_route() {
	setup_test_env
	define_process_helper || { print_result "defines process helper" 1 "could not extract _process_single_ready_pr"; teardown_test_env; return 0; }

	_process_single_ready_pr "owner/repo" "$PR_OBJECT" || true

	if [[ "$GATE_CALLS" -ne 1 ]]; then
		print_result "red PR runs merge gates before CI repair routing" 1 "Expected 1 gate call, got ${GATE_CALLS}"
	elif [[ "$ROUTE_CALLS" -ne 1 || "$ROUTE_ARGS" != "100|owner/repo|42|ci" ]]; then
		print_result "red PR routes one CI repair after gates pass" 1 "route_calls=${ROUTE_CALLS}, route_args=${ROUTE_ARGS}"
	else
		print_result "red PR passes gates then routes exactly one CI repair" 0
	fi
	teardown_test_env
	return 0
}

test_rebase_success_defers_ci_repair_route() {
	setup_test_env
	define_process_helper || { print_result "defines process helper for rebase deferral" 1 "could not extract _process_single_ready_pr"; teardown_test_env; return 0; }

	local rc=0
	REBASE_RETRY_RC=0
	_process_single_ready_pr "owner/repo" "$PR_OBJECT" || rc=$?

	if [[ "$rc" -ne 1 ]]; then
		print_result "successful CI-drift rebase defers CI repair routing" 1 "Expected skip return 1, got ${rc}"
	elif [[ "$GATE_CALLS" -ne 1 ]]; then
		print_result "successful CI-drift rebase defers CI repair routing" 1 "gate_calls=${GATE_CALLS}"
	elif [[ "$ROUTE_CALLS" -ne 0 ]]; then
		print_result "successful CI-drift rebase defers CI repair routing" 1 "route_calls=${ROUTE_CALLS}, route_args=${ROUTE_ARGS}"
	else
		print_result "successful CI-drift rebase defers CI repair routing" 0
	fi
	teardown_test_env
	return 0
}

test_ci_drift_ledger_routing() {
	local scenario="" signature="" expected_rebases=0 expected_routes=0
	for scenario in absent different repeat same_head pending dry unknown expired corrupt; do
		setup_test_env
		define_process_helper || return 1
		local pr_number=100 repo_slug="owner/repo" pr_labels="origin:worker"
		local timing_prefix="" pr_head_ref_oid="new-head" pr_base_ref_name="main"
		local linked_issue=42 pr_updated_at="" pr_author="worker-bot" pr_obj="{}"
		REBASE_RETRY_RC=0
		signature=$(printf 'Lint\n' | shasum -a 256 | cut -d ' ' -f 1)
		if [[ "$scenario" != absent ]]; then
			_ci_drift_ledger_record "$repo_slug" "$pr_number" "old-head" "$signature"
		fi
		expected_rebases=1 expected_routes=0
		case "$scenario" in
		different) DRIFT_NAMES="Unit" ;;
		repeat) expected_rebases=0 expected_routes=1 ;;
		same_head) pr_head_ref_oid="old-head" ;;
		pending)
			DRIFT_PENDING_RC=0
			expected_rebases=0
			;;
		dry)
			DRY_RUN=1
			expected_rebases=0
			;;
		unknown) DRIFT_NAMES_RC=1 ;;
		expired) printf '%s\t%s\told-head\t1\n' "${repo_slug}#${pr_number}" "$signature" >"${AIDEVOPS_HEADLESS_RUNTIME_DIR}/ci-drift-ledger.tsv" ;;
		corrupt) printf 'invalid\n' >"${AIDEVOPS_HEADLESS_RUNTIME_DIR}/ci-drift-ledger.tsv" ;;
		esac
		_pmp_stage_required_checks || true
		if [[ "$REBASE_RETRY_CALLS" != "$expected_rebases" || "$ROUTE_CALLS" != "$expected_routes" ]]; then
			print_result "CI-drift ledger: ${scenario}" 1 "rebase=${REBASE_RETRY_CALLS}, route=${ROUTE_CALLS}"
		elif [[ "$expected_rebases" == 1 && "$scenario" != unknown ]] && ! _ci_drift_ledger_should_skip "$repo_slug" "$pr_number" "next-head" "$(printf '%s\n' "$DRIFT_NAMES" | shasum -a 256 | cut -d ' ' -f 1)"; then
			print_result "CI-drift ledger: ${scenario}" 1 "successful rebase not recorded"
		elif [[ "$scenario" == repeat ]] && ! grep -q 'same failing required contexts (Lint)' "$LOGFILE"; then
			print_result "CI-drift ledger: ${scenario}" 1 "missing context diagnostic"
		elif [[ "$scenario" == unknown ]] && ! grep -q 'classification unavailable' "$LOGFILE"; then
			print_result "CI-drift ledger: ${scenario}" 1 "missing fail-open diagnostic"
		else
			print_result "CI-drift ledger: ${scenario}" 0
		fi
		teardown_test_env
	done
	return 0
}

test_ci_drift_unavailable_classification() {
	local rebase_rc=0 stage_rc=0
	for rebase_rc in 0 1; do
		setup_test_env
		define_process_helper || return 1
		local pr_number=100 repo_slug="owner/repo" pr_labels="origin:worker"
		local timing_prefix="" pr_head_ref_oid="unknown-head" pr_base_ref_name="main"
		local linked_issue=42 pr_updated_at="" pr_author="worker-bot" pr_obj="{}"
		DRIFT_NAMES_RC=1
		REBASE_RETRY_RC="$rebase_rc"
		_pmp_stage_required_checks || true
		stage_rc=0
		_pmp_stage_required_checks || stage_rc=$?
		if [[ "$REBASE_RETRY_CALLS" != 1 || "$ROUTE_CALLS" != 0 || "$stage_rc" != 1 ]]; then
			print_result "unavailable classification bounds same-head attempts (rebase rc=${rebase_rc})" 1 "rebase=${REBASE_RETRY_CALLS}, route=${ROUTE_CALLS}, rc=${stage_rc}"
		elif ! grep -q 'deferring without rebase or CI fix-worker routing' "$LOGFILE"; then
			print_result "unavailable classification bounds same-head attempts (rebase rc=${rebase_rc})" 1 "missing skip diagnostic"
		else
			print_result "unavailable classification bounds same-head attempts (rebase rc=${rebase_rc})" 0
		fi
		pr_head_ref_oid="changed-head"
		_pmp_stage_required_checks || true
		if [[ "$REBASE_RETRY_CALLS" != 2 || "$ROUTE_CALLS" != 0 ]]; then
			print_result "unavailable classification allows a changed head (rebase rc=${rebase_rc})" 1 "rebase=${REBASE_RETRY_CALLS}, route=${ROUTE_CALLS}"
		else
			print_result "unavailable classification allows a changed head (rebase rc=${rebase_rc})" 0
		fi
		DRIFT_NAMES_RC=0
		REBASE_RETRY_RC=1
		_pmp_stage_required_checks || true
		if [[ "$REBASE_RETRY_CALLS" != 3 || "$ROUTE_CALLS" != 1 ]]; then
			print_result "recovered classification routes known failures (rebase rc=${rebase_rc})" 1 "rebase=${REBASE_RETRY_CALLS}, route=${ROUTE_CALLS}"
		else
			print_result "recovered classification routes known failures (rebase rc=${rebase_rc})" 0
		fi
		teardown_test_env
	done
	return 0
}

test_ci_drift_context_names() {
	setup_test_env
	local fn_src="" names=""
	fn_src=$(extract_function _required_checks_terminal_failure_names "${SCRIPT_DIR}/../pulse-merge-required-checks.sh")
	eval "$fn_src"
	_required_contexts_for_default_branch() {
		printf 'Unit\nLint\nPending\nMissing\n'
		return 0
	}
	# GH#42763: base-aware resolver wraps the stubbed context lookup.
	_pmrc_pr_base_required_contexts() {
		_required_contexts_for_default_branch "$1"
		return $?
	}
	gh_pr_check_runs_rest() {
		printf '%s\n' '[{"name":"Lint","conclusion":"success"},{"name":"Unit","conclusion":"timed_out"},{"name":"Lint","conclusion":"failure"},{"name":"Pending","status":"in_progress","conclusion":null},{"name":"Advisory","conclusion":"failure"}]'
		return 0
	}
	names=$(_required_checks_terminal_failure_names "owner/repo" 100 "head")
	if [[ "$names" == $'Lint\nUnit' ]]; then
		print_result "CI-drift names sorted, required-only, terminal-only, latest result" 0
	else
		print_result "CI-drift names sorted, required-only, terminal-only, latest result" 1 "$names"
	fi
	gh_pr_check_runs_rest() {
		printf 'null\n'
		return 0
	}
	if _required_checks_terminal_failure_names "owner/repo" 100 "head" 2>/dev/null; then
		print_result "CI-drift invalid rollup is unclassifiable" 1
	else
		print_result "CI-drift invalid rollup is unclassifiable" 0
	fi
	teardown_test_env
	return 0
}

test_converged_changes_requested_prefers_strict_rebase_before_ci_repair() {
	setup_test_env
	define_process_helper || { print_result "defines process helper for review-repair rebase" 1 "could not extract _process_single_ready_pr or review gate"; teardown_test_env; return 0; }
	_pulse_merge_changes_requested_thread_remediation_first_enabled() { return 0; }
	_pulse_merge_dispatch_review_thread_remediation() { _PULSE_MERGE_REMEDIATION_OUTCOME="converged"; return 0; }

	local pr_object rc=0
	REBASE_RETRY_RC=0
	DUPLICATE_CLOSE_RC=0
	printf -v pr_object '%s' '{"number":558,"state":"OPEN","mergeable":"MERGEABLE","reviewDecision":"CHANGES_REQUESTED","author":{"login":"worker-bot"},"title":"GH#503: repair drift","updatedAt":"2026-08-03T00:00:00Z","headRefOid":"sha558","headRefName":"fix/review-repair","baseRefName":"main","labels":[{"name":"origin:worker"},{"name":"status:in-review"}],"isDraft":false}'
	_process_single_ready_pr "owner/repo" "$pr_object" || rc=$?

	if [[ "$rc" -ne 1 ]]; then
		print_result "converged CHANGES_REQUESTED runs strict rebase only" 1 "Expected skip return 1, got ${rc}"
	elif [[ "$GATE_CALLS" -ne 1 || "$GATE_REVIEW_ARG" != "CHANGES_REQUESTED" || "$GATE_REVIEW_MODE" != "ci-repair-only" ]]; then
		print_result "converged CHANGES_REQUESTED runs strict rebase only" 1 "gate_calls=${GATE_CALLS}, gate_review=${GATE_REVIEW_ARG}, gate_mode=${GATE_REVIEW_MODE}"
	elif [[ "$REBASE_RETRY_CALLS" -ne 1 || "$REBASE_RETRY_POLICY" != "review-repair" ]]; then
		print_result "converged CHANGES_REQUESTED runs strict rebase only" 1 "rebase_calls=${REBASE_RETRY_CALLS}, policy=${REBASE_RETRY_POLICY}"
	elif [[ "$DUPLICATE_CLOSE_CALLS" -ne 0 ]]; then
		print_result "converged CHANGES_REQUESTED runs strict rebase only" 1 "duplicate_close_calls=${DUPLICATE_CLOSE_CALLS}"
	elif [[ "$ROUTE_CALLS" -ne 0 ]]; then
		print_result "converged CHANGES_REQUESTED runs strict rebase only" 1 "route_calls=${ROUTE_CALLS}, route_args=${ROUTE_ARGS}"
	else
		print_result "converged CHANGES_REQUESTED prefers trust-gated strict rebase before CI repair" 0
	fi
	teardown_test_env
	return 0
}

test_converged_changes_requested_routes_terminal_ci_after_rebase_noop() {
	setup_test_env
	define_process_helper || { print_result "defines process helper for review-blocked CI repair" 1 "could not extract repair helpers"; teardown_test_env; return 0; }
	_pulse_merge_changes_requested_thread_remediation_first_enabled() { return 0; }
	_pulse_merge_dispatch_review_thread_remediation() { _PULSE_MERGE_REMEDIATION_OUTCOME="converged"; return 0; }

	local pr_object rc=0
	PR_REQUIRED_CHECKS_RC=1
	REBASE_RETRY_RC=1
	printf -v pr_object '%s' '{"number":561,"state":"OPEN","mergeable":"MERGEABLE","reviewDecision":"CHANGES_REQUESTED","author":{"login":"worker-bot"},"title":"GH#505: repair terminal CI","updatedAt":"2026-08-03T00:00:00Z","headRefOid":"sha561","headRefName":"fix/review-ci","baseRefName":"main","labels":[{"name":"origin:worker"},{"name":"status:in-review"}],"isDraft":false}'
	_process_single_ready_pr "owner/repo" "$pr_object" || rc=$?

	if [[ "$rc" -ne 1 ]]; then
		print_result "converged CHANGES_REQUESTED routes terminal CI after rebase no-op" 1 "Expected skip return 1, got ${rc}"
	elif [[ "$GATE_REVIEW_MODE" != "ci-repair-only" || "$REBASE_RETRY_CALLS" -ne 1 ]]; then
		print_result "converged CHANGES_REQUESTED routes terminal CI after rebase no-op" 1 "gate_mode=${GATE_REVIEW_MODE}, rebase_calls=${REBASE_RETRY_CALLS}"
	elif [[ "$ROUTE_CALLS" -ne 1 || "$ROUTE_ARGS" != "561|owner/repo|42|ci" ]]; then
		print_result "converged CHANGES_REQUESTED routes terminal CI after rebase no-op" 1 "route_calls=${ROUTE_CALLS}, route_args=${ROUTE_ARGS}"
	else
		print_result "converged CHANGES_REQUESTED routes one trust-gated terminal CI repair" 0
	fi
	teardown_test_env
	return 0
}

test_converged_changes_requested_never_falls_through_to_merge() {
	setup_test_env
	define_process_helper || { print_result "defines process helper for review-repair merge block" 1 "could not extract _process_single_ready_pr or review gate"; teardown_test_env; return 0; }
	_pulse_merge_changes_requested_thread_remediation_first_enabled() { return 0; }
	_pulse_merge_dispatch_review_thread_remediation() { _PULSE_MERGE_REMEDIATION_OUTCOME="converged"; return 0; }

	local pr_object rc=0
	PR_REQUIRED_CHECKS_RC=0
	REBASE_RETRY_RC=1
	printf -v pr_object '%s' '{"number":559,"state":"OPEN","mergeable":"MERGEABLE","reviewDecision":"CHANGES_REQUESTED","author":{"login":"worker-bot"},"title":"GH#504: preserve review block","updatedAt":"2026-08-03T00:00:00Z","headRefOid":"sha559","headRefName":"fix/review-block","baseRefName":"main","labels":[{"name":"origin:worker"},{"name":"status:in-review"}],"isDraft":false}'
	_process_single_ready_pr "owner/repo" "$pr_object" || rc=$?

	if [[ "$rc" -ne 1 || "$REBASE_RETRY_CALLS" -ne 1 || "$ROUTE_CALLS" -ne 0 ]]; then
		print_result "converged CHANGES_REQUESTED never reaches merge" 1 "rc=${rc}, rebase_calls=${REBASE_RETRY_CALLS}, route_calls=${ROUTE_CALLS}"
	else
		print_result "converged CHANGES_REQUESTED remains blocking after repair-only no-op" 0
	fi
	teardown_test_env
	return 0
}

test_ci_rebase_only_gate_stops_before_review_bot_boundary() {
	setup_test_env
	# Closure validation has its own merge-contradiction harness.
	_gh_pr_merge_closure_check() { return 0; }
	define_process_helper || { print_result "defines repair-only gate helper" 1 "could not extract review gate"; teardown_test_env; return 0; }
	local gate_src="" gate_rc=0 review_bot_calls=0
	local old_agents_dir="${AGENTS_DIR:-}"
	gate_src=$(extract_merge_gate_functions "$MERGE_SCRIPT")
	if [[ -z "$gate_src" ]]; then
		print_result "repair-only gate stops before review-bot boundary" 1 "could not extract _check_pr_merge_gates"
		teardown_test_env
		return 0
	fi
	AGENTS_DIR="${TEST_ROOT}/agents"
	mkdir -p "${AGENTS_DIR}/scripts"
	: >"${AGENTS_DIR}/scripts/review-bot-gate-helper.sh"
	_is_collaborator_author() { _PULSE_AUTHOR_PERMISSION_VALUE="write"; return 0; }
	check_pr_modifies_workflows() { return 1; }
	_pm_issue_api() { local repo_slug="$1" issue_number="$2"; printf 'repos/%s/issues/%s\n' "$repo_slug" "$issue_number"; return 0; }
	gh() { return 0; }
	gh_pr_view() {
		if [[ "$*" == *"labels,isDraft"* ]]; then
			printf '%s\n' '{"labels":[{"name":"origin:worker"}],"isDraft":false}'
		else
			printf 'origin:worker\n'
		fi
		return 0
	}
	_attempt_worker_briefed_auto_merge() { return 0; }
	bash() { review_bot_calls=$((review_bot_calls + 1)); return 1; }
	# shellcheck disable=SC1090
	eval "$gate_src"

	_check_pr_merge_gates "560" "owner/repo" "worker-bot" "CHANGES_REQUESTED" "42" "origin:worker" "sha560" "ci-rebase-only" || gate_rc=$?
	unset -f bash gh gh_pr_view _is_collaborator_author check_pr_modifies_workflows \
		_pm_issue_api _attempt_worker_briefed_auto_merge _check_pr_merge_gates
	if [[ -n "$old_agents_dir" ]]; then
		AGENTS_DIR="$old_agents_dir"
	else
		unset AGENTS_DIR
	fi

	if [[ "$gate_rc" -ne 0 || "$review_bot_calls" -ne 0 ]]; then
		print_result "repair-only gate stops before review-bot boundary" 1 "gate_rc=${gate_rc}, review_bot_calls=${review_bot_calls}"
	else
		print_result "repair-only mode applies non-review trust gates without treating review as cleared" 0
	fi
	teardown_test_env
	return 0
}

test_ci_repair_only_gate_requires_review_bot_boundary() {
	setup_test_env
	# Closure validation has its own merge-contradiction harness.
	_gh_pr_merge_closure_check() { return 0; }
	define_process_helper || { print_result "defines CI repair-only gate helper" 1 "could not extract review gate"; teardown_test_env; return 0; }
	local gate_src="" gate_rc=0
	local old_agents_dir="${AGENTS_DIR:-}"
	local review_bot_log="${TEST_ROOT}/review-bot.log"
	gate_src=$(extract_merge_gate_functions "$MERGE_SCRIPT")
	if [[ -z "$gate_src" ]]; then
		print_result "CI repair-only gate requires review-bot boundary" 1 "could not extract _check_pr_merge_gates"
		teardown_test_env
		return 0
	fi
	AGENTS_DIR="${TEST_ROOT}/agents"
	mkdir -p "${AGENTS_DIR}/scripts"
	: >"${AGENTS_DIR}/scripts/review-bot-gate-helper.sh"
	_is_collaborator_author() { _PULSE_AUTHOR_PERMISSION_VALUE="write"; return 0; }
	check_pr_modifies_workflows() { return 1; }
	_pm_issue_api() { local repo_slug="$1" issue_number="$2"; printf 'repos/%s/issues/%s\n' "$repo_slug" "$issue_number"; return 0; }
	gh() { return 0; }
	gh_pr_view() {
		if [[ "$*" == *"labels,isDraft"* ]]; then
			printf '%s\n' '{"labels":[{"name":"origin:worker"}],"isDraft":false}'
		else
			printf 'origin:worker\n'
		fi
		return 0
	}
	_attempt_worker_briefed_auto_merge() { return 0; }
	bash() {
		printf 'called\n' >>"$review_bot_log"
		printf '%s\n' '{"schema":"aidevops.review-gate-evidence/v1","repo":"owner/repo","pr":560,"head_sha":"sha560","status":"PASS","permitted":true,"state":"pass","merge_gate":"clear"}'
		return 0
	}
	# shellcheck disable=SC1090
	eval "$gate_src"

	_check_pr_merge_gates "560" "owner/repo" "worker-bot" "CHANGES_REQUESTED" "42" "origin:worker" "sha560" "ci-repair-only" || gate_rc=$?
	unset -f bash gh gh_pr_view _is_collaborator_author check_pr_modifies_workflows \
		_pm_issue_api _attempt_worker_briefed_auto_merge _check_pr_merge_gates
	if [[ -n "$old_agents_dir" ]]; then
		AGENTS_DIR="$old_agents_dir"
	else
		unset AGENTS_DIR
	fi

	if [[ "$gate_rc" -ne 0 || ! -s "$review_bot_log" ]]; then
		print_result "CI repair-only gate requires review-bot boundary" 1 "gate_rc=${gate_rc}, review_bot_calls=$(wc -l <"$review_bot_log")"
	else
		print_result "CI repair-only mode requires current-head review-bot evidence" 0
	fi
	teardown_test_env
	return 0
}

test_preflight_terminal_blocker_routes_supplied_evidence() {
	setup_test_env
	define_process_helper || { print_result "defines process helper for preflight blocker routing" 1 "could not extract _process_single_ready_pr"; teardown_test_env; return 0; }

	local rc=0
	local expected_evidence='[{"name":"CodeFactor","bucket":"fail","state":"FAILURE","conclusion":"failure","link":"https://github.com/owner/repo/runs/99"}]'
	PR_REQUIRED_CHECKS_RC=0
	PREFLIGHT_RC=1
	PREFLIGHT_EVIDENCE="$expected_evidence"
	REQUIRED_PASSING_RC=0
	# GH#37795: with no pending required checks, native auto-merge declines (rc 1)
	# so the admin stage runs the single final gate, which routes the evidence.
	NATIVE_AUTO_RC=1
	_process_single_ready_pr "owner/repo" "$PR_OBJECT" || rc=$?

	if [[ "$rc" -ne 1 ]]; then
		print_result "preflight terminal blocker routes supplied evidence" 1 "Expected skip return 1, got ${rc}"
	elif [[ "$ROUTE_CALLS" -ne 1 || "$ROUTE_ARGS" != "100|owner/repo|42|ci" ]]; then
		print_result "preflight terminal blocker routes supplied evidence" 1 "route_calls=${ROUTE_CALLS}, route_args=${ROUTE_ARGS}"
	elif [[ "$ROUTE_EVIDENCE" != "$expected_evidence" ]]; then
		print_result "preflight terminal blocker routes supplied evidence" 1 "route_evidence=${ROUTE_EVIDENCE}"
	else
		print_result "head-bound preflight blocker reaches trusted CI repair route" 0
	fi
	teardown_test_env

	local scenario="" expected_routes=0 expected_rc=1
	for scenario in newly_failed mixed_active_failure pending_only head_changed; do
		setup_test_env
		define_process_helper || return 1
		PR_REQUIRED_CHECKS_RC=0
		PREFLIGHT_RC=1
		PREFLIGHT_KIND="checks_failed"
		PREFLIGHT_EVIDENCE="$expected_evidence"
		expected_routes=1
		expected_rc=1
		case "$scenario" in
		mixed_active_failure)
			PR_REQUIRED_CHECKS_RC=1
			DRIFT_PENDING_RC=0
			;;
		pending_only)
			PREFLIGHT_KIND="$PMRC_BLOCKER_CHECKS_ACTIVE"
			PREFLIGHT_EVIDENCE="[]"
			expected_routes=0
			expected_rc=4
			;;
		head_changed)
			PREFLIGHT_KIND="head_changed"
			PREFLIGHT_EVIDENCE="[]"
			expected_routes=0
			;;
		esac
		rc=0
		_process_single_ready_pr "owner/repo" "$PR_OBJECT" || rc=$?
		if [[ "$rc" -eq "$expected_rc" && "$ROUTE_CALLS" -eq "$expected_routes" && "$REBASE_RETRY_CALLS" -eq 0 ]] \
			&& { [[ "$expected_routes" -eq 0 ]] || [[ "$ROUTE_EVIDENCE" == "$expected_evidence" ]]; }; then
			print_result "native defer exact-head CI routing: ${scenario}" 0
		else
			print_result "native defer exact-head CI routing: ${scenario}" 1 "rc=${rc}, routes=${ROUTE_CALLS}, rebases=${REBASE_RETRY_CALLS}"
		fi
		teardown_test_env
	done
	return 0
}

test_changes_requested_unknown_routes_before_mergeable_skip() {
	setup_test_env
	define_process_helper || { print_result "defines process helper for review routing" 1 "could not extract _process_single_ready_pr or review gate"; teardown_test_env; return 0; }

	local pr_object rc=0
	printf -v pr_object '%s' '{"number":554,"state":"OPEN","mergeable":"UNKNOWN","reviewDecision":"CHANGES_REQUESTED","author":{"login":"worker-bot"},"title":"GH#500: fix","updatedAt":"2026-06-21T00:00:00Z","headRefOid":"sha554","headRefName":"fix/review","baseRefName":"main","labels":[{"name":"origin:worker"},{"name":"status:in-review"}],"isDraft":false}'
	_process_single_ready_pr "owner/repo" "$pr_object" || rc=$?

	if [[ "$rc" -ne 1 ]]; then
		print_result "CHANGES_REQUESTED+UNKNOWN routes before mergeability skip" 1 "Expected skip return 1, got ${rc}"
	elif [[ "$ROUTE_CALLS" -ne 1 || "$ROUTE_ARGS" != "554|owner/repo|42|review" ]]; then
		print_result "CHANGES_REQUESTED+UNKNOWN routes before mergeability skip" 1 "route_calls=${ROUTE_CALLS}, route_args=${ROUTE_ARGS}"
	elif [[ "$RESOLVE_CALLS" -ne 0 || "$GATE_CALLS" -ne 0 ]]; then
		print_result "CHANGES_REQUESTED+UNKNOWN routes before mergeability skip" 1 "resolve_calls=${RESOLVE_CALLS}, gate_calls=${GATE_CALLS}"
	else
		print_result "CHANGES_REQUESTED+UNKNOWN routes before mergeability skip" 0
	fi
	teardown_test_env
	return 0
}

test_rest_missing_review_decision_refreshes_before_ci_route() {
	setup_test_env
	define_process_helper || { print_result "defines process helper for REST review refresh" 1 "could not extract _process_single_ready_pr"; teardown_test_env; return 0; }

	local pr_object rc=0
	REFRESHED_REVIEW_DECISION="CHANGES_REQUESTED"
	printf -v pr_object '%s' '{"number":557,"state":"OPEN","mergeable":"MERGEABLE","reviewDecision":null,"author":{"login":"worker-bot"},"title":"GH#502: fix","updatedAt":"2026-06-21T00:00:00Z","headRefOid":"sha557","headRefName":"fix/rest-review","baseRefName":"main","labels":[{"name":"origin:worker"},{"name":"status:in-review"}],"isDraft":false}'
	_process_single_ready_pr "owner/repo" "$pr_object" || rc=$?

	if [[ "$rc" -ne 1 ]]; then
		print_result "REST-missing reviewDecision refreshes before CI route" 1 "Expected skip return 1, got ${rc}"
	elif [[ "$REVIEW_REFRESH_CALLS" -ne 1 ]]; then
		print_result "REST-missing reviewDecision refreshes before CI route" 1 "review_refresh_calls=${REVIEW_REFRESH_CALLS}"
	elif [[ "$ROUTE_CALLS" -ne 1 || "$ROUTE_ARGS" != "557|owner/repo|42|review" ]]; then
		print_result "REST-missing reviewDecision refreshes before CI route" 1 "route_calls=${ROUTE_CALLS}, route_args=${ROUTE_ARGS}"
	elif [[ "$GATE_CALLS" -ne 0 ]]; then
		print_result "REST-missing reviewDecision refreshes before CI route" 1 "gate_calls=${GATE_CALLS}"
	else
		print_result "REST-missing reviewDecision refreshes before CI route" 0
	fi
	teardown_test_env
	return 0
}

test_review_routing_deferred_when_blocking_review_predates_head() {
	setup_test_env
	define_process_helper || { print_result "defines review gate for stale-review deferral" 1 "could not extract review gate"; teardown_test_env; return 0; }

	local old_sha="1111111111111111111111111111111111111111"
	local new_sha="2222222222222222222222222222222222222222"
	local current_head="$new_sha" rc_stale=0 rc_current=0
	gh_pr_view() { printf '%s\n' "$current_head"; return 0; }
	ACTIVE_CHANGE_REQUESTS_JSON="[{\"id\":1,\"state\":\"CHANGES_REQUESTED\",\"submitted_at\":\"2026-08-03T00:00:00Z\",\"commit_id\":\"${old_sha}\",\"user\":{\"login\":\"maintainer\",\"type\":\"User\"},\"author_association\":\"OWNER\"}]"

	ROUTE_CALLS=0
	_handle_changes_requested_review_gate "560" "owner/repo" "CHANGES_REQUESTED" "42" ",origin:worker," || rc_stale=$?
	local stale_route_calls="$ROUTE_CALLS"

	# Review against the current head keeps the existing routing behaviour.
	current_head="$old_sha"
	ROUTE_CALLS=0
	_handle_changes_requested_review_gate "560" "owner/repo" "CHANGES_REQUESTED" "42" ",origin:worker," || rc_current=$?

	if [[ "$rc_stale" -ne 1 || "$stale_route_calls" -ne 0 ]] \
		|| ! grep -qF 'blocking review predates head' "$LOGFILE"; then
		print_result "blocking review predating head defers routing" 1 "rc=${rc_stale}, route_calls=${stale_route_calls}"
	elif [[ "$rc_current" -ne 1 || "$ROUTE_CALLS" -ne 1 ]]; then
		print_result "blocking review on current head still routes" 1 "rc=${rc_current}, route_calls=${ROUTE_CALLS}"
	else
		print_result "blocking review predating head defers routing" 0
	fi
	teardown_test_env
	return 0
}

test_coderabbit_nits_ok_dismissed_once_before_late_gate() {
	setup_test_env
	define_process_helper || { print_result "defines process helper for coderabbit review routing" 1 "could not extract _process_single_ready_pr or review gate"; teardown_test_env; return 0; }

	local pr_object rc=0 dismiss_log="${TEST_ROOT}/advisory-dismiss.log" dismiss_calls=0
	DRY_RUN=0
	PR_REQUIRED_CHECKS_RC=0
	# Bot-only change request: the early gate dismisses it once (GH#35867).
	ACTIVE_CHANGE_REQUESTS_JSON='[{"id":1,"state":"CHANGES_REQUESTED","submitted_at":"2026-06-21T00:00:00Z","user":{"login":"coderabbitai[bot]","type":"Bot"},"author_association":"NONE"}]'
	printf -v pr_object '%s' '{"number":555,"state":"OPEN","mergeable":"UNKNOWN","reviewDecision":"CHANGES_REQUESTED","author":{"login":"worker-bot"},"title":"GH#501: fix","updatedAt":"2026-06-21T00:00:00Z","headRefOid":"sha555","headRefName":"fix/nits","baseRefName":"main","labels":[{"name":"origin:worker"},{"name":"status:in-review"},{"name":"coderabbit-nits-ok"}],"isDraft":false}'
	_process_single_ready_pr "owner/repo" "$pr_object" || rc=$?
	if [[ -f "$dismiss_log" ]]; then
		dismiss_calls=$(grep -c . "$dismiss_log" || true)
	fi

	if [[ "$rc" -ne 4 ]]; then
		print_result "coderabbit-nits-ok dismissal is not reprocessed by late gate" 1 "Expected native-auto defer return 4, got ${rc}"
	elif [[ "$dismiss_calls" -ne 1 ]] || ! grep -qx 'dismiss-advisory-coderabbit 555 owner/repo' "$dismiss_log"; then
		print_result "coderabbit-nits-ok dismissal is not reprocessed by late gate" 1 "dismiss_calls=${dismiss_calls}"
	elif [[ "$GATE_CALLS" -ne 1 || "$GATE_REVIEW_ARG" != "NONE" ]]; then
		print_result "coderabbit-nits-ok dismissal is not reprocessed by late gate" 1 "gate_calls=${GATE_CALLS}, gate_review=${GATE_REVIEW_ARG}"
	elif [[ "$ROUTE_CALLS" -ne 0 ]]; then
		print_result "coderabbit-nits-ok dismissal is not reprocessed by late gate" 1 "route_calls=${ROUTE_CALLS}"
	else
		print_result "coderabbit-nits-ok dismissal is not reprocessed by late gate" 0
	fi
	teardown_test_env
	return 0
}

test_changes_requested_empty_labels_refresh_current_metadata() {
	setup_test_env
	define_process_helper || { print_result "defines process helper for explicit empty labels" 1 "could not extract review gate"; teardown_test_env; return 0; }

	: >"$GH_LOG"
	_handle_changes_requested_review_gate "556" "owner/repo" "CHANGES_REQUESTED" "42" "" || true

	local label_fetch_count=0
	label_fetch_count=$(grep -c -- '--json labels' "$GH_LOG" || true)
	[[ "$label_fetch_count" =~ ^[0-9]+$ ]] || label_fetch_count=0
	if [[ "$label_fetch_count" -ne 1 ]]; then
		print_result "empty PR labels refresh current metadata once" 1 "label_fetch_count=${label_fetch_count}"
	elif [[ "$ROUTE_CALLS" -ne 1 || "$ROUTE_ARGS" != "556|owner/repo|42|review" ]]; then
		print_result "refreshed empty PR labels preserve review routing" 1 "route_calls=${ROUTE_CALLS}, route_args=${ROUTE_ARGS}"
	else
		print_result "empty PR labels refresh current metadata before review routing" 0
	fi
	teardown_test_env
	return 0
}

test_ci_repair_resolves_authenticated_runner_identity() {
	setup_test_env
	define_feedback_helpers || { print_result "defines authenticated CI repair identity helpers" 1 "could not extract feedback helpers"; teardown_test_env; return 0; }

	local resolved_login=""
	local rc=0
	resolved_login=$(AIDEVOPS_PULSE_RUNNER_LOGIN="forged-runner" _ci_repair_resolve_runner_login) || rc=$?
	if [[ "$rc" -eq 0 && "$resolved_login" == "expected-runner" ]]; then
		print_result "CI repair identity ignores caller environment and uses authenticated REST viewer" 0
	else
		print_result "CI repair identity ignores caller environment and uses authenticated REST viewer" 1 "login=${resolved_login:-missing}, rc=${rc}"
	fi

	rc=0
	resolved_login=$(TEST_GH_REST_FAIL=1 TEST_GH_GRAPHQL_LOGIN="graphql-runner" _ci_repair_resolve_runner_login) || rc=$?
	if [[ "$rc" -eq 0 && "$resolved_login" == "graphql-runner" ]]; then
		print_result "CI repair identity uses authenticated GraphQL viewer fallback" 0
	else
		print_result "CI repair identity uses authenticated GraphQL viewer fallback" 1 "login=${resolved_login:-missing}, rc=${rc}"
	fi

	mkdir -p "${TEST_ROOT}/lease-success"
	: >"$GH_LOG"
	rc=0
	AIDEVOPS_PULSE_RUNNER_LOGIN="forged-runner" _ci_repair_launch_worker \
		"${TEST_ROOT}/lease-success" "$AIDEVOPS_HEADLESS_RUNTIME_HELPER" "owner/repo" "100" "42" \
		"$TEST_PR_HEAD_SHA" "feature/repair" "fingerprint" "${TEST_ROOT}/worktrees/repair" \
		"1" "ci-repair-auth-success" "${TEST_ROOT}/prompt.md" || rc=$?
	if [[ "$rc" -eq 0 ]] && grep -qF '|expected-runner|run --role worker' "$GH_LOG"; then
		print_result "authenticated CI repair identity reaches worker launch" 0
	else
		print_result "authenticated CI repair identity reaches worker launch" 1 "rc=${rc}, log=$(<"$GH_LOG")"
	fi

	: >"$GH_LOG"
	rc=0
	TEST_GH_REST_FAIL=1 TEST_GH_GRAPHQL_FAIL=1 _ci_repair_launch_worker \
		"${TEST_ROOT}/lease" "$AIDEVOPS_HEADLESS_RUNTIME_HELPER" "owner/repo" "100" "42" \
		"$TEST_PR_HEAD_SHA" "feature/repair" "fingerprint" "${TEST_ROOT}/worktrees/repair" \
		"1" "ci-repair-auth-test" "${TEST_ROOT}/prompt.md" || rc=$?
	if [[ "$rc" -eq 0 ]]; then
		print_result "CI repair launch fails closed without authenticated identity" 1 "launch unexpectedly succeeded"
	elif grep -qF 'run --role worker' "$GH_LOG"; then
		print_result "CI repair launch fails closed without authenticated identity" 1 "worker helper was invoked"
	else
		print_result "CI repair launch fails closed without authenticated identity" 0
	fi
	teardown_test_env
	return 0
}

test_ci_repair_dedupes_identical_evidence_for_same_head() {
	setup_test_env
	define_feedback_helpers || { print_result "defines feedback helpers" 1 "could not extract feedback helpers"; teardown_test_env; return 0; }

	_dispatch_ci_fix_worker "100" "owner/repo" "42"
	_dispatch_ci_fix_worker "100" "owner/repo" "42"

	local edit_count state_count worktree_count dispatch_count active_count ownership_mode_count
	edit_count=$(grep -c 'gh issue edit .*--body' "$GH_LOG" || true)
	[[ "$edit_count" =~ ^[0-9]+$ ]] || edit_count=0
	state_count=$(find "$AIDEVOPS_CI_REPAIR_STATE_DIR" -name state.json -type f | wc -l | tr -d ' ')
	worktree_count=$(grep -c '^worktree add ' "$GH_LOG" || true)
	dispatch_count=$(grep -c 'dispatched in-place CI repair' "$LOGFILE" || true)
	active_count=$(grep -c 'in-place CI repair already active' "$LOGFILE" || true)
	ownership_mode_count=$(grep -c '|linked-issue|' "$GH_LOG" || true)

	if [[ "$edit_count" -ne 0 || "$state_count" -ne 1 || "$worktree_count" -ne 1 ]]; then
		print_result "CI repair dedupes identical evidence by repo/PR/head" 1 "issue_edits=${edit_count}, states=${state_count}, worktrees=${worktree_count}"
	elif [[ "$dispatch_count" -ne 1 || "$active_count" -ne 1 || "$ownership_mode_count" -ne 1 ]]; then
		print_result "CI repair distinguishes dispatch from a live lease" 1 "dispatches=${dispatch_count}, active=${active_count}, ownership_modes=${ownership_mode_count}"
	else
		print_result "CI repair dedupes and reports a live lease without false dispatch" 0
	fi
	teardown_test_env
	return 0
}

test_ci_repair_dedupes_changed_evidence_for_same_head() {
	setup_test_env
	define_feedback_helpers || { print_result "defines feedback helpers for changed evidence" 1 "could not extract feedback helpers"; teardown_test_env; return 0; }

	_dispatch_ci_repair_session "100" "owner/repo" "42" "$TEST_PR_HEAD_SHA" "feature/repair" \
		"fingerprint-one" "- **Lint**: failure — [check URL](https://github.com/owner/repo/actions/runs/123/job/456)"
	_dispatch_ci_repair_session "100" "owner/repo" "42" "$TEST_PR_HEAD_SHA" "feature/repair" \
		"fingerprint-two" "- **Unit**: failure — [check URL](https://github.com/owner/repo/actions/runs/124/job/789)"

	local state_count=0 worktree_count=0
	state_count=$(find "$AIDEVOPS_CI_REPAIR_STATE_DIR" -name state.json -type f | wc -l | tr -d ' ')
	worktree_count=$(grep -c '^worktree add ' "$GH_LOG" || true)
	if [[ "$state_count" -ne 1 || "$worktree_count" -ne 1 ]]; then
		print_result "changed CI evidence shares one PR/head lease" 1 "states=${state_count}, worktrees=${worktree_count}"
	else
		print_result "changed CI evidence cannot overlap repair workers for one head" 0
	fi
	teardown_test_env
	return 0
}

test_ci_repair_respects_live_legacy_lease() {
	setup_test_env
	define_feedback_helpers || { print_result "defines feedback helpers for legacy lease" 1 "could not extract feedback helpers"; teardown_test_env; return 0; }

	local legacy_key="owner_repo-100-${TEST_PR_HEAD_SHA}-legacyfingerprint"
	local legacy_dir="${AIDEVOPS_CI_REPAIR_STATE_DIR}/${legacy_key}"
	local legacy_pid=""
	sleep 30 &
	legacy_pid=$!
	mkdir -p "$legacy_dir"
	printf '{"repo":"owner/repo","pr":100,"head":"%s","fingerprint":"legacyfingerprint","pid":%s,"status":"dispatched"}\n' \
		"$TEST_PR_HEAD_SHA" "$legacy_pid" >"${legacy_dir}/state.json"
	mkdir -p "${AIDEVOPS_HEADLESS_RUNTIME_DIR}/locks"
	printf '%s|\n' "$legacy_pid" >"${AIDEVOPS_HEADLESS_RUNTIME_DIR}/locks/ci-repair-100-${TEST_PR_HEAD_SHA:0:12}-legacyfinger.pid"
	_dispatch_ci_repair_session "100" "owner/repo" "42" "$TEST_PR_HEAD_SHA" "feature/repair" \
		"new-fingerprint" "- **Lint**: failure — [check URL](https://github.com/owner/repo/actions/runs/123/job/456)"
	kill "$legacy_pid" 2>/dev/null || true
	wait "$legacy_pid" 2>/dev/null || true

	local worktree_count=0
	worktree_count=$(grep -c '^worktree add ' "$GH_LOG" || true)
	if [[ "$worktree_count" -ne 0 || "${_CI_REPAIR_DISPATCH_RESULT:-}" != "active" ]]; then
		print_result "live legacy CI lease blocks migrated overlap" 1 "worktrees=${worktree_count}, result=${_CI_REPAIR_DISPATCH_RESULT:-unset}"
	else
		print_result "live legacy fingerprint lease remains exclusive during migration" 0
	fi
	teardown_test_env
	return 0
}

test_ci_repair_session_keys_are_repository_scoped() {
	setup_test_env
	define_feedback_helpers || { print_result "defines feedback helpers for repository session keys" 1 "could not extract feedback helpers"; teardown_test_env; return 0; }

	local first_key="" second_key=""
	first_key=$(_ci_repair_session_key "acme/foo_bar" "100" "$TEST_PR_HEAD_SHA")
	second_key=$(_ci_repair_session_key "acme_foo/bar" "100" "$TEST_PR_HEAD_SHA")
	if [[ "$first_key" == "$second_key" ]]; then
		print_result "CI repair session keys include repository identity" 1 "first=${first_key}, second=${second_key}"
	else
		print_result "flattening-collision repository slugs have isolated session keys" 0
	fi
	teardown_test_env
	return 0
}

test_ci_repair_worktree_paths_are_repository_scoped() {
	setup_test_env
	define_feedback_helpers || { print_result "defines feedback helpers for repository worktrees" 1 "could not extract feedback helpers"; teardown_test_env; return 0; }

	local first_path="" second_path=""
	first_path=$(_ci_repair_create_worktree "${TEST_ROOT}/repo" "first/repo" "42" "100" "$TEST_PR_HEAD_SHA" \
		"feature/repair" "fingerprint" "1")
	second_path=$(_ci_repair_create_worktree "${TEST_ROOT}/repo" "second/repo" "42" "100" "$TEST_PR_HEAD_SHA" \
		"feature/repair" "fingerprint" "1")
	if [[ "$first_path" == "$second_path" || -z "$first_path" || -z "$second_path" ]]; then
		print_result "CI repair worktree paths include repository identity" 1 "first=${first_path}, second=${second_path}"
	elif ! grep -q " ${AIDEVOPS_CI_REPAIR_WORKTREE_BASE_DIR}$" "$GH_LOG"; then
		print_result "CI-specific worktree base reaches worktree helper validation" 1 "Log: $(cat "$GH_LOG")"
	else
		print_result "same-basename repositories have isolated repair worktrees" 0
	fi
	teardown_test_env
	return 0
}

# GH#38031 fixture: a canonical checkout whose remote holds a PR head it has
# not fetched, behind a git that refuses `fetch` in a main worktree exactly as
# the canonical Git guard does. Linked worktrees and the object store are real.
setup_guarded_head_fetch_fixture() {
	local candidate="" real_git=""
	# shellcheck source=../runtime-env.sh
	AIDEVOPS_RUNTIME_ENV_LIBRARY_ONLY=1 source "${SCRIPT_DIR}/../runtime-env.sh" || return 1
	while IFS= read -r candidate; do
		[[ "$candidate" != "${TEST_ROOT}/bin/git" && -x "$candidate" ]] || continue
		aidevops_is_git_shim "$candidate" && continue
		real_git="$candidate"
		break
	done < <(type -a -P git 2>/dev/null)
	[[ -n "$real_git" ]] || return 1
	GUARDED_FETCH_SAVED_HOME="$HOME"
	export TEST_REAL_GIT="$real_git"
	export HOME="${TEST_ROOT}/home"
	export AIDEVOPS_CLEANUP_LOG="${TEST_ROOT}/cleanup.log"
	export WORKTREE_REGISTRY_DIR="${TEST_ROOT}/registry"
	export WORKTREE_REGISTRY_DB="${WORKTREE_REGISTRY_DIR}/owners.db"
	# Generation enrollment is not under test and would otherwise address the
	# invoking session's lifecycle state.
	export AIDEVOPS_LIFECYCLE_DISABLED=1
	mkdir -p "$HOME"
	cat >"${TEST_ROOT}/bin/git" <<'EOF'
#!/usr/bin/env bash
target="$PWD"
subcommand=""
args=("$@")
index=0
while [[ "$index" -lt "${#args[@]}" ]]; do
	case "${args[$index]}" in
	-C)
		target="${args[$((index + 1))]}"
		index=$((index + 2))
		;;
	-c) index=$((index + 2)) ;;
	-*) index=$((index + 1)) ;;
	*)
		subcommand="${args[$index]}"
		break
		;;
	esac
done
if [[ "$subcommand" == "fetch" ]]; then
	git_dir=$("$TEST_REAL_GIT" -C "$target" rev-parse --path-format=absolute --git-dir 2>/dev/null)
	common_dir=$("$TEST_REAL_GIT" -C "$target" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)
	if [[ -z "$git_dir" || "$git_dir" == "$common_dir" ]]; then
		printf 'fetch-denied %s\n' "${target##*/}" >>"${GH_LOG}"
		printf "BLOCKED by canonical Git guard: canonical worktree mutation via 'git fetch'\n" >&2
		exit 42
	fi
	printf 'fetch-allowed %s\n' "${target##*/}" >>"${GH_LOG}"
fi
exec "$TEST_REAL_GIT" "$@"
EOF
	chmod +x "${TEST_ROOT}/bin/git"
	cat >"${TEST_ROOT}/bin/worktree-helper.sh" <<'EOF'
#!/usr/bin/env bash
[[ "${1:-}" == "add" ]] || exit 1
branch="${2:-}"
path="${3:-}"
shift 3
base=""
while [[ $# -gt 0 ]]; do
	case "$1" in
	--base)
		base="${2:-}"
		shift 2
		;;
	*) shift ;;
	esac
done
git worktree add -q -b "$branch" "$path" "$base"
EOF
	chmod +x "${TEST_ROOT}/bin/worktree-helper.sh"

	local seed="${TEST_ROOT}/seed" origin="${TEST_ROOT}/origin.git"
	local -a identity=(-c user.name=Test -c user.email=test@example.invalid)
	"$real_git" init -q --bare -b main "$origin" || return 1
	"$real_git" init -q -b main "$seed" || return 1
	"$real_git" -C "$seed" "${identity[@]}" commit -q --allow-empty -m seed || return 1
	"$real_git" -C "$seed" push -q "$origin" main || return 1
	"$real_git" clone -q "$origin" "${TEST_ROOT}/repo" || return 1
	"$real_git" -C "$seed" checkout -q -b feature/repair || return 1
	"$real_git" -C "$seed" "${identity[@]}" commit -q --allow-empty -m "pr head" || return 1
	"$real_git" -C "$seed" push -q "$origin" feature/repair || return 1
	GUARDED_FETCH_HEAD_SHA=$("$real_git" -C "$seed" rev-parse HEAD) || return 1
	# shellcheck source=../scratch-worktree-helper.sh
	source "${SCRIPT_DIR}/../scratch-worktree-helper.sh" || return 1
	return 0
}

teardown_guarded_head_fetch_fixture() {
	[[ -n "${GUARDED_FETCH_SAVED_HOME:-}" ]] && export HOME="$GUARDED_FETCH_SAVED_HOME"
	unset TEST_REAL_GIT AIDEVOPS_CLEANUP_LOG WORKTREE_REGISTRY_DIR WORKTREE_REGISTRY_DB
	unset AIDEVOPS_LIFECYCLE_DISABLED GUARDED_FETCH_SAVED_HOME GUARDED_FETCH_HEAD_SHA
	teardown_test_env
	return 0
}

# Count scratch fetch contexts still present under the repair worktree base.
guarded_fetch_scratch_leftovers() {
	find "$AIDEVOPS_CI_REPAIR_WORKTREE_BASE_DIR" -maxdepth 1 -name '.repo-ci-repair-fetch-*' 2>/dev/null |
		wc -l | tr -d ' '
	return 0
}

test_ci_repair_fetches_absent_head_through_scratch_context() {
	setup_test_env
	define_feedback_helpers || { print_result "defines feedback helpers for guarded head fetch" 1 "could not extract feedback helpers"; teardown_test_env; return 0; }
	setup_guarded_head_fetch_fixture || { print_result "builds guarded head fetch fixture" 1 "fixture setup failed"; teardown_guarded_head_fetch_fixture; return 0; }

	local repo="${TEST_ROOT}/repo" diagnostic="${TEST_ROOT}/worktree-failure.state"
	local missing_rc=0 created_path="" created_head="" fetches_before=0 fetches_after=0 reused_path=""
	_ci_repair_create_worktree "$repo" "owner/repo" "42" "100" "$GUARDED_FETCH_HEAD_SHA" \
		"feature/absent" "fingerprint" "1" "$diagnostic" >/dev/null || missing_rc=$?
	if [[ "$missing_rc" -eq 0 || "$(cat "$diagnostic" 2>/dev/null)" != "head_fetch|pr_head_fetch_failed|verify_remote_branch_access_and_retry" ]]; then
		print_result "missing remote branch fails closed as a head fetch failure" 1 "rc=${missing_rc}, diagnostic=$(cat "$diagnostic" 2>/dev/null)"
	elif [[ "$(guarded_fetch_scratch_leftovers)" != "0" ]]; then
		print_result "failed head fetch removes its scratch context" 1 "leftovers=$(guarded_fetch_scratch_leftovers)"
	else
		print_result "failed head fetch is diagnosed and leaves no scratch context" 0
	fi

	created_path=$(_ci_repair_create_worktree "$repo" "owner/repo" "42" "100" "$GUARDED_FETCH_HEAD_SHA" \
		"feature/repair" "fingerprint" "1" "$diagnostic") || created_path=""
	created_head=$(git -C "${created_path:-/nonexistent}" rev-parse HEAD 2>/dev/null) || created_head=""
	if [[ -z "$created_path" || "$created_head" != "$GUARDED_FETCH_HEAD_SHA" ]]; then
		print_result "absent PR head is fetched through a scratch context" 1 "path=${created_path}, head=${created_head}, diagnostic=$(cat "$diagnostic" 2>/dev/null), log=$(cat "$GH_LOG")"
	elif grep -q '^fetch-denied ' "$GH_LOG" || ! grep -q '^fetch-allowed \.repo-ci-repair-fetch-' "$GH_LOG"; then
		print_result "head fetch never targets the canonical checkout" 1 "Log: $(cat "$GH_LOG")"
	elif [[ "$(guarded_fetch_scratch_leftovers)" != "0" ]]; then
		print_result "successful head fetch removes its scratch context" 1 "leftovers=$(guarded_fetch_scratch_leftovers)"
	else
		print_result "absent PR head is fetched through an owned scratch context" 0
	fi

	fetches_before=$(grep -c '^fetch-' "$GH_LOG" || true)
	reused_path=$(_ci_repair_create_worktree "$repo" "owner/repo" "42" "100" "$GUARDED_FETCH_HEAD_SHA" \
		"feature/repair" "fingerprint" "2" "$diagnostic") || reused_path=""
	fetches_after=$(grep -c '^fetch-' "$GH_LOG" || true)
	if [[ -z "$reused_path" || "$fetches_before" != "$fetches_after" ]]; then
		print_result "locally available PR head skips the fetch" 1 "path=${reused_path}, before=${fetches_before}, after=${fetches_after}"
	else
		print_result "locally available PR head creates no fetch context" 0
	fi
	teardown_guarded_head_fetch_fixture
	return 0
}

test_ci_repair_fetches_absent_head_through_sibling_worktree() {
	setup_test_env
	define_feedback_helpers || { print_result "defines feedback helpers for sibling head fetch" 1 "could not extract feedback helpers"; teardown_test_env; return 0; }
	setup_guarded_head_fetch_fixture || { print_result "builds sibling head fetch fixture" 1 "fixture setup failed"; teardown_guarded_head_fetch_fixture; return 0; }

	local repo="${TEST_ROOT}/repo" diagnostic="${TEST_ROOT}/worktree-failure.state"
	local moved_rc=0 created_path="" created_head=""
	"$TEST_REAL_GIT" -C "$repo" worktree add -q --detach "${TEST_ROOT}/sibling" HEAD || true
	created_path=$(_ci_repair_create_worktree "$repo" "owner/repo" "42" "100" "$GUARDED_FETCH_HEAD_SHA" \
		"feature/repair" "fingerprint" "1" "$diagnostic") || created_path=""
	created_head=$(git -C "${created_path:-/nonexistent}" rev-parse HEAD 2>/dev/null) || created_head=""
	if [[ -z "$created_path" || "$created_head" != "$GUARDED_FETCH_HEAD_SHA" ]]; then
		print_result "absent PR head is fetched through a sibling worktree" 1 "path=${created_path}, head=${created_head}, diagnostic=$(cat "$diagnostic" 2>/dev/null), log=$(cat "$GH_LOG")"
	elif grep -q -e '^fetch-denied ' -e '^fetch-allowed \.repo-ci-repair-fetch-' "$GH_LOG" || ! grep -q '^fetch-allowed sibling$' "$GH_LOG"; then
		print_result "sibling worktree is borrowed instead of a scratch context" 1 "Log: $(cat "$GH_LOG")"
	else
		print_result "absent PR head is fetched through a borrowed sibling worktree" 0
	fi

	# The remote branch exists but its tip is not the expected head.
	_ci_repair_create_worktree "$repo" "owner/repo" "42" "100" "1111111111111111111111111111111111111111" \
		"feature/repair" "fingerprint" "2" "$diagnostic" >/dev/null || moved_rc=$?
	if [[ "$moved_rc" -eq 0 || "$(cat "$diagnostic" 2>/dev/null)" != "head_validation|pr_head_commit_unavailable|refresh_pr_head_and_retry" ]]; then
		print_result "moved PR head still fails closed after the fetch" 1 "rc=${moved_rc}, diagnostic=$(cat "$diagnostic" 2>/dev/null)"
	elif grep -q '^fetch-denied ' "$GH_LOG"; then
		print_result "moved PR head fetch never targets the canonical checkout" 1 "Log: $(cat "$GH_LOG")"
	else
		print_result "moved PR head still fails closed after the fetch" 0
	fi
	teardown_guarded_head_fetch_fixture
	return 0
}

# The remote branch advanced to a descendant after the PR head was read: the
# fetch delivers the expected commit as an ancestor, which must not be accepted.
test_ci_repair_rejects_head_superseded_by_descendant() {
	setup_test_env
	define_feedback_helpers || { print_result "defines feedback helpers for superseded head fetch" 1 "could not extract feedback helpers"; teardown_test_env; return 0; }
	setup_guarded_head_fetch_fixture || { print_result "builds superseded head fetch fixture" 1 "fixture setup failed"; teardown_guarded_head_fetch_fixture; return 0; }

	local repo="${TEST_ROOT}/repo" seed="${TEST_ROOT}/seed" diagnostic="${TEST_ROOT}/worktree-failure.state"
	local superseded_rc=0 descendant_sha="" created_path="" created_head="" worktrees=""
	"$TEST_REAL_GIT" -C "$seed" -c user.name=Test -c user.email=test@example.invalid \
		commit -q --allow-empty -m "descendant" || true
	"$TEST_REAL_GIT" -C "$seed" push -q "${TEST_ROOT}/origin.git" feature/repair || true
	descendant_sha=$("$TEST_REAL_GIT" -C "$seed" rev-parse HEAD 2>/dev/null) || descendant_sha=""

	_ci_repair_create_worktree "$repo" "owner/repo" "42" "100" "$GUARDED_FETCH_HEAD_SHA" \
		"feature/repair" "fingerprint" "1" "$diagnostic" >/dev/null || superseded_rc=$?
	worktrees=$("$TEST_REAL_GIT" -C "$repo" worktree list --porcelain 2>/dev/null) || worktrees=""
	if [[ -z "$descendant_sha" || "$descendant_sha" == "$GUARDED_FETCH_HEAD_SHA" ]] ||
		! "$TEST_REAL_GIT" -C "$repo" cat-file -e "${GUARDED_FETCH_HEAD_SHA}^{commit}" 2>/dev/null; then
		print_result "superseded head fixture delivers the expected commit as an ancestor" 1 "descendant=${descendant_sha}, log=$(cat "$GH_LOG")"
	elif [[ "$superseded_rc" -eq 0 || "$(cat "$diagnostic" 2>/dev/null)" != "head_validation|pr_head_moved|refresh_pr_head_and_retry" ]]; then
		print_result "PR head superseded by a descendant fails closed" 1 "rc=${superseded_rc}, diagnostic=$(cat "$diagnostic" 2>/dev/null)"
	elif [[ "$worktrees" == *ci-repair-pr100* ]]; then
		print_result "superseded PR head creates no repair worktree" 1 "worktrees=${worktrees}"
	else
		print_result "PR head superseded by a descendant fails closed" 0
	fi

	created_path=$(_ci_repair_create_worktree "$repo" "owner/repo" "42" "100" "$descendant_sha" \
		"feature/repair" "fingerprint" "2" "$diagnostic") || created_path=""
	created_head=$(git -C "${created_path:-/nonexistent}" rev-parse HEAD 2>/dev/null) || created_head=""
	if [[ -z "$created_path" || "$created_head" != "$descendant_sha" ]]; then
		print_result "refreshed PR head is repairable after a superseded attempt" 1 "path=${created_path}, head=${created_head}, diagnostic=$(cat "$diagnostic" 2>/dev/null)"
	else
		print_result "refreshed PR head is repairable after a superseded attempt" 0
	fi
	teardown_guarded_head_fetch_fixture
	return 0
}

test_ci_feedback_skips_pending_only_checks() {
	setup_test_env
	TEST_CHECK_SCENARIO="pending_only"
	define_feedback_helpers || { print_result "defines feedback helpers for pending-only" 1 "could not extract feedback helpers"; teardown_test_env; return 0; }

	_dispatch_ci_fix_worker "100" "owner/repo" "42"

	if grep -qF 'CI Repair Feedback' "${TEST_ROOT}/issue-body.txt"; then
		print_result "pending-only checks do not emit CI repair feedback" 1 "Body: $(cat "${TEST_ROOT}/issue-body.txt")"
	elif ! grep -qF 'no actionable failed checks with URLs' "$LOGFILE"; then
		print_result "pending-only checks log terminal-failure skip" 1 "Log: $(cat "$LOGFILE")"
	else
		print_result "pending-only checks do not emit CI repair feedback" 0
	fi
	teardown_test_env
	return 0
}

test_ci_feedback_skips_mixed_pending_pass_checks() {
	setup_test_env
	TEST_CHECK_SCENARIO="mixed_pending_pass"
	define_feedback_helpers || { print_result "defines feedback helpers for mixed pending/pass" 1 "could not extract feedback helpers"; teardown_test_env; return 0; }

	_dispatch_ci_fix_worker "100" "owner/repo" "42"

	if grep -qF 'CI Repair Feedback' "${TEST_ROOT}/issue-body.txt"; then
		print_result "mixed pending/pass checks do not emit CI repair feedback" 1 "Body: $(cat "${TEST_ROOT}/issue-body.txt")"
	else
		print_result "mixed pending/pass checks do not emit CI repair feedback" 0
	fi
	teardown_test_env
	return 0
}

test_ci_feedback_filters_qlty_billing_only() {
	local scenario="" expected="" checks="" supplied=""
	for scenario in private org case minutes analysis_minutes public unknown malformed real regression check_run mixed supplied error_private error_public error_real; do
		setup_test_env
		define_feedback_helpers || return 1
		TEST_CHECK_SCENARIO="qlty_quota"
		expected="skip"
		checks='[{"name":"qlty check","bucket":"fail","state":"FAILURE","workflow":"","description":"Qlty did not run because you are out of credits.","link":"https://example.invalid/qlty"}]'
		case "$scenario" in
		org) TEST_QLTY_METADATA='{"private":false,"owner":{"type":"Organization"}}' ;;
		case) checks=$(jq -c '.[0].name = "QLTY CHECK" | .[0].description = "OUT OF CREDITS"' <<<"$checks") ;;
		minutes) checks=$(jq -c '.[0].description = "Out of minutes"' <<<"$checks") ;;
		analysis_minutes) checks=$(jq -c '.[0].description = "out of analysis minutes"' <<<"$checks") ;;
		public) TEST_QLTY_METADATA='{"private":false,"owner":{"type":"User"}}' ;;
		unknown) TEST_QLTY_METADATA="unavailable"; expected="dispatch" ;;
		malformed) TEST_QLTY_METADATA='{"private":"true","owner":{"type":"User"}}'; expected="dispatch" ;;
		real) checks=$(jq -c '.[0].description = "Code findings exceed threshold"' <<<"$checks"); expected="dispatch" ;;
		regression) checks=$(jq -c '.[0].name = "Qlty Regression Gate"' <<<"$checks"); expected="dispatch" ;;
		check_run) checks=$(jq -c '.[0].source = "check_run"' <<<"$checks"); expected="dispatch" ;;
		mixed) checks=$(jq -c '. + [{name:"Lint",bucket:"fail",state:"FAILURE",link:"https://example.invalid/lint"}]' <<<"$checks"); expected="dispatch" ;;
		error_private) checks=$(jq -c '.[0].state = "ERROR"' <<<"$checks") ;;
		error_public) checks=$(jq -c '.[0].state = "ERROR"' <<<"$checks"); TEST_QLTY_METADATA='{"private":false,"owner":{"type":"User"}}' ;;
		error_real) checks=$(jq -c '.[0].state = "ERROR" | .[0].description = "Analysis failed on source code"' <<<"$checks"); expected="dispatch" ;;
		esac
		export TEST_QLTY_CHECKS="$checks"
		supplied=""
		[[ "$scenario" == "supplied" ]] && supplied=$(jq -c '.[0].source = "commit_status"' <<<"$checks")
		_dispatch_ci_repair_session() {
			printf 'quota-test-dispatch\n' >>"$GH_LOG"
			return 0
		}
		_dispatch_ci_fix_worker "100" "owner/repo" "42" "$supplied"
		if [[ "$expected" == "skip" ]] && ! grep -qF 'quota-test-dispatch' "$GH_LOG" &&
			! grep -qF 'CI Repair Feedback' "${TEST_ROOT}/issue-body.txt" && [[ ! -e "${TEST_ROOT}/classified-names.txt" ]]; then
			print_result "qlty ${scenario} billing-only evidence never reaches repair or classification" 0
		elif [[ "$expected" == "dispatch" ]] && grep -qF 'quota-test-dispatch' "$GH_LOG"; then
			if [[ "$scenario" != "mixed" || "$(<"${TEST_ROOT}/classified-names.txt")" == "Lint" ]]; then
				print_result "qlty ${scenario} actionable failure retains repair dispatch" 0
			else
				print_result "mixed failure excludes only billing evidence" 1
			fi
		else
			print_result "qlty ${scenario} expected ${expected}" 1 "$(<"$LOGFILE")"
		fi
		teardown_test_env
	done
	return 0
}

test_ci_feedback_classifies_qlty_evidence_roles() {
	setup_test_env
	define_feedback_helpers || { print_result "defines feedback helpers for Qlty evidence roles" 1 "could not extract feedback helpers"; teardown_test_env; return 0; }

	local checks_json='' rendered=''
	checks_json='[{"name":"Qlty PR Regression","conclusion":"failure","link":"https://github.com/owner/repo/actions/runs/123/job/456"},{"name":"Qlty New-file Maintainability Smells","conclusion":"failure","link":"https://github.com/owner/repo/actions/runs/124/job/789"},{"name":"Qlty Absolute Threshold","conclusion":"failure","link":"https://github.com/owner/repo/actions/runs/125/job/790"}]'
	rendered=$(_ci_actionable_failed_checks_markdown "100" "owner/repo" "$checks_json")

	if [[ "$rendered" != *"Qlty PR Regression"*"primary PR-delta/new-file evidence"* \
		|| "$rendered" != *"Qlty New-file Maintainability Smells"*"primary PR-delta/new-file evidence"* \
		|| "$rendered" != *"Qlty Absolute Threshold"*"contextual repository-baseline evidence"* ]]; then
		print_result "Qlty evidence distinguishes PR delta from baseline context" 1 "rendered=${rendered}"
	else
		print_result "Qlty evidence distinguishes PR regressions from contextual baseline debt" 0
	fi
	teardown_test_env
	return 0
}

test_ci_repair_archives_trusted_terminal_outcome() {
	setup_test_env
	define_feedback_helpers || { print_result "defines feedback helpers for terminal outcomes" 1 "could not extract feedback helpers"; teardown_test_env; return 0; }

	local lease_dir="${AIDEVOPS_CI_REPAIR_STATE_DIR}/outcome-contract"
	local state_file="${lease_dir}/state.json" outcome_file="" outcome_id="" finished_at="" summary=""
	local markdown_tick=$'\x60'
	mkdir -p "$lease_dir"
	_ci_repair_write_state "$state_file" "owner/repo" "100" "$TEST_PR_HEAD_SHA" "feature/repair" \
		"fingerprint" "${TEST_ROOT}/worktrees/repair" "999999" "stale" "1" "dispatched" "ci-repair-contract"
	outcome_file=$(_ci_repair_outcome_file "$lease_dir" "1")
	outcome_id=$(jq -r '.outcome_id' "$state_file")
	finished_at=$(date +%s)
	printf 'session_key=ci-repair-contract\noutcome_id=%s\nreason=rate_limit<script>\nsession_count=0\nretry_class=infrastructure\nfinished_at=%s\n' \
		"$outcome_id" "$finished_at" >"$outcome_file"

	if ! _ci_repair_archive_attempt "$state_file" "$lease_dir" "1"; then
		print_result "trusted terminal outcome archives atomically" 1 "archive failed"
		teardown_test_env
		return 0
	fi
	summary=$(_ci_repair_attempt_summary "$lease_dir")
	if ! jq -e '.stage == "worker_runtime" and .result == "retryable" and .failure_reason == "rate_limitscript" and .next_action == "retry_infrastructure" and .session_count == 0' \
		"${lease_dir}/state-attempt-1.json" >/dev/null 2>&1; then
		print_result "trusted terminal outcome projects sanitized lifecycle fields" 1 "archive=$(<"${lease_dir}/state-attempt-1.json")"
	elif [[ -f "$state_file" || -f "$outcome_file" ]]; then
		print_result "trusted terminal outcome consumes live state files" 1 "state or outcome file remained"
	elif [[ "$summary" != *"result=${markdown_tick}retryable${markdown_tick}"*"failure_reason=${markdown_tick}rate_limitscript${markdown_tick}"*"next_action=${markdown_tick}retry_infrastructure${markdown_tick}"* ]]; then
		print_result "trusted terminal outcome renders bounded fallback summary" 1 "summary=${summary}"
	else
		print_result "trusted terminal outcome is sanitized, archived, and summarized" 0
	fi
	teardown_test_env
	return 0
}

test_ci_feedback_emits_terminal_failure_with_conclusion_and_url() {
	setup_test_env
	TEST_CHECK_SCENARIO="terminal_failure"
	define_feedback_helpers || { print_result "defines feedback helpers for terminal failure" 1 "could not extract feedback helpers"; teardown_test_env; return 0; }

	_dispatch_ci_fix_worker "100" "owner/repo" "42"
	sleep 1

	local prompt_file=""
	prompt_file=$(find "$AIDEVOPS_CI_REPAIR_STATE_DIR" -name prompt.md -type f -print -quit)
	if [[ -z "$prompt_file" ]] || ! grep -qF '**Lint**: failure — [check URL](https://github.com/owner/repo/actions/runs/123/job/456)' "$prompt_file"; then
		print_result "terminal failure dispatch includes conclusion and check URL" 1 "Dispatch log: $(cat "$GH_LOG")"
	elif ! grep -q "${TEST_ROOT}/worktrees/.*|1|expected-runner|run --role worker.*--dir ${TEST_ROOT}/worktrees/" "$GH_LOG"; then
		print_result "terminal failure dispatch uses matching worker worktree env and directory" 1 "Dispatch log: $(cat "$GH_LOG")"
	elif grep -qF 'gh pr close 100' "$GH_LOG"; then
		print_result "terminal failure preserves existing PR" 1 "Unexpected close: $(cat "$GH_LOG")"
	else
		print_result "terminal failure dispatches against and preserves existing PR" 0
	fi
	teardown_test_env
	return 0
}

test_ci_repair_uses_merge_required_contexts() {
	local scenario="" selected="" actionable="" expected=0
	local filter='(.bucket == "fail") and (.state == "FAILURE") and ((.link // "") != "")'
	for scenario in failure pending advisory lookup_failed read_failed baseline; do
		setup_test_env
		define_feedback_helpers || return 1
		TEST_CHECK_SCENARIO="merge_required_subset"
		TEST_MERGE_REQUIRED_CONTEXTS="Qlty Regression Gate"
		TEST_ALL_CHECKS='[{"name":"Qlty Regression Gate","bucket":"fail","state":"FAILURE","link":"https://github.com/owner/repo/actions/runs/123/job/456"},{"name":"Advisory","bucket":"fail","state":"FAILURE","link":"https://github.com/owner/repo/actions/runs/123/job/457"}]'
		expected=0
		case "$scenario" in
		failure) expected=1 ;;
		pending) TEST_ALL_CHECKS=$(jq -c '.[0].bucket = "pending" | .[0].state = "IN_PROGRESS"' <<<"$TEST_ALL_CHECKS"); TEST_ALL_CHECKS_RC=8 ;;
		advisory) TEST_MERGE_REQUIRED_CONTEXTS="maintainer-gate" ;;
		lookup_failed) TEST_MERGE_REQUIRED_RC=1 ;;
		read_failed) TEST_ALL_CHECKS_RC=2 ;;
		baseline)
			TEST_MERGE_REQUIRED_CONTEXTS="Qlty Smell Threshold"
			TEST_ALL_CHECKS='[{"name":"Qlty Smell Threshold","bucket":"fail","state":"FAILURE","link":"https://github.com/owner/repo/actions/runs/123/job/456"},{"name":"Qlty Smell Regression","bucket":"pass","state":"SUCCESS","link":""}]'
			expected=1
			;;
		esac
		selected=$(_ci_repair_checks_for_dispatch "owner/repo" "100")
		if [[ "$scenario" == "baseline" ]]; then
			selected=$(_ci_filter_nonrequired_baseline_evidence "owner/repo" "100" "$selected")
		fi
		actionable=$(jq -c "[.[] | select($filter)]" <<<"$selected")
		if [[ "$(jq length <<<"$actionable")" != "$expected" ]] ||
			jq -e 'any(.[]; .name == "Advisory")' <<<"$selected" >/dev/null; then
			print_result "merge-required evidence: $scenario" 1 "$selected"
		else
			print_result "merge-required evidence: $scenario" 0
		fi
		if [[ "$scenario" == "failure" ]]; then
			_dispatch_ci_fix_worker "100" "owner/repo" "42"
			_dispatch_ci_fix_worker "100" "owner/repo" "42"
			# grep, not rg: CI runners do not install ripgrep (GH#35943).
			if [[ "$(grep -cF -- 'run --role worker' "$GH_LOG")" == "1" ]] &&
				! grep -qF -- 'gh pr close' "$GH_LOG"; then
				print_result "merge-required terminal failure has one in-place repair owner" 0
			else
				print_result "merge-required terminal failure has one in-place repair owner" 1
			fi
		fi
		teardown_test_env
	done
	return 0
}

test_ci_feedback_preserves_supplied_nonrequired_baseline_evidence() {
	setup_test_env
	TEST_CHECK_SCENARIO="nonrequired_baseline"
	define_feedback_helpers || { print_result "defines feedback helpers for supplied preflight evidence" 1 "could not extract feedback helpers"; teardown_test_env; return 0; }

	local supplied='[{"name":"Qlty Smell Threshold","bucket":"fail","state":"FAILURE","conclusion":"failure","link":"https://github.com/owner/repo/actions/runs/125/job/791"}]'
	_dispatch_ci_fix_worker "100" "owner/repo" "42" "$supplied"

	if grep -qF 'PR #100: CI repair' "$GH_LOG"; then
		print_result "non-required baseline failure preserves PR and skips CI repair" 1 "Dispatch log: $(cat "$GH_LOG")"
	elif ! grep -qF 'no actionable failed checks' "$LOGFILE"; then
		print_result "non-required baseline failure preserves PR and skips CI repair" 1 "Log: $(cat "$LOGFILE")"
	else
		print_result "non-required baseline failure preserves PR and skips CI repair" 0
	fi
	teardown_test_env
	return 0
}

test_ci_feedback_defers_when_head_changes_during_collection() {
	setup_test_env
	export TEST_INITIAL_PR_HEAD_SHA="1111111111111111111111111111111111111111"
	define_feedback_helpers || { print_result "defines feedback helpers for moving head" 1 "could not extract feedback helpers"; teardown_test_env; return 0; }

	_dispatch_ci_fix_worker "100" "owner/repo" "42"
	if grep -q '^worktree add ' "$GH_LOG"; then
		print_result "moving PR head defers stale CI evidence" 1 "Dispatch log: $(cat "$GH_LOG")"
	elif ! grep -qF 'head changed while collecting CI evidence' "$LOGFILE"; then
		print_result "moving PR head records repair deferral" 1 "Log: $(cat "$LOGFILE")"
	else
		print_result "CI evidence is not bound to a concurrently changed head" 0
	fi
	teardown_test_env
	return 0
}

test_ci_feedback_defers_without_initial_head_snapshot() {
	setup_test_env
	export TEST_INITIAL_PR_HEAD_EMPTY="1"
	define_feedback_helpers || { print_result "defines feedback helpers for missing head snapshot" 1 "could not extract feedback helpers"; teardown_test_env; return 0; }

	_dispatch_ci_fix_worker "100" "owner/repo" "42"
	if grep -q '^worktree add ' "$GH_LOG"; then
		print_result "missing PR head snapshot defers CI repair" 1 "Dispatch log: $(cat "$GH_LOG")"
	elif ! grep -qF 'head snapshot unavailable' "$LOGFILE"; then
		print_result "missing PR head snapshot records repair deferral" 1 "Log: $(cat "$LOGFILE")"
	else
		print_result "CI repair fails closed without an initial head snapshot" 0
	fi
	teardown_test_env
	return 0
}

test_ci_feedback_refuses_ownership_label_added_before_launch() {
	setup_test_env
	TEST_CHECK_SCENARIO="terminal_failure"
	define_feedback_helpers || { print_result "defines feedback helpers for launch-time labels" 1 "could not extract feedback helpers"; teardown_test_env; return 0; }

	local label="" prompt_file=""
	for label in no-takeover needs-maintainer-review external-contributor; do
		export TEST_DISPATCH_PR_LABELS="origin:worker,${label}"
		_dispatch_ci_fix_worker "100" "owner/repo" "42"
	done
	unset TEST_DISPATCH_PR_LABELS
	# The state dir stays absent when nothing launched; find then exits non-zero.
	prompt_file=$(find "$AIDEVOPS_CI_REPAIR_STATE_DIR" -name prompt.md -type f -print -quit 2>/dev/null) || prompt_file=""
	if [[ -n "$prompt_file" ]] || grep -qF 'run --role worker' "$GH_LOG"; then
		print_result "launch-time ownership label stops CI repair" 1 "Dispatch log: $(cat "$GH_LOG")"
	elif [[ "$(grep -cF 'gained an ownership label' "$LOGFILE")" != "3" ]]; then
		print_result "launch-time ownership label records each refusal" 1 "Log: $(cat "$LOGFILE")"
	else
		print_result "CI repair re-reads ownership labels at the launch boundary" 0
	fi
	teardown_test_env
	return 0
}

test_ci_feedback_skips_infra_timeout_checks() {
	setup_test_env
	TEST_CHECK_SCENARIO="infra_timeout"
	define_feedback_helpers || { print_result "defines feedback helpers for infra timeout" 1 "could not extract feedback helpers"; teardown_test_env; return 0; }

	_dispatch_ci_fix_worker "100" "owner/repo" "42"

	if grep -qF 'CI Repair Feedback' "${TEST_ROOT}/issue-body.txt"; then
		print_result "infra timeout checks do not emit CI repair feedback" 1 "Body: $(cat "${TEST_ROOT}/issue-body.txt")"
	else
		print_result "infra timeout checks do not emit CI repair feedback" 0
	fi
	teardown_test_env
	return 0
}

test_ci_feedback_skips_failed_check_with_exit_143_log() {
	setup_test_env
	TEST_CHECK_SCENARIO="log_exit_143"
	define_feedback_helpers || { print_result "defines feedback helpers for log exit 143" 1 "could not extract feedback helpers"; teardown_test_env; return 0; }

	_dispatch_ci_fix_worker "100" "owner/repo" "42"

	if grep -qF 'CI Repair Feedback' "${TEST_ROOT}/issue-body.txt"; then
		print_result "failed check with exit 143 log does not emit CI repair feedback" 1 "Body: $(cat "${TEST_ROOT}/issue-body.txt")"
	elif ! grep -qF 'classified as infrastructure failure' "$LOGFILE"; then
		print_result "failed check with exit 143 log records infrastructure classification" 1 "Log: $(cat "$LOGFILE")"
	else
		print_result "failed check with exit 143 log does not emit CI repair feedback" 0
	fi
	teardown_test_env
	return 0
}

test_ci_feedback_skips_registry_rate_limit_failure() {
	setup_test_env
	TEST_CHECK_SCENARIO="infra_registry_rate_limit"
	define_feedback_helpers || { print_result "defines feedback helpers for registry rate limit" 1 "could not extract feedback helpers"; teardown_test_env; return 0; }

	_dispatch_ci_fix_worker "100" "owner/repo" "42"

	if grep -qF 'PR #100: CI repair' "$GH_LOG"; then
		print_result "registry rate limit does not dispatch a code repair" 1 "Dispatch log: $(cat "$GH_LOG")"
	elif ! grep -qF 'classified as infrastructure failure' "$LOGFILE"; then
		print_result "registry rate limit records infrastructure classification" 1 "Log: $(cat "$LOGFILE")"
	else
		print_result "registry rate limit is classified as infrastructure" 0
	fi
	teardown_test_env
	return 0
}

test_ci_feedback_skips_registry_data_limit_failure() {
	setup_test_env
	TEST_CHECK_SCENARIO="infra_registry_data_limit"
	define_feedback_helpers || { print_result "defines feedback helpers for registry data limit" 1 "could not extract feedback helpers"; teardown_test_env; return 0; }

	_dispatch_ci_fix_worker "100" "owner/repo" "42"

	if grep -qF 'PR #100: CI repair' "$GH_LOG"; then
		print_result "registry data limit does not dispatch a code repair" 1 "Dispatch log: $(cat "$GH_LOG")"
	elif ! grep -qF 'classified as infrastructure failure' "$LOGFILE"; then
		print_result "registry data limit records infrastructure classification" 1 "Log: $(cat "$LOGFILE")"
	else
		print_result "registry data limit is classified as infrastructure" 0
	fi
	teardown_test_env
	return 0
}

test_ci_feedback_skips_dockerhub_pull_rate_limit_failure() {
	setup_test_env
	TEST_CHECK_SCENARIO="infra_dockerhub_rate_limit"
	define_feedback_helpers || { print_result "defines feedback helpers for Docker Hub rate limit" 1 "could not extract feedback helpers"; teardown_test_env; return 0; }

	_dispatch_ci_fix_worker "100" "owner/repo" "42"
	if grep -qF 'PR #100: CI repair' "$GH_LOG"; then
		print_result "Docker Hub pull rate limit does not dispatch code repair" 1 "Dispatch log: $(cat "$GH_LOG")"
	elif ! grep -qF 'classified as infrastructure failure' "$LOGFILE"; then
		print_result "Docker Hub pull rate limit records infrastructure classification" 1 "Log: $(cat "$LOGFILE")"
	else
		print_result "Docker Hub unauthenticated pull limit is classified as infrastructure" 0
	fi
	teardown_test_env
	return 0
}

test_ci_feedback_skips_github_api_rate_limit_failure() {
	setup_test_env
	TEST_CHECK_SCENARIO="infra_github_api_rate_limit"
	define_feedback_helpers || { print_result "defines feedback helpers for GitHub API rate limit" 1 "could not extract feedback helpers"; teardown_test_env; return 0; }

	_dispatch_ci_fix_worker "100" "owner/repo" "42"
	if grep -qF 'PR #100: CI repair' "$GH_LOG"; then
		print_result "GitHub API rate limit does not dispatch code repair" 1 "Dispatch log: $(cat "$GH_LOG")"
	elif ! grep -qF 'classified as infrastructure failure' "$LOGFILE"; then
		print_result "GitHub API rate limit records infrastructure classification" 1 "Log: $(cat "$LOGFILE")"
	elif ! grep -qF 'owner/repo|100|Lint|https://github.com/owner/repo/actions/runs/123/job/456' "${TEST_ROOT}/infra-rerun-calls.log" 2>/dev/null; then
		print_result "GitHub API rate limit requests bounded infrastructure rerun" 1 "Rerun calls missing or incorrect"
	else
		print_result "GitHub API installation limit requests bounded infrastructure rerun" 0
	fi
	teardown_test_env
	return 0
}

# GH#32869: a job GitHub refused to start for Actions billing/spending reasons
# is a capability failure — no code repair and no rerun.
test_ci_feedback_skips_billing_blocked_check() {
	setup_test_env
	TEST_CHECK_SCENARIO="billing_blocked"
	define_feedback_helpers || { print_result "defines feedback helpers for billing block" 1 "could not extract feedback helpers"; teardown_test_env; return 0; }

	_dispatch_ci_fix_worker "100" "owner/repo" "42"
	sleep 1
	local prompt_file=""
	prompt_file=$(find "$AIDEVOPS_CI_REPAIR_STATE_DIR" -name prompt.md -type f -print -quit 2>/dev/null) || prompt_file=""
	if [[ -n "$prompt_file" ]] || grep -qF 'CI Repair Feedback' "${TEST_ROOT}/issue-body.txt"; then
		print_result "billing-blocked check does not dispatch code repair" 1 "Dispatch log: $(cat "$GH_LOG")"
	elif [[ -s "${TEST_ROOT}/infra-rerun-calls.log" ]]; then
		print_result "billing-blocked check does not request a rerun" 1 "Rerun calls: $(cat "${TEST_ROOT}/infra-rerun-calls.log")"
	elif ! grep -qF "check 'Lint' classified as Actions billing/spending block — no code repair, no rerun" "$LOGFILE"; then
		print_result "billing-blocked check records billing classification" 1 "Log: $(cat "$LOGFILE")"
	else
		print_result "billing-blocked check skips code repair and rerun" 0
	fi
	teardown_test_env
	return 0
}

# A zero-step job without a billing annotation keeps the existing routing:
# no infra log signature, so it remains actionable repair evidence.
test_ci_feedback_keeps_zero_step_check_without_billing_annotation() {
	setup_test_env
	TEST_CHECK_SCENARIO="zero_step_no_annotation"
	define_feedback_helpers || { print_result "defines feedback helpers for zero-step job" 1 "could not extract feedback helpers"; teardown_test_env; return 0; }

	_dispatch_ci_fix_worker "100" "owner/repo" "42"
	sleep 1
	local prompt_file=""
	prompt_file=$(find "$AIDEVOPS_CI_REPAIR_STATE_DIR" -name prompt.md -type f -print -quit)
	if grep -qF 'billing/spending block' "$LOGFILE"; then
		print_result "zero-step check without annotation is not billing-classified" 1 "Log: $(cat "$LOGFILE")"
	elif ! grep -qF 'annotations repos/owner/repo/check-runs/456/annotations' "${TEST_ROOT}/gh-annotations.log" 2>/dev/null; then
		print_result "zero-step check reads check-run annotations" 1 "Annotations lookup missing"
	elif [[ -s "${TEST_ROOT}/infra-rerun-calls.log" ]]; then
		print_result "zero-step check without annotation does not request a rerun" 1 "Rerun calls: $(cat "${TEST_ROOT}/infra-rerun-calls.log")"
	elif [[ -z "$prompt_file" ]] || ! grep -qF '**Lint**: failure — [check URL](https://github.com/owner/repo/actions/runs/123/job/456)' "$prompt_file"; then
		print_result "zero-step check without annotation keeps repair routing" 1 "Dispatch log: $(cat "$GH_LOG")"
	else
		print_result "zero-step check without billing annotation keeps existing routing" 0
	fi
	teardown_test_env
	return 0
}

test_ci_feedback_owner_arrives_during_routing() {
	setup_test_env
	define_feedback_helpers || return 1
	export TEST_CLAIM_ON_ASSIGNEE_READ=1
	local rc=0
	_transition_issue_for_redispatch 42 owner/repo source:ci-feedback || rc=$?
	if [[ "$rc" == 75 ]] && ! grep -q 'gh issue edit\|gh pr close' "$GH_LOG"; then
		print_result "interactive claim arriving during assignee read prevents destructive routing" 0
	else
		print_result "interactive claim arriving during assignee read prevents destructive routing" 1 "rc=$rc"
	fi
	unset TEST_CLAIM_ON_ASSIGNEE_READ
	# A guarded takeover can also change PR ownership after the issue snapshot.
	printf 'origin:interactive\n' >"${TEST_ROOT}/pr-labels.txt"
	rc=0
	_feedback_route_close_and_finish ci 100 owner/repo 42 "$TEST_PR_HEAD_SHA" ci-feedback-routed completion fixture comment OPEN start || rc=$?
	if [[ "$rc" == 75 ]] && ! grep -q 'gh pr close' "$GH_LOG"; then
		print_result "fresh interactive PR metadata prevents stale worker-origin close" 0
	else
		print_result "fresh interactive PR metadata prevents stale worker-origin close" 1 "rc=$rc"
	fi
	teardown_test_env
	return 0
}

# GH#41476: capacity-gate refusals happen before any worker and must not
# consume the bounded repair budget.
test_ci_repair_capacity_refusals_do_not_consume_budget() {
	setup_test_env
	export TEST_WORKTREE_ADD_FAIL="capacity"
	define_feedback_helpers || { print_result "defines feedback helpers for capacity refusals" 1 "could not extract feedback helpers"; teardown_test_env; return 0; }

	local attempt=0 close_count=0 claim_count=0
	for attempt in 1 2 3 4; do
		_dispatch_ci_fix_worker "100" "owner/repo" "42"
	done
	close_count=$(grep -cF 'gh pr close 100' "$GH_LOG" || true)
	claim_count=$(find "$AIDEVOPS_CI_REPAIR_STATE_DIR" -name 'attempt-*.claim' | wc -l | tr -d ' ')
	if [[ "$close_count" -ne 0 || "$claim_count" -ne 0 ]]; then
		print_result "capacity refusals leave repair budget unconsumed" 1 "closes=${close_count} claims=${claim_count}"
	else
		print_result "capacity refusals leave repair budget unconsumed" 0
	fi
	teardown_test_env
	return 0
}

test_ci_repair_preserves_pr_until_launch_retries_exhausted() {
	setup_test_env
	export TEST_WORKTREE_ADD_FAIL="1"
	define_feedback_helpers || { print_result "defines feedback helpers for retryable launch failures" 1 "could not extract feedback helpers"; teardown_test_env; return 0; }

	local first_close_count=0 second_close_count=0 final_close_count=0 first_state_file=""
	local markdown_tick=$'\x60' expected_outcome_line=""
	expected_outcome_line="stage=${markdown_tick}worktree_create${markdown_tick}; result=${markdown_tick}launch_failed${markdown_tick}; failure_reason=${markdown_tick}worktree_helper_failed${markdown_tick}; next_action=${markdown_tick}inspect_worktree_helper_log_and_retry${markdown_tick}"
	_dispatch_ci_fix_worker "100" "owner/repo" "42"
	first_close_count=$(grep -cF 'gh pr close 100' "$GH_LOG" || true)
	first_state_file=$(find "$AIDEVOPS_CI_REPAIR_STATE_DIR" -name state.json -type f -print -quit)
	if [[ -z "$first_state_file" ]] || ! jq -e '
		.status == "worktree_failed" and .stage == "worktree_create" and
		.failure_reason == "worktree_helper_failed" and
		.next_action == "inspect_worktree_helper_log_and_retry"' "$first_state_file" >/dev/null 2>&1; then
		print_result "terminal worktree failure persists actionable lifecycle fields" 1 \
			"state=${first_state_file:+$(<"$first_state_file")}"
		teardown_test_env
		return 0
	fi
	print_result "terminal worktree failure persists actionable lifecycle fields" 0
	_dispatch_ci_fix_worker "100" "owner/repo" "42"
	second_close_count=$(grep -cF 'gh pr close 100' "$GH_LOG" || true)
	_dispatch_ci_fix_worker "100" "owner/repo" "42"
	final_close_count=$(grep -cF 'gh pr close 100' "$GH_LOG" || true)

	if [[ "$first_close_count" -ne 0 || "$second_close_count" -ne 0 ]]; then
		print_result "retryable CI repair failures preserve the PR" 1 "close counts before exhaustion: first=${first_close_count}, second=${second_close_count}"
	elif [[ "$final_close_count" -ne 1 ]]; then
		print_result "exhausted CI repair failures take one durable fallback" 1 "final close count=${final_close_count}; GH log: $(cat "$GH_LOG")"
	elif ! grep -qF '### In-place repair attempt outcomes' "${TEST_ROOT}/issue-body.txt" \
		|| ! grep -qF "$expected_outcome_line" "${TEST_ROOT}/issue-body.txt"; then
		print_result "exhausted CI repair fallback includes durable attempt outcomes" 1 "Body: $(cat "${TEST_ROOT}/issue-body.txt")"
	elif grep -qF 'review-repair:non-closing' "${TEST_ROOT}/issue-body.txt"; then
		print_result "a closing source PR gets no non-closing receipt" 1 "Body: $(cat "${TEST_ROOT}/issue-body.txt")"
	else
		print_result "CI repair preserves the PR until bounded launch retries exhaust" 0
	fi
	teardown_test_env
	return 0
}

# A For/Ref source PR is a partial delivery: the exhausted CI fallback must
# persist the non-closing receipt so the replacement PR keeps For #N.
test_ci_repair_fallback_preserves_non_closing_linkage() {
	setup_test_env
	export TEST_WORKTREE_ADD_FAIL="1"
	export TEST_PR_BODY=$'Partial delivery\n\nFor #42'
	define_feedback_helpers || { print_result "defines feedback helpers for non-closing CI fallback" 1 "could not extract feedback helpers"; unset TEST_PR_BODY; teardown_test_env; return 0; }
	local attempt=0 close_count=0
	for attempt in 1 2 3; do
		_dispatch_ci_fix_worker "100" "owner/repo" "42"
	done
	close_count=$(grep -cF 'gh pr close 100' "$GH_LOG" || true)
	if [[ "$close_count" -ne 1 ]]; then
		print_result "non-closing source PR takes one durable CI fallback" 1 "close count=${close_count}; GH log: $(cat "$GH_LOG")"
	elif ! grep -qF '<!-- aidevops:review-repair:non-closing:42 -->' "${TEST_ROOT}/issue-body.txt"; then
		print_result "CI fallback persists the non-closing receipt for a For/Ref source PR" 1 "Body: $(cat "${TEST_ROOT}/issue-body.txt")"
	else
		print_result "CI fallback persists the non-closing receipt for a For/Ref source PR" 0
	fi
	unset TEST_PR_BODY
	teardown_test_env
	return 0
}

test_ci_repair_recovers_one_stale_lease_then_exhausts() {
	setup_test_env
	export TEST_WORKER_SLEEP_SECONDS="0.2"
	define_feedback_helpers || { print_result "defines feedback helpers for stale repair lease" 1 "could not extract feedback helpers"; teardown_test_env; return 0; }

	_dispatch_ci_fix_worker "100" "owner/repo" "42"
	sleep 1
	_dispatch_ci_fix_worker "100" "owner/repo" "42"
	sleep 1
	_dispatch_ci_fix_worker "100" "owner/repo" "42"

	local worktree_count=0 archived_attempt=""
	worktree_count=$(grep -c '^worktree add ' "$GH_LOG" || true)
	archived_attempt=$(find "$AIDEVOPS_CI_REPAIR_STATE_DIR" -name state-attempt-2.json -type f -exec jq -r '.attempt // empty' {} \;)
	if [[ "$worktree_count" -ne 1 || "$archived_attempt" != "2" ]]; then
		print_result "stale CI repair lease resumes one worktree for a bounded retry" 1 "worktrees=${worktree_count}, archived_attempt=${archived_attempt}"
	elif ! grep -qF 'recovering stale repair' "$LOGFILE"; then
		print_result "stale CI repair retry is observable" 1 "Log: $(cat "$LOGFILE")"
	elif ! grep -qF 'resuming stale repair worktree' "$LOGFILE"; then
		print_result "stale CI repair preserves prior worktree evidence" 1 "Log: $(cat "$LOGFILE")"
	elif ! grep -qF 'exhausted 2 attempts' "$LOGFILE"; then
		print_result "exhausted CI repair lease is observable" 1 "Log: $(cat "$LOGFILE")"
	elif ! grep -qF 'gh pr close 100' "$GH_LOG"; then
		print_result "exhausted CI repair lease takes durable fallback" 1 "GH log: $(cat "$GH_LOG")"
	else
		print_result "stale CI repair lease retries once then takes durable fallback" 0
	fi
	teardown_test_env
	return 0
}

test_ci_repair_consumes_abandoned_append_only_claim() {
	setup_test_env
	export AIDEVOPS_CI_REPAIR_LOCK_GRACE_SECONDS="0"
	define_feedback_helpers || { print_result "defines feedback helpers for incomplete lease" 1 "could not extract feedback helpers"; teardown_test_env; return 0; }

	local lease_dir="${AIDEVOPS_CI_REPAIR_STATE_DIR}/incomplete"
	local action=""
	mkdir -p "${lease_dir}/attempt-1.claim"
	printf '{"pid":999999,"pid_start":"stale"}\n' >"${lease_dir}/attempt-1.claim/owner.json"
	# GH#38194: the harness stub reports every mtime as `date +%s`, sampled after
	# _ci_repair_lock_is_stale has read `now`. Across a second boundary the claim
	# looks one second in the future, and zero grace then reports it "active".
	# Pin this abandoned claim in the past; the next define_feedback_helpers call
	# restores the harness stub.
	_file_mtime_epoch() { local file_path="$1"; [[ -e "$file_path" ]] || return 1; printf '0\n'; return 0; }
	action=$(_ci_repair_claim_lease "$lease_dir" "owner/repo" "100" "$TEST_PR_HEAD_SHA" \
		"fingerprint" "2" "feature/repair" "ci-repair-test")

	if [[ "$action" != "launch|2|" ]]; then
		print_result "abandoned CI repair attempt advances safely" 1 "action=${action}"
	elif ! jq -e '.status == "preparing" and .attempt == 2 and .session == "ci-repair-test"' "${lease_dir}/state.json" >/dev/null; then
		print_result "reclaimed CI repair state is complete JSON" 1 "State: $(cat "${lease_dir}/state.json")"
	else
		print_result "abandoned append-only claim is consumed without lock replacement" 0
	fi
	teardown_test_env
	return 0
}

test_ci_repair_waits_for_prelock_startup_before_retry() {
	setup_test_env
	export AIDEVOPS_CI_REPAIR_LOCK_GRACE_SECONDS="0"
	export AIDEVOPS_CI_REPAIR_LAUNCH_GRACE_SECONDS="240"
	define_feedback_helpers || { print_result "defines feedback helpers for startup grace" 1 "could not extract feedback helpers"; teardown_test_env; return 0; }

	local lease_dir="${AIDEVOPS_CI_REPAIR_STATE_DIR}/startup-grace"
	local state_file="${lease_dir}/state.json"
	local action="" expired_action=""
	mkdir -p "${lease_dir}/attempt-1.claim"
	printf '{"pid":999999,"pid_start":"stale"}\n' >"${lease_dir}/attempt-1.claim/owner.json"
	_ci_repair_write_state "$state_file" "owner/repo" "100" "$TEST_PR_HEAD_SHA" "feature/repair" \
		"fingerprint" "${TEST_ROOT}/worktrees/preserved" "999999" "stale" "1" "preparing" "ci-repair-test"
	action=$(_ci_repair_claim_lease "$lease_dir" "owner/repo" "100" "$TEST_PR_HEAD_SHA" \
		"fingerprint" "2" "feature/repair" "ci-repair-test")
	jq '.updated_at = 0' "$state_file" >"${state_file}.tmp"
	mv "${state_file}.tmp" "$state_file"
	expired_action=$(_ci_repair_claim_lease "$lease_dir" "owner/repo" "100" "$TEST_PR_HEAD_SHA" \
		"fingerprint" "2" "feature/repair" "ci-repair-test")

	if [[ "$action" != "active" ]]; then
		print_result "pre-lock startup grace suppresses duplicate launch" 1 "action=${action}"
	elif [[ "$expired_action" != "launch|2|${TEST_ROOT}/worktrees/preserved" ]]; then
		print_result "expired startup grace permits bounded retry" 1 "expired_action=${expired_action}"
	else
		print_result "pre-lock startup grace blocks overlap then permits bounded retry" 0
	fi
	teardown_test_env
	return 0
}

# Ask verify-runtime's dispatch validator whether a lease admits a dispatch.
# The stub worker is this shell's child, not the verifier's ancestor, so only
# the ancestry step is stubbed; the state root is the fixture's Pulse root.
runtime_verify_lease_admits() {
	local repo="$1"
	local pr="$2"
	local head="$3"
	local dispatch="$4"
	(
		print_error() { printf '%s\n' "$1" >>"${LOGFILE}"; return 0; }
		# shellcheck source=../full-loop-helper-verify-runtime.sh
		source "${SCRIPT_DIR}/../full-loop-helper-verify-runtime.sh" || exit 1
		_verify_runtime_dispatch_state_root() { printf '%s\n' "$AIDEVOPS_CI_REPAIR_STATE_DIR"; return 0; }
		_verify_runtime_pid_is_ancestor() { return 0; }
		_verify_runtime_dispatch_record_matches "$repo" "$pr" "$head" "$dispatch"
	)
	return $?
}

# GH#40607: the real launcher hands a runtime-verify-high worker its kind,
# session and repository, and publishes the lease verify-runtime accepts. A
# CI repair launch on the same head hands over neither, and its lease is not
# a verifier lease.
test_runtime_verify_launch_publishes_verifier_lease() {
	setup_test_env
	export TEST_WORKER_SLEEP_SECONDS="30"
	define_feedback_helpers || { print_result "defines runtime-verify launch helpers" 1 "could not extract feedback helpers"; teardown_test_env; return 0; }
	local repo_hash="" kind_hash="" session_key="" lease_dir="" rc=0 repair_admits=0 verify_admits=0
	local repair_env="" verify_env="" repair_pid="" verify_pid=""
	repo_hash=$(_ci_repair_hash_text "owner/repo")
	kind_hash=$(_ci_repair_hash_text "runtime-verify-high")
	session_key=$(_ci_repair_session_key "owner/repo" "100" "$TEST_PR_HEAD_SHA")
	lease_dir="${AIDEVOPS_CI_REPAIR_STATE_DIR}/${repo_hash}-100-${TEST_PR_HEAD_SHA}"
	mkdir -p "$lease_dir"

	_ci_repair_launch_worker "$lease_dir" "$AIDEVOPS_HEADLESS_RUNTIME_HELPER" "owner/repo" "100" "42" \
		"$TEST_PR_HEAD_SHA" "feature/repair" "ci-fingerprint" "${TEST_ROOT}/worktrees/repair" \
		"1" "$session_key" "${TEST_ROOT}/prompt.md" || rc=$?
	repair_env=$(sed -n '$p' "${GH_LOG}.verify-env" 2>/dev/null)
	runtime_verify_lease_admits "owner/repo" "100" "$TEST_PR_HEAD_SHA" "$session_key" && repair_admits=1
	repair_pid=$(jq -r '.pid // empty' "${lease_dir}/state.json" 2>/dev/null)
	[[ "$repair_pid" =~ ^[0-9]+$ ]] && kill "$repair_pid" 2>/dev/null

	_CI_REPAIR_RUNTIME_VERIFY_KIND="runtime-verify-high" _ci_repair_launch_worker \
		"$lease_dir" "$AIDEVOPS_HEADLESS_RUNTIME_HELPER" "owner/repo" "100" "42" \
		"$TEST_PR_HEAD_SHA" "feature/repair" "$kind_hash" "${TEST_ROOT}/worktrees/verify" \
		"1" "$session_key" "${TEST_ROOT}/prompt.md" || rc=$?
	verify_env=$(sed -n '$p' "${GH_LOG}.verify-env" 2>/dev/null)
	runtime_verify_lease_admits "owner/repo" "100" "$TEST_PR_HEAD_SHA" "$session_key" && verify_admits=1

	if [[ "$rc" -ne 0 ]]; then
		print_result "runtime-verify launch publishes the verifier lease" 1 "launch rc=${rc}, log=$(<"$LOGFILE")"
	elif [[ "$repair_env" != "||owner/repo" || "$repair_admits" -ne 0 ]]; then
		print_result "CI repair launch hands over no verifier identity" 1 "env=${repair_env}, admitted=${repair_admits}"
	elif [[ "$verify_env" != "runtime-verify-high|${session_key}|owner/repo" ]]; then
		print_result "runtime-verify launch passes kind, session and repository" 1 "env=${verify_env}"
	elif [[ "$verify_admits" -ne 1 ]]; then
		print_result "verify-runtime accepts the lease the launcher published" 1 "state=$(<"${lease_dir}/state.json"), log=$(<"$LOGFILE")"
	elif runtime_verify_lease_admits "owner/other" "100" "$TEST_PR_HEAD_SHA" "$session_key" ||
		runtime_verify_lease_admits "owner/repo" "101" "$TEST_PR_HEAD_SHA" "$session_key"; then
		print_result "verifier lease is bound to its repository and PR" 1 "another repository or PR was admitted"
	else
		print_result "runtime-verify launch passes its identity and publishes the lease verify-runtime accepts" 0
	fi
	verify_pid=$(jq -r '.pid // empty' "${lease_dir}/state.json" 2>/dev/null)
	[[ "$verify_pid" =~ ^[0-9]+$ ]] && kill "$verify_pid" 2>/dev/null || true
	teardown_test_env
	return 0
}

test_ci_feedback_skips_advisory_failure_when_required_clean() {
	setup_test_env
	TEST_CHECK_SCENARIO="advisory_failure"
	define_feedback_helpers || { print_result "defines feedback helpers for advisory failure" 1 "could not extract feedback helpers"; teardown_test_env; return 0; }

	_dispatch_ci_fix_worker "100" "owner/repo" "42"
	if grep -qF 'PR #100: CI repair' "$GH_LOG"; then
		print_result "advisory-only failure does not dispatch CI repair" 1 "Dispatch log: $(cat "$GH_LOG")"
	else
		print_result "advisory-only failure does not dispatch CI repair" 0
	fi
	teardown_test_env
	return 0
}

test_missing_merge_gate_dependency_fails_harness() {
	setup_test_env
	define_process_helper || { print_result "missing merge-gate dependency fails harness" 1 "could not initialize merge-gate dependencies"; teardown_test_env; return 0; }
	unset -f _interactive_claim_fence_blocks_merge
	if _require_merge_gate_dependencies; then
		print_result "missing merge-gate dependency fails harness" 1 "dependency validation unexpectedly passed"
	else
		print_result "missing merge-gate dependency fails harness" 0
	fi
	teardown_test_env
	return 0
}
