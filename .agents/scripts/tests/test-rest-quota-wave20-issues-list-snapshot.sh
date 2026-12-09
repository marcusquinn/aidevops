#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
#
# GH#42267 (Wave 20): verify the short-TTL open-issue list snapshot shares one
# REST read across intra-cycle callers, keeps query separation, expires on TTL,
# is bypassable, and is invalidated by local issue writes.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
SCRIPTS_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)" || exit 1

PASS=0
FAIL=0

assert_eq() {
	local name="$1" expected="$2" actual="$3"
	if [[ "$expected" == "$actual" ]]; then
		printf 'PASS: %s\n' "$name"
		PASS=$((PASS + 1))
	else
		printf 'FAIL: %s (expected=%q actual=%q)\n' "$name" "$expected" "$actual" >&2
		FAIL=$((FAIL + 1))
	fi
	return 0
}

TEMP_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/wave20-issues-snapshot.XXXXXX") || exit 1
trap 'rm -rf -- "$TEMP_ROOT"' EXIT

CALLS_FILE="${TEMP_ROOT}/calls"
: >"$CALLS_FILE"

# shellcheck source=/dev/null
source "${SCRIPTS_DIR}/shared-gh-wrappers-rest-read-semantics.sh"

# Stubs: count live REST reads instead of calling gh.
gh_record_call() { return 0; }
_rest_limit_array_json() { cat; return 0; }
_rest_api_call() {
	printf 'x\n' >>"$CALLS_FILE"
	printf '[{"number":1,"labels":[{"name":"status:available"}]},{"number":2,"pull_request":{}}]'
	return 0
}

calls() { wc -l <"$CALLS_FILE" | tr -d ' '; return 0; }

export AIDEVOPS_GH_ISSUE_LIST_SNAPSHOT_DIR="${TEMP_ROOT}/snap"
unset AIDEVOPS_GH_ISSUE_LIST_SNAPSHOT_DISABLE
export AIDEVOPS_GH_ISSUE_LIST_SNAPSHOT_TTL=45
Q="state=open&per_page=100"

# Disabled by default: every call is live.
unset AIDEVOPS_GH_ISSUE_LIST_SNAPSHOT
_rest_issue_list_collect_pages o/r "$Q" 100 100 >/dev/null
_rest_issue_list_collect_pages o/r "$Q" 100 100 >/dev/null
assert_eq "disabled: no sharing" "2" "$(calls)"

: >"$CALLS_FILE"
export AIDEVOPS_GH_ISSUE_LIST_SNAPSHOT=1
first="$(_rest_issue_list_collect_pages o/r "$Q" 100 100)"
second="$(_rest_issue_list_collect_pages o/r "$Q" 100 100)"
assert_eq "enabled: second read shares snapshot" "1" "$(calls)"
assert_eq "enabled: identical payload, PRs filtered" "$first" "$second"
assert_eq "enabled: PR entries excluded" "1" "$(printf '%s' "$second" | jq 'length')"

_rest_issue_list_collect_pages o/r "state=open&labels=status%3Aavailable&per_page=100" 100 100 >/dev/null
assert_eq "different query is a separate key" "2" "$(calls)"
_rest_issue_list_collect_pages o/other "$Q" 100 100 >/dev/null
assert_eq "different repo is a separate key" "3" "$(calls)"

AIDEVOPS_GH_ISSUE_LIST_SNAPSHOT_DISABLE=1 _rest_issue_list_collect_pages o/r "$Q" 100 100 >/dev/null
assert_eq "per-call bypass reads live" "4" "$(calls)"

_rest_issue_list_snapshot_invalidate o/r
_rest_issue_list_collect_pages o/r "$Q" 100 100 >/dev/null
assert_eq "write invalidation forces live read" "5" "$(calls)"
_rest_issue_list_collect_pages o/other "$Q" 100 100 >/dev/null
assert_eq "invalidation is repo-scoped" "5" "$(calls)"

# TTL expiry: age the snapshot file past the TTL.
snap="$(_rest_issue_list_snapshot_path o/r "$Q" 100 100)"
touch -t 200001010000 "$snap"
_rest_issue_list_collect_pages o/r "$Q" 100 100 >/dev/null
assert_eq "TTL expiry forces live read" "6" "$(calls)"

printf '\nResults: %d passed, %d failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]] || exit 1
exit 0
