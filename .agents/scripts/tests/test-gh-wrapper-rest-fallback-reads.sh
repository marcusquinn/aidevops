#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# test-gh-wrapper-rest-fallback-reads.sh — REST read fallbacks (issue/PR view/list/search, cache, REST-first)
#
# Module sourced by test-gh-wrapper-rest-fallback.sh (shares its stubs, pass/fail
# counters and sandbox). Not runnable standalone.

# Include guard: only run when sourced by the orchestrator.
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
	printf '%s is a module of test-gh-wrapper-rest-fallback.sh; run that instead.\n' "${0##*/}" >&2
	exit 0
fi

# =============================================================================
# Test 20: gh_issue_view routes directly to REST when GraphQL remaining is low
# =============================================================================
: >"$GH_CALLS"
: >"$GH_INFO_OUTPUT"
export STUB_RATE_LIMIT_REMAINING=0

gh_issue_view 4242 --repo "owner/repo" --json number --jq '.number' >/dev/null 2>&1 || true

if grep -qE '^api rate_limit' "$GH_CALLS" 2>/dev/null &&
	grep -qE '^api /repos/owner/repo/issues/4242' "$GH_CALLS" 2>/dev/null &&
	! grep -qE '^issue view 4242' "$GH_CALLS" 2>/dev/null; then
	pass "gh_issue_view proactively routes to REST when GraphQL budget is low"
else
	fail "gh_issue_view proactively routes to REST when GraphQL budget is low" \
		"GH_CALLS=$(cat "$GH_CALLS") | INFO=$(cat "$GH_INFO_OUTPUT")"
fi

# Locked is a direct REST issue field used by Pulse dispatch admission. Keep
# the full state/label/assignee view on REST instead of falling back to GraphQL.
: >"$GH_CALLS"
: >"$GH_INFO_OUTPUT"
export STUB_RATE_LIMIT_REMAINING=5000
export AIDEVOPS_GH_REST_FIRST_READS=1
export STUB_ISSUE_VIEW_FIXTURE='{"state":"open","locked":true,"labels":[{"name":"status:available"}],"assignees":[]}'

issue_locked=$(gh_issue_view 4242 --repo "owner/repo" \
	--json state,labels,assignees,locked --jq '.locked' 2>/dev/null || true)

if [[ "$issue_locked" == "true" ]] &&
	grep -qE '^api /repos/owner/repo/issues/4242' "$GH_CALLS" 2>/dev/null &&
	! grep -qE '^issue view 4242' "$GH_CALLS" 2>/dev/null; then
	pass "gh_issue_view preserves locked admission state through REST"
else
	fail "gh_issue_view preserves locked admission state through REST" \
		"locked=${issue_locked} GH_CALLS=$(cat "$GH_CALLS")"
fi

# Missing or malformed admission state must never be projected as unlocked.
: >"$GH_CALLS"
export STUB_ISSUE_VIEW_FIXTURE='{"state":"open","locked":null,"labels":[{"name":"status:available"}],"assignees":[]}'
issue_locked=""
issue_locked_rc=0
issue_locked=$(gh_issue_view 4242 --repo "owner/repo" \
	--json state,labels,assignees,locked --jq '.locked' 2>/dev/null) || issue_locked_rc=$?

if [[ "$issue_locked_rc" -ne 0 && -z "$issue_locked" ]] &&
	grep -qE '^api /repos/owner/repo/issues/4242' "$GH_CALLS" 2>/dev/null &&
	! grep -qE '^issue view 4242' "$GH_CALLS" 2>/dev/null; then
	pass "gh_issue_view fails closed on malformed REST locked state"
else
	fail "gh_issue_view fails closed on malformed REST locked state" \
		"rc=${issue_locked_rc} locked=${issue_locked} GH_CALLS=$(cat "$GH_CALLS")"
fi
unset STUB_ISSUE_VIEW_FIXTURE AIDEVOPS_GH_REST_FIRST_READS

# =============================================================================
# Test 21: gh_issue_list keeps the primary path when GraphQL is healthy
# =============================================================================
: >"$GH_CALLS"
: >"$GH_INFO_OUTPUT"
export STUB_RATE_LIMIT_REMAINING=5000

gh_issue_list --repo "owner/repo" --state open --json number --jq length >/dev/null 2>&1 || true

if grep -qE '^issue list' "$GH_CALLS" 2>/dev/null &&
	! grep -qE '^api /repos/owner/repo/issues\?' "$GH_CALLS" 2>/dev/null; then
	pass "gh_issue_list uses primary path when GraphQL budget is healthy"
else
	fail "gh_issue_list uses primary path when GraphQL budget is healthy" \
		"GH_CALLS=$(cat "$GH_CALLS") | INFO=$(cat "$GH_INFO_OUTPUT")"
fi
# =============================================================================
# Test 22: gh_issue_list preserves --search by routing low-budget calls to search
# =============================================================================
: >"$GH_CALLS"
: >"$GH_INFO_OUTPUT"
export STUB_RATE_LIMIT_REMAINING=0
gh_issue_list --repo "owner/repo" --search "fallback" --state open --json number --jq '.[0].number' >/dev/null 2>&1 || true
if grep -qE '^api (-i )?/search/issues\?' "$GH_CALLS" 2>/dev/null &&
	! grep -qE '^issue list' "$GH_CALLS" 2>/dev/null; then
	pass "gh_issue_list proactively routes --search to /search/issues"
else
	fail "gh_issue_list proactively routes --search to /search/issues" \
		"GH_CALLS=$(cat "$GH_CALLS") | INFO=$(cat "$GH_INFO_OUTPUT")"
fi
# Test 22a: _rest_issue_search captures headers but preserves caller output
: >"$GH_CALLS"; : >"$GH_INFO_OUTPUT"; export STUB_RATE_LIMIT_REMAINING=0
search_output=$(_rest_issue_search --repo "owner/repo" --search "fallback" --state open --json number --jq '.[0].number' 2>/dev/null || true)
if [[ "$search_output" == "22430" ]] && grep -qE '^api -i /search/issues\?' "$GH_CALLS" 2>/dev/null && ! printf '%s\n' "$search_output" | grep -qE '^(HTTP/|X-RateLimit|X-GitHub-Request-Id)'; then
	pass "_rest_issue_search includes headers for diagnostics without leaking them to callers"
else
	fail "_rest_issue_search includes headers for diagnostics without leaking them to callers" \
		"output=${search_output} GH_CALLS=$(cat "$GH_CALLS") | INFO=$(cat "$GH_INFO_OUTPUT")"
fi

# Test 22b: _rest_issue_search returns valid JSON when the response has no body
: >"$GH_CALLS"; : >"$GH_INFO_OUTPUT"; export STUB_RATE_LIMIT_REMAINING=0
STUB_SEARCH_RAW_RESPONSE=$'HTTP/2 204\r\nX-RateLimit-Remaining: 29\r\n\r\n'
search_output=$(_rest_issue_search --repo "owner/repo" --search "fallback" --state open --json number --jq '.[0].number')
unset STUB_SEARCH_RAW_RESPONSE
if [[ "$search_output" == "null" ]] && grep -qE '^api -i /search/issues\?' "$GH_CALLS" 2>/dev/null; then
	pass "_rest_issue_search applies caller jq to an empty result array"
else
	fail "_rest_issue_search applies caller jq to an empty result array" \
		"output=${search_output} GH_CALLS=$(cat "$GH_CALLS") | INFO=$(cat "$GH_INFO_OUTPUT")"
fi

# =============================================================================
# Test 23: gh_pr_list routes directly to REST when GraphQL remaining is low
# =============================================================================
: >"$GH_CALLS"
: >"$GH_INFO_OUTPUT"
export STUB_RATE_LIMIT_REMAINING=0

gh_pr_list --repo "owner/repo" --state open --json number --jq length >/dev/null 2>&1 || true

if grep -qE '^api /repos/owner/repo/pulls\?' "$GH_CALLS" 2>/dev/null &&
	! grep -qE '^pr list' "$GH_CALLS" 2>/dev/null; then
	pass "gh_pr_list proactively routes to REST when GraphQL budget is low"
else
	fail "gh_pr_list proactively routes to REST when GraphQL budget is low" \
		"GH_CALLS=$(cat "$GH_CALLS") | INFO=$(cat "$GH_INFO_OUTPUT")"
fi

# =============================================================================
# Test 23a: gh_pr_list records exact argv shape telemetry
# =============================================================================
: >"$GH_CALLS"
: >"$GH_INFO_OUTPUT"
: >"$AIDEVOPS_GH_API_LOG"
export STUB_RATE_LIMIT_REMAINING=5000

gh_pr_list --repo "owner/repo" --state open --json number --limit 10 >/dev/null 2>&1 || true
gh_pr_list --repo "owner/repo" --state open --json number --limit 10 >/dev/null 2>&1 || true
gh_pr_list --repo "owner/repo" --state open --json number,title --limit 10 >/dev/null 2>&1 || true

shape_total=$(grep -c $'\tgh_pr_list_shape\t' "$AIDEVOPS_GH_API_LOG" 2>/dev/null || true)
shape_unique=$(grep $'\tgh_pr_list_shape\t' "$AIDEVOPS_GH_API_LOG" 2>/dev/null | cut -f6 | sort -u | wc -l | tr -d '[:space:]' || true)
if [[ "$shape_total" == "3" && "$shape_unique" == "2" ]]; then
	pass "gh_pr_list records exact argv shape telemetry for repeated-call analysis"
else
	fail "gh_pr_list records exact argv shape telemetry for repeated-call analysis" \
		"shape_total=${shape_total} shape_unique=${shape_unique} log=$(cat "$AIDEVOPS_GH_API_LOG")"
fi

# =============================================================================
# Test 23b: gh_pr_list REST fallback preserves --head and gh-shaped JSON output
# =============================================================================
: >"$GH_CALLS"
: >"$GH_INFO_OUTPUT"
export STUB_RATE_LIMIT_REMAINING=0

pr_list_numbers=$(gh_pr_list --repo "owner/repo" --head "feature/auto-20260502-135611-gh22289" \
	--state all --json number,state,mergedAt,url --jq '.[].number' 2>/dev/null || true)

if [[ "$pr_list_numbers" == "22337" ]] &&
	grep -qE '^api /repos/owner/repo/pulls\?state=all&per_page=30&head=owner%3Afeature%2Fauto-20260502-135611-gh22289' "$GH_CALLS" 2>/dev/null &&
	! grep -qE '^pr list' "$GH_CALLS" 2>/dev/null; then
	pass "gh_pr_list REST fallback preserves --head and compact --json/--jq shape"
else
	fail "gh_pr_list REST fallback preserves --head and compact --json/--jq shape" \
		"output=${pr_list_numbers} GH_CALLS=$(cat "$GH_CALLS") | INFO=$(cat "$GH_INFO_OUTPUT")"
fi

# =============================================================================
# Test 23c: gh_pr_list REST fallback translates --state merged to closed+merged_at
# =============================================================================
: >"$GH_CALLS"
: >"$GH_INFO_OUTPUT"
export STUB_RATE_LIMIT_REMAINING=0
export STUB_PR_LIST_FIXTURE='[{"number":22337,"state":"open","merged_at":null,"html_url":"https://github.com/owner/repo/pull/22337","head":{"ref":"open-branch"},"base":{"ref":"main"}},{"number":22338,"state":"closed","merged_at":null,"html_url":"https://github.com/owner/repo/pull/22338","head":{"ref":"closed-branch"},"base":{"ref":"main"}},{"number":22339,"state":"closed","merged_at":"2026-05-20T00:00:00Z","html_url":"https://github.com/owner/repo/pull/22339","head":{"ref":"merged-branch"},"base":{"ref":"main"}}]'

merged_prs=$(gh_pr_list --repo "owner/repo" --state merged --json number,state,mergedAt,headRefName --jq '.' 2>/dev/null || true)
merged_count=$(printf '%s\n' "$merged_prs" | jq 'length' 2>/dev/null || printf '0')
merged_number=$(printf '%s\n' "$merged_prs" | jq -r '.[0].number // empty' 2>/dev/null || true)
merged_state=$(printf '%s\n' "$merged_prs" | jq -r '.[0].state // empty' 2>/dev/null || true)

if [[ "$merged_count" == "1" && "$merged_number" == "22339" && "$merged_state" == "MERGED" ]] &&
	grep -qE '^api /repos/owner/repo/pulls\?state=closed&per_page=30' "$GH_CALLS" 2>/dev/null &&
	! grep -qE 'state=merged' "$GH_CALLS" 2>/dev/null; then
	pass "gh_pr_list REST fallback maps --state merged to closed PRs filtered by merged_at"
else
	fail "gh_pr_list REST fallback maps --state merged to closed PRs filtered by merged_at" \
		"output=${merged_prs} GH_CALLS=$(cat "$GH_CALLS") | INFO=$(cat "$GH_INFO_OUTPUT")"
fi
unset STUB_PR_LIST_FIXTURE

# =============================================================================
# Test 23c: gh_issue_list REST fallback preserves gh-shaped JSON output
# =============================================================================
: >"$GH_CALLS"
: >"$GH_INFO_OUTPUT"
export STUB_RATE_LIMIT_REMAINING=0

issue_list_title=$(gh_issue_list --repo "owner/repo" --state open \
	--json number,title,url,assignees,labels,updatedAt --jq '.[0].title' 2>/dev/null || true)

if [[ "$issue_list_title" == "Reduce GraphQL list-call pressure" ]] &&
	grep -qE '^api /repos/owner/repo/issues\?state=open&per_page=30' "$GH_CALLS" 2>/dev/null &&
	! grep -qE '^issue list' "$GH_CALLS" 2>/dev/null; then
	pass "gh_issue_list REST fallback preserves compact --json/--jq shape"
else
	fail "gh_issue_list REST fallback preserves compact --json/--jq shape" \
		"output=${issue_list_title} GH_CALLS=$(cat "$GH_CALLS") | INFO=$(cat "$GH_INFO_OUTPUT")"
fi

# =============================================================================
# Test 23d: issue author filters map exactly to the REST creator parameter
# =============================================================================
: >"$GH_CALLS"
: >"$GH_INFO_OUTPUT"
export STUB_RATE_LIMIT_REMAINING=0
export STUB_ISSUE_LIST_FIXTURE='[{"number":22431,"state":"open","title":"Authored issue","html_url":"https://github.com/owner/repo/issues/22431","user":{"login":"alice"}}]'

issue_author=$(gh_issue_list --repo "owner/repo" --state all --author alice \
	--json number,author --jq '.[0].author.login' 2>/dev/null || true)

if [[ "$issue_author" == "alice" ]] &&
	grep -qE '^api /repos/owner/repo/issues\?state=all&per_page=30&creator=alice&page=1' "$GH_CALLS" 2>/dev/null &&
	! grep -qE '^issue list' "$GH_CALLS" 2>/dev/null; then
	pass "gh_issue_list preserves --author with REST creator filtering"
else
	fail "gh_issue_list preserves --author with REST creator filtering" \
		"output=${issue_author} GH_CALLS=$(cat "$GH_CALLS")"
fi
unset STUB_ISSUE_LIST_FIXTURE

# =============================================================================
# Test 23e: issue author @me resolves before the creator request
# =============================================================================
: >"$GH_CALLS"
: >"$GH_INFO_OUTPUT"
export STUB_ISSUE_LIST_FIXTURE='[{"number":22432,"state":"open","title":"Own issue","html_url":"https://github.com/owner/repo/issues/22432","user":{"login":"testuser"}}]'

issue_author=$(gh_issue_list --repo "owner/repo" --state all --author @me \
	--json number,author --jq '.[0].author.login' 2>/dev/null || true)

if [[ "$issue_author" == "testuser" ]] && grep -qE '^api user --jq ' "$GH_CALLS" 2>/dev/null &&
	grep -qE 'creator=testuser' "$GH_CALLS" 2>/dev/null; then
	pass "gh_issue_list resolves --author @me before REST routing"
else
	fail "gh_issue_list resolves --author @me before REST routing" \
		"output=${issue_author} GH_CALLS=$(cat "$GH_CALLS")"
fi
unset STUB_ISSUE_LIST_FIXTURE

# =============================================================================
# Test 23f: PR author filters route through exact Search API qualifiers
# =============================================================================
: >"$GH_CALLS"
: >"$GH_INFO_OUTPUT"
export STUB_SEARCH_FIXTURE='{"items":[{"number":22433,"state":"closed","title":"Authored PR","html_url":"https://github.com/owner/repo/pull/22433","user":{"login":"alice"},"pull_request":{"merged_at":"2026-05-20T00:00:00Z"}}]}'

pr_author=$(gh_pr_list --repo "owner/repo" --state merged --author alice --limit 30 \
	--json number,state,author,mergedAt --jq '.[0].author.login + ":" + .[0].state' 2>/dev/null || true)

if [[ "$pr_author" == "alice:MERGED" ]] && grep -qE '^api -i /search/issues\?' "$GH_CALLS" 2>/dev/null &&
	grep -q 'author%3Aalice' "$GH_CALLS" 2>/dev/null && grep -q 'is%3Amerged' "$GH_CALLS" 2>/dev/null &&
	! grep -qE '^pr list' "$GH_CALLS" 2>/dev/null; then
	pass "gh_pr_list preserves --author through Search API qualifiers"
else
	fail "gh_pr_list preserves --author through Search API qualifiers" \
		"output=${pr_author} GH_CALLS=$(cat "$GH_CALLS")"
fi
unset STUB_SEARCH_FIXTURE

# =============================================================================
# Test 23g: PR author @me resolves before Search API routing
# =============================================================================
: >"$GH_CALLS"
: >"$GH_INFO_OUTPUT"
export STUB_SEARCH_FIXTURE='{"items":[{"number":22434,"state":"open","title":"Own PR","html_url":"https://github.com/owner/repo/pull/22434","user":{"login":"testuser"},"pull_request":{"merged_at":null}}]}'

pr_author=$(gh_pr_list --repo "owner/repo" --state all --author @me --limit 30 \
	--json number,author --jq '.[0].author.login' 2>/dev/null || true)

if [[ "$pr_author" == "testuser" ]] && grep -qE '^api user --jq ' "$GH_CALLS" 2>/dev/null &&
	grep -q 'author%3Atestuser' "$GH_CALLS" 2>/dev/null; then
	pass "gh_pr_list resolves --author @me before Search API routing"
else
	fail "gh_pr_list resolves --author @me before Search API routing" \
		"output=${pr_author} GH_CALLS=$(cat "$GH_CALLS")"
fi
unset STUB_SEARCH_FIXTURE

# =============================================================================
# Test 23h: PR Search pagination reaches the requested matching result count
# =============================================================================
: >"$GH_CALLS"
: >"$GH_INFO_OUTPUT"
export STUB_SEARCH_PAGINATED=1

pr_author_count=$(_rest_pr_search --repo "owner/repo" --state all --author alice \
	--limit 150 --json number --jq 'length' 2>/dev/null || true)
pr_author_pages=$(grep -cE '^api -i /search/issues\?' "$GH_CALLS" 2>/dev/null || true)

if [[ "$pr_author_count" == "150" && "$pr_author_pages" == "2" ]]; then
	pass "_rest_pr_search paginates to the requested matching result count"
else
	fail "_rest_pr_search paginates to the requested matching result count" \
		"count=${pr_author_count} pages=${pr_author_pages} GH_CALLS=$(cat "$GH_CALLS")"
fi
unset STUB_SEARCH_PAGINATED

# =============================================================================
# Test 23i: unsupported low-budget filters fail closed after GraphQL failure
# =============================================================================
: >"$GH_CALLS"
: >"$GH_INFO_OUTPUT"
export STUB_PRIMARY_FAIL=1

gh_issue_list --repo "owner/repo" --state open --milestone future --json number >/dev/null 2>&1
unsupported_rc=$?

if [[ "$unsupported_rc" -ne 0 ]] && grep -qE '^issue list' "$GH_CALLS" 2>/dev/null &&
	! grep -qE '^api (/repos/.+/issues\?|(-i )?/search/issues\?)' "$GH_CALLS" 2>/dev/null; then
	pass "gh_issue_list fails closed when REST cannot preserve an unknown filter"
else
	fail "gh_issue_list fails closed when REST cannot preserve an unknown filter" \
		"rc=${unsupported_rc} GH_CALLS=$(cat "$GH_CALLS")"
fi
unset STUB_PRIMARY_FAIL

# =============================================================================
# Test 24: gh_pr_list routes --search through exact Search API semantics
# =============================================================================
: >"$GH_CALLS"
: >"$GH_INFO_OUTPUT"
export STUB_RATE_LIMIT_REMAINING=0

pr_search_count=$(gh_pr_list --repo "owner/repo" --search "fallback" --state open --json number --jq length 2>/dev/null || true)

if [[ "$pr_search_count" == "1" ]] && grep -qE '^api -i /search/issues\?' "$GH_CALLS" 2>/dev/null &&
	grep -q 'fallback%20repo%3Aowner%2Frepo%20is%3Apr%20is%3Aopen' "$GH_CALLS" 2>/dev/null &&
	! grep -qE '^(pr list|api /repos/owner/repo/pulls\?)' "$GH_CALLS" 2>/dev/null; then
	pass "gh_pr_list preserves --search through Search API qualifiers without requiring --author"
else
	fail "gh_pr_list preserves --search through Search API qualifiers without requiring --author" \
		"count=${pr_search_count} GH_CALLS=$(cat "$GH_CALLS") | INFO=$(cat "$GH_INFO_OUTPUT")"
fi

# Search-only PR filters must select /search/issues even without --search or
# --author; the direct /pulls endpoint cannot preserve these semantics.
: >"$GH_CALLS"
: >"$GH_INFO_OUTPUT"
export AIDEVOPS_GH_PR_LIST_CACHE_DISABLE=1
gh_pr_list --repo "owner/repo" --assignee bob --state open --json number >/dev/null 2>&1 || true
gh_pr_list --repo "owner/repo" --label "needs review" --state open --json number >/dev/null 2>&1 || true
gh_pr_list --repo "owner/repo" --draft --state open --json number >/dev/null 2>&1 || true
search_only_calls=$(grep -cE '^api -i /search/issues\?' "$GH_CALLS" 2>/dev/null || true)
if [[ "$search_only_calls" == "3" ]] && grep -q 'assignee%3Abob' "$GH_CALLS" 2>/dev/null &&
	grep -q 'label%3A%22needs%20review%22' "$GH_CALLS" 2>/dev/null &&
	grep -q 'draft%3Atrue' "$GH_CALLS" 2>/dev/null &&
	! grep -qE '^(pr list|api /repos/owner/repo/pulls\?)' "$GH_CALLS" 2>/dev/null; then
	pass "gh_pr_list routes assignee, label, and draft filters through Search API"
else
	fail "gh_pr_list routes assignee, label, and draft filters through Search API" \
		"search_calls=${search_only_calls} GH_CALLS=$(cat "$GH_CALLS") | INFO=$(cat "$GH_INFO_OUTPUT")"
fi
unset AIDEVOPS_GH_PR_LIST_CACHE_DISABLE

# =============================================================================
# Test 25: gh_pr_view routes directly to REST when GraphQL remaining is low
# =============================================================================
: >"$GH_CALLS"
: >"$GH_INFO_OUTPUT"
export STUB_RATE_LIMIT_REMAINING=0

gh_pr_view 123 --repo "owner/repo" --json number,title --jq '.number' >/dev/null 2>&1 || true

if grep -qE '^api rate_limit' "$GH_CALLS" 2>/dev/null &&
	grep -qE '^api /repos/owner/repo/pulls/123' "$GH_CALLS" 2>/dev/null &&
	! grep -qE '^pr view 123' "$GH_CALLS" 2>/dev/null; then
	pass "gh_pr_view proactively routes to REST when GraphQL budget is low"
else
	fail "gh_pr_view proactively routes to REST when GraphQL budget is low" \
		"GH_CALLS=$(cat "$GH_CALLS") | INFO=$(cat "$GH_INFO_OUTPUT")"
fi

# =============================================================================
# Test 25a: gh_pr_view maps merged REST fields to gh-compatible JSON
# =============================================================================
: >"$GH_CALLS"
: >"$GH_INFO_OUTPUT"
export STUB_RATE_LIMIT_REMAINING=0
export STUB_PR_VIEW_FIXTURE='{"number":5777,"state":"closed","merged":true,"merged_at":"2026-05-28T01:26:52Z","closed_at":"2026-05-28T01:26:52Z","merge_commit_sha":"7b5aff4a61e0df594cdee103fa651e0d1d52c3fd","merged_by":{"login":"maintainer"}}'

pr_view_merged=$(gh_pr_view 5777 --repo "owner/repo" \
	--json state,closedAt,mergedAt,mergeCommit,merged,mergedBy --jq '.' 2>/dev/null || true)
pr_view_state=$(printf '%s\n' "$pr_view_merged" | jq -r '.state // empty' 2>/dev/null || true)
pr_view_closed_at=$(printf '%s\n' "$pr_view_merged" | jq -r '.closedAt // empty' 2>/dev/null || true)
pr_view_merged_at=$(printf '%s\n' "$pr_view_merged" | jq -r '.mergedAt // empty' 2>/dev/null || true)
pr_view_merge_oid=$(printf '%s\n' "$pr_view_merged" | jq -r '.mergeCommit.oid // empty' 2>/dev/null || true)
pr_view_merged_bool=$(printf '%s\n' "$pr_view_merged" | jq -r '.merged // empty' 2>/dev/null || true)
pr_view_merged_by=$(printf '%s\n' "$pr_view_merged" | jq -r '.mergedBy.login // empty' 2>/dev/null || true)

if [[ "$pr_view_state" == "MERGED" && "$pr_view_closed_at" == "2026-05-28T01:26:52Z" && "$pr_view_merged_at" == "2026-05-28T01:26:52Z" && "$pr_view_merge_oid" == "7b5aff4a61e0df594cdee103fa651e0d1d52c3fd" && "$pr_view_merged_bool" == "true" && "$pr_view_merged_by" == "maintainer" ]]; then
	pass "gh_pr_view REST fallback maps merged fields to gh-compatible JSON"
else
	fail "gh_pr_view REST fallback maps merged fields to gh-compatible JSON" \
		"output=${pr_view_merged} GH_CALLS=$(cat "$GH_CALLS")"
fi
unset STUB_PR_VIEW_FIXTURE

# Exact REST-first reads can preserve the volatile mergeable enum from the
# single-PR endpoint without spending GraphQL quota.
: >"$GH_CALLS"
: >"$GH_INFO_OUTPUT"
export STUB_RATE_LIMIT_REMAINING=5000
export AIDEVOPS_GH_REST_FIRST_READS=1
export STUB_PR_VIEW_FIXTURE='{"number":123,"mergeable":false}'

pr_view_mergeable=$(gh_pr_view 123 --repo "owner/repo" --json mergeable --jq '.mergeable' 2>/dev/null || true)

if [[ "$pr_view_mergeable" == "CONFLICTING" ]] &&
	grep -qE '^api /repos/owner/repo/pulls/123( |$)' "$GH_CALLS" 2>/dev/null &&
	! grep -qE '^pr view 123' "$GH_CALLS" 2>/dev/null; then
	pass "gh_pr_view REST-first mode preserves exact mergeable state"
else
	fail "gh_pr_view REST-first mode preserves exact mergeable state" \
		"output=${pr_view_mergeable} GH_CALLS=$(cat "$GH_CALLS")"
fi
unset STUB_PR_VIEW_FIXTURE AIDEVOPS_GH_REST_FIRST_READS

# =============================================================================
# Test 25b: REST PR view normalizes REST boolean mergeable to gh GraphQL enum
# =============================================================================
: >"$GH_CALLS"
: >"$GH_INFO_OUTPUT"
export STUB_RATE_LIMIT_REMAINING=0
export STUB_PR_VIEW_FIXTURE='{"number":123,"mergeable":true}'
export STUB_PRIMARY_FAIL=1

pr_view_mergeable=$(gh_pr_view 123 --repo "owner/repo" --json mergeable --jq '.mergeable' 2>/dev/null || true)
unset STUB_PRIMARY_FAIL

if [[ "$pr_view_mergeable" == "MERGEABLE" ]]; then
	pass "gh_pr_view REST fallback normalizes mergeable=true to MERGEABLE"
else
	fail "gh_pr_view REST fallback normalizes mergeable=true to MERGEABLE" \
		"output=${pr_view_mergeable} GH_CALLS=$(cat "$GH_CALLS")"
fi
unset STUB_PR_VIEW_FIXTURE

# =============================================================================
# Test 25d: REST PR view normalizes null mergeable to UNKNOWN
# =============================================================================
: >"$GH_CALLS"
: >"$GH_INFO_OUTPUT"
export STUB_RATE_LIMIT_REMAINING=0
export STUB_PR_VIEW_FIXTURE='{"number":123,"mergeable":null}'
export STUB_PRIMARY_FAIL=1

pr_view_mergeable=$(gh_pr_view 123 --repo "owner/repo" --json mergeable --jq '.mergeable' 2>/dev/null || true)
unset STUB_PRIMARY_FAIL

if [[ "$pr_view_mergeable" == "UNKNOWN" ]]; then
	pass "gh_pr_view REST fallback normalizes mergeable=null to UNKNOWN"
else
	fail "gh_pr_view REST fallback normalizes mergeable=null to UNKNOWN" \
		"output=${pr_view_mergeable} GH_CALLS=$(cat "$GH_CALLS")"
fi
unset STUB_PR_VIEW_FIXTURE

# =============================================================================
# Test 25e: PR view cache coalesces duplicate REST reads for the same repo#PR
# =============================================================================
: >"$GH_CALLS"
: >"$GH_INFO_OUTPUT"
export STUB_RATE_LIMIT_REMAINING=0
export STUB_PR_VIEW_FIXTURE='{"number":123,"title":"cached title","mergeable":true}'
export AIDEVOPS_GH_PR_VIEW_CACHE=1
export AIDEVOPS_GH_PR_VIEW_CACHE_DIR="${TMP}/pr_view_cache"
rm -rf "$AIDEVOPS_GH_PR_VIEW_CACHE_DIR"

pr_view_cached_title=$(gh_pr_view 123 --repo "owner/repo" --json title --jq '.title' 2>/dev/null || true)
export STUB_PRIMARY_FAIL=1
pr_view_cached_mergeable=$(gh_pr_view 123 --repo "owner/repo" --json mergeable --jq '.mergeable' 2>/dev/null || true)
unset STUB_PRIMARY_FAIL
pr_view_rest_calls=$(grep -cE '^api /repos/owner/repo/pulls/123$' "$GH_CALLS" 2>/dev/null || true)

if [[ "$pr_view_cached_title" == "cached title" && "$pr_view_cached_mergeable" == "MERGEABLE" && "$pr_view_rest_calls" == "1" ]]; then
	pass "gh_pr_view cache coalesces duplicate REST reads for same repo#PR"
else
	fail "gh_pr_view cache coalesces duplicate REST reads for same repo#PR" \
		"title=${pr_view_cached_title} mergeable=${pr_view_cached_mergeable} rest_calls=${pr_view_rest_calls} GH_CALLS=$(cat "$GH_CALLS")"
fi
unset STUB_PR_VIEW_FIXTURE
unset AIDEVOPS_GH_PR_VIEW_CACHE
unset AIDEVOPS_GH_PR_VIEW_CACHE_DIR

# =============================================================================
# Test 25f: unavailable reviewDecision remains on GraphQL and fails closed
# =============================================================================
: >"$GH_CALLS"
: >"$GH_INFO_OUTPUT"
export STUB_RATE_LIMIT_REMAINING=0
export STUB_PR_VIEW_FIXTURE='{"number":123,"title":"review state unavailable from REST"}'
export STUB_PRIMARY_FAIL=1

pr_view_review_decision_rc=0
pr_view_review_decision=$(gh_pr_view 123 --repo "owner/repo" --json reviewDecision --jq '.reviewDecision == null' 2>/dev/null) || pr_view_review_decision_rc=$?
unset STUB_PRIMARY_FAIL

if [[ "$pr_view_review_decision_rc" -ne 0 && -z "$pr_view_review_decision" ]] &&
	grep -qE '^pr view 123 .*--json reviewDecision' "$GH_CALLS" 2>/dev/null &&
	! grep -qE '^api /repos/owner/repo/pulls/123$' "$GH_CALLS" 2>/dev/null; then
	pass "gh_pr_view fails closed instead of fabricating reviewDecision"
else
	fail "gh_pr_view fails closed instead of fabricating reviewDecision" \
		"rc=${pr_view_review_decision_rc} output=${pr_view_review_decision} GH_CALLS=$(cat "$GH_CALLS")"
fi
unset STUB_PR_VIEW_FIXTURE

# =============================================================================
# Test 25c: mergeable stays on GraphQL because list REST omits reliable values
# =============================================================================
: >"$GH_CALLS"
: >"$GH_INFO_OUTPUT"
export STUB_RATE_LIMIT_REMAINING=0
export STUB_PR_LIST_FIXTURE='[{"number":22337,"mergeable":false,"state":"open","merged_at":null,"html_url":"https://github.com/owner/repo/pull/22337","head":{"ref":"feature/rest-mergeable"},"base":{"ref":"main"}}]'

pr_list_mergeable=$(gh_pr_list --repo "owner/repo" --state open --json mergeable --jq '.[0].mergeable' 2>/dev/null || true)

if grep -qE '^pr list .*--json mergeable' "$GH_CALLS" 2>/dev/null &&
	! grep -qE '^api /repos/owner/repo/pulls\?' "$GH_CALLS" 2>/dev/null; then
	pass "gh_pr_list keeps mergeable on GraphQL instead of fabricating REST state"
else
	fail "gh_pr_list keeps mergeable on GraphQL instead of fabricating REST state" \
		"output=${pr_list_mergeable} GH_CALLS=$(cat "$GH_CALLS")"
fi
unset STUB_PR_LIST_FIXTURE

# =============================================================================
# Test 25e: missing REST mergeable still stays on GraphQL
# =============================================================================
: >"$GH_CALLS"
: >"$GH_INFO_OUTPUT"
export STUB_RATE_LIMIT_REMAINING=0
export STUB_PR_LIST_FIXTURE='[{"number":22337,"state":"open","merged_at":null,"html_url":"https://github.com/owner/repo/pull/22337","head":{"ref":"feature/rest-mergeable"},"base":{"ref":"main"}}]'

pr_list_mergeable=$(gh_pr_list --repo "owner/repo" --state open --json mergeable --jq '.[0].mergeable' 2>/dev/null || true)

if grep -qE '^pr list .*--json mergeable' "$GH_CALLS" 2>/dev/null &&
	! grep -qE '^api /repos/owner/repo/pulls\?' "$GH_CALLS" 2>/dev/null; then
	pass "gh_pr_list does not translate unavailable mergeable fields"
else
	fail "gh_pr_list does not translate unavailable mergeable fields" \
		"output=${pr_list_mergeable} GH_CALLS=$(cat "$GH_CALLS")"
fi
unset STUB_PR_LIST_FIXTURE

# =============================================================================
# Test 25g: reviewDecision stays on GraphQL instead of becoming synthetic null
# =============================================================================
: >"$GH_CALLS"
: >"$GH_INFO_OUTPUT"
export STUB_RATE_LIMIT_REMAINING=0
export STUB_PR_LIST_FIXTURE='[{"number":22337,"state":"open","merged_at":null,"html_url":"https://github.com/owner/repo/pull/22337","head":{"ref":"feature/rest-review"},"base":{"ref":"main"}}]'

pr_list_review_decision=$(gh_pr_list --repo "owner/repo" --state open --json number,reviewDecision --jq '.[0].reviewDecision == null' 2>/dev/null || true)

if grep -qE '^pr list .*--json number,reviewDecision' "$GH_CALLS" 2>/dev/null &&
	! grep -qE '^api /repos/owner/repo/pulls\?' "$GH_CALLS" 2>/dev/null; then
	pass "gh_pr_list keeps reviewDecision on GraphQL"
else
	fail "gh_pr_list keeps reviewDecision on GraphQL" \
		"output=${pr_list_review_decision} GH_CALLS=$(cat "$GH_CALLS")"
fi
unset STUB_PR_LIST_FIXTURE

# =============================================================================
# Test 26: forced REST read mode routes supported list calls without rate_limit
# =============================================================================
: >"$GH_CALLS"
: >"$GH_INFO_OUTPUT"
export STUB_RATE_LIMIT_REMAINING=5000
export AIDEVOPS_GH_FORCE_REST_READS=1

gh_issue_list --repo "owner/repo" --state open --json number --jq length >/dev/null 2>&1 || true

if grep -qE '^api /repos/owner/repo/issues\?' "$GH_CALLS" 2>/dev/null &&
	! grep -qE '^api rate_limit' "$GH_CALLS" 2>/dev/null &&
	! grep -qE '^issue list' "$GH_CALLS" 2>/dev/null; then
	pass "AIDEVOPS_GH_FORCE_REST_READS routes issue list to REST without rate_limit probe"
else
	fail "AIDEVOPS_GH_FORCE_REST_READS routes issue list to REST without rate_limit probe" \
		"GH_CALLS=$(cat "$GH_CALLS") | INFO=$(cat "$GH_INFO_OUTPUT")"
fi
unset AIDEVOPS_GH_FORCE_REST_READS

# =============================================================================
# Test 27: REST-first read mode shares pools without probing GraphQL budget
# =============================================================================
: >"$GH_CALLS"
: >"$GH_INFO_OUTPUT"
export STUB_RATE_LIMIT_REMAINING=5000
export AIDEVOPS_GH_REST_FIRST_READS=1

gh_issue_list --repo "owner/repo" --state open --json number --jq length >/dev/null 2>&1 || true
gh_pr_list --repo "owner/repo" --state all --json createdAt --limit 200 >/dev/null 2>&1 || true

if grep -qE '^api /repos/owner/repo/issues\?' "$GH_CALLS" 2>/dev/null &&
	grep -qE '^api /repos/owner/repo/pulls\?' "$GH_CALLS" 2>/dev/null &&
	! grep -qE '^api rate_limit' "$GH_CALLS" 2>/dev/null &&
	! grep -qE '^(issue|pr) list' "$GH_CALLS" 2>/dev/null; then
	pass "AIDEVOPS_GH_REST_FIRST_READS routes REST-equivalent reads without rate_limit probe"
else
	fail "AIDEVOPS_GH_REST_FIRST_READS routes REST-equivalent reads without rate_limit probe" \
		"GH_CALLS=$(cat "$GH_CALLS") | INFO=$(cat "$GH_INFO_OUTPUT")"
fi

: >"$GH_CALLS"
: >"$GH_INFO_OUTPUT"
gh_pr_list --repo "owner/repo" --state open --json number,reviewDecision,headRefOid --limit 30 >/dev/null 2>&1 || true

if grep -qE '^pr list' "$GH_CALLS" 2>/dev/null &&
	! grep -qE '^api /repos/owner/repo/pulls' "$GH_CALLS" 2>/dev/null; then
	pass "AIDEVOPS_GH_REST_FIRST_READS leaves GraphQL-only pr list fields on GraphQL"
else
	fail "AIDEVOPS_GH_REST_FIRST_READS leaves GraphQL-only pr list fields on GraphQL" \
		"GH_CALLS=$(cat "$GH_CALLS") | INFO=$(cat "$GH_INFO_OUTPUT")"
fi

: >"$GH_CALLS"
: >"$GH_INFO_OUTPUT"
: >"$AIDEVOPS_GH_API_LOG"
export STUB_PR_VIEW_FIXTURE='{"number":123,"title":"rest title","state":"open"}'
export STUB_PR_VIEW_STDOUT='{"statusCheckRollup":[{"conclusion":"SUCCESS"}]}'
mixed_split_value=$(gh_pr_view 123 --repo "owner/repo" --json title,statusCheckRollup --jq '.title + ":" + (.statusCheckRollup[0].conclusion // "")' 2>/dev/null || true)
mixed_split_rest_calls=$(grep -cE '^api /repos/owner/repo/pulls/123( |$)' "$GH_CALLS" 2>/dev/null || true)
mixed_split_gql_subset_calls=$(grep -cE '^pr view 123 --repo owner/repo --json statusCheckRollup$' "$GH_CALLS" 2>/dev/null || true)
mixed_split_full_gql_calls=$(grep -cE '^pr view 123 --repo owner/repo --json title,statusCheckRollup' "$GH_CALLS" 2>/dev/null || true)
mixed_split_records=$(grep -c $'gh_pr_view_split\tgraphql' "$AIDEVOPS_GH_API_LOG" 2>/dev/null || true)
if [[ "$mixed_split_value" == "rest title:SUCCESS" && "$mixed_split_rest_calls" == "1" && "$mixed_split_gql_subset_calls" == "1" && "$mixed_split_full_gql_calls" == "0" && "$mixed_split_records" == "1" ]]; then
	pass "gh_pr_view mixed REST/GQL field set fetches REST fields separately and applies jq"
else
	fail "gh_pr_view mixed REST/GQL field set fetches REST fields separately and applies jq" \
		"value=${mixed_split_value} rest=${mixed_split_rest_calls} gql_subset=${mixed_split_gql_subset_calls} gql_full=${mixed_split_full_gql_calls} split_records=${mixed_split_records} GH_CALLS=$(cat "$GH_CALLS") API_LOG=$(cat "$AIDEVOPS_GH_API_LOG")"
fi
unset STUB_PR_VIEW_FIXTURE STUB_PR_VIEW_STDOUT

: >"$GH_CALLS"
: >"$GH_INFO_OUTPUT"
trailing_json_args=""
trailing_json_args="$(_gh_pr_view_args_for_json_fields "number" 123 --repo "owner/repo" --json 2>"$TMP/trailing-json.err" | tr '\0' ' ')"
if [[ "$trailing_json_args" == "123 --repo owner/repo --json number " && ! -s "$TMP/trailing-json.err" ]]; then
	pass "gh_pr_view arg splitter handles trailing --json without shift error"
else
	fail "gh_pr_view arg splitter handles trailing --json without shift error" \
		"args=${trailing_json_args} stderr=$(cat "$TMP/trailing-json.err")"
fi

: >"$GH_CALLS"
: >"$GH_INFO_OUTPUT"
trailing_jq_args=""
trailing_jq_args="$(_gh_pr_view_args_for_json_fields "number" 123 --repo "owner/repo" --jq 2>"$TMP/trailing-jq.err" | tr '\0' ' ')"
if [[ "$trailing_jq_args" == "123 --repo owner/repo --json number " && ! -s "$TMP/trailing-jq.err" ]]; then
	pass "gh_pr_view arg splitter handles trailing --jq without shift error"
else
	fail "gh_pr_view arg splitter handles trailing --jq without shift error" \
		"args=${trailing_jq_args} stderr=$(cat "$TMP/trailing-jq.err")"
fi

: >"$GH_CALLS"
: >"$GH_INFO_OUTPUT"
: >"$AIDEVOPS_GH_API_LOG"
export STUB_PR_VIEW_FIXTURE='{"number":123,"title":"rest title","state":"open"}'
export STUB_PR_VIEW_STDOUT=''
mixed_split_empty_gql_value=$(gh_pr_view 123 --repo "owner/repo" --json title,statusCheckRollup --jq '.title // empty' 2>/dev/null || true)
mixed_split_empty_gql_calls=$(grep -cE '^pr view 123 --repo owner/repo --json statusCheckRollup$' "$GH_CALLS" 2>/dev/null || true)
if [[ "$mixed_split_empty_gql_value" == "rest title" && "$mixed_split_empty_gql_calls" == "1" ]]; then
	pass "gh_pr_view mixed split tolerates successful empty GraphQL stdout"
else
	fail "gh_pr_view mixed split tolerates successful empty GraphQL stdout" \
		"value=${mixed_split_empty_gql_value} gql_calls=${mixed_split_empty_gql_calls} GH_CALLS=$(cat "$GH_CALLS") API_LOG=$(cat "$AIDEVOPS_GH_API_LOG")"
fi
unset STUB_PR_VIEW_FIXTURE STUB_PR_VIEW_STDOUT

: >"$GH_CALLS"
: >"$GH_INFO_OUTPUT"
export AIDEVOPS_GH_PR_LIST_CACHE_DIR="$TMP/pr-list-cache"
export AIDEVOPS_GH_PR_LIST_CACHE_TTL=30
gh_pr_list --repo "owner/repo" --state open --json number --jq length --limit 200 >/dev/null 2>&1 || true
gh_pr_list --repo "owner/repo" --state open --json number --jq length --limit 200 >/dev/null 2>&1 || true

pr_pull_calls=$(grep -cE '^api /repos/owner/repo/pulls\?' "$GH_CALLS" 2>/dev/null || true)
if [[ "$pr_pull_calls" == "1" ]]; then
	pass "gh_pr_list short-lived snapshot cache coalesces identical open PR reads"
else
	fail "gh_pr_list short-lived snapshot cache coalesces identical open PR reads" \
		"pull_calls=${pr_pull_calls} GH_CALLS=$(cat "$GH_CALLS") | INFO=$(cat "$GH_INFO_OUTPUT")"
fi
unset AIDEVOPS_GH_PR_LIST_CACHE_DIR AIDEVOPS_GH_PR_LIST_CACHE_TTL

: >"$GH_CALLS"
: >"$GH_INFO_OUTPUT"
: >"$AIDEVOPS_GH_API_LOG"
export AIDEVOPS_GH_PR_LIST_CACHE_DIR="$TMP/pr-list-repo-invalidation-cache"
export AIDEVOPS_GH_PR_LIST_CACHE_TTL=30
gh_pr_list --repo "owner/repo" --state open --json number --limit 200 >/dev/null 2>&1 || true
gh_pr_list --repo "owner/repo" --state open --json number --limit 200 >/dev/null 2>&1 || true
gh_pr_list --repo "owner/other" --state open --json number --limit 200 >/dev/null 2>&1 || true
gh_pr_list --repo "owner/other" --state open --json number --limit 200 >/dev/null 2>&1 || true
gh_pr_list_cache_invalidate_repo "owner/repo"
gh_pr_list --repo "owner/repo" --state open --json number --limit 200 >/dev/null 2>&1 || true
gh_pr_list --repo "owner/other" --state open --json number --limit 200 >/dev/null 2>&1 || true

invalidated_repo_calls=$(grep -cE '^api /repos/owner/repo/pulls\?' "$GH_CALLS" 2>/dev/null || true)
preserved_repo_calls=$(grep -cE '^api /repos/owner/other/pulls\?' "$GH_CALLS" 2>/dev/null || true)
list_invalidation_events=$(grep -c $'gh_pr_list_cache\tother\tunknown\tother\tinvalidate' "$AIDEVOPS_GH_API_LOG" 2>/dev/null || true)
if [[ "$invalidated_repo_calls" == "2" && "$preserved_repo_calls" == "1" && "$list_invalidation_events" == "1" ]]; then
	pass "gh_pr_list repo invalidation evicts only the mutated repository"
else
	fail "gh_pr_list repo invalidation evicts only the mutated repository" \
		"invalidated_repo_calls=${invalidated_repo_calls} preserved_repo_calls=${preserved_repo_calls} invalidations=${list_invalidation_events} GH_CALLS=$(cat "$GH_CALLS") API_LOG=$(cat "$AIDEVOPS_GH_API_LOG")"
fi
unset AIDEVOPS_GH_PR_LIST_CACHE_DIR AIDEVOPS_GH_PR_LIST_CACHE_TTL

: >"$GH_CALLS"
: >"$GH_INFO_OUTPUT"
: >"$AIDEVOPS_GH_API_LOG"
unset AIDEVOPS_GH_REST_FIRST_READS
export AIDEVOPS_GH_PR_LIST_CACHE_DIR="$TMP/pr-list-empty-cache"
export AIDEVOPS_GH_PR_LIST_CACHE_TTL=30
export STUB_PR_LIST_STDOUT=""
empty_list_first=$(gh_pr_list --repo "owner/repo" --state open --json number --jq '.[].number // empty' --limit 200 2>/dev/null || true)
empty_list_second=$(gh_pr_list --repo "owner/repo" --state open --json number --jq '.[].number // empty' --limit 200 2>/dev/null || true)
empty_pr_list_calls=$(grep -cE '^pr list --repo owner/repo --state open --json number --jq' "$GH_CALLS" 2>/dev/null || true)
empty_cache_hits=$(grep -c $'gh_pr_list_cache\tother\tunknown\tother\thit' "$AIDEVOPS_GH_API_LOG" 2>/dev/null || true)
empty_cache_stores=$(grep -c $'gh_pr_list_cache\tother\tunknown\tother\tstore' "$AIDEVOPS_GH_API_LOG" 2>/dev/null || true)
if [[ -z "${empty_list_first}${empty_list_second}" && "$empty_pr_list_calls" == "1" && "$empty_cache_hits" == "1" && "$empty_cache_stores" == "1" ]]; then
	pass "gh_pr_list snapshot cache treats successful empty stdout as a valid hit"
else
	fail "gh_pr_list snapshot cache treats successful empty stdout as a valid hit" \
		"first=${empty_list_first} second=${empty_list_second} calls=${empty_pr_list_calls} hits=${empty_cache_hits} stores=${empty_cache_stores} GH_CALLS=$(cat "$GH_CALLS") API_LOG=$(cat "$AIDEVOPS_GH_API_LOG")"
fi
unset AIDEVOPS_GH_PR_LIST_CACHE_DIR AIDEVOPS_GH_PR_LIST_CACHE_TTL STUB_PR_LIST_STDOUT
export AIDEVOPS_GH_REST_FIRST_READS=1

: >"$GH_CALLS"
: >"$GH_INFO_OUTPUT"
: >"$AIDEVOPS_GH_API_LOG"
export AIDEVOPS_GH_PR_VIEW_CACHE=1
export AIDEVOPS_GH_PR_VIEW_CACHE_DIR="$TMP/pr-view-cache"
export AIDEVOPS_GH_PR_VIEW_CACHE_TTL=30
gh_pr_view 123 --repo "owner/repo" --json statusCheckRollup --jq '.number // 0' >/dev/null 2>&1 || true
gh_pr_view 123 --repo "owner/repo" --json statusCheckRollup --jq '.number // 0' >/dev/null 2>&1 || true

pr_view_calls=$(grep -cE '^pr view 123 --repo owner/repo --json statusCheckRollup' "$GH_CALLS" 2>/dev/null || true)

exact_cache_misses=$(grep -c $'gh_pr_view_cache\tother\tunknown\tother\tmiss' "$AIDEVOPS_GH_API_LOG" 2>/dev/null || true)
exact_cache_hits=$(grep -c $'gh_pr_view_cache\tother\tunknown\tother\thit' "$AIDEVOPS_GH_API_LOG" 2>/dev/null || true)
exact_cache_stores=$(grep -c $'gh_pr_view_cache\tother\tunknown\tother\tstore' "$AIDEVOPS_GH_API_LOG" 2>/dev/null || true)
if [[ "$pr_view_calls" == "1" && "$exact_cache_misses" == "1" && "$exact_cache_hits" == "1" && "$exact_cache_stores" == "1" ]]; then
	pass "gh_pr_view exact-output cache coalesces identical GraphQL-only PR reads"
else
	fail "gh_pr_view exact-output cache coalesces identical GraphQL-only PR reads" \
		"pr_view_calls=${pr_view_calls} miss=${exact_cache_misses} hit=${exact_cache_hits} store=${exact_cache_stores} GH_CALLS=$(cat "$GH_CALLS") API_LOG=$(cat "$AIDEVOPS_GH_API_LOG") | INFO=$(cat "$GH_INFO_OUTPUT")"
fi
unset AIDEVOPS_GH_PR_VIEW_CACHE AIDEVOPS_GH_PR_VIEW_CACHE_DIR AIDEVOPS_GH_PR_VIEW_CACHE_TTL

: >"$GH_CALLS"
: >"$GH_INFO_OUTPUT"
: >"$AIDEVOPS_GH_API_LOG"
export STUB_RATE_LIMIT_REMAINING=0
export AIDEVOPS_GH_PR_VIEW_CACHE=1
export AIDEVOPS_GH_PR_VIEW_CACHE_DIR="$TMP/rest-pr-view-cache"
export AIDEVOPS_GH_PR_VIEW_CACHE_TTL=30
rm -rf "$AIDEVOPS_GH_PR_VIEW_CACHE_DIR"
_rest_pr_view 123 --repo "owner/repo" --json title --jq '.title' >/dev/null 2>&1 || true
_rest_pr_view 123 --repo "owner/repo" --json title --jq '.title' >/dev/null 2>&1 || true

rest_pr_view_calls=$(grep -cE '^api /repos/owner/repo/pulls/123( |$)' "$GH_CALLS" 2>/dev/null || true)
rest_cache_misses=$(grep -c $'rest_pr_view_cache\tother\tunknown\tother\tmiss' "$AIDEVOPS_GH_API_LOG" 2>/dev/null || true)
rest_cache_hits=$(grep -c $'rest_pr_view_cache\tother\tunknown\tother\thit' "$AIDEVOPS_GH_API_LOG" 2>/dev/null || true)
rest_cache_stores=$(grep -c $'rest_pr_view_cache\tother\tunknown\tother\tstore' "$AIDEVOPS_GH_API_LOG" 2>/dev/null || true)
if [[ "$rest_pr_view_calls" == "1" && "$rest_cache_misses" == "1" && "$rest_cache_hits" == "1" && "$rest_cache_stores" == "1" ]]; then
	pass "_rest_pr_view repo#PR cache records miss/store/hit for duplicate reads"
else
	fail "_rest_pr_view repo#PR cache records miss/store/hit for duplicate reads" \
		"calls=${rest_pr_view_calls} miss=${rest_cache_misses} hit=${rest_cache_hits} store=${rest_cache_stores} GH_CALLS=$(cat "$GH_CALLS") API_LOG=$(cat "$AIDEVOPS_GH_API_LOG")"
fi
diag_output=$(PULSE_DIAGNOSE_GH_API_LOG="$AIDEVOPS_GH_API_LOG" \
	PULSE_DIAGNOSE_STATS_FILE="$TMP/pulse-stats.json" \
	PULSE_DIAGNOSE_LOGFILE="$TMP/pulse.log" \
	AIDEVOPS_GH_PR_VIEW_CACHE_DIR="$AIDEVOPS_GH_PR_VIEW_CACHE_DIR" \
	"${SCRIPTS_DIR}/pulse-diagnose-helper.sh" api-budget --json 2>/dev/null || true)
if printf '%s' "$diag_output" | grep -q 'rest_pr_view_repo_cache' &&
	printf '%s' "$diag_output" | grep -q 'hit=1 miss=1' &&
	! printf '%s' "$diag_output" | grep -q 'owner/repo' &&
	! printf '%s' "$diag_output" | grep -q "$TMP"; then
	pass "pulse-diagnose api-budget reports sanitized PR view cache counters"
else
	fail "pulse-diagnose api-budget reports sanitized PR view cache counters" \
		"diag=${diag_output}"
fi

: >"$GH_CALLS"
: >"$GH_INFO_OUTPUT"
: >"$AIDEVOPS_GH_API_LOG"
export STUB_RATE_LIMIT_REMAINING=0
export AIDEVOPS_GH_PR_VIEW_CACHE=1
export AIDEVOPS_GH_PR_VIEW_CACHE_DIR="$TMP/rest-pr-view-stale-cache"
export AIDEVOPS_GH_PR_VIEW_CACHE_TTL=1
rm -rf "$AIDEVOPS_GH_PR_VIEW_CACHE_DIR"
export STUB_PR_VIEW_FIXTURE='{"number":123,"title":"stale first"}'
_rest_pr_view 123 --repo "owner/repo" --json title --jq '.title' >/dev/null 2>&1 || true
cache_file="$AIDEVOPS_GH_PR_VIEW_CACHE_DIR/owner_repo__123.json"
perl -e 'utime(time - 5, time - 5, @ARGV)' "$cache_file" 2>/dev/null || true
export STUB_PR_VIEW_FIXTURE='{"number":123,"title":"fresh second"}'
rest_stale_title=$(_rest_pr_view 123 --repo "owner/repo" --json title --jq '.title' 2>/dev/null || true)
rest_stale_calls=$(grep -cE '^api /repos/owner/repo/pulls/123( |$)' "$GH_CALLS" 2>/dev/null || true)
rest_cache_stales=$(grep -c $'rest_pr_view_cache\tother\tunknown\tother\tstale' "$AIDEVOPS_GH_API_LOG" 2>/dev/null || true)
if [[ "$rest_stale_title" == "fresh second" && "$rest_stale_calls" == "2" && "$rest_cache_stales" == "1" ]]; then
	pass "_rest_pr_view repo#PR cache refetches stale persistent entries"
else
	fail "_rest_pr_view repo#PR cache refetches stale persistent entries" \
		"title=${rest_stale_title} calls=${rest_stale_calls} stale=${rest_cache_stales} GH_CALLS=$(cat "$GH_CALLS") API_LOG=$(cat "$AIDEVOPS_GH_API_LOG")"
fi
unset STUB_PR_VIEW_FIXTURE
unset AIDEVOPS_GH_PR_VIEW_CACHE AIDEVOPS_GH_PR_VIEW_CACHE_DIR AIDEVOPS_GH_PR_VIEW_CACHE_TTL

: >"$GH_CALLS"
: >"$GH_INFO_OUTPUT"
unsupported_pr_view_fields=(authorAssociation statusCheckRollup reviews latestReviews reviewThreads commits files reviewDecision autoMergeRequest mergeStateStatus)
unsupported_preserve_ok=1
for field in "${unsupported_pr_view_fields[@]}"; do
	if _rest_pr_view_can_preserve_args 123 --repo "owner/repo" --json "$field"; then
		unsupported_preserve_ok=0
	fi
	gh_pr_view 123 --repo "owner/repo" --json "$field" >/dev/null 2>&1 || true
done

unsupported_rest_calls=$(grep -cE '^api /repos/owner/repo/pulls/123$' "$GH_CALLS" 2>/dev/null || true)
unsupported_graphql_calls=$(grep -cE '^pr view 123 --repo owner/repo --json ' "$GH_CALLS" 2>/dev/null || true)
if [[ "$unsupported_preserve_ok" == "1" && "$unsupported_rest_calls" == "0" && "$unsupported_graphql_calls" == "${#unsupported_pr_view_fields[@]}" ]]; then
	pass "gh_pr_view freshness classes keep GraphQL-only fields off REST reuse"
else
	fail "gh_pr_view freshness classes keep GraphQL-only fields off REST reuse" \
		"preserve_ok=${unsupported_preserve_ok} rest_calls=${unsupported_rest_calls} graphql_calls=${unsupported_graphql_calls} GH_CALLS=$(cat "$GH_CALLS")"
fi

: >"$GH_CALLS"
: >"$GH_INFO_OUTPUT"
export STUB_RATE_LIMIT_REMAINING=0
export STUB_PRIMARY_FAIL=1
export AIDEVOPS_GH_PR_VIEW_CACHE_DISABLE=1
unsupported_fallback_output=""
unsupported_fallback_rc=0
unsupported_fallback_output=$(gh_pr_view 123 --repo "owner/repo" --json reviews 2>/dev/null) || unsupported_fallback_rc=$?
unset STUB_PRIMARY_FAIL AIDEVOPS_GH_PR_VIEW_CACHE_DISABLE
export STUB_RATE_LIMIT_REMAINING=5000

unsupported_fallback_rest_calls=$(grep -cE '^api /repos/owner/repo/pulls/123$' "$GH_CALLS" 2>/dev/null || true)
unsupported_fallback_graphql_calls=$(grep -cE '^pr view 123 --repo owner/repo --json reviews$' "$GH_CALLS" 2>/dev/null || true)
if [[ "$unsupported_fallback_rc" -ne 0 && -z "$unsupported_fallback_output" && "$unsupported_fallback_rest_calls" == "0" && "$unsupported_fallback_graphql_calls" == "1" ]]; then
	pass "gh_pr_view exhaustion preserves failure for GraphQL-only fields"
else
	fail "gh_pr_view exhaustion preserves failure for GraphQL-only fields" \
		"rc=${unsupported_fallback_rc} output=${unsupported_fallback_output} rest_calls=${unsupported_fallback_rest_calls} graphql_calls=${unsupported_fallback_graphql_calls} GH_CALLS=$(cat "$GH_CALLS")"
fi

: >"$GH_CALLS"
: >"$GH_INFO_OUTPUT"
export STUB_RATE_LIMIT_REMAINING=0
export STUB_PRIMARY_FAIL=1
unsupported_view_arg_rc=0
gh_pr_view 123 --repo "owner/repo" --web --json number >/dev/null 2>&1 || unsupported_view_arg_rc=$?
unset STUB_PRIMARY_FAIL
export STUB_RATE_LIMIT_REMAINING=5000

if [[ "$unsupported_view_arg_rc" -ne 0 ]] &&
	grep -qE '^pr view 123 .*--web --json number' "$GH_CALLS" 2>/dev/null &&
	! grep -qE '^api /repos/owner/repo/pulls/123$' "$GH_CALLS" 2>/dev/null; then
	pass "gh_pr_view never rewrites unknown semantic flags to REST"
else
	fail "gh_pr_view never rewrites unknown semantic flags to REST" \
		"rc=${unsupported_view_arg_rc} GH_CALLS=$(cat "$GH_CALLS")"
fi

if _rest_pr_view_can_preserve_args 123 --repo "owner/repo" --json title &&
	_rest_pr_view_can_preserve_args 123 --repo "owner/repo" --json labels,author &&
	_rest_pr_view_can_preserve_args 123 --repo "owner/repo" --json mergeable &&
	_rest_pr_view_can_emergency_fallback_args 123 --repo "owner/repo" --json mergeable &&
	! _rest_pr_view_can_preserve_args 123 --repo "owner/repo" --json labels,author,authorAssociation &&
	! _rest_pr_view_can_emergency_fallback_args 123 --repo "owner/repo" --json reviewDecision; then
	pass "gh_pr_view validators preserve labels,author and reject GraphQL-only fields"
else
	fail "gh_pr_view validators preserve labels,author and reject GraphQL-only fields" \
		"unexpected proactive or emergency field classification"
fi

: >"$GH_CALLS"
: >"$GH_INFO_OUTPUT"
: >"$AIDEVOPS_GH_API_LOG"
export STUB_RATE_LIMIT_REMAINING=0
export AIDEVOPS_GH_PR_VIEW_CACHE=1
export STUB_PR_VIEW_FIXTURE='{"number":123,"title":"uncached title"}'
export STUB_JQ_FAIL=1
pr_view_uncached_json=$(_rest_pr_view 123 --repo "owner/repo" || true)
unset STUB_JQ_FAIL
rest_cache_bypasses=$(grep -c $'rest_pr_view_cache\tother\tunknown\tother\tbypass' "$AIDEVOPS_GH_API_LOG" 2>/dev/null || true)
rest_cache_disabled_bypasses=$(grep -c $'rest_pr_view_cache\tother\tunknown\tother\tbypass-disabled' "$AIDEVOPS_GH_API_LOG" 2>/dev/null || true)
if [[ "$pr_view_uncached_json" == *'"uncached title"'* && "$rest_cache_bypasses" == "1" && "$rest_cache_disabled_bypasses" == "0" ]]; then
	pass "AIDEVOPS_GH_PR_VIEW_CACHE unavailable prerequisites record non-disabled REST bypass"
else
	fail "AIDEVOPS_GH_PR_VIEW_CACHE unavailable prerequisites record non-disabled REST bypass" \
		"json=${pr_view_uncached_json} bypass=${rest_cache_bypasses} disabled=${rest_cache_disabled_bypasses} API_LOG=$(cat "$AIDEVOPS_GH_API_LOG")"
fi
unset STUB_PR_VIEW_FIXTURE
unset AIDEVOPS_GH_PR_VIEW_CACHE

: >"$GH_CALLS"
: >"$GH_INFO_OUTPUT"
: >"$AIDEVOPS_GH_API_LOG"
export STUB_RATE_LIMIT_REMAINING=0
export AIDEVOPS_GH_PR_VIEW_CACHE=1
export AIDEVOPS_GH_PR_VIEW_CACHE_DIR="$TMP/pr-view-disable-cache"
export AIDEVOPS_GH_PR_VIEW_CACHE_TTL=30
rm -rf "$AIDEVOPS_GH_PR_VIEW_CACHE_DIR"
export STUB_PR_VIEW_FIXTURE='{"number":123,"title":"stale title"}'
pr_view_stale_title=$(gh_pr_view 123 --repo "owner/repo" --json title --jq '.title' 2>/dev/null || true)
export STUB_PR_VIEW_FIXTURE='{"number":123,"title":"fresh title"}'
pr_view_fresh_title=$(AIDEVOPS_GH_PR_VIEW_CACHE_DISABLE=1 gh_pr_view 123 --repo "owner/repo" --json title --jq '.title' 2>/dev/null || true)
pr_view_disable_calls=$(grep -cE '^api /repos/owner/repo/pulls/123( |$)' "$GH_CALLS" 2>/dev/null || true)
exact_cache_disabled_bypasses=$(grep -c $'gh_pr_view_cache\tother\tunknown\tother\tbypass-disabled' "$AIDEVOPS_GH_API_LOG" 2>/dev/null || true)
rest_cache_disabled_bypasses=$(grep -c $'rest_pr_view_cache\tother\tunknown\tother\tbypass-disabled' "$AIDEVOPS_GH_API_LOG" 2>/dev/null || true)
if [[ "$pr_view_stale_title" == "stale title" && "$pr_view_fresh_title" == "fresh title" && "$pr_view_disable_calls" == "2" && "$exact_cache_disabled_bypasses" == "1" && "$rest_cache_disabled_bypasses" == "1" ]]; then
	pass "AIDEVOPS_GH_PR_VIEW_CACHE_DISABLE bypasses exact-output and REST-object PR view caches"
else
	fail "AIDEVOPS_GH_PR_VIEW_CACHE_DISABLE bypasses exact-output and REST-object PR view caches" \
		"stale=${pr_view_stale_title} fresh=${pr_view_fresh_title} calls=${pr_view_disable_calls} exact_disabled=${exact_cache_disabled_bypasses} rest_disabled=${rest_cache_disabled_bypasses} GH_CALLS=$(cat "$GH_CALLS") API_LOG=$(cat "$AIDEVOPS_GH_API_LOG")"
fi
unset STUB_PR_VIEW_FIXTURE
unset AIDEVOPS_GH_PR_VIEW_CACHE AIDEVOPS_GH_PR_VIEW_CACHE_DIR AIDEVOPS_GH_PR_VIEW_CACHE_TTL

unset AIDEVOPS_GH_REST_FIRST_READS

# =============================================================================
# Test 28: gh_pr_list combines caller search and exact filter qualifiers
# =============================================================================
: >"$GH_CALLS"
: >"$GH_INFO_OUTPUT"
export STUB_RATE_LIMIT_REMAINING=0
export STUB_SEARCH_FIXTURE='{"items":[{"number":42,"state":"open","title":"Matching draft PR","html_url":"https://github.com/owner/repo/pull/42","draft":true,"assignees":[{"login":"bob"}],"labels":[{"name":"needs review"}],"pull_request":{"merged_at":null}}]}'

filtered_pr_number=$(gh_pr_list --repo "owner/repo" --state open --search "Resolves #42 in:body" \
	--assignee bob --label "needs review" --draft --json number --limit 5 --jq '.[0].number' 2>/dev/null || true)

if [[ "$filtered_pr_number" == "42" ]] && grep -qE '^api -i /search/issues\?' "$GH_CALLS" 2>/dev/null &&
	grep -q 'Resolves%20%2342%20in%3Abody' "$GH_CALLS" 2>/dev/null &&
	grep -q 'assignee%3Abob' "$GH_CALLS" 2>/dev/null && grep -q 'draft%3Atrue' "$GH_CALLS" 2>/dev/null &&
	grep -q 'label%3A%22needs%20review%22' "$GH_CALLS" 2>/dev/null &&
	! grep -q 'author%3A' "$GH_CALLS" 2>/dev/null &&
	! grep -qE '^(pr list|api /repos/owner/repo/pulls)' "$GH_CALLS" 2>/dev/null; then
	pass "gh_pr_list combines caller search and exact filters without an author qualifier"
else
	fail "gh_pr_list combines caller search and exact filters without an author qualifier" \
		"number=${filtered_pr_number} GH_CALLS=$(cat "$GH_CALLS") | INFO=$(cat "$GH_INFO_OUTPUT")"
fi

unset STUB_SEARCH_FIXTURE
export STUB_RATE_LIMIT_REMAINING=5000

