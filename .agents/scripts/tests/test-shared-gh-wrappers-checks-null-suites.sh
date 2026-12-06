#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

set -euo pipefail

SCRIPT_DIR_TEST="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPTS_DIR="$(cd "${SCRIPT_DIR_TEST}/.." && pwd)"
CHECKS_LIB="${SCRIPTS_DIR}/shared-gh-wrappers-checks.sh"

# shellcheck source=../shared-gh-wrappers-checks.sh
source "$CHECKS_LIB"

CHECK_SUITES_FIXTURE='{}'
# GH#40660: check-runs page served only when cancelled suites need resolving.
# The literal "API_ERROR" makes the stubbed read fail.
CHECK_RUNS_FIXTURE='{"check_runs":[]}'
# Each assertion changes the response for the same SHA. Exercise aggregation,
# not the persistent exact-head cache (covered by its dedicated cache suite).
export AIDEVOPS_GH_CHECK_STATUS_CACHE_DISABLE=1

_gh_checks_api_read() {
	local endpoint="$1"
	shift
	local jq_filter=""
	local fixture="$CHECK_SUITES_FIXTURE"

	case "$endpoint" in
	"repos/owner/repo/commits/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/check-suites") ;;
	"repos/owner/repo/commits/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/check-runs?per_page=100")
		[[ "$CHECK_RUNS_FIXTURE" != "API_ERROR" ]] || return 1
		fixture="$CHECK_RUNS_FIXTURE"
		;;
	*)
		printf 'FAIL: unexpected endpoint: %s\n' "$endpoint" >&2
		return 1
		;;
	esac

	while [[ "$#" -gt 0 ]]; do
		local arg="$1"
		case "$arg" in
		--jq)
			shift
			local filter_arg="$1"
			jq_filter="$filter_arg"
			;;
		esac
		if [[ "$#" -gt 0 ]]; then
			shift
		fi
	done

	if [[ -z "$jq_filter" ]]; then
		printf 'FAIL: missing jq filter\n' >&2
		return 1
	fi

	printf '%s\n' "$fixture" | jq -r "$jq_filter"
	return $?
}

assert_status() {
	local name="$1"
	local expected="$2"
	local fixture="$3"
	local runs_fixture='{"check_runs":[]}'
	if [[ "$#" -ge 4 ]]; then
		runs_fixture="$4"
	fi

	CHECK_SUITES_FIXTURE="$fixture"
	CHECK_RUNS_FIXTURE="$runs_fixture"
	local actual
	actual="$(gh_pr_check_status_rest "owner/repo" "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")"

	if [[ "$actual" != "$expected" ]]; then
		printf 'FAIL: %s expected %s, got %s\n' "$name" "$expected" "$actual" >&2
		return 1
	fi

	return 0
}

main() {
	assert_status "missing check_suites defaults to none" "none" '{}'
	assert_status "null check_suites defaults to none" "none" '{"check_suites":null}'
	assert_status "null queued app suites ignored when actions passed" "PASS" '{"check_suites":[{"app":{"slug":"github-actions"},"status":"completed","conclusion":"success"},{"app":{"slug":"coderabbitai"},"status":"queued","conclusion":null}]}'
	assert_status "all null suites mean no active checks" "none" '{"check_suites":[{"app":{"slug":"coderabbitai"},"status":"queued","conclusion":null}]}'
	assert_status "terminal failure still fails" "FAIL" '{"check_suites":[{"app":{"slug":"github-actions"},"status":"completed","conclusion":"success"},{"app":{"slug":"github-actions"},"status":"completed","conclusion":"failure"},{"app":{"slug":"coderabbitai"},"status":"queued","conclusion":null}]}'
	assert_status "in-progress null suite remains pending" "PENDING" '{"check_suites":[{"app":{"slug":"github-actions"},"status":"completed","conclusion":"success"},{"app":{"slug":"github-actions"},"status":"in_progress","conclusion":null}]}'

	# GH#40660: cancelled suites are resolved by newest named check run.
	local cancelled_suites='{"check_suites":[{"app":{"id":15368},"status":"completed","conclusion":"cancelled"},{"app":{"id":15368},"status":"completed","conclusion":"success"}]}'
	assert_status "superseded cancelled run with later same-name success passes" "PASS" "$cancelled_suites" \
		'{"check_runs":[{"name":"gate / review-bot-gate","conclusion":"cancelled","started_at":"2026-11-28T10:00:00Z","completed_at":"2026-11-28T10:01:00Z"},{"name":"gate / review-bot-gate","conclusion":"success","started_at":"2026-11-28T10:02:00Z","completed_at":"2026-11-28T10:05:00Z"},{"name":"lint","conclusion":"success","started_at":"2026-11-28T10:00:00Z","completed_at":"2026-11-28T10:03:00Z"}]}'
	assert_status "cancelled run hidden only by a different check still fails" "FAIL" "$cancelled_suites" \
		'{"check_runs":[{"name":"ci","conclusion":"cancelled","started_at":"2026-11-28T10:00:00Z","completed_at":"2026-11-28T10:01:00Z"},{"name":"labeler","conclusion":"success","started_at":"2026-11-28T10:02:00Z","completed_at":"2026-11-28T10:03:00Z"}]}'
	assert_status "same-name success from another app does not hide a cancellation" "FAIL" "$cancelled_suites" \
		'{"check_runs":[{"app":{"id":1},"name":"ci","conclusion":"cancelled","started_at":"2026-11-28T10:00:00Z","completed_at":"2026-11-28T10:01:00Z"},{"app":{"id":2},"name":"ci","conclusion":"success","started_at":"2026-11-28T10:02:00Z","completed_at":"2026-11-28T10:03:00Z"}]}'
	assert_status "lone cancelled suite still fails" "FAIL" '{"check_suites":[{"app":{"id":15368},"status":"completed","conclusion":"cancelled"}]}' \
		'{"check_runs":[{"name":"ci","conclusion":"cancelled","started_at":"2026-11-28T10:00:00Z","completed_at":"2026-11-28T10:01:00Z"}]}'
	assert_status "superseding run still in progress is pending" "PENDING" "$cancelled_suites" \
		'{"check_runs":[{"name":"ci","conclusion":"cancelled","started_at":"2026-11-28T10:00:00Z","completed_at":"2026-11-28T10:01:00Z"},{"name":"ci","conclusion":null,"started_at":"2026-11-28T10:02:00Z","completed_at":null}]}'
	# GH#41669: newest is the highest creation id, not the latest completion.
	assert_status "late-completing superseded failure does not override newer pass" "PASS" "$cancelled_suites" \
		'{"check_runs":[{"id":200,"name":"ci","conclusion":"success","started_at":"2026-11-28T10:05:00Z","completed_at":"2026-11-28T10:11:00Z"},{"id":100,"name":"ci","conclusion":"cancelled","started_at":"2026-11-28T10:04:00Z","completed_at":"2026-11-28T11:03:00Z"}]}'
	assert_status "check-runs read failure keeps cancelled suites failing" "FAIL" "$cancelled_suites" "API_ERROR"
	assert_status "real failure beside cancelled suite fails without check-runs read" "FAIL" '{"check_suites":[{"status":"completed","conclusion":"cancelled"},{"status":"completed","conclusion":"failure"}]}' "API_ERROR"

	printf 'PASS shared-gh-wrappers-checks null-conclusion suites ignored\n'
	return 0
}

main "$@"
