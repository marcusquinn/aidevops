#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Regression coverage for GH#29507: the t2091 closed-issue guard has one
# explicit, audited, interactive-maintainer completion-bookkeeping exception.

set -uo pipefail

SCRIPT_DIR_TEST="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
SCRIPTS_DIR="$(cd "${SCRIPT_DIR_TEST}/.." && pwd)" || exit 1
TMP_ROOT=$(mktemp -d -t gh29507.XXXXXX) || exit 1
trap 'rm -rf "$TMP_ROOT"' EXIT

CALL_LOG="${TMP_ROOT}/calls.log"
MESSAGE_LOG="${TMP_ROOT}/messages.log"
CREATED_BODY_FILE="${TMP_ROOT}/created-body.md"
FIXTURE_ROOT="${TMP_ROOT}/repo"
mkdir -p "$FIXTURE_ROOT" || exit 1

TESTS_RUN=0
TESTS_FAILED=0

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
	printf 'FAIL %s: %s\n' "$name" "$detail" >&2
	return 0
}

extract_function() {
	local source_file="$1"
	local function_name="$2"
	sed -n "/^${function_name}() {/,/^}/p" "$source_file"
	return 0
}

COMMIT_HELPER="${SCRIPTS_DIR}/full-loop-helper-commit.sh"
BOOKKEEPING_HELPER="${SCRIPTS_DIR}/full-loop-helper-commit-bookkeeping.sh"
MAIN_HELPER="${SCRIPTS_DIR}/full-loop-helper.sh"
GATES_HELPER="${SCRIPTS_DIR}/full-loop-helper-commit-gates.sh"
# cmd_commit_and_pr validates the squash subject before any mutation.
# shellcheck source=../full-loop-helper-subject.sh
source "${SCRIPTS_DIR}/full-loop-helper-subject.sh"
# Metadata and bookkeeping share the production merge-base resolver.
# shellcheck source=../full-loop-helper-risk.sh
source "${SCRIPTS_DIR}/full-loop-helper-risk.sh"

eval "$(extract_function "$COMMIT_HELPER" _parse_commit_and_pr_args)"
eval "$(extract_function "$COMMIT_HELPER" _validate_keep_issue_open_request)"
eval "$(extract_function "$COMMIT_HELPER" _issue_authorizes_partial_delivery)"
eval "$(extract_function "$BOOKKEEPING_HELPER" _validate_completion_bookkeeping_request)"
eval "$(extract_function "$BOOKKEEPING_HELPER" _completion_bookkeeping_body_has_reference)"
eval "$(extract_function "$BOOKKEEPING_HELPER" _completion_bookkeeping_body_has_closing_reference)"
eval "$(extract_function "$BOOKKEEPING_HELPER" _verify_completion_bookkeeping_proof)"
eval "$(extract_function "$BOOKKEEPING_HELPER" _validate_completion_bookkeeping_paths)"
eval "$(extract_function "$BOOKKEEPING_HELPER" _validate_completion_bookkeeping_todo)"
eval "$(extract_function "$BOOKKEEPING_HELPER" _validate_completion_bookkeeping_pr_body)"
eval "$(extract_function "$BOOKKEEPING_HELPER" _validate_closed_issue_completion_bookkeeping)"
eval "$(extract_function "$COMMIT_HELPER" _create_or_continue_pr)"
eval "$(extract_function "$MAIN_HELPER" cmd_commit_and_pr)"
eval "$(extract_function "$GATES_HELPER" _apply_pr_base_arg)"
eval "$(extract_function "$MAIN_HELPER" _append_validator_testing_notes)"
eval "$(extract_function "$COMMIT_HELPER" _require_commit_and_pr_inputs)"
eval "$(extract_function "$MAIN_HELPER" _commit_and_pr_validate_title)"
eval "$(extract_function "$MAIN_HELPER" _diff_is_planning_only)"
eval "$(extract_function "$MAIN_HELPER" _pending_change_is_planning_only)"
eval "$(extract_function "$MAIN_HELPER" _commit_footer_is_non_closing)"
eval "$(extract_function "$COMMIT_HELPER" _commit_message_with_issue_footer)"
eval "$(extract_function "$COMMIT_HELPER" _review_repair_closing_keyword)"
eval "$(extract_function "$MAIN_HELPER" _commit_and_pr_platform_evidence_preflight)"
eval "$(extract_function "$MAIN_HELPER" _commit_and_pr_prepare_metadata)"
eval "$(extract_function "$COMMIT_HELPER" _commit_and_pr_platform_evidence_gate)"
eval "$(extract_function "$MAIN_HELPER" _commit_and_pr_check_readiness)"
eval "$(extract_function "$MAIN_HELPER" _commit_and_pr_publish)"

_commit_and_pr_privacy_scan() {
	return 0
}

macos_checks_evidence() {
	return 0
}

macos_checks_route() {
	return 0
}

_FULL_LOOP_TRUE="true"
FULL_LOOP_COMPLETION_BOOKKEEPING_AUDIT=""
FULL_LOOP_COMPLETION_BOOKKEEPING_FILES=""
HEADLESS=false
SCRIPT_DIR="${TMP_ROOT}/no-helper-binaries"

record_call() {
	local name="$1"
	printf '%s\n' "$name" >>"$CALL_LOG"
	return 0
}

call_count() {
	local name="$1"
	local count=""
	count=$(grep -cFx "$name" "$CALL_LOG" 2>/dev/null || true)
	printf '%s\n' "${count:-0}"
	return 0
}

print_info() {
	local message="$*"
	printf 'INFO %s\n' "$message" >>"$MESSAGE_LOG"
	return 0
}

print_error() {
	local message="$*"
	printf 'ERROR %s\n' "$message" >>"$MESSAGE_LOG"
	return 0
}

print_warning() {
	local message="$*"
	printf 'WARN %s\n' "$message" >>"$MESSAGE_LOG"
	return 0
}

print_success() {
	local message="$*"
	printf 'OK %s\n' "$message" >>"$MESSAGE_LOG"
	return 0
}

detect_session_origin() {
	printf '%s\n' "${TEST_SESSION_ORIGIN}"
	return 0
}

session_origin_label() {
	printf 'origin:%s\n' "${TEST_SESSION_ORIGIN}"
	return 0
}

_gh_current_user_allows_repo_write() {
	local repo_slug="$1"
	[[ -n "$repo_slug" && "$TEST_PERMISSION" == "allowed" ]]
	return $?
}

gh() {
	local area="${1:-}"
	shift || true
	local action="${1:-}"
	if [[ "$area" == "issue" && "$action" == "view" ]]; then
		printf '%s\t%s\n' "$TEST_ISSUE_STATE" "$TEST_ISSUE_REASON"
		return 0
	fi
	if [[ "$area" == "api" ]]; then
		if [[ "${TEST_PARTIAL_AUTH:-0}" == "1" && "${1:-}" == repos/*/issues/42 ]]; then
			jq -cn '{author_association:"OWNER",body:"brief\n<!-- aidevops:completion-contract:partial-delivery/v1 -->"}'
			return 0
		fi
		if [[ "$TEST_PROOF_LOOKUP" == "fail" ]]; then
			return 1
		fi
		jq -cn \
			--argjson number "$TEST_PROOF_NUMBER" \
			--arg state "$TEST_PROOF_STATE" \
			--arg merged_at "$TEST_PROOF_MERGED_AT" \
			--arg title "$TEST_PROOF_TITLE" \
			--arg body "$TEST_PROOF_BODY" \
			'{number:$number,state:$state,merged_at:$merged_at,title:$title,body:$body}'
		return $?
	fi
	return 1
}

git() {
	local command_name="${1:-}"
	shift || true
	local first_arg="${1:-}"
	local arguments=" $* "
	case "$command_name" in
	merge-base)
		printf '%s\n' 'fixture-merge-base'
		return 0
		;;
	diff)
		case "$arguments" in
		*" --diff-filter=D "*) printf '%s' "$TEST_DELETED_FILES" ;;
		*" --unified=0 "*) printf '%s\n' "$TEST_TODO_PATCH" ;;
		*" --name-only "*) printf '%s\n' "$TEST_CHANGED_FILES" ;;
		*) return 1 ;;
		esac
		return 0
		;;
	rev-parse)
		if [[ "$first_arg" == "--show-toplevel" ]]; then
			printf '%s\n' "$FIXTURE_ROOT"
			return 0
		fi
		if [[ "$first_arg" == "--verify" ]]; then
			printf '%s\n' 'fixture-commit'
			return 0
		fi
		return 1
		;;
	esac
	return 0
}

# GH#34052 PR-only scope has dedicated coverage in
# test-full-loop-merge-authority-guard.sh; these fixtures carry no marker.
_issue_pr_only_contract_state() {
	return 1
}

_validate_commit_and_pr_inputs() {
	local issue_number_arg="$1"
	local commit_message_arg="$2"
	[[ -n "$issue_number_arg" && -n "$commit_message_arg" ]] || return 1
	repo="example/repo"
	branch="feature/gh29507-test"
	return 0
}

_validate_explicit_pr_metadata() {
	local runtime_risk_arg="$1"
	local testing_level_arg="$2"
	[[ -n "$runtime_risk_arg" && -n "$testing_level_arg" ]] || return 1
	return 0
}

_validate_pending_runtime_metadata() {
	# This harness supplies only low-risk metadata fixtures; runtime-risk
	# derivation has separate coverage and does not use this synthetic git stub.
	[[ "$1" == "low" && "$2" == "self-assessed" ]]
	return $?
}

_stage_and_commit() {
	local commit_message="$1"
	[[ -n "$commit_message" ]] || return 1
	record_call "stage"
	return 0
}

_finalize_wip_history() {
	local commit_message="$1"
	[[ -n "$commit_message" ]] || return 1
	return 0
}

# GH#33253: no fixture in this suite exercises --replace-pr, so ancestry is
# always a no-op skip (mirrors the real helper's behavior without a replacement).
REPLACEMENT_PR_ANCESTRY_VALIDATED=0
_validate_replacement_pr_ancestry() {
	REPLACEMENT_PR_ANCESTRY_VALIDATED=0
	return 0
}

_run_project_validators() {
	local skip_hooks="$1"
	[[ "$skip_hooks" -ge 0 ]] || return 1
	return 0
}

_rebase_for_push() {
	local branch_name="$1"
	local skip_rebase="$2"
	[[ -n "$branch_name" && "$skip_rebase" -ge 0 ]] || return 1
	return 0
}

_resolve_remote_default_branch() {
	local remote_name="$1"
	[[ "$remote_name" == "origin" ]] || return 1
	printf 'main\n'
	return 0
}
_validate_stack_base() {
	return 0
}
_resolve_pr_base_branch() {
	_resolve_remote_default_branch "$@"
	return $?
}

_build_pr_body() {
	local issue_number="$1"
	local summary_what="$2"
	local summary_testing="$3"
	local files_changed="$4"
	local sig_footer="$5"
	local closing_keyword="${6:-Resolves}"
	[[ -n "$summary_what" && -n "$summary_testing" && -n "$files_changed" ]] || return 1
	[[ -n "$sig_footer" ]] || true
	if [[ -n "$TEST_FORCE_KEYWORD" ]]; then
		closing_keyword="$TEST_FORCE_KEYWORD"
	fi
	printf '## Summary\n\n%s\n\n%s #%s\n' "$summary_what" "$closing_keyword" "$issue_number"
	return 0
}

_compose_pr_title() {
	local issue_number="$1"
	local commit_message="$2"
	printf 'GH#%s: %s\n' "$issue_number" "$commit_message"
	return 0
}

_issue_has_parent_task_label() {
	local issue_number="$1"
	local repo_slug="$2"
	[[ -n "$issue_number" && -n "$repo_slug" ]] || return 1
	return 1
}

issue_open_pr_guard_check() {
	return 0
}

_validate_worker_claim() {
	local issue_number="$1"
	local repo_slug="$2"
	[[ -n "$issue_number" && -n "$repo_slug" ]] || return 1
	return 0
}

gh_issue_comment() {
	local issue_number="$1"
	[[ -n "$issue_number" ]] || return 1
	record_call "issue-comment"
	return 0
}

_push_branch() {
	local branch_name="$1"
	local skip_hooks="$2"
	[[ -n "$branch_name" && "$skip_hooks" -ge 0 ]] || return 1
	record_call "push"
	return 0
}

_create_pr() {
	local repo_slug="$1"
	local pr_title="$2"
	local pr_body="$3"
	local origin_label="$4"
	[[ -n "$repo_slug" && -n "$pr_title" && "$origin_label" == "origin:interactive" ]] || return 1
	printf '%s\n' "$pr_body" >"$CREATED_BODY_FILE"
	record_call "create-pr"
	printf '77\n'
	return 0
}

_post_merge_summary() {
	local pr_number="$1"
	local repo_slug="$2"
	local issue_number="$3"
	local summary_what="$4"
	local files_changed="$5"
	local summary_testing="$6"
	local summary_decisions="$7"
	[[ -n "$pr_number" && -n "$repo_slug" && -n "$issue_number" && -n "$summary_what" && -n "$files_changed" && -n "$summary_testing" ]] || return 1
	printf '%s\n' "$summary_decisions" >>"$MESSAGE_LOG"
	record_call "merge-summary"
	return 0
}

_label_issue_in_review() {
	local issue_number="$1"
	local repo_slug="$2"
	[[ -n "$issue_number" && -n "$repo_slug" ]] || return 1
	record_call "issue-in-review"
	return 0
}

_label_pr_in_review() {
	local pr_number="$1"
	local repo_slug="$2"
	[[ -n "$pr_number" && -n "$repo_slug" ]] || return 1
	return 0
}

is_loop_active() {
	return 1
}

_full_loop_record_phase() {
	local phase="$1"
	local pr_number="$2"
	[[ -n "$phase" && -n "$pr_number" ]] || return 1
	return 0
}

reset_case() {
	: >"$CALL_LOG"
	: >"$MESSAGE_LOG"
	: >"$CREATED_BODY_FILE"
	unset FULL_LOOP_HEADLESS AIDEVOPS_HEADLESS OPENCODE_HEADLESS CLAUDE_HEADLESS GITHUB_ACTIONS
	unset WORKER_ISSUE_NUMBER WORKER_REPO_SLUG AIDEVOPS_SESSION_ORIGIN
	HEADLESS=false
	TEST_SESSION_ORIGIN="interactive"
	TEST_PERMISSION="allowed"
	TEST_ISSUE_STATE="CLOSED"
	TEST_ISSUE_REASON="COMPLETED"
	TEST_PROOF_LOOKUP="ok"
	TEST_PROOF_NUMBER=900
	TEST_PROOF_STATE="closed"
	TEST_PROOF_MERGED_AT="2026-08-04T12:00:00Z"
	TEST_PROOF_TITLE="t4242: Deliver substantive work"
	TEST_PROOF_BODY="Resolves #42"
	TEST_CHANGED_FILES=$'TODO.md\ntodo/tasks/t4242-brief.md'
	TEST_DELETED_FILES=""
	TEST_FORCE_KEYWORD=""
	TEST_TODO_PATCH=$'diff --git a/TODO.md b/TODO.md\nindex 111..222 100644\n--- a/TODO.md\n+++ b/TODO.md\n@@ -1 +1 @@\n-- [ ] t4242 Terminal task ref:GH#42\n+- [x] t4242 Terminal task ref:GH#42 pr:#900 testing:self-assessed completed:2026-08-04'
	printf '%s\n' '- [x] t4242 Terminal task ref:GH#42 pr:#900 testing:self-assessed completed:2026-08-04' >"${FIXTURE_ROOT}/TODO.md"
	FULL_LOOP_COMPLETION_BOOKKEEPING_AUDIT=""
	FULL_LOOP_COMPLETION_BOOKKEEPING_FILES=""
	return 0
}

invoke_bookkeeping() {
	cmd_commit_and_pr \
		--issue 42 \
		--message "chore: reconcile terminal completion metadata" \
		--summary "Record terminal completion proof" \
		--testing "focused fixture passed" \
		--risk-level low \
		--testing-level self-assessed \
		--completion-bookkeeping \
		--proof-pr 900 \
		--task-id t4242
	return $?
}

invoke_default() {
	cmd_commit_and_pr \
		--issue 42 \
		--message "fix: late duplicate implementation" \
		--summary "Late implementation" \
		--testing "fixture" \
		--risk-level low \
		--testing-level self-assessed
	return $?
}

test_completed_success() {
	reset_case
	local output=""
	local rc=0
	output=$(invoke_bookkeeping) || rc=$?
	if [[ "$rc" -eq 0 && "$output" == "77" && "$(call_count push)" -eq 1 &&
	"$(call_count create-pr)" -eq 1 && "$(call_count merge-summary)" -eq 1 ]] &&
		grep -qF 'terminal issue #42 (COMPLETED)' "$MESSAGE_LOG" &&
		grep -qF 'merged proof PR #900' "$MESSAGE_LOG" &&
		grep -qF 'allowed files: TODO.md, todo/tasks/t4242-brief.md' "$MESSAGE_LOG" &&
		grep -qF 'non-closing reference: For #42' "$MESSAGE_LOG" &&
		grep -qF 'For #42' "$CREATED_BODY_FILE"; then
		pass "COMPLETED bookkeeping creates exactly one non-closing PR with audit evidence"
	else
		fail "COMPLETED bookkeeping creates exactly one non-closing PR with audit evidence" "rc=${rc} output=${output} calls=$(<"$CALL_LOG")"
	fi
	return 0
}

test_issue_prefixed_proof() {
	reset_case
	TEST_PROOF_TITLE="GH#42: Deliver substantive work"
	local rc=0
	invoke_bookkeeping >/dev/null || rc=$?
	if [[ "$rc" -eq 0 && "$(call_count push)" -eq 1 && "$(call_count create-pr)" -eq 1 ]]; then
		pass "bookkeeping accepts the exact issue-prefixed merged proof title"
	else
		fail "bookkeeping accepts the exact issue-prefixed merged proof title" "rc=${rc}"
	fi
	local title=""
	for title in "GH#43: Wrong issue" "GH#420: Numeric prefix collision" "GH#42 Missing colon" "t42420: Wrong task" "t4242 Missing colon"; do
		reset_case
		TEST_PROOF_TITLE="$title"
		rc=0
		invoke_bookkeeping >/dev/null || rc=$?
		if [[ "$rc" -ne 0 && "$(call_count push)" -eq 0 && "$(call_count create-pr)" -eq 0 ]]; then
			pass "bookkeeping rejects proof title ${title}"
		else
			fail "bookkeeping rejects proof title ${title}" "rc=${rc}"
		fi
	done
	reset_case
	TEST_PROOF_TITLE="GH#42: Deliver substantive work"
	TEST_PROOF_BODY="Resolves #420"
	rc=0
	invoke_bookkeeping >/dev/null || rc=$?
	if [[ "$rc" -ne 0 && "$(call_count push)" -eq 0 && "$(call_count create-pr)" -eq 0 ]]; then
		pass "issue-prefixed proof still requires an exact body issue reference"
	else
		fail "issue-prefixed proof still requires an exact body issue reference" "rc=${rc}"
	fi
	return 0
}

test_not_planned_success() {
	reset_case
	TEST_ISSUE_REASON="NOT_PLANNED"
	local rc=0
	invoke_bookkeeping >/dev/null || rc=$?
	if [[ "$rc" -eq 0 && "$(call_count create-pr)" -eq 1 ]] && grep -qF 'terminal issue #42 (NOT_PLANNED)' "$MESSAGE_LOG"; then
		pass "NOT_PLANNED bookkeeping is accepted with the same narrow guard"
	else
		fail "NOT_PLANNED bookkeeping is accepted with the same narrow guard" "rc=${rc}"
	fi
	return 0
}

test_default_closed_refusal() {
	reset_case
	local rc=0
	invoke_default >/dev/null || rc=$?
	if [[ "$rc" -ne 0 && "$(call_count push)" -eq 0 && "$(call_count create-pr)" -eq 0 && "$(call_count issue-comment)" -eq 1 ]]; then
		pass "default t2091 path still rejects closed-issue implementation before push"
	else
		fail "default t2091 path still rejects closed-issue implementation before push" "rc=${rc} calls=$(<"$CALL_LOG")"
	fi
	return 0
}

test_open_issue_refusal() {
	reset_case
	TEST_ISSUE_STATE="OPEN"
	TEST_ISSUE_REASON=""
	local rc=0
	invoke_bookkeeping >/dev/null || rc=$?
	if [[ "$rc" -ne 0 && "$(call_count push)" -eq 0 && "$(call_count create-pr)" -eq 0 ]]; then
		pass "bookkeeping mode requires a verified terminal issue"
	else
		fail "bookkeeping mode requires a verified terminal issue" "rc=${rc}"
	fi
	return 0
}

test_missing_proof_refusal() {
	reset_case
	local rc=0
	cmd_commit_and_pr --issue 42 --message "chore: metadata" --risk-level low --testing-level self-assessed \
		--completion-bookkeeping --task-id t4242 >/dev/null || rc=$?
	if [[ "$rc" -ne 0 && "$(call_count push)" -eq 0 && "$(call_count create-pr)" -eq 0 ]]; then
		pass "bookkeeping mode rejects an absent proof PR"
	else
		fail "bookkeeping mode rejects an absent proof PR" "rc=${rc}"
	fi
	return 0
}

test_unmerged_proof_refusal() {
	reset_case
	TEST_PROOF_STATE="open"
	TEST_PROOF_MERGED_AT=""
	local rc=0
	invoke_bookkeeping >/dev/null || rc=$?
	if [[ "$rc" -ne 0 && "$(call_count push)" -eq 0 && "$(call_count create-pr)" -eq 0 ]]; then
		pass "bookkeeping mode rejects an unmerged proof PR"
	else
		fail "bookkeeping mode rejects an unmerged proof PR" "rc=${rc}"
	fi
	return 0
}

test_worker_refusal() {
	reset_case
	AIDEVOPS_HEADLESS=true
	local rc=0
	invoke_bookkeeping >/dev/null || rc=$?
	unset AIDEVOPS_HEADLESS
	if [[ "$rc" -ne 0 && "$(call_count stage)" -eq 0 && "$(call_count push)" -eq 0 && "$(call_count create-pr)" -eq 0 ]]; then
		pass "bookkeeping mode rejects headless workers before local or remote mutation"
	else
		fail "bookkeeping mode rejects headless workers before local or remote mutation" "rc=${rc}"
	fi
	return 0
}

test_non_maintainer_refusal() {
	reset_case
	TEST_PERMISSION="read"
	local rc=0
	invoke_bookkeeping >/dev/null || rc=$?
	if [[ "$rc" -ne 0 && "$(call_count stage)" -eq 0 && "$(call_count create-pr)" -eq 0 ]]; then
		pass "bookkeeping mode rejects sessions without maintainer-equivalent permission"
	else
		fail "bookkeeping mode rejects sessions without maintainer-equivalent permission" "rc=${rc}"
	fi
	return 0
}

test_source_change_refusal() {
	reset_case
	TEST_CHANGED_FILES=$'TODO.md\nsrc/implementation.sh'
	local rc=0
	invoke_bookkeeping >/dev/null || rc=$?
	if [[ "$rc" -ne 0 && "$(call_count push)" -eq 0 && "$(call_count create-pr)" -eq 0 ]]; then
		pass "bookkeeping mode rejects source-code changes before push"
	else
		fail "bookkeeping mode rejects source-code changes before push" "rc=${rc}"
	fi
	return 0
}

test_mismatched_task_refusal() {
	reset_case
	TEST_PROOF_TITLE="t9999: Unrelated merged work"
	local rc=0
	invoke_bookkeeping >/dev/null || rc=$?
	if [[ "$rc" -ne 0 && "$(call_count push)" -eq 0 && "$(call_count create-pr)" -eq 0 ]]; then
		pass "bookkeeping mode rejects mismatched task and proof identity"
	else
		fail "bookkeeping mode rejects mismatched task and proof identity" "rc=${rc}"
	fi
	return 0
}

test_closing_keyword_refusal() {
	reset_case
	TEST_FORCE_KEYWORD="Resolves"
	local rc=0
	invoke_bookkeeping >/dev/null || rc=$?
	if [[ "$rc" -ne 0 && "$(call_count push)" -eq 0 && "$(call_count create-pr)" -eq 0 ]]; then
		pass "bookkeeping mode rejects a closing keyword before push"
	else
		fail "bookkeeping mode rejects a closing keyword before push" "rc=${rc}"
	fi
	return 0
}

test_dual_origin_refusal() {
	reset_case
	local rc=0
	cmd_commit_and_pr --issue 42 --message "chore: metadata" --risk-level low --testing-level self-assessed \
		--completion-bookkeeping --proof-pr 900 --task-id t4242 --label origin:worker >/dev/null || rc=$?
	if [[ "$rc" -ne 0 && "$(call_count stage)" -eq 0 && "$(call_count push)" -eq 0 && "$(call_count create-pr)" -eq 0 ]]; then
		pass "bookkeeping mode rejects caller-supplied dual-origin labels"
	else
		fail "bookkeeping mode rejects caller-supplied dual-origin labels" "rc=${rc}"
	fi
	return 0
}

test_unrelated_todo_change_refusal() {
	reset_case
	TEST_TODO_PATCH=$'diff --git a/TODO.md b/TODO.md\n--- a/TODO.md\n+++ b/TODO.md\n@@ -2 +2 @@\n-- [ ] t9999 Unrelated task ref:GH#99\n+- [x] t9999 Unrelated task ref:GH#99 completed:2026-08-04'
	local rc=0
	invoke_bookkeeping >/dev/null || rc=$?
	if [[ "$rc" -ne 0 && "$(call_count push)" -eq 0 && "$(call_count create-pr)" -eq 0 ]]; then
		pass "bookkeeping mode rejects unrelated TODO.md edits"
	else
		fail "bookkeeping mode rejects unrelated TODO.md edits" "rc=${rc}"
	fi
	return 0
}

test_indented_completion() {
	local indent=""
	local rc=0
	for indent in '  ' $'\t'; do
		reset_case
		printf '%s- [x] t4242 Child ref:GH#42 pr:#900 completed:2026-08-04\n' "$indent" >"${FIXTURE_ROOT}/TODO.md"
		printf -v TEST_TODO_PATCH '@@ -1 +1 @@\n-%s- [ ] t4242 Child ref:GH#42\n+%s- [x] t4242 Child ref:GH#42 pr:#900 completed:2026-08-04' "$indent" "$indent"
		rc=0
		invoke_bookkeeping >/dev/null || rc=$?
		if [[ "$rc" -eq 0 && "$(call_count create-pr)" -eq 1 ]]; then
			pass "indented child completion preserves the bookkeeping contract"
		else
			fail "indented child completion preserves the bookkeeping contract" "rc=${rc}"
		fi
	done
	reset_case
	printf '  - [x] t4242 Duplicate ref:GH#42 pr:#900 completed:2026-08-04\n' >>"${FIXTURE_ROOT}/TODO.md"
	rc=0
	invoke_bookkeeping >/dev/null || rc=$?
	if [[ "$rc" -ne 0 && "$(call_count push)" -eq 0 ]]; then
		pass "mixed-indent duplicate issue mappings remain rejected"
	else
		fail "mixed-indent duplicate issue mappings remain rejected" "rc=${rc}"
	fi
	reset_case
	TEST_TODO_PATCH=$'@@ -1 +1 @@\n-  - [ ] t9999 Other ref:GH#99\n+  - [x] t9999 Other ref:GH#99'
	rc=0
	invoke_bookkeeping >/dev/null || rc=$?
	if [[ "$rc" -ne 0 && "$(call_count push)" -eq 0 ]]; then
		pass "unrelated indented task changes remain rejected"
	else
		fail "unrelated indented task changes remain rejected" "rc=${rc}"
	fi
	return 0
}

# GH#36598: --keep-issue-open links an open, non-parent issue without closing it.
invoke_keep_open() {
	cmd_commit_and_pr \
		--issue 42 \
		--message "fix: long-running increment" \
		--summary "Increment for a recurring task" \
		--testing "fixture" \
		--risk-level low \
		--testing-level self-assessed \
		--keep-issue-open "$@"
	return $?
}

test_keep_issue_open() {
	reset_case
	TEST_ISSUE_STATE="OPEN"
	TEST_ISSUE_REASON=""
	TEST_CHANGED_FILES="src/implementation.sh"
	local rc=0
	invoke_keep_open >/dev/null || rc=$?
	if [[ "$rc" -eq 0 && "$(call_count create-pr)" -eq 1 && "$(call_count issue-in-review)" -eq 0 ]] &&
		grep -qF 'For #42' "$CREATED_BODY_FILE" && ! grep -qF 'Resolves #42' "$CREATED_BODY_FILE"; then
		pass "--keep-issue-open uses For #N and skips the issue in-review handoff"
	else
		fail "--keep-issue-open uses For #N and skips the issue in-review handoff" "rc=${rc} calls=$(<"$CALL_LOG")"
	fi
	reset_case
	TEST_ISSUE_STATE="OPEN"
	TEST_CHANGED_FILES="src/implementation.sh"
	rc=0
	invoke_default >/dev/null || rc=$?
	if [[ "$rc" -eq 0 && "$(call_count issue-in-review)" -eq 1 ]] && grep -qF 'Resolves #42' "$CREATED_BODY_FILE"; then
		pass "default open-issue PR still resolves and hands off the issue"
	else
		fail "default open-issue PR still resolves and hands off the issue" "rc=${rc}"
	fi
	local case_args=""
	for case_args in worker --allow-parent-close --completion-bookkeeping; do
		reset_case
		TEST_ISSUE_STATE="OPEN"
		TEST_CHANGED_FILES="src/implementation.sh"
		rc=0
		if [[ "$case_args" == "worker" ]]; then
			TEST_SESSION_ORIGIN="worker"
			invoke_keep_open >/dev/null || rc=$?
		else
			invoke_keep_open "$case_args" >/dev/null || rc=$?
		fi
		if [[ "$rc" -ne 0 && "$(call_count stage)" -eq 0 && "$(call_count create-pr)" -eq 0 ]]; then
			pass "--keep-issue-open refuses ${case_args} before mutation"
		else
			fail "--keep-issue-open refuses ${case_args} before mutation" "rc=${rc}"
		fi
	done
	# GH#40836: a worker with trusted partial-delivery authorization opens a ready For #N PR.
	# The validator runs standalone (the harness lacks worker-only PR helpers).
	reset_case
	TEST_SESSION_ORIGIN="worker"
	TEST_PARTIAL_AUTH=1
	local keep_issue_open=1 allow_parent_close=0 completion_bookkeeping=0 create_ready=0
	local issue_number=42 repo="owner/repo"
	local WORKER_ISSUE_NUMBER=42 WORKER_REPO_SLUG="owner/repo"
	rc=0
	_validate_keep_issue_open_request >/dev/null || rc=$?
	if [[ "$rc" -eq 0 && "$create_ready" -eq 1 ]]; then
		pass "authorized worker --keep-issue-open is accepted and forces a ready PR"
	else
		fail "authorized worker --keep-issue-open is accepted and forces a ready PR" "rc=${rc} ready=${create_ready}"
	fi
	local dispatch_case=""
	for dispatch_case in wrong-issue wrong-repo missing-issue missing-repo; do
		WORKER_ISSUE_NUMBER=42 WORKER_REPO_SLUG="owner/repo"
		case "$dispatch_case" in
		wrong-issue) WORKER_ISSUE_NUMBER=41 ;;
		wrong-repo) WORKER_REPO_SLUG="other/repo" ;;
		missing-issue) WORKER_ISSUE_NUMBER="" ;;
		missing-repo) WORKER_REPO_SLUG="" ;;
		esac
		create_ready=0
		rc=0
		_validate_keep_issue_open_request >/dev/null || rc=$?
		if [[ "$rc" -ne 0 && "$create_ready" -eq 0 ]]; then
			pass "authorized keep-open refuses dispatch ${dispatch_case}"
		else
			fail "authorized keep-open refuses dispatch ${dispatch_case}" "rc=${rc}"
		fi
	done
	WORKER_ISSUE_NUMBER=42 WORKER_REPO_SLUG="owner/repo"
	TEST_PARTIAL_AUTH=0
	create_ready=0
	rc=0
	_validate_keep_issue_open_request >/dev/null || rc=$?
	if [[ "$rc" -ne 0 && "$create_ready" -eq 0 ]]; then
		pass "unauthorized worker --keep-issue-open is still refused"
	else
		fail "unauthorized worker --keep-issue-open is still refused" "rc=${rc}"
	fi
	return 0
}

test_keep_issue_open
test_indented_completion
test_completed_success
test_issue_prefixed_proof
test_not_planned_success
test_default_closed_refusal
test_open_issue_refusal
test_missing_proof_refusal
test_unmerged_proof_refusal
test_worker_refusal
test_non_maintainer_refusal
test_source_change_refusal
test_mismatched_task_refusal
test_closing_keyword_refusal
test_dual_origin_refusal
test_unrelated_todo_change_refusal

if [[ "$TESTS_FAILED" -ne 0 ]]; then
	printf '%s/%s closed-issue bookkeeping tests failed\n' "$TESTS_FAILED" "$TESTS_RUN" >&2
	exit 1
fi

printf 'All %s closed-issue bookkeeping tests passed\n' "$TESTS_RUN"
