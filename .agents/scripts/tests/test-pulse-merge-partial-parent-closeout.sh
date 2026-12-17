#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# Tests for GH#23937: when a merged PR references a broad parent with
# `For #NNN` / `Ref #NNN`, deterministic post-merge automation must keep the
# parent open but post an explicit partial closeout trail with remaining
# follow-ups.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit
MERGE_SCRIPT="${SCRIPT_DIR}/../pulse-merge.sh"

readonly TEST_RED=$'\033[0;31m'
readonly TEST_GREEN=$'\033[0;32m'
readonly TEST_RESET=$'\033[0m'

TESTS_RUN=0
TESTS_FAILED=0
TEST_ROOT=""
readonly _PM_PARENT_TASK_LABEL_NEEDLE=",parent-task,"

print_result() {
	local test_name="$1"
	local passed="$2"
	local message="${3:-}"
	TESTS_RUN=$((TESTS_RUN + 1))

	if [[ "$passed" -eq 0 ]]; then
		printf '%sPASS%s %s\n' "$TEST_GREEN" "$TEST_RESET" "$test_name"
		return 0
	fi

	printf '%sFAIL%s %s\n' "$TEST_RED" "$TEST_RESET" "$test_name"
	if [[ -n "$message" ]]; then
		printf '       %s\n' "$message"
	fi
	TESTS_FAILED=$((TESTS_FAILED + 1))
	return 0
}

setup_test_env() {
	TEST_ROOT=$(mktemp -d)
	mkdir -p "${TEST_ROOT}/bin"
	export PATH="${TEST_ROOT}/bin:${PATH}"
	export LOGFILE="${TEST_ROOT}/pulse.log"
	export GH_CALL_LOG="${TEST_ROOT}/gh-calls.log"
	export GH_COMMENT_LOG="${TEST_ROOT}/gh-comments.log"
	# Run the real signed editor against only the fixture repository.
	export HOME="$TEST_ROOT"
	export PRIVACY_CACHE_FILE="${TEST_ROOT}/privacy.json"
	export PRIVACY_REPOS_CONFIG="${TEST_ROOT}/repos.json"
	printf '%s\n' '{"initialized_repos":[{"slug":"owner/repo"}]}' >"$PRIVACY_REPOS_CONFIG"
	export TEST_PR_BODY=""
	export TEST_ISSUE_BODY=""
	export TEST_ISSUE_LABELS=""
	export TEST_ISSUE_STATE=""
	export TEST_EXISTING_COMMENTS="[]"
	: >"$LOGFILE"
	: >"$GH_CALL_LOG"
	: >"$GH_COMMENT_LOG"

	cat >"${TEST_ROOT}/bin/gh" <<'EOF'
#!/usr/bin/env bash
# Mock gh for test-pulse-merge-partial-parent-closeout.sh
printf '%s\n' "$*" >>"${GH_CALL_LOG}"

if [[ "$1" == "api" && "$2" == *"/issues/23932/comments"* ]]; then
	[[ "$*" == *"--paginate --slurp"* ]] || exit 1
	jq -c '[.[0:100], .[100:]]' <<<"${TEST_EXISTING_COMMENTS:-[]}"
	exit 0
fi

if [[ "$1" == "api" && "$2" == "user" ]]; then
	printf 'runner\n'
	exit 0
fi
if [[ "$1" == "api" && "$2" == "repos/owner/repo" ]]; then
	printf 'false\n'
	exit 0
fi
if [[ "$1" == "api" && "$2" == *"/issues/comments/321" ]]; then
	if [[ "$*" == *"--jq .body"* ]]; then
		jq -r '.[] | select(.id == 321) | .body' <<<"$TEST_EXISTING_COMMENTS"
	else
		printf 'runner\t23932\n'
	fi
	exit 0
fi
if [[ "$*" == *"-X PATCH repos/owner/repo/issues/comments/321"* ]]; then
	[[ "${TEST_PATCH_FAIL:-}" != 1 ]] || exit 1
	for field in "$@"; do
		if [[ "$field" == body=@* ]]; then
			printf 'PATCH\n' >>"$GH_COMMENT_LOG"
			cat "${field#body=@}" >>"$GH_COMMENT_LOG"
		fi
	done
	exit 0
fi

if [[ "$1" == "api" && "$2" == *"/issues/23932"* ]]; then
	jq -n --arg body "${TEST_ISSUE_BODY:-}" --arg labels "${TEST_ISSUE_LABELS:-}" \
		--arg state "${TEST_ISSUE_STATE:-}" \
		'{body:$body,author_association:"OWNER",labels:($labels | split(",") | map(select(length > 0) | {name:.}))}
		+ (if $state == "" then {} else {state:$state} end)'
	exit 0
fi

exit 0
EOF
	chmod +x "${TEST_ROOT}/bin/gh"
	return 0
}

teardown_test_env() {
	if [[ -n "$TEST_ROOT" && -d "$TEST_ROOT" ]]; then
		rm -rf "$TEST_ROOT"
	fi
	return 0
}

gh_pr_view() {
	local pr_number="$1"
	shift
	printf '%s\n' "${TEST_PR_BODY:-}"
	return 0
}

gh_issue_comment() {
	printf '%s\n' "$*" >>"$GH_COMMENT_LOG"
	return 0
}

define_functions_under_test() {
	local fn_src
	fn_src=$(awk '
		/^_pm_issue_api\(\) \{/,/^}$/ { print }
		/^_pm_pr_body_is_todo_projection\(\) \{/,/^}$/ { print }
		/^_pm_extract_partial_parent_reference\(\) \{/,/^}$/ { print }
		/^_pm_issue_needs_partial_closeout\(\) \{/,/^}$/ { print }
		/^_pm_unmet_acceptance_criteria\(\) \{/,/^}$/ { print }
		/^_pm_worker_declared_completion\(\) \{/,/^}$/ { print }
		/^_pm_rolling_.*\(\) \{/,/^}$/ { print }
		/^_pm_handle_partial_parent_closeout\(\) \{/,/^}$/ { print }
		/^_handle_post_merge_actions\(\) \{/,/^}$/ { print }
	' "$MERGE_SCRIPT" "${SCRIPT_DIR}/../pulse-merge-issue-closeout.sh")
	if [[ -z "$fn_src" ]]; then
		printf 'ERROR: could not extract partial closeout helpers from %s\n' "$MERGE_SCRIPT" >&2
		return 1
	fi
	# shellcheck disable=SC1090  # dynamic source from extracted helpers
	eval "$fn_src"
	return 0
}

assert_comment_contains() {
	local pattern="$1"
	local label="$2"
	if grep -q -- "$pattern" "$GH_COMMENT_LOG" 2>/dev/null; then
		print_result "$label" 0
	else
		print_result "$label" 1 "Expected comment pattern: $pattern"
	fi
	return 0
}

# Production-path stubs for _handle_post_merge_actions callees. Only the PR
# closeout upsert writes a comment (the normal, non-partial-parent one).
_pm_build_closing_comment() {
	printf 'Normal PR closeout\n'
	return 0
}
_pm_upsert_pr_closing_comment() {
	local pr_number="$1"
	local repo_slug="$2"
	local comment_body="$3"
	printf '%s\n' "$comment_body" >>"$GH_COMMENT_LOG"
	return 0
}
_pm_close_primary_linked_issue() { return 0; }
_pm_close_superseded_original_issue() { return 0; }
_release_interactive_claim_on_merge() { return 0; }
_unblock_circuit_breaker_meta_pr() { return 0; }
auto_file_next_phase() { return 0; }

assert_no_partial_closeout_comment() {
	local label="$1"
	if grep -q 'PARTIAL_PARENT_CLOSEOUT' "$GH_COMMENT_LOG" 2>/dev/null; then
		print_result "$label" 1 "Unexpected partial closeout: $(tr '\n' ' ' <"$GH_COMMENT_LOG")"
	else
		print_result "$label" 0
	fi
	return 0
}

assert_no_comment() {
	local label="$1"
	if [[ ! -s "$GH_COMMENT_LOG" ]]; then
		print_result "$label" 0
	else
		print_result "$label" 1 "Unexpected comment: $(tr '\n' ' ' <"$GH_COMMENT_LOG")"
	fi
	return 0
}

assert_api_issue_fetch_count() {
	local expected="$1"
	local label="$2"
	local actual
	actual=$(grep -c 'repos/marcusquinn/aidevops/issues/23932$' "$GH_CALL_LOG" 2>/dev/null || true)
	if [[ "$actual" == "$expected" ]]; then
		print_result "$label" 0
	else
		print_result "$label" 1 "Expected ${expected} issue fetches, saw ${actual}"
	fi
	return 0
}

test_for_reference_posts_partial_closeout() {
	: >"$GH_COMMENT_LOG"
	: >"$LOGFILE"
	export TEST_PR_BODY="For #23932

Delivered leaf work only."
	export TEST_ISSUE_LABELS="enhancement,tier:standard"
	export TEST_ISSUE_BODY="## Summary

Umbrella lifecycle parent.

## Acceptance Criteria

- [ ] Delivered leaf: dependency graph fail-closed unknown blocked-by resolution.
- [ ] Remaining: stale/no_work re-checks.
- [ ] Remaining: candidate ranking suppression.
- [ ] Remaining: worker bootstrap hard-stop."
	export TEST_EXISTING_COMMENTS="[]"

	_pm_handle_partial_parent_closeout "23936" "marcusquinn/aidevops" "Merged dependency graph leaf."

	assert_comment_contains "PARTIAL_PARENT_CLOSEOUT:PR#23936" \
		"For/Ref broad parent: posts dedup marker"
	assert_comment_contains "Remaining: stale/no_work re-checks" \
		"For/Ref broad parent: lists remaining acceptance criteria"
	assert_comment_contains "Do not close this parent" \
		"For/Ref broad parent: records no-close rule"
	assert_api_issue_fetch_count "1" \
		"For/Ref broad parent: fetches issue body and labels once"
	return 0
}

test_worker_completion_declaration_skips_partial_closeout() {
	: >"$GH_COMMENT_LOG"
	: >"$LOGFILE"
	export TEST_PR_BODY="For #23932"
	export TEST_ISSUE_LABELS="enhancement"
	export TEST_ISSUE_BODY="## Acceptance Criteria

- [ ] First
- [ ] Second"
	TEST_EXISTING_COMMENTS=$(jq -nc '[range(100) | {body:"other"}] + [{"author_association":"MEMBER","body":"Data PR: #23936 (Resolves this issue). Unfinished rows: none"}]')

	_pm_handle_partial_parent_closeout "23936" "marcusquinn/aidevops" "Ledger done."

	assert_comment_contains "COMPLETION_CHECK:PR#23936" \
		"worker declared completion: posts completion check"
	assert_no_partial_closeout_comment \
		"worker declared completion: no partial closeout"

	: >"$GH_COMMENT_LOG"
	export TEST_EXISTING_COMMENTS='[{"author_association":"MEMBER","body":"Data PR: #23936 (Resolves this issue). Unfinished rows: 3"}]'
	_pm_handle_partial_parent_closeout "23936" "marcusquinn/aidevops" "Ledger partial."
	assert_comment_contains "PARTIAL_PARENT_CLOSEOUT:PR#23936" \
		"unfinished rows listed: partial closeout still posted"
	export TEST_EXISTING_COMMENTS="[]"
	return 0
}

test_alternate_checklist_bullets_detect_parent_and_followups() {
	: >"$GH_COMMENT_LOG"
	: >"$GH_CALL_LOG"
	export TEST_PR_BODY="For #23932"
	export TEST_ISSUE_LABELS="bug,tier:simple"
	export TEST_ISSUE_BODY="Small parent checklist.

* [ ] Remaining: star bullet.
+ [ ] Remaining: plus bullet."
	export TEST_EXISTING_COMMENTS="[]"

	_pm_handle_partial_parent_closeout "23936" "marcusquinn/aidevops" "Leaf fix."

	assert_comment_contains "Remaining: star bullet" \
		"alternate checklist bullets: extracts star task"
	assert_comment_contains "Remaining: plus bullet" \
		"alternate checklist bullets: extracts plus task"
	return 0
}

test_primary_linked_issue_skips_partial_closeout() {
	: >"$GH_COMMENT_LOG"
	: >"$GH_CALL_LOG"
	export TEST_PR_BODY="Resolves #23932

For #23932"
	export TEST_ISSUE_LABELS="parent-task"
	export TEST_ISSUE_BODY="## Acceptance Criteria

- [ ] One
- [ ] Two"
	export TEST_EXISTING_COMMENTS="[]"

	_pm_handle_partial_parent_closeout "23936" "marcusquinn/aidevops" "Leaf fix." "23932"
	assert_no_comment "primary linked issue: partial parent closeout skipped"
	assert_api_issue_fetch_count "0" \
		"primary linked issue: skips issue fetch before duplicate path"
	return 0
}

test_leaf_reference_without_broad_signal_skips_comment() {
	: >"$GH_COMMENT_LOG"
	export TEST_PR_BODY="Ref #23932"
	export TEST_ISSUE_LABELS="bug,tier:simple"
	export TEST_ISSUE_BODY="Small leaf bug report without checklist."
	export TEST_EXISTING_COMMENTS="[]"

	_pm_handle_partial_parent_closeout "23936" "marcusquinn/aidevops" "Leaf fix."
	assert_no_comment "leaf issue: partial parent closeout skipped"
	return 0
}

test_planning_publication_skips_partial_closeout() {
	: >"$GH_COMMENT_LOG"
	: >"$GH_CALL_LOG"
	export TEST_PR_BODY="## Planning publication

## Task and issue manifest

<!-- aidevops:planning-publication:v1 id=pub-1 -->
<!-- aidevops:planning-task:v1 task=t1 issue=23932 -->
- For #23932"
	export TEST_ISSUE_LABELS="bug,tier:simple"
	export TEST_ISSUE_BODY="## Acceptance Criteria

- [ ] One
- [ ] Two"
	export TEST_EXISTING_COMMENTS="[]"

	_handle_post_merge_actions "23936" "marcusquinn/aidevops" "" "Planning only." "" "main"
	assert_comment_contains "Normal PR closeout" \
		"planning publication PR: normal PR closeout still posted"
	assert_no_partial_closeout_comment "planning publication PR: partial parent closeout skipped"
	assert_api_issue_fetch_count "0" \
		"planning publication PR: skips issue fetch"
	return 0
}

test_existing_marker_skips_duplicate_comment() {
	: >"$GH_COMMENT_LOG"
	export TEST_PR_BODY="For #23932"
	export TEST_ISSUE_LABELS="parent-task"
	export TEST_ISSUE_BODY="## Acceptance Criteria

- [ ] One
- [ ] Two"
	TEST_EXISTING_COMMENTS=$(jq -nc '[range(100) | {body:"other"}] + [{body:"<!-- PARTIAL_PARENT_CLOSEOUT:PR#23936 -->"}]')

	_pm_handle_partial_parent_closeout "23936" "marcusquinn/aidevops" "Leaf fix."
	assert_no_comment "duplicate marker: comment skipped"
	return 0
}

test_rolling_closeout() {
	local _PULSE_MERGE_DIR="${SCRIPT_DIR}/.." repo="owner/repo"
	local marker='<!-- PARTIAL_PARENT_CLOSEOUT:ROLLING -->'
	export _PULSE_MERGE_DIR
	export TEST_PR_BODY="For #23932" TEST_ISSUE_LABELS=""
	export TEST_ISSUE_BODY="<!-- aidevops:completion-contract:partial-delivery/v1 -->"
	export TEST_EXISTING_COMMENTS="[]"
	: >"$GH_COMMENT_LOG"
	_pm_handle_partial_parent_closeout 23935 "$repo" "First delivery."
	assert_comment_contains "$marker" "explicit partial contract starts a rolling closeout"

	TEST_EXISTING_COMMENTS=$(jq -nc --arg marker "$marker" '
		[range(100) | {body:"other"}] + [{id:321,user:{login:"runner"},
			body:($marker + "\n<!-- PARTIAL_PARENT_CLOSEOUT:PR#23935 -->\nold footer")}]')
	: >"$GH_COMMENT_LOG"
	_pm_handle_partial_parent_closeout 23935 "$repo" "Duplicate."
	assert_no_comment "page two rolling marker suppresses a duplicate"
	_pm_handle_partial_parent_closeout 23936 "$repo" "Second delivery."
	assert_comment_contains '^PATCH$' "signed editor patches the existing receipt"
	assert_comment_contains 'PARTIAL_PARENT_CLOSEOUT:PR#23935' "PATCH preserves earlier markers"
	assert_comment_contains 'PARTIAL_PARENT_CLOSEOUT:PR#23936' "PATCH adds the new marker"
	: >"$GH_COMMENT_LOG"
	TEST_PATCH_FAIL=1 _pm_handle_partial_parent_closeout 23937 "$repo" "Write failed."
	assert_no_comment "a failed PATCH never falls back to an extra post"

	export TEST_ISSUE_BODY="<!-- aidevops:recovery-policy:session_cap_split:42:r2 -->"
	TEST_EXISTING_COMMENTS=$(jq -nc --arg marker "$marker" '
		[{id:321,user:{login:"runner"},body:($marker + "\n" +
			([range(10000;11150) | "- PR #\(.) <!-- PARTIAL_PARENT_CLOSEOUT:PR#\(.) -->"] | join("\n")))}]')
	_pm_handle_partial_parent_closeout 23938 "$repo" "Rollover."
	assert_comment_contains "$marker" "session split starts another rolling receipt before the limit"
	assert_comment_contains 'PARTIAL_PARENT_CLOSEOUT:PR#23938' "rollover credits the new delivery"
	if grep -qE '^PATCH|PR#10000' "$GH_COMMENT_LOG"; then
		print_result "rollover leaves prior receipts intact" 1
	else
		print_result "rollover leaves prior receipts intact" 0
	fi
	return 0
}

# GH#36299: TODO-projection PRs carry `Ref #N` linkage only.
assert_projection_pr_skips_partial_closeout() {
	local pr_body="$1"
	local label="$2"
	: >"$GH_COMMENT_LOG"
	: >"$GH_CALL_LOG"
	export TEST_PR_BODY="$pr_body"
	export TEST_ISSUE_LABELS="parent-task"
	export TEST_ISSUE_BODY="## Acceptance Criteria

- [ ] One
- [ ] Two"
	export TEST_EXISTING_COMMENTS="[]"

	_pm_handle_partial_parent_closeout "23936" "marcusquinn/aidevops" "TODO projection."
	assert_no_comment "${label}: partial parent closeout skipped"
	assert_api_issue_fetch_count "0" "${label}: skips issue fetch"
	return 0
}

test_todo_projection_prs_skip_partial_closeout() {
	assert_projection_pr_skips_partial_closeout "<!-- aidevops:issue-sync-todo-pr -->
## Issue-sync TODO publication

## Linkage

- Ref #23932" "issue-sync TODO PR"
	assert_projection_pr_skips_partial_closeout "<!-- aidevops:pulse-todo-handoff id=a0f604373b96223324615a243c4a6e231d3a91a6 -->
## Pulse TODO publication

## Related issues

- Ref #23932" "pulse TODO handoff PR"
	return 0
}

test_closed_issue_skips_partial_closeout() {
	: >"$GH_COMMENT_LOG"
	: >"$GH_CALL_LOG"
	export TEST_PR_BODY="For #23932"
	export TEST_ISSUE_LABELS="parent-task"
	export TEST_ISSUE_STATE="closed"
	export TEST_ISSUE_BODY="## Acceptance Criteria

- [ ] One
- [ ] Two"
	export TEST_EXISTING_COMMENTS="[]"

	_pm_handle_partial_parent_closeout "23936" "marcusquinn/aidevops" "Leaf fix."
	assert_no_comment "closed issue: partial parent closeout skipped"
	export TEST_ISSUE_STATE="open"
	: >"$GH_COMMENT_LOG"
	_pm_handle_partial_parent_closeout "23936" "marcusquinn/aidevops" "Leaf fix."
	assert_comment_contains "PARTIAL_PARENT_CLOSEOUT:PR#23936" \
		"open issue: partial parent closeout still posted"
	export TEST_ISSUE_STATE=""
	return 0
}

main() {
	trap teardown_test_env EXIT
	setup_test_env

	if ! define_functions_under_test; then
		printf 'FATAL: function extraction failed\n' >&2
		return 1
	fi

	test_for_reference_posts_partial_closeout
	test_worker_completion_declaration_skips_partial_closeout
	test_alternate_checklist_bullets_detect_parent_and_followups
	test_primary_linked_issue_skips_partial_closeout
	test_leaf_reference_without_broad_signal_skips_comment
	test_planning_publication_skips_partial_closeout
	test_existing_marker_skips_duplicate_comment
	test_todo_projection_prs_skip_partial_closeout
	test_closed_issue_skips_partial_closeout
	test_rolling_closeout

	printf '\nRan %s tests, %s failed.\n' "$TESTS_RUN" "$TESTS_FAILED"
	if [[ "$TESTS_FAILED" -gt 0 ]]; then
		return 1
	fi
	return 0
}

main "$@"
