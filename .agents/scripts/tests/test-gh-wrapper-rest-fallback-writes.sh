#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# test-gh-wrapper-rest-fallback-writes.sh — REST write fallbacks (issue/PR create, comment, edit, labels)
#
# Module sourced by test-gh-wrapper-rest-fallback.sh (shares its stubs, pass/fail
# counters and sandbox). Run the orchestrator, not this file.

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
	# Not a standalone suite: the orchestrator runs this module, so a direct
	# run (e.g. the shell-suite health sweep) is a skip, not a regression.
	printf '%s\n' 'SKIP: module sourced by test-gh-wrapper-rest-fallback.sh; run that orchestrator to exercise GitHub writes.' >&2
	exit 0
fi
if ! declare -F gh >/dev/null; then
	printf '%s\n' 'ERROR: gh stub is not defined; cannot run the writes tests.' >&2
	exit 2
fi

# =============================================================================
# Test 1: _rest_should_fallback returns 0 (true) when remaining <= 10
# =============================================================================
STUB_RATE_LIMIT_REMAINING=0
if _rest_should_fallback; then
	pass "should_fallback returns true when remaining=0"
else
	fail "should_fallback returns true when remaining=0" \
		"expected 0 (true) but got non-zero"
fi

STUB_RATE_LIMIT_REMAINING=10
if _rest_should_fallback; then
	pass "should_fallback returns true when remaining=10 (boundary)"
else
	fail "should_fallback returns true when remaining=10 (boundary)" \
		"expected 0 (true) at boundary"
fi

# =============================================================================
# Test 2: _rest_should_fallback returns 1 (false) when remaining > 10
# =============================================================================
STUB_RATE_LIMIT_REMAINING=100
if ! _rest_should_fallback; then
	pass "should_fallback returns false when remaining=100"
else
	fail "should_fallback returns false when remaining=100" \
		"expected non-zero (false) but got 0 (true)"
fi

# =============================================================================
# Test 3: _rest_should_fallback fail-safe when rate_limit unparseable
# Stub returns non-numeric — fallback should NOT activate (fail-safe: let
# caller see original error rather than running REST call that may also fail).
# =============================================================================
STUB_RATE_LIMIT_REMAINING="unknown"
if ! _rest_should_fallback; then
	pass "should_fallback returns false when rate_limit unparseable (fail-safe)"
else
	fail "should_fallback returns false when rate_limit unparseable (fail-safe)" \
		"expected false but got true — would trigger unnecessary REST fallback"
fi

# A read-only routing override must not authorize a write fallback.
export AIDEVOPS_GH_FORCE_REST_READS=1
STUB_RATE_LIMIT_REMAINING=100
if ! _rest_should_fallback_write; then
	pass "write fallback ignores AIDEVOPS_GH_FORCE_REST_READS"
else
	fail "write fallback ignores AIDEVOPS_GH_FORCE_REST_READS" \
		"read-only override incorrectly authorized a write transport"
fi
STUB_RATE_LIMIT_REMAINING=0
if _rest_should_fallback_write; then
	pass "write fallback still honors live low GraphQL budget"
else
	fail "write fallback still honors live low GraphQL budget" \
		"live exhausted budget did not authorize REST write fallback"
fi
unset AIDEVOPS_GH_FORCE_REST_READS

# Reset for remaining tests
export STUB_RATE_LIMIT_REMAINING=5000

# =============================================================================
# Test 4: _rest_issue_create → POST /repos/.../issues with correct args
# =============================================================================
: >"$GH_CALLS"
_rest_issue_create \
	--repo "owner/repo" \
	--title "t9991: test create" \
	--body "test body" \
	--label "bug,auto-dispatch" >/dev/null 2>&1 || true

if grep -qE '^api.*-X POST.*/repos/owner/repo/issues' "$GH_CALLS" 2>/dev/null &&
	grep -qE 'title=t9991: test create' "$GH_CALLS" 2>/dev/null &&
	grep -qE 'labels\[\]=bug' "$GH_CALLS" 2>/dev/null &&
	grep -qE 'labels\[\]=auto-dispatch' "$GH_CALLS" 2>/dev/null; then
	pass "_rest_issue_create translates to POST /repos/.../issues with labels"
else
	fail "_rest_issue_create translates to POST /repos/.../issues with labels" \
		"GH_CALLS=$(cat "$GH_CALLS")"
fi

# =============================================================================
# Test 5: _rest_issue_create uses -F body=@file (for newline/unicode safety)
# =============================================================================
: >"$GH_CALLS"
_rest_issue_create \
	--repo "owner/repo" \
	--title "t9992: newline test" \
	--body "line1
line2
line3" >/dev/null 2>&1 || true

if grep -qE 'body=@/.*aidevops-gh-rest-body' "$GH_CALLS" 2>/dev/null; then
	pass "_rest_issue_create uses -F body=@tmpfile for body"
else
	fail "_rest_issue_create uses -F body=@tmpfile for body" \
		"GH_CALLS=$(cat "$GH_CALLS")"
fi

# =============================================================================
# Test 6: _rest_issue_comment translates --body → POST .../comments
# =============================================================================
: >"$GH_CALLS"
_rest_issue_comment 12345 \
	--repo "owner/repo" \
	--body "test comment" >/dev/null 2>&1 || true

if grep -qE '^api.*-X POST.*/repos/owner/repo/issues/12345/comments' "$GH_CALLS" 2>/dev/null; then
	pass "_rest_issue_comment translates to POST /issues/N/comments"
else
	fail "_rest_issue_comment translates to POST /issues/N/comments" \
		"GH_CALLS=$(cat "$GH_CALLS")"
fi

# =============================================================================
# Test 7: _rest_issue_comment extracts repo + num from a URL argument
# =============================================================================
: >"$GH_CALLS"
_rest_issue_comment "https://github.com/owner/repo/issues/777" \
	--body "url-form comment" >/dev/null 2>&1 || true

if grep -qE '^api.*-X POST.*/repos/owner/repo/issues/777/comments' "$GH_CALLS" 2>/dev/null; then
	pass "_rest_issue_comment extracts repo+num from URL"
else
	fail "_rest_issue_comment extracts repo+num from URL" \
		"GH_CALLS=$(cat "$GH_CALLS")"
fi

# =============================================================================
# Test 8: mixed edits use an array-free scalar PATCH and targeted deltas.
# Unrelated metadata in the snapshot models values that concurrent writers may
# retain or add because generic edit never submits replacement arrays.
# =============================================================================
: >"$GH_CALLS"
export STUB_ISSUE_VIEW_FIXTURE='{"labels":[{"name":"bug"},{"name":"external-label"}],"assignees":[{"login":"old-worker"},{"login":"second-worker"}]}'
_rest_issue_edit 42 \
	--repo "owner/repo" \
	--title "Updated title" \
	--add-label "auto-dispatch" \
	--remove-assignee "old-worker" >/dev/null 2>&1
rest_edit_rc=$?

if [[ "$rest_edit_rc" -eq 0 ]] &&
	grep -qE '^api -X PATCH.*/issues/42.*title=Updated title' "$GH_CALLS" 2>/dev/null &&
	grep -qE '^api -X POST.*/issues/42/labels.*labels\[\]=auto-dispatch' "$GH_CALLS" 2>/dev/null &&
	grep -qE '^api -X DELETE.*/issues/42/assignees.*assignees\[\]=old-worker' "$GH_CALLS" 2>/dev/null &&
	! grep -qE '^api -X PATCH.*(labels|assignees)\[\]' "$GH_CALLS" 2>/dev/null &&
	! grep -qE '^api -X (POST|DELETE).*external-label|^api -X (POST|DELETE).*second-worker' "$GH_CALLS" 2>/dev/null; then
	pass "_rest_issue_edit preserves unrelated metadata through targeted deltas"
else
	fail "_rest_issue_edit preserves unrelated metadata through targeted deltas" \
		"rc=${rest_edit_rc}; GH_CALLS=$(cat "$GH_CALLS")"
fi

unset STUB_ISSUE_VIEW_FIXTURE

# =============================================================================
# Test 8a: current-state GET failure is fail-closed and emits no PATCH.
# =============================================================================
: >"$GH_CALLS"
export STUB_ISSUE_GET_FAIL=1
_rest_issue_edit 43 --repo "owner/repo" --remove-label "bug" >/dev/null 2>&1
rest_edit_rc=$?
if [[ "$rest_edit_rc" -ne 0 ]] &&
	! grep -qE '^api -X PATCH.*/repos/owner/repo/issues/43' "$GH_CALLS" 2>/dev/null; then
	pass "_rest_issue_edit fails closed when current-state GET fails"
else
	fail "_rest_issue_edit fails closed when current-state GET fails" \
		"rc=${rest_edit_rc}; GH_CALLS=$(cat "$GH_CALLS")"
fi
unset STUB_ISSUE_GET_FAIL

# =============================================================================
# Test 8b: malformed full-array state is fail-closed and emits no PATCH.
# =============================================================================
: >"$GH_CALLS"
export STUB_ISSUE_VIEW_FIXTURE='{"labels":"malformed","assignees":[]}'
_rest_issue_edit 44 --repo "owner/repo" --remove-label "bug" >/dev/null 2>&1
rest_edit_rc=$?
if [[ "$rest_edit_rc" -ne 0 ]] &&
	! grep -qE '^api -X PATCH.*/repos/owner/repo/issues/44' "$GH_CALLS" 2>/dev/null; then
	pass "_rest_issue_edit fails closed on malformed current arrays"
else
	fail "_rest_issue_edit fails closed on malformed current arrays" \
		"rc=${rest_edit_rc}; GH_CALLS=$(cat "$GH_CALLS")"
fi
unset STUB_ISSUE_VIEW_FIXTURE

# =============================================================================
# Test 8c: removing the final value uses the exact label endpoint and no PATCH.
# =============================================================================
: >"$GH_CALLS"
export STUB_ISSUE_VIEW_FIXTURE='{"labels":[{"name":"bug"}],"assignees":[]}'
_rest_issue_edit 45 --repo "owner/repo" --remove-label "bug" >/dev/null 2>&1
rest_edit_rc=$?
if [[ "$rest_edit_rc" -eq 0 ]] &&
	grep -qE '^api -X DELETE.*/repos/owner/repo/issues/45/labels/bug' "$GH_CALLS" 2>/dev/null &&
	! grep -qE '^api -X PATCH.*/repos/owner/repo/issues/45' "$GH_CALLS" 2>/dev/null; then
	pass "_rest_issue_edit removes the final label without array replacement"
else
	fail "_rest_issue_edit removes the final label without array replacement" \
		"rc=${rest_edit_rc}; GH_CALLS=$(cat "$GH_CALLS")"
fi
unset STUB_ISSUE_VIEW_FIXTURE

# =============================================================================
# Test 8d: array-only no-op deltas share one GET and emit no write.
# =============================================================================
: >"$GH_CALLS"
export STUB_ISSUE_VIEW_FIXTURE='{"labels":[{"name":"bug"}],"assignees":[{"login":"old-worker"}]}'
_rest_issue_edit 46 --repo "owner/repo" \
	--add-label "bug,bug" --remove-assignee "absent-worker" >/dev/null 2>&1
rest_edit_rc=$?
issue_get_count=$(grep -c '^api /repos/owner/repo/issues/46$' "$GH_CALLS" 2>/dev/null || true)
if [[ "$rest_edit_rc" -eq 0 && "$issue_get_count" -eq 1 ]] &&
	! grep -qE '^api -X (PATCH|POST|DELETE).*/repos/owner/repo/issues/46' "$GH_CALLS" 2>/dev/null; then
	pass "_rest_issue_edit skips all writes for no-op array deltas"
else
	fail "_rest_issue_edit skips all writes for no-op array deltas" \
		"rc=${rest_edit_rc}; gets=${issue_get_count}; GH_CALLS=$(cat "$GH_CALLS")"
fi
unset STUB_ISSUE_VIEW_FIXTURE

# =============================================================================
# Test 8e: scalar-only edits remain one PATCH and skip the snapshot GET.
# =============================================================================
: >"$GH_CALLS"
_rest_issue_edit 47 --repo "owner/repo" --title "Scalar only" --state open >/dev/null 2>&1
rest_edit_rc=$?
if [[ "$rest_edit_rc" -eq 0 ]] &&
	[[ "$(grep -c '^api -X PATCH.*/repos/owner/repo/issues/47' "$GH_CALLS" 2>/dev/null || true)" -eq 1 ]] &&
	! grep -qE '^api /repos/owner/repo/issues/47$' "$GH_CALLS" 2>/dev/null; then
	pass "_rest_issue_edit keeps scalar-only edits to one PATCH"
else
	fail "_rest_issue_edit keeps scalar-only edits to one PATCH" \
		"rc=${rest_edit_rc}; GH_CALLS=$(cat "$GH_CALLS")"
fi

# =============================================================================
# Test 8f: scalar failure prevents all planned deltas and reports the phase.
# =============================================================================
: >"$GH_CALLS"
export STUB_ISSUE_VIEW_FIXTURE='{"labels":[],"assignees":[]}'
export STUB_REST_FAIL_MATCH='PATCH /repos/owner/repo/issues/48'
_rest_issue_edit 48 --repo "owner/repo" --title "Fails" --add-label "planned" >/dev/null 2>&1
rest_edit_rc=$?
if [[ "$rest_edit_rc" -ne 0 && "$_REST_ISSUE_EDIT_FAILURE_STAGE" == "scalar" ]] &&
	! grep -qE '^api -X POST.*/repos/owner/repo/issues/48/labels' "$GH_CALLS" 2>/dev/null; then
	pass "_rest_issue_edit scalar failure emits no deltas"
else
	fail "_rest_issue_edit scalar failure emits no deltas" \
		"rc=${rest_edit_rc}; stage=${_REST_ISSUE_EDIT_FAILURE_STAGE}; GH_CALLS=$(cat "$GH_CALLS")"
fi
unset STUB_REST_FAIL_MATCH

# =============================================================================
# Test 8g: a targeted failure after scalar success is attributable and bounded.
# =============================================================================
: >"$GH_CALLS"
export STUB_REST_FAIL_MATCH='POST /repos/owner/repo/issues/49/labels'
_rest_issue_edit 49 --repo "owner/repo" --title "Persists" \
	--add-label "fails" --add-assignee "must-not-run" >/dev/null 2>&1
rest_edit_rc=$?
if [[ "$rest_edit_rc" -ne 0 && "$_REST_ISSUE_EDIT_FAILURE_STAGE" == "delta" ]] &&
	grep -qE '^api -X PATCH.*/repos/owner/repo/issues/49.*title=Persists' "$GH_CALLS" 2>/dev/null &&
	grep -qE '^api -X POST.*/repos/owner/repo/issues/49/labels' "$GH_CALLS" 2>/dev/null &&
	! grep -qE '^api -X POST.*/repos/owner/repo/issues/49/assignees' "$GH_CALLS" 2>/dev/null; then
	pass "_rest_issue_edit reports bounded partial delta failure"
else
	fail "_rest_issue_edit reports bounded partial delta failure" \
		"rc=${rest_edit_rc}; stage=${_REST_ISSUE_EDIT_FAILURE_STAGE}; GH_CALLS=$(cat "$GH_CALLS")"
fi
unset STUB_REST_FAIL_MATCH

# =============================================================================
# Test 8h: retrying an already-applied add converges without another mutation.
# =============================================================================
: >"$GH_CALLS"
export STUB_ISSUE_VIEW_FIXTURE='{"labels":[],"assignees":[]}'
_rest_issue_edit 50 --repo "owner/repo" --add-label "converged,converged" >/dev/null 2>&1
export STUB_ISSUE_VIEW_FIXTURE='{"labels":[{"name":"converged"}],"assignees":[]}'
_rest_issue_edit 50 --repo "owner/repo" --add-label "converged" >/dev/null 2>&1
mutation_count=$(grep -c '^api -X POST.*/repos/owner/repo/issues/50/labels.*labels\[\]=converged' "$GH_CALLS" 2>/dev/null || true)
if [[ "$mutation_count" -eq 1 ]]; then
	pass "_rest_issue_edit retries converge without duplicate mutations"
else
	fail "_rest_issue_edit retries converge without duplicate mutations" \
		"mutations=${mutation_count}; GH_CALLS=$(cat "$GH_CALLS")"
fi
unset STUB_ISSUE_VIEW_FIXTURE

# =============================================================================
# Test 8i: healthy-budget native label failure reconciles an absent removal as
# a validated REST no-op instead of surfacing a false validation failure.
# =============================================================================
: >"$GH_CALLS"
: >"$GH_INFO_OUTPUT"
export STUB_PRIMARY_FAIL=1
export STUB_RATE_LIMIT_REMAINING=5000
export STUB_ISSUE_VIEW_FIXTURE='{"labels":[{"name":"no-auto-dispatch"}],"assignees":[]}'
label_reconcile_rc=0
gh_issue_edit_safe 51 --repo "owner/repo" \
	--add-label "no-auto-dispatch" --remove-label "auto-dispatch" >/dev/null 2>&1 || label_reconcile_rc=$?
if [[ "$label_reconcile_rc" -eq 0 ]] &&
	grep -qE '^issue edit 51' "$GH_CALLS" 2>/dev/null &&
	grep -q 'reconciling failed issue-label edit through validated REST deltas' "$GH_INFO_OUTPUT" 2>/dev/null &&
	! grep -qE '^api -X (PATCH|POST|DELETE).*/repos/owner/repo/issues/51' "$GH_CALLS" 2>/dev/null; then
	pass "gh_issue_edit_safe reconciles an already-converged label edit at healthy budget"
else
	fail "gh_issue_edit_safe reconciles an already-converged label edit at healthy budget" \
		"rc=${label_reconcile_rc}; GH_CALLS=$(cat "$GH_CALLS"); INFO=$(cat "$GH_INFO_OUTPUT")"
fi

# Scalar failures must retain the native error and must not broaden into REST
# writes merely because label reconciliation exists for delta-bearing edits.
: >"$GH_CALLS"
: >"$GH_INFO_OUTPUT"
scalar_reconcile_rc=0
gh_issue_edit_safe 52 --repo "owner/repo" --title "Native failure" >/dev/null 2>&1 || scalar_reconcile_rc=$?
if [[ "$scalar_reconcile_rc" -ne 0 ]] &&
	! grep -q 'reconciling failed issue-label edit' "$GH_INFO_OUTPUT" 2>/dev/null &&
	! grep -qE '^api -X PATCH.*/repos/owner/repo/issues/52' "$GH_CALLS" 2>/dev/null; then
	pass "gh_issue_edit_safe does not broaden healthy-budget scalar failures into REST writes"
else
	fail "gh_issue_edit_safe does not broaden healthy-budget scalar failures into REST writes" \
		"rc=${scalar_reconcile_rc}; GH_CALLS=$(cat "$GH_CALLS"); INFO=$(cat "$GH_INFO_OUTPUT")"
fi
unset STUB_PRIMARY_FAIL STUB_ISSUE_VIEW_FIXTURE

# =============================================================================
# Test 9: gh_issue_comment → falls back to REST when primary fails AND exhausted
# =============================================================================
: >"$GH_CALLS"
: >"$GH_INFO_OUTPUT"
export STUB_PRIMARY_FAIL=1
export STUB_RATE_LIMIT_REMAINING=0

gh_issue_comment 5555 --repo "owner/repo" --body "fallback test" >/dev/null 2>&1 || true

# Verify: primary was called AND rate_limit was checked AND REST was called
if grep -qE '^issue comment 5555' "$GH_CALLS" 2>/dev/null &&
	grep -qE '^api rate_limit' "$GH_CALLS" 2>/dev/null &&
	grep -qE '^api.*-X POST.*/repos/owner/repo/issues/5555/comments' "$GH_CALLS" 2>/dev/null; then
	pass "gh_issue_comment falls back to REST when primary fails AND exhausted"
else
	fail "gh_issue_comment falls back to REST when primary fails AND exhausted" \
		"GH_CALLS=$(cat "$GH_CALLS")"
fi

if grep -qE 'GraphQL exhausted.*falling back to REST' "$GH_INFO_OUTPUT" 2>/dev/null; then
	pass "gh_issue_comment emits fallback log line"
else
	fail "gh_issue_comment emits fallback log line" \
		"INFO log: $(cat "$GH_INFO_OUTPUT")"
fi

unset STUB_PRIMARY_FAIL
export STUB_RATE_LIMIT_REMAINING=5000

# =============================================================================
# Test 10: gh_issue_comment → does NOT fall back when primary succeeds
# =============================================================================
: >"$GH_CALLS"
: >"$GH_INFO_OUTPUT"
gh_issue_comment 6666 --repo "owner/repo" --body "success path" >/dev/null 2>&1 || true

if grep -qE '^issue comment 6666' "$GH_CALLS" 2>/dev/null &&
	! grep -qE '^api.*-X POST.*/repos/owner/repo/issues/6666' "$GH_CALLS" 2>/dev/null; then
	pass "gh_issue_comment does NOT fall back when primary succeeds"
else
	fail "gh_issue_comment does NOT fall back when primary succeeds" \
		"GH_CALLS=$(cat "$GH_CALLS") | INFO=$(cat "$GH_INFO_OUTPUT")"
fi

# =============================================================================
# Test 11: gh_issue_comment → does NOT fall back when primary fails but healthy
# =============================================================================
: >"$GH_CALLS"
: >"$GH_INFO_OUTPUT"
export STUB_PRIMARY_FAIL=1
export STUB_RATE_LIMIT_REMAINING=5000

gh_issue_comment 7777 --repo "owner/repo" --body "healthy fail" >/dev/null 2>&1 || true

# Primary should fail; rate_limit checked (returns healthy); NO REST call.
if grep -qE '^issue comment 7777' "$GH_CALLS" 2>/dev/null &&
	grep -qE '^api rate_limit' "$GH_CALLS" 2>/dev/null &&
	! grep -qE '^api.*-X POST.*/repos/owner/repo/issues/7777' "$GH_CALLS" 2>/dev/null; then
	pass "gh_issue_comment does NOT fall back when primary fails but healthy"
else
	fail "gh_issue_comment does NOT fall back when primary fails but healthy" \
		"GH_CALLS=$(cat "$GH_CALLS")"
fi

unset STUB_PRIMARY_FAIL
export STUB_RATE_LIMIT_REMAINING=5000

# =============================================================================
# Test 12: _rest_pr_create → POST /repos/.../pulls with correct args
# =============================================================================
: >"$GH_CALLS"
_rest_pr_create \
	--repo "owner/repo" \
	--title "t9993: test PR create" \
	--head "feature/t9993-test" \
	--base "main" \
	--body "PR body" >/dev/null 2>&1 || true

if grep -qE '^api.*-X POST.*/repos/owner/repo/pulls' "$GH_CALLS" 2>/dev/null &&
	grep -qE 'title=t9993: test PR create' "$GH_CALLS" 2>/dev/null &&
	grep -qE 'head=feature/t9993-test' "$GH_CALLS" 2>/dev/null &&
	grep -qE 'base=main' "$GH_CALLS" 2>/dev/null; then
	pass "_rest_pr_create translates to POST /repos/.../pulls with head/base/title"
else
	fail "_rest_pr_create translates to POST /repos/.../pulls with head/base/title" \
		"GH_CALLS=$(cat "$GH_CALLS")"
fi

# =============================================================================
# Test 13: _rest_pr_create uses -F body=@file for body
# =============================================================================
: >"$GH_CALLS"
_rest_pr_create \
	--repo "owner/repo" \
	--title "t9994: body file test" \
	--head "feature/t9994-body" \
	--base "main" \
	--body "line1
line2
line3" >/dev/null 2>&1 || true

if grep -qE 'body=@/.*aidevops-gh-rest-body' "$GH_CALLS" 2>/dev/null; then
	pass "_rest_pr_create uses -F body=@tmpfile for body"
else
	fail "_rest_pr_create uses -F body=@tmpfile for body" \
		"GH_CALLS=$(cat "$GH_CALLS")"
fi

# =============================================================================
# Test 14: _rest_pr_create applies labels via POST /repos/.../issues/{N}/labels
# The stub returns https://github.com/owner/repo/issues/9999 for REST calls,
# so label call should target issues/9999/labels.
# =============================================================================
: >"$GH_CALLS"
_rest_pr_create \
	--repo "owner/repo" \
	--title "t9995: label test" \
	--head "feature/t9995-labels" \
	--base "main" \
	--label "origin:worker,auto-dispatch" >/dev/null 2>&1 || true

if grep -qE '^api.*-X POST.*/repos/owner/repo/issues/[0-9]+/labels' "$GH_CALLS" 2>/dev/null &&
	grep -qE 'labels\[\]=origin:worker' "$GH_CALLS" 2>/dev/null &&
	grep -qE 'labels\[\]=auto-dispatch' "$GH_CALLS" 2>/dev/null; then
	pass "_rest_pr_create applies labels via POST /issues/{N}/labels"
else
	fail "_rest_pr_create applies labels via POST /issues/{N}/labels" \
		"GH_CALLS=$(cat "$GH_CALLS")"
fi

# =============================================================================
# Test 14b: requested PR labels are verified after application
# =============================================================================
: >"$GH_CALLS"
export STUB_ISSUE_VIEW_FIXTURE='{"labels":[{"name":"origin:worker"},{"name":"auto-dispatch"}],"assignees":[]}'
export AIDEVOPS_GH_REST_LABEL_RETRY_DELAY=0
label_verify_stderr="${TMP}/pr-label-verify-success.stderr"
_rest_pr_create \
	--repo "owner/repo" \
	--title "t9995: verified label test" \
	--head "feature/t9995-verified-labels" \
	--base "main" \
	--label "origin:worker,auto-dispatch" >/dev/null 2>"$label_verify_stderr" || true

if grep -qE '^api /repos/owner/repo/issues/[0-9]+ --jq \.labels\[\]\.name' "$GH_CALLS" 2>/dev/null &&
	[[ ! -s "$label_verify_stderr" ]]; then
	pass "_rest_pr_create verifies requested labels after REST application"
else
	fail "_rest_pr_create verifies requested labels after REST application" \
		"GH_CALLS=$(cat "$GH_CALLS"); stderr=$(cat "$label_verify_stderr")"
fi

# =============================================================================
# Test 14c: persistent label failure does not turn an existing PR into a retry
# =============================================================================
: >"$GH_CALLS"
export STUB_REST_FAIL_MATCH='POST /repos/owner/repo/issues/9999/labels'
label_failure_stderr="${TMP}/pr-label-verify-failure.stderr"
label_failure_output=""
label_failure_rc=0
label_failure_output=$(_rest_pr_create \
	--repo "owner/repo" \
	--title "t9995: persistent label failure" \
	--head "feature/t9995-persistent-label-failure" \
	--base "main" \
	--label "origin:worker" 2>"$label_failure_stderr") || label_failure_rc=$?
pull_create_count=$(grep -cE '^api -X POST /repos/owner/repo/pulls' "$GH_CALLS" 2>/dev/null || true)
label_apply_count=$(grep -cE '^api -X POST /repos/owner/repo/issues/9999/labels' "$GH_CALLS" 2>/dev/null || true)

if [[ $label_failure_rc -eq 78 && "$label_failure_output" == "https://github.com/owner/repo/issues/9999" &&
	"$pull_create_count" -eq 1 && "$label_apply_count" -eq 3 ]] &&
	grep -q 'created PR #9999 but could not verify requested labels after bounded retries; not retrying creation' "$label_failure_stderr" 2>/dev/null; then
	pass "_rest_pr_create surfaces label failure without risking duplicate PR creation"
else
	fail "_rest_pr_create surfaces label failure without risking duplicate PR creation" \
		"rc=${label_failure_rc}; output=${label_failure_output}; pulls=${pull_create_count}; labels=${label_apply_count}; stderr=$(cat "$label_failure_stderr")"
fi
unset STUB_REST_FAIL_MATCH STUB_ISSUE_VIEW_FIXTURE AIDEVOPS_GH_REST_LABEL_RETRY_DELAY

# =============================================================================
# Test 15: gh_pr_comment → falls back to REST when primary fails AND exhausted
# =============================================================================
: >"$GH_CALLS"
: >"$GH_INFO_OUTPUT"
export STUB_PRIMARY_FAIL=1
export STUB_RATE_LIMIT_REMAINING=0
export STUB_ISSUE_VIEW_FIXTURE='{"labels":[{"name":"origin:interactive"}],"assignees":[]}'

gh_pr_comment 8888 --repo "owner/repo" --body "fallback pr comment" >/dev/null 2>&1 || true

if grep -qE '^pr comment 8888' "$GH_CALLS" 2>/dev/null &&
	grep -qE '^api rate_limit' "$GH_CALLS" 2>/dev/null &&
	grep -qE '^api.*-X POST.*/repos/owner/repo/issues/8888/comments' "$GH_CALLS" 2>/dev/null; then
	pass "gh_pr_comment falls back to REST when primary fails AND exhausted"
else
	fail "gh_pr_comment falls back to REST when primary fails AND exhausted" \
		"GH_CALLS=$(cat "$GH_CALLS")"
fi

if grep -qE 'GraphQL exhausted.*falling back to REST' "$GH_INFO_OUTPUT" 2>/dev/null; then
	pass "gh_pr_comment emits fallback log line"
else
	fail "gh_pr_comment emits fallback log line" \
		"INFO log: $(cat "$GH_INFO_OUTPUT")"
fi

unset STUB_PRIMARY_FAIL STUB_ISSUE_VIEW_FIXTURE
export STUB_RATE_LIMIT_REMAINING=5000

# =============================================================================
# Test 16: gh_pr_comment → does NOT fall back when primary succeeds
# =============================================================================
: >"$GH_CALLS"
: >"$GH_INFO_OUTPUT"
gh_pr_comment 8889 --repo "owner/repo" --body "success pr comment" >/dev/null 2>&1 || true

if grep -qE '^pr comment 8889' "$GH_CALLS" 2>/dev/null &&
	! grep -qE '^api.*-X POST.*/repos/owner/repo/issues/8889/comments' "$GH_CALLS" 2>/dev/null; then
	pass "gh_pr_comment does NOT fall back when primary succeeds"
else
	fail "gh_pr_comment does NOT fall back when primary succeeds" \
		"GH_CALLS=$(cat "$GH_CALLS") | INFO=$(cat "$GH_INFO_OUTPUT")"
fi

# =============================================================================
# Test 17: gh_pr_comment → does NOT fall back when primary fails but healthy
# =============================================================================
: >"$GH_CALLS"
: >"$GH_INFO_OUTPUT"
export STUB_PRIMARY_FAIL=1
export STUB_RATE_LIMIT_REMAINING=5000

gh_pr_comment 8890 --repo "owner/repo" --body "healthy pr fail" >/dev/null 2>&1 || true

if grep -qE '^pr comment 8890' "$GH_CALLS" 2>/dev/null &&
	grep -qE '^api rate_limit' "$GH_CALLS" 2>/dev/null &&
	! grep -qE '^api.*-X POST.*/repos/owner/repo/issues/8890/comments' "$GH_CALLS" 2>/dev/null; then
	pass "gh_pr_comment does NOT fall back when primary fails but healthy"
else
	fail "gh_pr_comment does NOT fall back when primary fails but healthy" \
		"GH_CALLS=$(cat "$GH_CALLS")"
fi

unset STUB_PRIMARY_FAIL
export STUB_RATE_LIMIT_REMAINING=5000

# =============================================================================
# Test 18: gh_create_pr → falls back to REST when primary fails AND exhausted
# =============================================================================
: >"$GH_CALLS"
: >"$GH_INFO_OUTPUT"
export STUB_PRIMARY_FAIL=1
export STUB_RATE_LIMIT_REMAINING=0
export STUB_PR_LIST_FIXTURE='[]'

gh_create_pr \
	--repo "owner/repo" \
	--title "t9996: fallback test" \
	--head "feature/t9996-fallback" \
	--base "main" \
	--body "fallback body" >/dev/null 2>&1 || true

# Verify: primary was called AND rate_limit was checked AND REST was called
if grep -qE '^pr create' "$GH_CALLS" 2>/dev/null &&
	grep -qE '^api rate_limit' "$GH_CALLS" 2>/dev/null &&
	grep -qE '^api.*-X POST.*/repos/owner/repo/pulls' "$GH_CALLS" 2>/dev/null; then
	pass "gh_create_pr falls back to REST when primary fails AND exhausted"
else
	fail "gh_create_pr falls back to REST when primary fails AND exhausted" \
		"GH_CALLS=$(cat "$GH_CALLS")"
fi

if grep -qE 'GraphQL exhausted.*falling back to REST' "$GH_INFO_OUTPUT" 2>/dev/null; then
	pass "gh_create_pr emits fallback log line"
else
	fail "gh_create_pr emits fallback log line" \
		"INFO log: $(cat "$GH_INFO_OUTPUT")"
fi

unset STUB_PRIMARY_FAIL STUB_PR_LIST_FIXTURE
export STUB_RATE_LIMIT_REMAINING=5000

# =============================================================================
# Test 19: gh_create_pr → does NOT fall back when primary succeeds
# =============================================================================
: >"$GH_CALLS"
: >"$GH_INFO_OUTPUT"

gh_create_pr \
	--repo "owner/repo" \
	--title "t9997: success test" \
	--head "feature/t9997-success" \
	--base "main" \
	--body "success body" >/dev/null 2>&1 || true

if grep -qE '^pr create' "$GH_CALLS" 2>/dev/null &&
	! grep -qE '^api.*-X POST.*/repos/owner/repo/pulls' "$GH_CALLS" 2>/dev/null; then
	pass "gh_create_pr does NOT fall back when primary succeeds"
else
	fail "gh_create_pr does NOT fall back when primary succeeds" \
		"GH_CALLS=$(cat "$GH_CALLS") | INFO=$(cat "$GH_INFO_OUTPUT")"
fi

# =============================================================================
# Test 19b: missing origin is reconciled on the durable PR, not recreated
# =============================================================================
: >"$GH_CALLS"
export STUB_CREATE_ORIGIN_FIXTURE='{"labels":[]}'
origin_reconcile_output=""
origin_reconcile_rc=0
origin_reconcile_output=$(gh_create_pr \
	--repo "owner/repo" \
	--title "t9997: origin reconcile" \
	--head "feature/t9997-origin-reconcile" \
	--base "main" \
	--body "origin reconcile body" 2>/dev/null) || origin_reconcile_rc=$?
origin_reconcile_create_count=$(grep -cE '^pr create' "$GH_CALLS" 2>/dev/null || true)
if [[ "$origin_reconcile_rc" -eq 0 \
	&& "$origin_reconcile_output" == "https://github.com/owner/repo/pull/9100" \
	&& "$origin_reconcile_create_count" -eq 1 ]] \
	&& grep -qF 'set-origin 9100 owner/repo interactive' "$GH_CALLS" 2>/dev/null; then
	pass "gh_create_pr reconciles missing origin on the durable PR"
else
	fail "gh_create_pr reconciles missing origin on the durable PR" \
		"rc=${origin_reconcile_rc}; output=${origin_reconcile_output}; calls=$(cat "$GH_CALLS")"
fi

# =============================================================================
# Test 19c: failed reconciliation returns typed partial success with URL
# =============================================================================
: >"$GH_CALLS"
export STUB_CREATE_ORIGIN_FIXTURE='{"labels":[]}'
export STUB_SET_ORIGIN_FAIL=1
origin_partial_output=""
origin_partial_rc=0
origin_partial_stderr="${TMP}/pr-origin-partial.stderr"
origin_partial_output=$(gh_create_pr \
	--repo "owner/repo" \
	--title "t9997: origin partial" \
	--head "feature/t9997-origin-partial" \
	--base "main" \
	--body "origin partial body" 2>"$origin_partial_stderr") || origin_partial_rc=$?
origin_partial_create_count=$(grep -cE '^pr create' "$GH_CALLS" 2>/dev/null || true)
if [[ "$origin_partial_rc" -eq 78 &&
	"$origin_partial_output" == "https://github.com/owner/repo/pull/9100" &&
	"$origin_partial_create_count" -eq 1 ]] &&
	grep -q 'origin label reconciliation failed: GitHub API rate limited the label write' \
		"$origin_partial_stderr" 2>/dev/null &&
	! grep -q 'test identity' "$origin_partial_stderr" 2>/dev/null &&
	grep -q 'durable PR #9100 exists but exact origin:interactive provenance is unverified; not retrying creation' \
		"$origin_partial_stderr" 2>/dev/null; then
	pass "gh_create_pr preserves URL and returns typed partial success"
else
	fail "gh_create_pr preserves URL and returns typed partial success" \
		"rc=${origin_partial_rc}; output=${origin_partial_output}; calls=$(cat "$GH_CALLS"); stderr=$(cat "$origin_partial_stderr")"
fi
unset STUB_CREATE_ORIGIN_FIXTURE STUB_SET_ORIGIN_FAIL

# =============================================================================
# Test 19d: native partial success with URL never invokes REST create
# =============================================================================
: >"$GH_CALLS"
export STUB_PRIMARY_PARTIAL_URL=1
native_partial_output=""
native_partial_rc=0
native_partial_output=$(gh_create_pr \
	--repo "owner/repo" \
	--title "t9997: native partial" \
	--head "feature/t9997-native-partial" \
	--base "main" \
	--body "native partial body" 2>/dev/null) || native_partial_rc=$?
native_partial_create_count=$(grep -cE '^pr create' "$GH_CALLS" 2>/dev/null || true)
native_partial_rest_count=$(grep -cE '^api.*-X POST.*/repos/owner/repo/pulls' "$GH_CALLS" 2>/dev/null || true)
if [[ "$native_partial_rc" -eq 0 \
	&& "$native_partial_output" == "https://github.com/owner/repo/pull/9100" \
	&& "$native_partial_create_count" -eq 1 \
	&& "$native_partial_rest_count" -eq 0 ]]; then
	pass "gh_create_pr never recreates a native partial success with durable URL"
else
	fail "gh_create_pr never recreates a native partial success with durable URL" \
		"rc=${native_partial_rc}; output=${native_partial_output}; creates=${native_partial_create_count}; rest=${native_partial_rest_count}; calls=$(cat "$GH_CALLS")"
fi
unset STUB_PRIMARY_PARTIAL_URL

# =============================================================================
# Test 20: gh_create_pr → does NOT fall back when primary fails but healthy
# =============================================================================
: >"$GH_CALLS"
: >"$GH_INFO_OUTPUT"
export STUB_PRIMARY_FAIL=1
export STUB_RATE_LIMIT_REMAINING=5000

gh_create_pr \
	--repo "owner/repo" \
	--title "t9998: healthy fail test" \
	--head "feature/t9998-healthy" \
	--base "main" \
	--body "healthy fail" >/dev/null 2>&1 || true

if grep -qE '^pr create' "$GH_CALLS" 2>/dev/null &&
	grep -qE '^api rate_limit' "$GH_CALLS" 2>/dev/null &&
	! grep -qE '^api.*-X POST.*/repos/owner/repo/pulls' "$GH_CALLS" 2>/dev/null; then
	pass "gh_create_pr does NOT fall back when primary fails but healthy"
else
	fail "gh_create_pr does NOT fall back when primary fails but healthy" \
		"GH_CALLS=$(cat "$GH_CALLS")"
fi

unset STUB_PRIMARY_FAIL
export STUB_RATE_LIMIT_REMAINING=5000

# GH#43928: exercise the production signer, creator policy and both creation
# transports. GitHub and the task-to-issue persistence are isolated.
if (
	export AIDEVOPS_SIG_CLI=OpenCode AIDEVOPS_SIG_CLI_VERSION=2.6.7 AIDEVOPS_SIG_MODEL=openai/gpt-6.3-astra
	_gh_current_user_allows_repo_write() { return 0; }
	_gh_managed_label_names_snapshot() { printf 'creator-harness:opencode-v2\ncreator-model:gpt-6.3-astra\n'; return 0; }
	# shellcheck source=../issue-sync-helper-push.sh
	source "${SCRIPTS_DIR}/issue-sync-helper-push.sh"
	# shellcheck source=../issue-sync-lib-compose.sh
	source "${SCRIPTS_DIR}/issue-sync-lib-compose.sh"
	gh_find_issue_by_title() { return 0; }
	ensure_labels_exist() { return 0; }
	gh_create_label() { return 0; }
	add_gh_ref_to_todo() { return 0; }
	require_task_issue_mapping() { return 0; }
	report=$'Reproduction:\n```\n<!-- aidevops:sig -->\n```'
	body=$(_compose_issue_html_notes_and_footer "$report" "" create) || exit 1
	[[ "$body" == *'Synced from TODO.md'* && "$body" != *'[aidevops.sh]'* ]] || exit 1
	: >"$GH_CALLS"
	STUB_PRIMARY_FAIL=1 STUB_RATE_LIMIT_REMAINING=0 \
		_push_create_issue t9000 owner/repo "$TMP/TODO.md" 't9000: sync' "$body" auto-dispatch "" || exit 1
	[[ "$_PUSH_CREATED_NUM" == 9999 ]] || exit 1
	grep -qE -- '--label creator-harness:opencode-v2 .*--label creator-model:gpt-6.3-astra' "$GH_CALLS" || exit 1
	grep -qE '^api -X POST .*labels\[\]=creator-harness:opencode-v2.*labels\[\]=creator-model:gpt-6.3-astra' "$GH_CALLS" || exit 1
	: >"$GH_CALLS"
	_GH_ISSUE_ROUTINE_SECONDS=45 gh_create_issue --repo owner/repo --title 'Routine' --body "$report" --label origin:worker,status:available >/dev/null || exit 1
	grep -qF 'headless bash routine' "$GH_CALLS" || exit 1
	grep -qE -- '--label creator-harness:opencode-v2 .*--label creator-model:gpt-6.3-astra' "$GH_CALLS" || exit 1
	forwarded=$(_compose_issue_html_notes_and_footer "$report" "") || exit 1
	[[ "$forwarded" == *'[aidevops.sh]'* ]] || exit 1
	: >"$GH_CALLS"
	gh_create_issue --repo owner/repo --title 'Forwarded report' --body "$forwarded" --label origin:interactive,status:available >/dev/null || exit 1
	grep -q '^issue create ' "$GH_CALLS" || exit 1
	[[ "$(grep -cF '[aidevops.sh]' "$GH_CALLS")" == 1 ]] || exit 1
	! grep -Eq 'creator-(model|harness):' "$GH_CALLS"
); then
	pass "sync labels native and REST creation after a fenced marker; forwarded reports stay signed once and unattributed"
else
	fail "creator attribution at publication" "check the sync create, retry and forwarded signature boundaries"
fi

# GH#40380: exercise both public create wrappers at healthy GraphQL quota.
# Stub only issue lifecycle preparation; retain native capture, classification,
# duplicate lookup and the actual REST translators. No network is used.
run_transient_create() (
	local kind="$1"
	shift
	if [[ "$kind" == "issue" ]]; then
		_gh_ci_prepare_todo_labels() { _GH_CI_FILTERED_ARGS=("$@"); _GH_CI_TODO_LABEL_ARGS=(); return 0; }
		_gh_ci_prepare_parent_contract_and_signature() { _GH_CI_READY_ARGS=("$@"); return 0; }
		_GH_WRAPPER_GENERATED_FOOTER=$'<!-- aidevops:sig -->\n---\n[aidevops.sh](https://aidevops.sh) v3.0.0 plugin for Claude Code with opus-test'
		_gh_current_user_allows_repo_write() { return 0; }
		_gh_managed_label_names_snapshot() { printf 'creator-harness:claude-code\ncreator-model:opus-test\n'; return 0; }
		_gh_ci_prepare_trusted_nmr_labels() { _GH_CI_TRUST_NORMALIZED_ARGS=("$@"); return 0; }
		_gh_ci_prepare_status_label() { _GH_CI_STATUS_LABEL_ARGS=(); return 0; }
		_gh_ci_validate_dispatch_scope() { return 0; }
		_gh_ci_ensure_requested_reminder_label() { return 0; }
		_gh_ci_settle_derived_labels() { return 0; }
		_gh_ci_select_auto_assignee() { _GH_CI_AUTO_ASSIGNEE=""; return 0; }
		_gh_finish_created_issue() { return 0; }
		gh_create_issue --repo owner/repo --title 'Transient create' --body 'body' --label origin:interactive "$@"
	else
		gh_create_pr --repo owner/repo --title 'Transient create' --head 'feature/transient' --base main --body 'body' "$@"
	fi
	return $?
)

export STUB_PR_LIST_FIXTURE='[]'
for create_kind in issue pr; do
	export STUB_PRIMARY_FAIL=1
	for create_error in \
		'GraphQL: Something went wrong while executing your query' \
		'HTTP 502: Bad Gateway' 'HTTP/2.0 503 Service Unavailable' \
		'HTTP 504: Gateway Timeout' 'GraphQL: query timeout'; do
		export STUB_PRIMARY_ERROR="$create_error"
		: >"$GH_CALLS"
		create_rc=0
		create_output=$(run_transient_create "$create_kind" 2>"$TMP/transient.err") || create_rc=$?
		create_count=$(grep -cE '^api -X POST /repos/owner/repo/(issues|pulls) ' "$GH_CALLS" || true)
		if [[ "$create_kind" == issue ]] && ! grep -qE '^api -X POST .*labels\[\]=creator-harness:claude-code.*labels\[\]=creator-model:opus-test' "$GH_CALLS"; then
			fail "REST fallback lost original issue creator labels"
		fi
		if [[ "$create_rc" -eq 0 && "$create_count" -eq 1 && "$create_output" == https://github.com/owner/repo/*/9999 ]]; then
			pass "$create_kind retries $create_error exactly once through REST"
		else
			fail "$create_kind retries $create_error exactly once through REST" "rc=$create_rc output=$create_output calls=$(cat "$GH_CALLS")"
		fi
	done
	export STUB_PRIMARY_ERROR='GraphQL: Something went wrong while executing your query'
	export STUB_RECOVERY_ISSUES
	STUB_RECOVERY_ISSUES=$(jq -cn '[[{title:"Transient create",state:"open",created_at:(now|strftime("%Y-%m-%dT%H:%M:%SZ")),html_url:"https://github.com/owner/repo/issues/123"}]]')
	export STUB_RECOVERY_PR='https://github.com/owner/repo/pull/123'
	: >"$GH_CALLS"
	create_rc=0
	create_output=$(run_transient_create "$create_kind" 2>"$TMP/transient.err") || create_rc=$?
	if [[ "$create_rc" -eq 0 && "$create_output" == https://github.com/owner/repo/*/123 ]] &&
		! grep -qE '^api -X POST /repos/owner/repo/(issues|pulls) ' "$GH_CALLS"; then
		pass "$create_kind adopts existing creation without a second mutation"
	else
		fail "$create_kind adopts existing creation without a second mutation" "rc=$create_rc output=$create_output calls=$(cat "$GH_CALLS")"
	fi
	unset STUB_RECOVERY_ISSUES STUB_RECOVERY_PR
	export STUB_RECOVERY_FAIL=1
	: >"$GH_CALLS"
	if run_transient_create "$create_kind" >"$TMP/transient.out" 2>"$TMP/transient.err" ||
		grep -qE '^api -X POST /repos/owner/repo/(issues|pulls) ' "$GH_CALLS"; then
		fail "$create_kind refuses a second mutation when reconciliation fails"
	else
		pass "$create_kind refuses a second mutation when reconciliation fails"
	fi
	unset STUB_RECOVERY_FAIL
	for create_error in 'HTTP 401: Bad credentials' 'HTTP 422: Validation Failed' 'HTTP 404: Not Found' 'HTTP 403: Forbidden'; do
		export STUB_PRIMARY_ERROR="$create_error"
		# Fatal responses must not become writes even at exhausted quota.
		export STUB_RATE_LIMIT_REMAINING=0
		: >"$GH_CALLS"
		if run_transient_create "$create_kind" >"$TMP/transient.out" 2>"$TMP/transient.err" ||
			grep -qE '^api -X POST /repos/owner/repo/(issues|pulls) ' "$GH_CALLS"; then
			fail "$create_kind does not retry $create_error"
		else
			pass "$create_kind does not retry $create_error"
		fi
	done
	export STUB_PRIMARY_ERROR='HTTP 403: Forbidden - API rate limit exceeded'
	: >"$GH_CALLS"
	create_rc=0
	create_output=$(run_transient_create "$create_kind" 2>"$TMP/transient.err") || create_rc=$?
	create_count=$(grep -cE '^api -X POST /repos/owner/repo/(issues|pulls) ' "$GH_CALLS" || true)
	if [[ "$create_rc" -eq 0 && "$create_count" -eq 1 ]]; then
		pass "$create_kind preserves quota fallback for rate-limited 403 Forbidden"
	else
		fail "$create_kind preserves quota fallback for rate-limited 403 Forbidden" "rc=$create_rc output=$create_output calls=$(cat "$GH_CALLS")"
	fi
	export STUB_RATE_LIMIT_REMAINING=5000
done
unset STUB_PRIMARY_FAIL STUB_PRIMARY_ERROR STUB_PR_LIST_FIXTURE

# Recovery must keep option-shaped title values literal.
if (
	_rest_recover_recent_issue() { local repo="$1" title="$2"; [[ "$repo" == owner/repo && "$title" == '--title=Actual' ]] || return 1; printf 'recovered\n'; return 0; }
	[[ "$(_gh_create_issue_retry_transient owner/repo --title '--title=Actual')" == recovered ]]
); then
	pass "issue recovery does not reparse a consumed title"
else
	fail "issue recovery does not reparse a consumed title"
fi

# Inspect the body while the translator's temporary file still exists.
if (
	gh() {
		local request_args="$*" arg="" body_path=""
		[[ "$request_args" == *'title=Example'* && "$request_args" == *'labels[]=bug'* && "$request_args" == *'assignees[]=worker'* && "$request_args" == *'milestone=1'* ]] || return 1
		for arg in "$@"; do
			case "$arg" in body=@*) body_path="${arg#body=@}" ;; esac
		done
		[[ -n "$body_path" && "$(cat "$body_path")" == 'Required issue content' ]] || return 1
		printf 'created\n'
		return 0
	}
	_rest_recover_recent_issue() { return 0; }
	[[ "$(_gh_create_issue_retry_transient owner/repo -R owner/repo -t Example -b 'Required issue content' -l bug -a worker -m 1)" == created ]] || exit 1
	printf 'Required issue content' >"$TMP/short-body"
	[[ "$(_rest_issue_create -R owner/repo -t Example -F "$TMP/short-body" -l bug -a worker -m 1)" == created ]]
); then
	pass "REST issue retry preserves short title, body, body-file and metadata options"
else
	fail "REST issue retry preserves short title, body, body-file and metadata options"
fi

for push_owner in owner fork-owner; do
	if (
		git() {
			case "$*" in
			'symbolic-ref --quiet HEAD') printf 'refs/heads/topic\n' ;;
			'for-each-ref --format=%(push:remotename) refs/heads/topic') printf 'fork\n' ;;
			'for-each-ref --format=%(push:remoteref) refs/heads/topic') printf 'refs/heads/topic\n' ;;
			'remote get-url --push fork') printf 'git@github.com:%s/repo.git\n' "$push_owner" ;;
			*) return 1 ;;
			esac
			return 0
		}
		gh() { [[ "$*" == *"head=$push_owner:topic"* ]] || return 1; return 0; }
		_rest_recover_created_pr owner/repo "$(_rest_pr_push_head)" || exit 1
		_gh_create_pr_recover_after_mutation_failure 'GraphQL: query timeout' --repo owner/repo
		[[ "${_GH_CREATE_PR_RECOVERY_FAILED:-0}" != 1 ]]
	); then
		pass "omitted PR head recovery queries push owner $push_owner"
	else
		fail "omitted PR head recovery queries push owner $push_owner"
	fi
done
# Exercise the public wrapper through an empty recovery lookup and REST POST.
# The remote branch deliberately differs from the local branch.
if (
	git() {
		case "$*" in
		'symbolic-ref --quiet HEAD') printf 'refs/heads/topic\n' ;;
		'for-each-ref --format=%(push:remotename) refs/heads/topic') printf 'fork\n' ;;
		'for-each-ref --format=%(push:remoteref) refs/heads/topic') printf 'refs/heads/remote-topic\n' ;;
		'remote get-url --push fork') printf 'git@github.com:fork-owner/repo.git\n' ;;
		*) command git "$@"; return $? ;;
		esac
		return 0
	}
	export STUB_PRIMARY_FAIL=1 STUB_PRIMARY_ERROR='GraphQL: query timeout'
	unset STUB_RECOVERY_PR STUB_RECOVERY_FAIL
	: >"$GH_CALLS"
	create_output=$(gh_create_pr --repo owner/repo --title 'Transient create' --base main --body body) || exit 1
	[[ "$create_output" == 'https://github.com/owner/repo/pull/9999' ]] || exit 1
	[[ "$(grep -cE '^api -X POST /repos/owner/repo/pulls ' "$GH_CALLS")" -eq 1 ]] || exit 1
	grep -qE '^api --method GET repos/owner/repo/pulls .*head=fork-owner:remote-topic ' "$GH_CALLS" || exit 1
	grep -qE '^api -X POST /repos/owner/repo/pulls .*head=fork-owner:remote-topic ' "$GH_CALLS"
); then
	pass "omitted PR head REST retry retains the fork owner and remote branch"
else
	fail "omitted PR head REST retry retains the fork owner and remote branch"
fi
if (
	git() { return 1; }
	_gh_create_pr_recover_after_mutation_failure 'GraphQL: query timeout' --repo owner/repo
	[[ "${_GH_CREATE_PR_RECOVERY_FAILED:-0}" == 1 ]]
); then
	pass "unknown PR push destination fails recovery closed"
else
	fail "unknown PR push destination fails recovery closed"
fi

if (
	_GH_CREATE_OUTPUT='stale resource URL'
	_GH_CREATE_ERROR='GraphQL: query timeout'
	mktemp() { return 1; }
	_gh_create_capture_native true && exit 1
	[[ -z "$_GH_CREATE_OUTPUT" && -z "$_GH_CREATE_ERROR" ]]
); then
	pass "native capture initialization failure clears stale identity and diagnostics"
else
	fail "native capture initialization failure clears stale identity and diagnostics"
fi

# =============================================================================
# Test 21: _rest_pr_create auto-detects --head from git HEAD when omitted
# Verifies that omitting --head causes the current branch to be used as head.
# =============================================================================
CURRENT_BRANCH=$(git rev-parse --abbrev-ref HEAD 2>/dev/null || true)
: >"$GH_CALLS"
_rest_pr_create \
	--repo "owner/repo" \
	--title "t9999: auto-head test" \
	--base "main" \
	--body "auto-detect head body" >/dev/null 2>&1 || true

if [[ "$CURRENT_BRANCH" == "HEAD" ]]; then
	pass "_rest_pr_create auto-detects --head skipped in detached HEAD rebase context"
elif [[ -n "$CURRENT_BRANCH" ]] && grep -qE "head=${CURRENT_BRANCH}" "$GH_CALLS" 2>/dev/null; then
	pass "_rest_pr_create auto-detects --head from git HEAD when omitted"
else
	fail "_rest_pr_create auto-detects --head from git HEAD when omitted" \
		"expected head=${CURRENT_BRANCH} in calls; GH_CALLS=$(cat "$GH_CALLS")"
fi

# =============================================================================
# Test 22: _rest_pr_create auto-detects --base from repo default_branch
# Uses STUB_REPO_DEFAULT_BRANCH=develop to verify REST resolution path.
# =============================================================================
: >"$GH_CALLS"
export STUB_REPO_DEFAULT_BRANCH="develop"
_rest_pr_create \
	--repo "owner/repo" \
	--title "t9999: auto-base test" \
	--head "feature/t9999-auto-base" \
	--body "auto-detect base body" >/dev/null 2>&1 || true

if grep -qE "base=develop" "$GH_CALLS" 2>/dev/null; then
	pass "_rest_pr_create auto-detects --base from repo default_branch via REST"
else
	fail "_rest_pr_create auto-detects --base from repo default_branch via REST" \
		"expected base=develop in calls; GH_CALLS=$(cat "$GH_CALLS")"
fi
unset STUB_REPO_DEFAULT_BRANCH

