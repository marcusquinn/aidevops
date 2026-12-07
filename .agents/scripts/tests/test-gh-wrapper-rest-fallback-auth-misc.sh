#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# test-gh-wrapper-rest-fallback-auth-misc.sh — App-token reads, collaborator permission memo, _rest_split_csv
#
# Module sourced by test-gh-wrapper-rest-fallback.sh (shares its stubs, pass/fail
# counters and sandbox). Not runnable standalone.

# Include guard: only run when sourced by the orchestrator.
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
	printf '%s is a module of test-gh-wrapper-rest-fallback.sh; run that instead.\n' "${0##*/}" >&2
	exit 0
fi

# =============================================================================
# Test 27: GitHub App auth routes REST-equivalent reads through app token
# =============================================================================
: >"$GH_CALLS"
: >"$GH_INFO_OUTPUT"
: >"$GH_APP_TOKEN_CALLS"
export AIDEVOPS_GITHUB_APP_CACHE_DIR="$TMP/app-cache"
export AIDEVOPS_GITHUB_APP_ENABLED=1
export AIDEVOPS_GITHUB_APP_ID=123
export AIDEVOPS_GITHUB_APP_INSTALLATION_ID=456
export AIDEVOPS_GITHUB_APP_REST_FIRST=1
_github_app_cache_token "456" "cached-app-token" "2099-01-01T00:00:00Z"

gh_issue_view 4243 --repo "owner/repo" --json number --jq '.number' >/dev/null 2>&1 || true

if grep -qE '^api /repos/owner/repo/issues/4243' "$GH_CALLS" 2>/dev/null &&
	! grep -qE '^issue view 4243' "$GH_CALLS" 2>/dev/null &&
	grep -q 'cached-app-token' "$GH_APP_TOKEN_CALLS" 2>/dev/null; then
	pass "GitHub App auth routes REST-equivalent issue view through app token"
else
	fail "GitHub App auth routes REST-equivalent issue view through app token" \
		"GH_CALLS=$(cat "$GH_CALLS") | TOKENS=$(cat "$GH_APP_TOKEN_CALLS")"
fi

: >"$GH_CALLS"
: >"$GH_APP_TOKEN_CALLS"
export STUB_COLLAB_PERMISSION=write
_AIDEVOPS_GH_COLLAB_PERMISSION_MEMO=""
collab_perm=""
_gh_collaborator_permission_lookup "owner/repo" "testuser" collab_perm 2>/dev/null || true
if [[ "$collab_perm" == "write" ]] &&
	grep -qE '^api -i /repos/owner/repo/collaborators/testuser/permission' "$GH_CALLS" 2>/dev/null &&
	grep -q 'cached-app-token' "$GH_APP_TOKEN_CALLS" 2>/dev/null; then
	pass "collaborator permission lookup uses GitHub App REST route when available"
else
	fail "collaborator permission lookup uses GitHub App REST route when available" \
		"perm=${collab_perm} GH_CALLS=$(cat "$GH_CALLS") | TOKENS=$(cat "$GH_APP_TOKEN_CALLS")"
fi

: >"$GH_CALLS"
: >"$GH_APP_TOKEN_CALLS"
export STUB_COLLAB_PERMISSION=admin
export STUB_COLLAB_APP_FAIL=1
_AIDEVOPS_GH_COLLAB_PERMISSION_MEMO=""
collab_perm=""
_gh_collaborator_permission_lookup "owner/repo" "testuser" collab_perm 2>/dev/null || true
if [[ "$collab_perm" == "admin" && "${AIDEVOPS_GH_COLLAB_PERMISSION_REASON:-}" == "gh-fallback-ok" ]] &&
	grep -q 'cached-app-token' "$GH_APP_TOKEN_CALLS" 2>/dev/null &&
	[[ "$(grep -cE '^api -i /repos/owner/repo/collaborators/testuser/permission' "$GH_CALLS")" -eq 2 ]]; then
	pass "collaborator permission retries with gh auth after GitHub App denial"
else
	fail "collaborator permission retries with gh auth after GitHub App denial" \
		"perm=${collab_perm} reason=${AIDEVOPS_GH_COLLAB_PERMISSION_REASON:-unset} GH_CALLS=$(cat "$GH_CALLS") | TOKENS=$(cat "$GH_APP_TOKEN_CALLS")"
fi
unset STUB_COLLAB_APP_FAIL

: >"$GH_CALLS"
: >"$GH_APP_TOKEN_CALLS"
export STUB_COLLAB_STATUS=404
_AIDEVOPS_GH_COLLAB_PERMISSION_MEMO=""
collab_perm=""
_gh_collaborator_permission_lookup "owner/repo" "outsider" collab_perm 2>/dev/null || true
if [[ "$collab_perm" == "none" && "${AIDEVOPS_GH_COLLAB_PERMISSION_HTTP:-}" == "404" ]] &&
	[[ "$(grep -cE '^api -i /repos/owner/repo/collaborators/outsider/permission' "$GH_CALLS")" -eq 1 ]]; then
	pass "GitHub App 404 remains a confirmed non-collaborator verdict"
else
	fail "GitHub App 404 remains a confirmed non-collaborator verdict" \
		"perm=${collab_perm} http=${AIDEVOPS_GH_COLLAB_PERMISSION_HTTP:-unset} GH_CALLS=$(cat "$GH_CALLS")"
fi
unset STUB_COLLAB_STATUS

: >"$GH_CALLS"
: >"$GH_APP_TOKEN_CALLS"
export STUB_COLLAB_APP_FAIL=1
export STUB_COLLAB_FAIL=1
_AIDEVOPS_GH_COLLAB_PERMISSION_MEMO=""
if ! _gh_collaborator_permission_lookup "owner/repo" "testuser" >/dev/null 2>&1 &&
	[[ "${AIDEVOPS_GH_COLLAB_PERMISSION_REASON:-}" == "app-and-gh-api-failure" ]] &&
	[[ "$(grep -cE '^api -i /repos/owner/repo/collaborators/testuser/permission' "$GH_CALLS")" -eq 2 ]]; then
	pass "collaborator permission fails closed when App and gh auth both fail"
else
	fail "collaborator permission fails closed when App and gh auth both fail" \
		"http=${AIDEVOPS_GH_COLLAB_PERMISSION_HTTP:-unset} reason=${AIDEVOPS_GH_COLLAB_PERMISSION_REASON:-unset} GH_CALLS=$(cat "$GH_CALLS")"
fi
unset STUB_COLLAB_APP_FAIL STUB_COLLAB_FAIL
export STUB_COLLAB_PERMISSION=write

unset AIDEVOPS_GITHUB_APP_ENABLED AIDEVOPS_GITHUB_APP_ID AIDEVOPS_GITHUB_APP_INSTALLATION_ID AIDEVOPS_GITHUB_APP_REST_FIRST

: >"$GH_CALLS"
: >"$GH_APP_TOKEN_CALLS"
_AIDEVOPS_GH_COLLAB_PERMISSION_MEMO=""
collab_perm=""
_gh_collaborator_permission_lookup "owner/repo" "testuser" collab_perm 2>/dev/null || true
if [[ "$collab_perm" == "write" ]] &&
	grep -qE '^api -i /repos/owner/repo/collaborators/testuser/permission' "$GH_CALLS" 2>/dev/null &&
	! grep -q 'cached-app-token' "$GH_APP_TOKEN_CALLS" 2>/dev/null; then
	pass "collaborator permission lookup falls back to normal gh auth when App auth is unavailable"
else
	fail "collaborator permission lookup falls back to normal gh auth when App auth is unavailable" \
		"perm=${collab_perm} GH_CALLS=$(cat "$GH_CALLS") | TOKENS=$(cat "$GH_APP_TOKEN_CALLS")"
fi

export STUB_COLLAB_PERMISSION=triage
_AIDEVOPS_GH_COLLAB_PERMISSION_MEMO=""
collab_perm=""
_gh_collaborator_permission_lookup "owner/repo" "testuser" collab_perm 2>/dev/null || true
if [[ "$collab_perm" == "triage" && "${AIDEVOPS_GH_COLLAB_PERMISSION_REASON:-}" == "ok" ]]; then
	pass "collaborator permission lookup accepts triage role"
else
	fail "collaborator permission lookup accepts triage role" \
		"perm=${collab_perm} reason=${AIDEVOPS_GH_COLLAB_PERMISSION_REASON:-unset}"
fi
export STUB_COLLAB_PERMISSION=write

export STUB_COLLAB_STATUS=404
_AIDEVOPS_GH_COLLAB_PERMISSION_MEMO=""
collab_perm=""
_gh_collaborator_permission_lookup "owner/repo" "outsider" collab_perm 2>/dev/null || true
if [[ "$collab_perm" == "none" && "${AIDEVOPS_GH_COLLAB_PERMISSION_HTTP:-}" == "404" ]]; then
	pass "collaborator permission lookup maps 404 to confirmed none"
else
	fail "collaborator permission lookup maps 404 to confirmed none" \
		"perm=${collab_perm} http=${AIDEVOPS_GH_COLLAB_PERMISSION_HTTP:-unset} reason=${AIDEVOPS_GH_COLLAB_PERMISSION_REASON:-unset}"
fi

export STUB_COLLAB_STATUS=403
export STUB_COLLAB_FAIL=1
_AIDEVOPS_GH_COLLAB_PERMISSION_MEMO=""
if ! _gh_collaborator_permission_lookup "owner/repo" "testuser" >/dev/null 2>&1 &&
	[[ "${AIDEVOPS_GH_COLLAB_PERMISSION_HTTP:-}" == "403" && "${AIDEVOPS_GH_COLLAB_PERMISSION_REASON:-}" == "api-failure" ]]; then
	pass "collaborator permission lookup keeps API failure distinct from none"
else
	fail "collaborator permission lookup keeps API failure distinct from none" \
		"http=${AIDEVOPS_GH_COLLAB_PERMISSION_HTTP:-unset} reason=${AIDEVOPS_GH_COLLAB_PERMISSION_REASON:-unset}"
fi
unset STUB_COLLAB_STATUS STUB_COLLAB_FAIL STUB_COLLAB_PERMISSION

STUB_COLLAB_RAW_RESPONSE_FILE="${TMP}/collab-spoof-response.txt"
printf '%s\n' 'HTTP/2.0 200 OK' '' '  "bio":"crafted \"permission\": \"admin\""' '  "permission":"write"' >"$STUB_COLLAB_RAW_RESPONSE_FILE"
export STUB_COLLAB_RAW_RESPONSE_FILE
_AIDEVOPS_GH_COLLAB_PERMISSION_MEMO=""
collab_perm=""
_gh_collaborator_permission_lookup "owner/repo" "testuser" collab_perm 2>/dev/null || true
if [[ "$collab_perm" == "write" ]]; then
	pass "collaborator permission fallback parser ignores nested spoof fields"
else
	fail "collaborator permission fallback parser ignores nested spoof fields" \
		"perm=${collab_perm} reason=${AIDEVOPS_GH_COLLAB_PERMISSION_REASON:-unset}"
fi
unset STUB_COLLAB_RAW_RESPONSE_FILE

# =============================================================================
# Test 39: _rest_split_csv suppresses early-close Broken pipe noise
# =============================================================================
long_csv=""
for i in $(seq 1 5000); do
	if [[ -z "$long_csv" ]]; then
		long_csv="token-${i}"
	else
		long_csv="${long_csv},token-${i}"
	fi
done

early_close_output=""
early_close_stderr=$({
	early_close_output=$(_rest_split_csv "$long_csv" | {
		IFS= read -r first_token || true
		printf '%s\n' "$first_token"
	})
	printf '%s\n' "$early_close_output" >"$TMP/early-close-output.log"
} 2>&1)

if [[ "$(cat "$TMP/early-close-output.log")" == "token-1" && "$early_close_stderr" != *"Broken pipe"* ]]; then
	pass "_rest_split_csv suppresses Broken pipe noise when consumers close early"
else
	fail "_rest_split_csv suppresses Broken pipe noise when consumers close early" \
		"stdout=$(cat "$TMP/early-close-output.log") stderr=${early_close_stderr}"
fi

