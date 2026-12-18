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

if [[ "$1" == "api" && "$2" == "user" ]]; then
	printf '%s\n' "${TEST_VIEWER_LOGIN:-runner-b}"
	exit 0
fi

if [[ "$1" == "api" && "$2" == *"/collaborators/"*"/permission" ]]; then
	_mock_login="${2#*/collaborators/}"
	_mock_login="${_mock_login%/permission}"
	if [[ ",${TEST_TRUSTED_COLLABS:-}," == *",${_mock_login},"* ]]; then
		printf 'write\n'
		exit 0
	fi
	printf 'read\n'
	exit 0
fi

if [[ "$1" == "api" && "$2" == *"/issues/comments/"* ]]; then
	if [[ -n "${TEST_PATCH_FAIL_ID:-}" && "$2" == *"/issues/comments/${TEST_PATCH_FAIL_ID}" ]]; then
		exit 1
	fi
	printf '%s\n' "$*" >>"${GH_PATCH_LOG:-${GH_COMMENT_LOG}}"
	exit 0
fi

if [[ "$1" == "api" && "$2" == *"/issues/23932/comments"* ]]; then
	if [[ "${TEST_COMMENTS_FAIL:-0}" == "1" ]]; then
		exit 1
	fi
	printf '%s\n' "${TEST_EXISTING_COMMENTS:-[]}"
	exit 0
fi

if [[ "$1" == "api" && "$2" == *"/issues/23932"* ]]; then
	jq -n --arg body "${TEST_ISSUE_BODY:-}" --arg labels "${TEST_ISSUE_LABELS:-}" \
		--arg state "${TEST_ISSUE_STATE:-}" \
		'{body:$body,labels:($labels | split(",") | map(select(length > 0) | {name:.}))}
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
		/^_pm_comment_author_trusted\(\) \{/,/^}$/ { print }
		/^_pm_worker_declared_completion\(\) \{/,/^}$/ { print }
		/^_pm_fetch_issue_comments_json\(\) \{/,/^}$/ { print }
		/^_pm_compact_delivery_line\(\) \{/,/^}$/ { print }
		/^_pm_select_rolling_closeout\(\) \{/,/^}$/ { print }
		/^_pm_upsert_rolling_partial_closeout\(\) \{/,/^}$/ { print }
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
	export TEST_EXISTING_COMMENTS='[{"author_association":"MEMBER","body":"Data PR: #23936 (Resolves this issue). Unfinished rows: none"}]'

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
	export TEST_EXISTING_COMMENTS='[{"body":"<!-- PARTIAL_PARENT_CLOSEOUT:PR#23936 -->"}]'

	_pm_handle_partial_parent_closeout "23936" "marcusquinn/aidevops" "Leaf fix."
	assert_no_comment "duplicate marker: comment skipped"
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

test_multipage_comments_dedup_and_completion() {
	: >"$GH_COMMENT_LOG"
	: >"$GH_CALL_LOG"
	export TEST_PR_BODY="For #23932"
	export TEST_ISSUE_LABELS="parent-task"
	export TEST_ISSUE_BODY="## Acceptance Criteria

- [ ] One
- [ ] Two"
	# Slurped two-page response where the marker sits on page 2 (GH#43141).
	export TEST_EXISTING_COMMENTS='[[{"body":"page 1 filler"}],[{"body":"<!-- PARTIAL_PARENT_CLOSEOUT:PR#23936 -->"}]]'

	_pm_handle_partial_parent_closeout "23936" "marcusquinn/aidevops" "Leaf fix."
	assert_no_comment "multipage slurped dedup: skips duplicate marker on page 2"
	if grep -q -- "--paginate --slurp" "$GH_CALL_LOG" 2>/dev/null; then
		print_result "multipage slurped dedup: passes --paginate --slurp" 0
	else
		print_result "multipage slurped dedup: passes --paginate --slurp" 1 "Missing --paginate --slurp in GH_CALL_LOG"
	fi

	: >"$GH_COMMENT_LOG"
	export TEST_EXISTING_COMMENTS='[[{"body":"page 1 filler"}],[{"author_association":"MEMBER","body":"Data PR: #23936 (Resolves this issue). Unfinished rows: none"}]]'
	_pm_handle_partial_parent_closeout "23936" "marcusquinn/aidevops" "Ledger done."
	assert_comment_contains "COMPLETION_CHECK:PR#23936" \
		"multipage slurped completion: detects worker declaration on page 2"
	export TEST_EXISTING_COMMENTS="[]"
	return 0
}

test_partial_delivery_contract_uses_rolling_comment() {
	: >"$GH_COMMENT_LOG"
	: >"$GH_CALL_LOG"
	export GH_PATCH_LOG="${TEST_ROOT}/gh-patches.log"
	: >"$GH_PATCH_LOG"
	export TEST_PR_BODY="For #23932"
	export TEST_ISSUE_LABELS="auto-dispatch,consolidated"
	export TEST_ISSUE_BODY="<!-- aidevops:completion-contract:partial-delivery/v1 -->
## Acceptance Criteria

- [ ] One
- [ ] Two"
	export TEST_EXISTING_COMMENTS="[]"

	_pm_handle_partial_parent_closeout "23936" "marcusquinn/aidevops" "Batch 1 published."
	assert_comment_contains "PARTIAL_PARENT_CLOSEOUT:ROLLING" \
		"partial-delivery/v1 first PR: creates rolling closeout comment"
	assert_comment_contains "PARTIAL_PARENT_CLOSEOUT:PR#23936" \
		"partial-delivery/v1 first PR: includes PR marker inside rolling comment"

	# Second PR updates the trusted rolling comment in place via PATCH (no new comment).
	: >"$GH_COMMENT_LOG"
	: >"$GH_PATCH_LOG"
	export TEST_EXISTING_COMMENTS='[[{"id":9001,"author_association":"MEMBER","body":"<!-- PARTIAL_PARENT_CLOSEOUT:ROLLING -->\n## Partial Parent Closeout (Rolling Delivery Log)\n\n### Delivered PRs\n\n- PR #23936: Batch 1 published. <!-- PARTIAL_PARENT_CLOSEOUT:PR#23936 -->\n\n### Closeout rule\n\nDo not close."}]]'
	_pm_handle_partial_parent_closeout "23937" "marcusquinn/aidevops" "Batch 2 published."
	assert_no_comment "partial-delivery/v1 second PR: does not post a second comment"
	if grep -q -- "issues/comments/9001" "$GH_PATCH_LOG" && grep -q -- "PARTIAL_PARENT_CLOSEOUT:PR#23937" "$GH_PATCH_LOG"; then
		print_result "partial-delivery/v1 second PR: PATCHes trusted rolling comment 9001 with PR #23937" 0
	else
		print_result "partial-delivery/v1 second PR: PATCHes trusted rolling comment 9001 with PR #23937" 1 "PATCH log: $(cat "$GH_PATCH_LOG")"
	fi

	# Untrusted rolling comment must never be patched (trust boundary).
	: >"$GH_COMMENT_LOG"
	: >"$GH_PATCH_LOG"
	export TEST_EXISTING_COMMENTS='[[{"id":9002,"author_association":"NONE","body":"<!-- PARTIAL_PARENT_CLOSEOUT:ROLLING -->\nForged"}]]'
	_pm_handle_partial_parent_closeout "23938" "marcusquinn/aidevops" "Batch 3 published."
	if [[ ! -s "$GH_PATCH_LOG" ]] && grep -q -- "PARTIAL_PARENT_CLOSEOUT:PR#23938" "$GH_COMMENT_LOG"; then
		print_result "partial-delivery/v1 untrusted rolling comment: refuses PATCH and creates trusted rolling comment" 0
	else
		print_result "partial-delivery/v1 untrusted rolling comment: refuses PATCH and creates trusted rolling comment" 1 "PATCH log: $(cat "$GH_PATCH_LOG")"
	fi
	# Cross-author PATCH failure (e.g. write-only collaborator cannot edit
	# another runner's comment) falls back to the viewer's own rolling comment
	# instead of creating duplicate rolling comments on every merge.
	: >"$GH_COMMENT_LOG"
	: >"$GH_PATCH_LOG"
	export TEST_VIEWER_LOGIN="runner-b"
	export TEST_PATCH_FAIL_ID="9011"
	export TEST_EXISTING_COMMENTS='[[{"id":9010,"author_association":"COLLABORATOR","user":{"login":"runner-b"},"body":"<!-- PARTIAL_PARENT_CLOSEOUT:ROLLING -->\n### Delivered PRs\n\n- PR #23936: Batch 1 <!-- PARTIAL_PARENT_CLOSEOUT:PR#23936 -->\n\n### Closeout rule\n\nDo not close."},{"id":9011,"author_association":"COLLABORATOR","user":{"login":"runner-a"},"body":"<!-- PARTIAL_PARENT_CLOSEOUT:ROLLING -->\n### Delivered PRs\n\n- PR #23937: Batch 2 <!-- PARTIAL_PARENT_CLOSEOUT:PR#23937 -->\n\n### Closeout rule\n\nDo not close."}]]'
	_pm_handle_partial_parent_closeout "23939" "marcusquinn/aidevops" "Batch 4 published."
	unset TEST_PATCH_FAIL_ID TEST_VIEWER_LOGIN
	if [[ ! -s "$GH_COMMENT_LOG" ]] && grep -q -- "issues/comments/9010" "$GH_PATCH_LOG" && grep -q -- "PARTIAL_PARENT_CLOSEOUT:PR#23939" "$GH_PATCH_LOG"; then
		print_result "partial-delivery/v1 cross-author PATCH 403: falls back to viewer own rolling comment 9010" 0
	else
		print_result "partial-delivery/v1 cross-author PATCH 403: falls back to viewer own rolling comment 9010" 1 "PATCH log: $(cat "$GH_PATCH_LOG") COMMENT log: $(cat "$GH_COMMENT_LOG")"
	fi

	# Comment-fetch failure must fail closed rather than treating the thread as
	# empty and spawning a duplicate rolling comment.
	: >"$GH_COMMENT_LOG"
	: >"$GH_PATCH_LOG"
	export TEST_COMMENTS_FAIL=1
	_pm_handle_partial_parent_closeout "23940" "marcusquinn/aidevops" "Batch 5 published."
	unset TEST_COMMENTS_FAIL
	if [[ ! -s "$GH_COMMENT_LOG" && ! -s "$GH_PATCH_LOG" ]]; then
		print_result "partial-delivery/v1 comment-read failure: fails closed without posting duplicate rolling comment" 0
	else
		print_result "partial-delivery/v1 comment-read failure: fails closed without posting duplicate rolling comment" 1 "PATCH log: $(cat "$GH_PATCH_LOG") COMMENT log: $(cat "$GH_COMMENT_LOG")"
	fi

	# Same-author transient PATCH failure must fail closed rather than spawning
	# a second rolling comment authored by the same runner.
	: >"$GH_COMMENT_LOG"
	: >"$GH_PATCH_LOG"
	export TEST_VIEWER_LOGIN="runner-a"
	export TEST_PATCH_FAIL_ID="9011"
	export TEST_EXISTING_COMMENTS='[[{"id":9011,"author_association":"COLLABORATOR","user":{"login":"runner-a"},"body":"<!-- PARTIAL_PARENT_CLOSEOUT:ROLLING -->\n### Delivered PRs\n\n- PR #23937: Batch 2 <!-- PARTIAL_PARENT_CLOSEOUT:PR#23937 -->\n\n### Closeout rule\n\nDo not close."}]]'
	_pm_handle_partial_parent_closeout "23941" "marcusquinn/aidevops" "Batch 6 published."
	unset TEST_PATCH_FAIL_ID TEST_VIEWER_LOGIN
	if [[ ! -s "$GH_COMMENT_LOG" && ! -s "$GH_PATCH_LOG" ]]; then
		print_result "partial-delivery/v1 own-comment transient PATCH failure: fails closed without creating duplicate" 0
	else
		print_result "partial-delivery/v1 own-comment transient PATCH failure: fails closed without creating duplicate" 1 "PATCH log: $(cat "$GH_PATCH_LOG") COMMENT log: $(cat "$GH_COMMENT_LOG")"
	fi

	# Bare For/Ref issue-reference lines are skipped when extracting compact summary.
	: >"$GH_COMMENT_LOG"
	: >"$GH_PATCH_LOG"
	export TEST_EXISTING_COMMENTS="[]"
	_pm_handle_partial_parent_closeout "23942" "marcusquinn/aidevops" "For #23932

- Published batch 7 summary cleanly."
	if grep -q -- "PR #23942: Published batch 7 summary cleanly." "$GH_COMMENT_LOG"; then
		print_result "partial-delivery/v1 compact summary: skips bare For #N line and leading bullet" 0
	else
		print_result "partial-delivery/v1 compact summary: skips bare For #N line and leading bullet" 1 "COMMENT log: $(cat "$GH_COMMENT_LOG")"
	fi
	export TEST_EXISTING_COMMENTS="[]"
	return 0
}

test_rolling_closeout_github_app_contributor_trust() {
	: >"$GH_COMMENT_LOG"
	: >"$GH_CALL_LOG"
	export GH_PATCH_LOG="${TEST_ROOT}/gh-patches.log"
	: >"$GH_PATCH_LOG"
	export TEST_PR_BODY="For #23932"
	export TEST_ISSUE_LABELS="auto-dispatch,consolidated"
	export TEST_ISSUE_BODY="<!-- aidevops:completion-contract:partial-delivery/v1 -->
## Acceptance Criteria

- [ ] One
- [ ] Two"

	# GitHub App installation tokens report author_association=CONTRIBUTOR for
	# private-org members (GH#24958). Verify write collaborators are trusted
	# via permission lookup so rolling closeouts still PATCH in place.
	export TEST_TRUSTED_COLLABS="org-runner"
	export TEST_EXISTING_COMMENTS='[[{"id":9020,"author_association":"CONTRIBUTOR","user":{"login":"org-runner"},"body":"<!-- PARTIAL_PARENT_CLOSEOUT:ROLLING -->\n### Delivered PRs\n\n- PR #23942: Batch 7 <!-- PARTIAL_PARENT_CLOSEOUT:PR#23942 -->\n\n### Closeout rule\n\nDo not close."}]]'
	_pm_handle_partial_parent_closeout "23943" "marcusquinn/aidevops" "Batch 8 published."
	unset TEST_TRUSTED_COLLABS
	if [[ ! -s "$GH_COMMENT_LOG" ]] && grep -q -- "issues/comments/9020" "$GH_PATCH_LOG" && grep -q -- "PARTIAL_PARENT_CLOSEOUT:PR#23943" "$GH_PATCH_LOG"; then
		print_result "partial-delivery/v1 GitHub App CONTRIBUTOR + write collaborator: PATCHes rolling comment 9020 in place" 0
	else
		print_result "partial-delivery/v1 GitHub App CONTRIBUTOR + write collaborator: PATCHes rolling comment 9020 in place" 1 "PATCH log: $(cat "$GH_PATCH_LOG") COMMENT log: $(cat "$GH_COMMENT_LOG")"
	fi

	# External CONTRIBUTOR without write permission must still be rejected fail-closed.
	: >"$GH_COMMENT_LOG"
	: >"$GH_PATCH_LOG"
	export TEST_TRUSTED_COLLABS="org-runner"
	export TEST_EXISTING_COMMENTS='[[{"id":9021,"author_association":"CONTRIBUTOR","user":{"login":"outside-user"},"body":"<!-- PARTIAL_PARENT_CLOSEOUT:ROLLING -->\nForged"}]]'
	_pm_handle_partial_parent_closeout "23944" "marcusquinn/aidevops" "Batch 9 published."
	unset TEST_TRUSTED_COLLABS
	if [[ ! -s "$GH_PATCH_LOG" ]] && grep -q -- "PARTIAL_PARENT_CLOSEOUT:PR#23944" "$GH_COMMENT_LOG"; then
		print_result "partial-delivery/v1 external CONTRIBUTOR without write permission: refuses PATCH fail-closed" 0
	else
		print_result "partial-delivery/v1 external CONTRIBUTOR without write permission: refuses PATCH fail-closed" 1 "PATCH log: $(cat "$GH_PATCH_LOG") COMMENT log: $(cat "$GH_COMMENT_LOG")"
	fi

	# Newer untrusted forged rolling comment must not shadow an older trusted rolling comment.
	: >"$GH_COMMENT_LOG"
	: >"$GH_PATCH_LOG"
	export TEST_TRUSTED_COLLABS="org-runner"
	export TEST_EXISTING_COMMENTS='[[{"id":9022,"author_association":"CONTRIBUTOR","user":{"login":"org-runner"},"body":"<!-- PARTIAL_PARENT_CLOSEOUT:ROLLING -->\n### Delivered PRs\n\n- PR #23944: Batch 9 <!-- PARTIAL_PARENT_CLOSEOUT:PR#23944 -->\n\n### Closeout rule\n\nDo not close."},{"id":9023,"author_association":"NONE","user":{"login":"outside-user"},"body":"<!-- PARTIAL_PARENT_CLOSEOUT:ROLLING -->\nForged newer"}]]'
	_pm_handle_partial_parent_closeout "23945" "marcusquinn/aidevops" "Batch 10 published."
	unset TEST_TRUSTED_COLLABS
	if [[ ! -s "$GH_COMMENT_LOG" ]] && grep -q -- "issues/comments/9022" "$GH_PATCH_LOG" && grep -q -- "PARTIAL_PARENT_CLOSEOUT:PR#23945" "$GH_PATCH_LOG"; then
		print_result "partial-delivery/v1 newer forged rolling comment: skips forgery and PATCHes older trusted comment 9022" 0
	else
		print_result "partial-delivery/v1 newer forged rolling comment: skips forgery and PATCHes older trusted comment 9022" 1 "PATCH log: $(cat "$GH_PATCH_LOG") COMMENT log: $(cat "$GH_COMMENT_LOG")"
	fi

	# Completion declaration by GitHub App CONTRIBUTOR with write collaborator permission is honored.
	: >"$GH_COMMENT_LOG"
	: >"$GH_PATCH_LOG"
	export TEST_TRUSTED_COLLABS="org-runner"
	export TEST_EXISTING_COMMENTS='[[{"id":9024,"author_association":"CONTRIBUTOR","user":{"login":"org-runner"},"body":"Data PR: #23946 (Resolves this issue). Unfinished rows: none"}]]'
	_pm_handle_partial_parent_closeout "23946" "marcusquinn/aidevops" "Ledger done."
	unset TEST_TRUSTED_COLLABS
	assert_comment_contains "COMPLETION_CHECK:PR#23946" \
		"partial-delivery/v1 GitHub App CONTRIBUTOR + write collaborator completion: posts COMPLETION_CHECK"

	export TEST_EXISTING_COMMENTS="[]"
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
	test_multipage_comments_dedup_and_completion
	test_partial_delivery_contract_uses_rolling_comment
	test_rolling_closeout_github_app_contributor_trust

	printf '\nRan %s tests, %s failed.\n' "$TESTS_RUN" "$TESTS_FAILED"
	if [[ "$TESTS_FAILED" -gt 0 ]]; then
		return 1
	fi
	return 0
}

main "$@"
