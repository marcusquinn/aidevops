#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# Tests for origin:interactive merge gates (t2411).
#
# Verifies the criteria that govern whether an origin:interactive PR is
# eligible for auto-merge in pulse-merge.sh:
#   Case 1: OWNER (admin perm) passes _is_owner_or_member_author
#   Case 2: COLLABORATOR (write perm) fails _is_owner_or_member_author
#   Case 3: plain interactive PR requires manual merge by default
#   Case 4: hold-for-review label blocks _check_interactive_pr_gates
#   Case 5: draft PR blocks _check_interactive_pr_gates
#   Case 6: explicit allow-auto-merge label opts in
#   Case 7: environment override opts in
#   Case 8: global config opts in
#   Case 9: per-repo repos.json override opts in
#   Case 10: environment false overrides repo/global preferences
#   Case 11: allow-auto-merge label remains a PR-specific opt-in
#   Case 12: stale interactive PR without active claim passes automation
#
# No real repository is touched. The gh binary is replaced with a mock stub
# that serves canned responses from TEST_ROOT fixture files.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit
MERGE_SCRIPT="${SCRIPT_DIR}/../pulse-merge-author-checks.sh"

readonly TEST_RED='\033[0;31m'
readonly TEST_GREEN='\033[0;32m'
readonly TEST_RESET='\033[0m'

TESTS_RUN=0
TESTS_FAILED=0
TEST_ROOT=""
GH_LOG=""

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
	if [[ -n "$message" ]]; then
		printf '       %s\n' "$message"
	fi
	TESTS_FAILED=$((TESTS_FAILED + 1))
	return 0
}

_write_mock_gh() {
	cat >"${TEST_ROOT}/bin/gh" <<'GHEOF'
#!/usr/bin/env bash
printf '%s\n' "gh $*" >>"${GH_LOG:-/dev/null}"
_all_args=("$@")
_jq_filter=""
_issue_path=""
for _i in "${!_all_args[@]}"; do
	if [[ "${_all_args[$_i]}" == "--jq" ]]; then
		_jq_filter="${_all_args[$((_i + 1))]:-}"
	elif [[ "${_all_args[$_i]}" == repos/*/*/issues/* ]]; then
		_issue_path="${_all_args[$_i]}"
	fi
done

_emit_json() {
	local payload="$1"
	if [[ -n "$_jq_filter" ]]; then
		printf '%s' "$payload" | jq -r "$_jq_filter"
	else
		printf '%s\n' "$payload"
	fi
}

# HEAD call for permission check (-i flag)
if [[ "$*" == *"-i"* && "$*" == *"permission"* ]]; then
	printf 'HTTP/2 200\n\n'
	cat "${TEST_ROOT}/perm.json"
	exit 0
fi

# Permission API
if [[ "$*" == *"collaborators"* && "$*" == *"permission"* ]]; then
	_emit_json "$(cat "${TEST_ROOT}/perm.json")"
	exit $?
fi

# labels+isDraft fetch for interactive gate
if [[ "$*" == *"--json"*"labels,isDraft"* || "$*" == *"labels,isDraft"* ]]; then
	cat "${TEST_ROOT:-/tmp}/pr-info.json" 2>/dev/null \
		|| printf '{"labels":[],"isDraft":false}'
	exit 0
fi

# closingIssuesReferences fetch for verified takeover linked-issue check (GH#43916)
if [[ "$*" == *"--json"*"closingIssuesReferences"* ]]; then
	[[ "${MOCK_CLOSING_REFS_FAIL:-0}" != "1" ]] || exit 1
	_emit_json "$(cat "${TEST_ROOT}/closing-refs.json" 2>/dev/null || printf '{"closingIssuesReferences":[]}')"
	exit $?
fi

# PR comments API for verified takeover handover comment check (GH#43916)
if [[ "$*" == *"api"* && "$*" == *"/comments"* ]]; then
	[[ "${MOCK_COMMENTS_FAIL:-0}" != "1" ]] || exit 1
	cat "${TEST_ROOT}/pr-comments.json" 2>/dev/null || printf '[[]]'
	exit 0
fi

# Linked issue metadata API for verified takeover reclaim check (GH#43916)
if [[ "$*" == *"api"* && "$*" == *"/issues/"* ]]; then
	[[ "${MOCK_ISSUE_FAIL:-0}" != "1" ]] || exit 1
	_issue_file="${TEST_ROOT}/linked-issue.json"
	if [[ -n "$_issue_path" && -f "${TEST_ROOT}/linked-issue-${_issue_path//\//-}.json" ]]; then
		_issue_file="${TEST_ROOT}/linked-issue-${_issue_path//\//-}.json"
	fi
	_emit_json "$(cat "$_issue_file" 2>/dev/null || printf '{"state":"open","labels":[]}')"
	exit $?
fi

exit 0
GHEOF
	chmod +x "${TEST_ROOT}/bin/gh"
	return 0
}

setup_test_env() {
	TEST_ROOT=$(mktemp -d)
	mkdir -p "${TEST_ROOT}/bin"
	export PATH="${TEST_ROOT}/bin:${PATH}"
	export LOGFILE="${TEST_ROOT}/pulse.log"
	: >"$LOGFILE"
	GH_LOG="${TEST_ROOT}/gh-calls.log"
	: >"$GH_LOG"
	export TEST_ROOT GH_LOG

	# Default permission fixture: admin (OWNER)
	printf '{"permission": "admin"}' >"${TEST_ROOT}/perm.json"

	# Mock gh: logs every call and returns canned data from TEST_ROOT fixtures.
	_write_mock_gh

	# Default PR info: not draft, no special labels
	printf '{"labels":[],"isDraft":false}' >"${TEST_ROOT}/pr-info.json"
	printf '{"initialized_repos":[]}' >"${TEST_ROOT}/repos.json"
	export REPOS_JSON="${TEST_ROOT}/repos.json"
	unset AIDEVOPS_INTERACTIVE_PR_AUTO_MERGE
	unset -f config_get 2>/dev/null || true
	return 0
}

teardown_test_env() {
	if [[ -n "$TEST_ROOT" && -d "$TEST_ROOT" ]]; then
		rm -rf "$TEST_ROOT"
	fi
	unset AIDEVOPS_INTERACTIVE_PR_AUTO_MERGE REPOS_JSON
	unset -f config_get 2>/dev/null || true
	return 0
}

define_helpers_under_test() {
	# Source the sub-library directly so helper dependencies added alongside
	# _check_interactive_pr_gates are exercised by the test.
	# shellcheck source=/dev/null
	source "$MERGE_SCRIPT"
	return 0
}

# =============================================================================
# Case 1: OWNER (admin permission) — _is_owner_or_member_author returns 0
# =============================================================================
test_case1_owner_admin_perm_passes() {
	setup_test_env
	define_helpers_under_test || { teardown_test_env; return 0; }

	printf '{"permission": "admin"}' >"${TEST_ROOT}/perm.json"
	: >"$GH_LOG"

	local result=0
	_is_owner_or_member_author "owner-user" "owner/repo" || result=$?

	if [[ "$result" -ne 0 ]]; then
		print_result "Case 1: OWNER (admin) passes _is_owner_or_member_author" 1 \
			"Expected exit 0, got ${result}"
	else
		print_result "Case 1: OWNER (admin) passes _is_owner_or_member_author" 0
	fi
	teardown_test_env
	return 0
}

# =============================================================================
# Case 2: COLLABORATOR (write permission) — _is_owner_or_member_author returns 1
# =============================================================================
test_case2_collaborator_write_perm_blocked() {
	setup_test_env
	define_helpers_under_test || { teardown_test_env; return 0; }

	printf '{"permission": "write"}' >"${TEST_ROOT}/perm.json"
	: >"$GH_LOG"

	local result=0
	_is_owner_or_member_author "collab-user" "owner/repo" && result=0 || result=$?

	if [[ "$result" -eq 0 ]]; then
		print_result "Case 2: COLLABORATOR (write) blocked by _is_owner_or_member_author" 1 \
			"Expected non-zero exit, got 0 (COLLABORATOR should not pass OWNER/MEMBER check)"
	else
		print_result "Case 2: COLLABORATOR (write) blocked by _is_owner_or_member_author" 0
	fi
	teardown_test_env
	return 0
}

# =============================================================================
# Case 3: plain interactive PR requires manual merge by default.
# =============================================================================
test_case3_plain_interactive_requires_manual_merge() {
	setup_test_env
	define_helpers_under_test || { teardown_test_env; return 0; }

	: >"$GH_LOG"
	local labels="origin:interactive"
	local result=0
	_check_interactive_pr_gates "101" "owner/repo" "$labels" "false" && result=0 || result=$?

	if [[ "$result" -eq 0 ]]; then
		print_result "Case 3: plain interactive PR requires manual merge" 1 \
			"Expected non-zero exit, got 0 (interactive PR should not auto-merge by default)"
	else
		if ! grep -q "requires manual merge" "$LOGFILE" 2>/dev/null; then
			print_result "Case 3: plain interactive PR requires manual merge" 1 \
				"Exit was non-zero but manual-merge log message missing from ${LOGFILE}"
		else
			print_result "Case 3: plain interactive PR requires manual merge" 0
		fi
	fi
	teardown_test_env
	return 0
}

# =============================================================================
# Case 4: hold-for-review label → _check_interactive_pr_gates returns 1
# =============================================================================
test_case4_hold_for_review_blocked() {
	setup_test_env
	define_helpers_under_test || { teardown_test_env; return 0; }

	: >"$GH_LOG"
	local labels="origin:interactive,hold-for-review"
	local result=0
	_check_interactive_pr_gates "102" "owner/repo" "$labels" "false" && result=0 || result=$?

	if [[ "$result" -eq 0 ]]; then
		print_result "Case 4: hold-for-review label blocks _check_interactive_pr_gates" 1 \
			"Expected non-zero exit, got 0 (hold-for-review should block)"
	else
		# Verify the log message was written
		if ! grep -q "hold-for-review opt-out" "$LOGFILE" 2>/dev/null; then
			print_result "Case 4: hold-for-review label blocks _check_interactive_pr_gates" 1 \
				"Exit was non-zero but hold-for-review log message missing from ${LOGFILE}"
		else
			print_result "Case 4: hold-for-review label blocks _check_interactive_pr_gates" 0
		fi
	fi
	teardown_test_env
	return 0
}

# =============================================================================
# Case 5: draft PR → _check_interactive_pr_gates returns 1
# =============================================================================
test_case5_draft_pr_blocked() {
	setup_test_env
	define_helpers_under_test || { teardown_test_env; return 0; }

	: >"$GH_LOG"
	local labels="origin:interactive"
	local result=0
	_check_interactive_pr_gates "103" "owner/repo" "$labels" "true" && result=0 || result=$?

	if [[ "$result" -eq 0 ]]; then
		print_result "Case 5: draft PR blocks _check_interactive_pr_gates" 1 \
			"Expected non-zero exit, got 0 (draft should block)"
	else
		if ! grep -q "draft PR not eligible" "$LOGFILE" 2>/dev/null; then
			print_result "Case 5: draft PR blocks _check_interactive_pr_gates" 1 \
				"Exit was non-zero but draft log message missing from ${LOGFILE}"
		else
			print_result "Case 5: draft PR blocks _check_interactive_pr_gates" 0
		fi
	fi
	teardown_test_env
	return 0
}

# =============================================================================
# Case 13 (GH#39158): stale interactive draft → exactly one handover, still skipped
# Case 14: hold-for-review / no-takeover / fresh draft → no handover
# =============================================================================
test_case13_stale_draft_hands_over() {
	setup_test_env
	define_helpers_under_test || { teardown_test_env; return 0; }
	local handovers=0
	_interactive_pr_is_stale() { return 0; }
	_interactive_pr_trigger_handover() { handovers=$((handovers + 1)); return 0; }

	local result=0
	_check_interactive_pr_gates "113" "owner/repo" "origin:interactive" "true" && result=0 || result=$?
	if [[ "$result" -ne 0 && "$handovers" -eq 1 ]]; then
		print_result "Case 13: stale interactive draft handed over once and not merged" 0
	else
		print_result "Case 13: stale interactive draft handed over once and not merged" 1 \
			"result=${result} handovers=${handovers}"
	fi
	unset -f _interactive_pr_is_stale _interactive_pr_trigger_handover
	teardown_test_env
	return 0
}

test_case14_opted_out_or_fresh_draft_not_handed_over() {
	setup_test_env
	define_helpers_under_test || { teardown_test_env; return 0; }
	local handovers=0
	_interactive_pr_is_stale() { return 1; }
	_recover_interactive_pr_work_issue() { return 1; }
	_interactive_pr_trigger_handover() { handovers=$((handovers + 1)); return 0; }

	_check_interactive_pr_gates "114" "owner/repo" "origin:interactive" "true" || true
	_interactive_pr_is_stale() { return 0; }
	_check_interactive_pr_gates "115" "owner/repo" "origin:interactive,hold-for-review" "true" || true
	_check_interactive_pr_gates "116" "owner/repo" "origin:interactive,no-takeover" "true" || true
	if [[ "$handovers" -eq 0 ]]; then
		print_result "Case 14: fresh and opted-out drafts are not handed over" 0
	else
		print_result "Case 14: fresh and opted-out drafts are not handed over" 1 \
			"handovers=${handovers}"
	fi
	unset -f _interactive_pr_is_stale _recover_interactive_pr_work_issue _interactive_pr_trigger_handover
	teardown_test_env
	return 0
}

# Recovery must complete closing linkage before the same-pass stale recheck.
test_orphan_draft_recheck_and_refusal_memo() {
	setup_test_env
	define_helpers_under_test || { teardown_test_env; return 0; }
	local linked=0 handovers=0 rc=0
	export AIDEVOPS_MERGE_VERDICT_DIR="${TEST_ROOT}/verdicts"
	_interactive_pr_is_stale() { [[ "$linked" -eq 1 ]]; return $?; }
	_recover_interactive_pr_work_issue() { linked=1; return 0; }
	_interactive_pr_trigger_handover() { handovers=$((handovers + 1)); return 0; }
	_interactive_draft_pr_try_handover 117 owner/repo origin:interactive || rc=1
	[[ "$handovers" -eq 1 ]] || rc=1
	_interactive_draft_handover_refused 118 owner/repo no-takeover || true
	# Subshells and repeated passes must share the rate limit without hiding
	# a different gate or a different PR.
	( _interactive_draft_handover_refused 118 owner/repo no-takeover ) || true
	_interactive_draft_handover_refused 118 owner/repo hold-for-review || true
	_interactive_draft_handover_refused 119 owner/repo no-takeover || true
	[[ "$(grep -c 'interactive-draft-handover: PR #118 refused: no-takeover' "$LOGFILE")" -eq 1 ]] || rc=1
	[[ "$(grep -c 'interactive-draft-handover:' "$LOGFILE")" -eq 3 ]] || rc=1
	AIDEVOPS_MERGE_VERDICT_TTL_S=0 _interactive_draft_handover_refused 118 owner/repo no-takeover || true
	[[ "$(grep -c 'interactive-draft-handover: PR #118 refused: no-takeover' "$LOGFILE")" -eq 2 ]] || rc=1
	print_result "orphan draft links and hands over in one pass; refusals are memoized per PR and gate" "$rc"
	unset -f _interactive_pr_is_stale _recover_interactive_pr_work_issue _interactive_pr_trigger_handover
	unset AIDEVOPS_MERGE_VERDICT_DIR
	teardown_test_env
	return 0
}

# =============================================================================
# Case 6: explicit allow-auto-merge label opts interactive PRs into automation.
# =============================================================================
test_case6_allow_auto_merge_opt_in_passes() {
	setup_test_env
	define_helpers_under_test || { teardown_test_env; return 0; }

	: >"$GH_LOG"
	local labels="origin:interactive,allow-auto-merge"
	local result=0
	_check_interactive_pr_gates "104" "owner/repo" "$labels" "false" || result=$?

	if [[ "$result" -ne 0 ]]; then
		print_result "Case 6: allow-auto-merge opt-in passes" 1 \
			"Expected exit 0, got ${result}"
	else
		print_result "Case 6: allow-auto-merge opt-in passes" 0
	fi
	teardown_test_env
	return 0
}

# =============================================================================
# Case 7: environment override opts interactive PRs into automation.
# =============================================================================
test_case7_env_override_passes() {
	setup_test_env
	define_helpers_under_test || { teardown_test_env; return 0; }

	: >"$GH_LOG"
	local labels="origin:interactive"
	local result=0
	AIDEVOPS_INTERACTIVE_PR_AUTO_MERGE=1 _check_interactive_pr_gates "105" "owner/repo" "$labels" "false" || result=$?

	if [[ "$result" -ne 0 ]]; then
		print_result "Case 7: env override passes" 1 \
			"Expected exit 0, got ${result}"
	else
		print_result "Case 7: env override passes" 0
	fi
	teardown_test_env
	return 0
}

# =============================================================================
# Case 8: global config opts interactive PRs into automation.
# =============================================================================
test_case8_global_config_passes() {
	setup_test_env
	define_helpers_under_test || { teardown_test_env; return 0; }

	config_get() {
		local dotpath="$1"
		local default="${2:-}"
		if [[ "$dotpath" == "orchestration.interactive_pr_auto_merge" ]]; then
			printf '%s\n' "true"
		else
			printf '%s\n' "$default"
		fi
		return 0
	}

	local labels="origin:interactive"
	local result=0
	_check_interactive_pr_gates "106" "owner/repo" "$labels" "false" || result=$?

	if [[ "$result" -ne 0 ]]; then
		print_result "Case 8: global config opt-in passes" 1 \
			"Expected exit 0, got ${result}"
	else
		print_result "Case 8: global config opt-in passes" 0
	fi
	teardown_test_env
	return 0
}

# =============================================================================
# Case 9: per-repo repos.json override opts this repo into automation.
# =============================================================================
test_case9_repo_override_passes() {
	setup_test_env
	define_helpers_under_test || { teardown_test_env; return 0; }

	printf '{"initialized_repos":[{"slug":"owner/repo","interactive_pr_auto_merge":true}]}' >"$REPOS_JSON"
	local labels="origin:interactive"
	local result=0
	_check_interactive_pr_gates "107" "owner/repo" "$labels" "false" || result=$?

	if [[ "$result" -ne 0 ]]; then
		print_result "Case 9: repo override opt-in passes" 1 \
			"Expected exit 0, got ${result}"
	else
		print_result "Case 9: repo override opt-in passes" 0
	fi
	teardown_test_env
	return 0
}

# =============================================================================
# Case 10: environment false overrides repo/global preferences.
# =============================================================================
test_case10_env_false_blocks_preferences() {
	setup_test_env
	define_helpers_under_test || { teardown_test_env; return 0; }

	printf '{"initialized_repos":[{"slug":"owner/repo","interactive_pr_auto_merge":true}]}' >"$REPOS_JSON"
	config_get() {
		local dotpath="$1"
		local default="${2:-}"
		if [[ "$dotpath" == "orchestration.interactive_pr_auto_merge" ]]; then
			printf '%s\n' "true"
		else
			printf '%s\n' "$default"
		fi
		return 0
	}

	local labels="origin:interactive"
	local result=0
	AIDEVOPS_INTERACTIVE_PR_AUTO_MERGE=0 _check_interactive_pr_gates "108" "owner/repo" "$labels" "false" && result=0 || result=$?

	if [[ "$result" -eq 0 ]]; then
		print_result "Case 10: env false blocks preferences" 1 \
			"Expected non-zero exit, got 0"
	else
		print_result "Case 10: env false blocks preferences" 0
	fi
	teardown_test_env
	return 0
}

# =============================================================================
# Case 11: allow-auto-merge label remains PR-specific opt-in.
# =============================================================================
test_case11_label_overrides_env_false() {
	setup_test_env
	define_helpers_under_test || { teardown_test_env; return 0; }

	local labels="origin:interactive,allow-auto-merge"
	local result=0
	AIDEVOPS_INTERACTIVE_PR_AUTO_MERGE=0 _check_interactive_pr_gates "109" "owner/repo" "$labels" "false" || result=$?

	if [[ "$result" -ne 0 ]]; then
		print_result "Case 11: allow-auto-merge label opt-in passes even with env false" 1 \
			"Expected exit 0, got ${result}"
	else
		print_result "Case 11: allow-auto-merge label opt-in passes even with env false" 0
	fi
	teardown_test_env
	return 0
}

# =============================================================================
# Case 12: stale interactive PR without active claim passes automation.
# =============================================================================
test_case12_stale_interactive_without_claim_passes() {
	setup_test_env
	define_helpers_under_test || { teardown_test_env; return 0; }

	_interactive_pr_is_stale() {
		local pr_number="$1"
		local repo_slug="$2"
		[[ "$pr_number" == "110" && "$repo_slug" == "owner/repo" ]]
		return $?
	}

	local labels="origin:interactive"
	local result=0
	_check_interactive_pr_gates "110" "owner/repo" "$labels" "false" || result=$?

	if [[ "$result" -ne 0 ]]; then
		print_result "Case 12: stale interactive PR without active claim passes" 1 \
			"Expected exit 0, got ${result}"
	elif ! grep -q "stale origin:interactive PR has no active claim" "$LOGFILE" 2>/dev/null; then
		print_result "Case 12: stale interactive PR without active claim passes" 1 \
			"Expected stale handover merge log in ${LOGFILE}"
	else
		print_result "Case 12: stale interactive PR without active claim passes" 0
	fi
	unset -f _interactive_pr_is_stale
	teardown_test_env
	return 0
}

# =============================================================================
# Cases 15-22 (GH#43916): verified origin:worker-takeover handover throughput
# =============================================================================
setup_verified_takeover_fixtures() {
	printf '{"permission": "write"}' >"${TEST_ROOT}/perm.json"
	printf '[[{"user":{"login":"pulse-runner"},"body":"<!-- pulse-interactive-handover -->\\n## Worker takeover"}]]' >"${TEST_ROOT}/pr-comments.json"
	printf '{"closingIssuesReferences":[{"number":43910,"repository":{"owner":{"login":"owner"},"name":"repo"}}]}' >"${TEST_ROOT}/closing-refs.json"
	printf '{"state":"open","labels":[{"name":"status:in-review"},{"name":"auto-dispatch"},{"name":"origin:interactive"}]}' >"${TEST_ROOT}/linked-issue.json"
	export CLAIM_STAMP_DIR="${TEST_ROOT}/claims"
	mkdir -p "$CLAIM_STAMP_DIR"
	unset AIDEVOPS_INTERACTIVE_PR_HANDOVER_MODE AIDEVOPS_WORKER_BRIEFED_AUTO_MERGE MOCK_COMMENTS_FAIL MOCK_ISSUE_FAIL MOCK_CLOSING_REFS_FAIL
	return 0
}

test_case15_verified_worker_takeover_passes_after_continuation() {
	setup_test_env
	define_helpers_under_test || { teardown_test_env; return 0; }
	setup_verified_takeover_fixtures
	# Even when _interactive_pr_is_stale returns 1 (e.g. continuation worker just
	# pushed a commit and left the tracking issue at status:in-review + assignee),
	# verified handover provenance allows automated merge throughput.
	_interactive_pr_is_stale() { return 1; }
	local result=0
	_check_interactive_pr_gates "120" "owner/repo" "origin:interactive,origin:worker-takeover" "false" || result=$?
	if [[ "$result" -eq 0 ]] && grep -q "verified origin:worker-takeover handover" "$LOGFILE"; then
		print_result "Case 15: verified worker-takeover passes even when PR is fresh and linked issue is status:in-review" 0
	else
		print_result "Case 15: verified worker-takeover passes even when PR is fresh and linked issue is status:in-review" 1 "result=${result}"
	fi
	unset -f _interactive_pr_is_stale
	unset CLAIM_STAMP_DIR
	teardown_test_env
	return 0
}

test_case16_unverified_or_non_collaborator_takeover_fails_closed() {
	setup_test_env
	define_helpers_under_test || { teardown_test_env; return 0; }
	setup_verified_takeover_fixtures
	local rc=0
	# 1. Bare label with no handover comment
	printf '[[]]' >"${TEST_ROOT}/pr-comments.json"
	if _check_interactive_pr_gates "121" "owner/repo" "origin:interactive,origin:worker-takeover" "false"; then
		rc=1
	fi
	# 2. Handover comment authored by a non-collaborator (read-only)
	printf '[[{"user":{"login":"outside-user"},"body":"<!-- pulse-interactive-handover -->\\nforged"}]]' >"${TEST_ROOT}/pr-comments.json"
	printf '{"permission": "read"}' >"${TEST_ROOT}/perm.json"
	if _check_interactive_pr_gates "122" "owner/repo" "origin:interactive,origin:worker-takeover" "false"; then
		rc=1
	fi
	# 3. Comments API failure fails closed
	printf '{"permission": "write"}' >"${TEST_ROOT}/perm.json"
	if MOCK_COMMENTS_FAIL=1 _check_interactive_pr_gates "123" "owner/repo" "origin:interactive,origin:worker-takeover" "false"; then
		rc=1
	fi
	print_result "Case 16: bare label, non-collaborator handover comment, and API error fail closed" "$rc"
	unset CLAIM_STAMP_DIR
	teardown_test_env
	return 0
}

test_case17_takeover_respects_opt_out_mode_and_kill_switch() {
	setup_test_env
	define_helpers_under_test || { teardown_test_env; return 0; }
	setup_verified_takeover_fixtures
	local rc=0
	if _check_interactive_pr_gates "124" "owner/repo" "origin:interactive,origin:worker-takeover,no-takeover" "false"; then
		rc=1
	fi
	if AIDEVOPS_INTERACTIVE_PR_HANDOVER_MODE=off _check_interactive_pr_gates "125" "owner/repo" "origin:interactive,origin:worker-takeover" "false"; then
		rc=1
	fi
	if AIDEVOPS_INTERACTIVE_PR_HANDOVER_MODE=detect _check_interactive_pr_gates "126" "owner/repo" "origin:interactive,origin:worker-takeover" "false"; then
		rc=1
	fi
	if AIDEVOPS_WORKER_BRIEFED_AUTO_MERGE=0 _check_interactive_pr_gates "127" "owner/repo" "origin:interactive,origin:worker-takeover" "false"; then
		rc=1
	fi
	if AIDEVOPS_INTERACTIVE_PR_AUTO_MERGE=false _check_interactive_pr_gates "128" "owner/repo" "origin:interactive,origin:worker-takeover" "false"; then
		rc=1
	fi
	# Explicit repos.json boolean false and string "false" both block takeover.
	printf '{"initialized_repos":[{"slug":"owner/repo","interactive_pr_auto_merge":false}]}' >"${TEST_ROOT}/repos.json"
	if _check_interactive_pr_gates "128" "owner/repo" "origin:interactive,origin:worker-takeover" "false"; then
		rc=1
	fi
	printf '{"initialized_repos":[{"slug":"owner/repo","interactive_pr_auto_merge":"false"}]}' >"${TEST_ROOT}/repos.json"
	if _check_interactive_pr_gates "128" "owner/repo" "origin:interactive,origin:worker-takeover" "false"; then
		rc=1
	fi
	printf '{"initialized_repos":[]}' >"${TEST_ROOT}/repos.json"
	print_result "Case 17: no-takeover, handover mode off/detect, worker-briefed=0, and explicit env/repo=false block takeover" "$rc"
	unset CLAIM_STAMP_DIR
	teardown_test_env
	return 0
}

test_case18_takeover_blocks_on_interactive_reclaim_or_issue_hold() {
	setup_test_env
	define_helpers_under_test || { teardown_test_env; return 0; }
	setup_verified_takeover_fixtures
	local rc=0
	# 1. Linked issue reclaimed via status:claimed
	printf '{"state":"open","labels":[{"name":"status:claimed"}]}' >"${TEST_ROOT}/linked-issue.json"
	if _check_interactive_pr_gates "129" "owner/repo" "origin:interactive,origin:worker-takeover" "false"; then
		rc=1
	fi
	# 2. Linked issue has hold-for-review
	printf '{"state":"open","labels":[{"name":"status:in-review"},{"name":"hold-for-review"}]}' >"${TEST_ROOT}/linked-issue.json"
	if _check_interactive_pr_gates "130" "owner/repo" "origin:interactive,origin:worker-takeover" "false"; then
		rc=1
	fi
	# 3. Local interactive claim stamp exists for linked issue
	printf '{"state":"open","labels":[{"name":"status:in-review"}]}' >"${TEST_ROOT}/linked-issue.json"
	printf '{"issue":43910}\n' >"${CLAIM_STAMP_DIR}/owner-repo-43910.json"
	if _check_interactive_pr_gates "131" "owner/repo" "origin:interactive,origin:worker-takeover" "false"; then
		rc=1
	fi
	rm -f "${CLAIM_STAMP_DIR}/owner-repo-43910.json"
	# 4. Lockdown issue (status:in-review + no-auto-dispatch, without local stamp) blocks takeover
	printf '{"state":"open","labels":[{"name":"status:in-review"},{"name":"no-auto-dispatch"}]}' >"${TEST_ROOT}/linked-issue.json"
	if _check_interactive_pr_gates "132" "owner/repo" "origin:interactive,origin:worker-takeover" "false"; then
		rc=1
	fi
	# 5. Sidebar-linked claimed issue still blocks even when _extract_linked_issue returns empty
	_extract_linked_issue() { return 0; }
	printf '{"state":"open","labels":[{"name":"status:claimed"}]}' >"${TEST_ROOT}/linked-issue.json"
	if _check_interactive_pr_gates "133" "owner/repo" "origin:interactive,origin:worker-takeover" "false"; then
		rc=1
	fi
	unset -f _extract_linked_issue
	# 6. Cross-repo claimed closing issue blocks even when local issue number is clean
	printf '{"closingIssuesReferences":[{"number":461,"repository":{"owner":{"login":"other"},"name":"repo-b"}}]}' >"${TEST_ROOT}/closing-refs.json"
	printf '{"state":"open","labels":[{"name":"status:in-review"}]}' >"${TEST_ROOT}/linked-issue.json"
	printf '{"state":"open","labels":[{"name":"status:claimed"}]}' >"${TEST_ROOT}/linked-issue-repos-other-repo-b-issues-461.json"
	if _check_interactive_pr_gates "134" "owner/repo" "origin:interactive,origin:worker-takeover" "false"; then
		rc=1
	fi
	# 7. Closing reference without repository identity fails closed
	printf '{"closingIssuesReferences":[{"number":461,"repository":null}]}' >"${TEST_ROOT}/closing-refs.json"
	if _check_interactive_pr_gates "135" "owner/repo" "origin:interactive,origin:worker-takeover" "false"; then
		rc=1
	fi
	# 8. Linked issue lookup failure fails closed
	printf '{"closingIssuesReferences":[{"number":43910,"repository":{"owner":{"login":"owner"},"name":"repo"}}]}' >"${TEST_ROOT}/closing-refs.json"
	if MOCK_ISSUE_FAIL=1 _check_interactive_pr_gates "136" "owner/repo" "origin:interactive,origin:worker-takeover" "false"; then
		rc=1
	fi
	print_result "Case 18: interactive reclaim (status:claimed/lockdown/stamp/sidebar/cross-repo), missing repo, and lookup failure block takeover" "$rc"
	unset CLAIM_STAMP_DIR
	teardown_test_env
	return 0
}

# =============================================================================
# Run all cases
# =============================================================================
main() {
	if [[ ! -f "$MERGE_SCRIPT" ]]; then
		printf 'ERROR: merge script not found: %s\n' "$MERGE_SCRIPT" >&2
		exit 1
	fi

	test_case1_owner_admin_perm_passes
	test_case2_collaborator_write_perm_blocked
	test_case3_plain_interactive_requires_manual_merge
	test_case4_hold_for_review_blocked
	test_case5_draft_pr_blocked
	test_case6_allow_auto_merge_opt_in_passes
	test_case7_env_override_passes
	test_case8_global_config_passes
	test_case9_repo_override_passes
	test_case10_env_false_blocks_preferences
	test_case11_label_overrides_env_false
	test_case12_stale_interactive_without_claim_passes
	test_case13_stale_draft_hands_over
	test_case14_opted_out_or_fresh_draft_not_handed_over
	test_orphan_draft_recheck_and_refusal_memo
	test_case15_verified_worker_takeover_passes_after_continuation
	test_case16_unverified_or_non_collaborator_takeover_fails_closed
	test_case17_takeover_respects_opt_out_mode_and_kill_switch
	test_case18_takeover_blocks_on_interactive_reclaim_or_issue_hold

	echo ""
	printf 'Results: %d/%d passed\n' "$((TESTS_RUN - TESTS_FAILED))" "$TESTS_RUN"
	[[ "$TESTS_FAILED" -eq 0 ]] || exit 1
	return 0
}

main "$@"
