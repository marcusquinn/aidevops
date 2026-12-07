#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# test-gh-wrapper-rest-fallback.sh — t2574 / GH#20243 regression guard.
#
# Asserts that `gh issue *` and `gh pr create|comment|view|list` wrappers in shared-gh-wrappers.sh
# fall back to REST API (`gh api -X POST|PATCH /repos/...`) when:
#   1. the primary `gh issue *` / `gh pr create|comment|view|list` call fails, AND
#   2. `gh api rate_limit --jq .resources.graphql.remaining` returns <= 10.
#
# Production failure (2026-04-21 ~01:00 UTC on marcusquinn/aidevops):
#   GraphQL quota saturated to 0/5000; `gh issue create|edit|comment` all
#   returned HTTP 403 "rate limit exceeded"; `gh api /repos/...` REST
#   endpoints continued to work because the core REST budget (5000/hour)
#   is separate from GraphQL. Workers had no escape hatch — interactive
#   operators pivoted manually; dispatched workers crashed at step 1.
#
# t2579 addendum: gh_create_pr also hit GraphQL exhaustion during PR creation.
# Fix (t2580): extend REST fallback to gh_create_pr via _rest_pr_create.
#
# Fix (t2574): add _rest_should_fallback + _gh_issue_*_rest helpers
# in shared-gh-wrappers-rest-fallback.sh; wrap the 4 entry points
# (gh_create_issue, gh_issue_comment, gh_issue_edit_safe, set_issue_status)
# to retry via REST when primary fails and GraphQL is exhausted.
#
# Stub strategy: define `gh` as a shell function. Shell functions take
# precedence over PATH binaries, so the stub captures all `gh` invocations
# without PATH mutation. Sub-stubs (primary-fail, rate-limit-return) are
# controlled via env vars set per-test.

set -uo pipefail

# Keep the harness hermetic: production pulse sessions may export REST-first
# routing globally, but this test enables it only in the dedicated scenarios.
unset AIDEVOPS_GH_REST_FIRST_READS
unset AIDEVOPS_GH_FORCE_REST_READS
unset AIDEVOPS_GH_PR_VIEW_CACHE
unset AIDEVOPS_GH_PR_VIEW_CACHE_DIR
unset AIDEVOPS_GH_PR_VIEW_CACHE_TTL
unset AIDEVOPS_GH_PR_VIEW_CACHE_DISABLE
unset AIDEVOPS_GH_PR_LIST_CACHE_DIR
unset AIDEVOPS_GH_PR_LIST_CACHE_TTL
unset AIDEVOPS_GH_PR_LIST_CACHE_DISABLE
unset AIDEVOPS_GH_API_LOG

SCRIPT_DIR_TEST="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
SCRIPTS_DIR="$(cd "${SCRIPT_DIR_TEST}/.." && pwd)" || exit 1

if [[ -t 1 ]]; then
	TEST_GREEN=$'\033[0;32m'
	TEST_RED=$'\033[0;31m'
	TEST_BLUE=$'\033[0;34m'
	TEST_NC=$'\033[0m'
else
	TEST_GREEN="" TEST_RED="" TEST_BLUE="" TEST_NC=""
fi

TESTS_RUN=0
TESTS_FAILED=0

pass() {
	TESTS_RUN=$((TESTS_RUN + 1))
	printf '  %sPASS%s %s\n' "$TEST_GREEN" "$TEST_NC" "$1"
	return 0
}

fail() {
	TESTS_RUN=$((TESTS_RUN + 1))
	TESTS_FAILED=$((TESTS_FAILED + 1))
	printf '  %sFAIL%s %s\n' "$TEST_RED" "$TEST_NC" "$1"
	if [[ -n "${2:-}" ]]; then
		printf '       %s\n' "$2"
	fi
	return 0
}

# =============================================================================
# Sandbox
# =============================================================================
TMP=$(mktemp -d -t t2574.XXXXXX)
trap 'rm -rf "$TMP"' EXIT

GH_CALLS="${TMP}/gh_calls.log"
GH_INFO_OUTPUT="${TMP}/info_output.log"
GH_APP_TOKEN_CALLS="${TMP}/gh_app_token_calls.log"
export AIDEVOPS_GH_API_LOG="${TMP}/gh-api-calls.log"

# GH#39814: keep the operator's live GitHub admission state (governor pacing
# budget, secondary/primary cooldown, read ramp) out of this suite, so results
# never depend on real API pacing (observed as github-api-read-deferred).
mkdir -m 700 "${TMP}/gh-transport-state" "${TMP}/gh-cooldown-home"
export AIDEVOPS_GH_TRANSPORT_STATE_DIR="${TMP}/gh-transport-state"
export AIDEVOPS_GH_SECONDARY_COOLDOWN_HOME="${TMP}/gh-cooldown-home"
unset AIDEVOPS_GH_SECONDARY_COOLDOWN_FILE AIDEVOPS_GH_SECONDARY_COOLDOWN_EVENTS_FILE \
	AIDEVOPS_GH_READ_RAMP_STATE_FILE

# Configurable stub behaviour per test via env vars:
#   STUB_RATE_LIMIT_REMAINING  — what gh api rate_limit returns (default: 5000)
#   STUB_PRIMARY_FAIL          — 1 to make gh issue create/comment/edit fail
#   STUB_REST_FAIL             — 1 to make gh api -X POST|PATCH fail
# =============================================================================
print_info() { printf '[INFO] %s\n' "$*" >>"${GH_INFO_OUTPUT}"; return 0; }
print_warning() { return 0; }
print_error() { return 0; }
print_success() { return 0; }
log_verbose() { return 0; }
export -f print_info print_warning print_error print_success log_verbose

export AIDEVOPS_SESSION_ORIGIN=interactive
export AIDEVOPS_SESSION_USER=testuser

# Lock fallback threshold to 10 before source so boundary tests verify
# fallback-when-remaining-≤-threshold logic, not the production default.
export AIDEVOPS_GH_REST_FALLBACK_THRESHOLD=10
export AIDEVOPS_GH_REST_FALLBACK_DISABLE_CACHE=1

# shellcheck source=../shared-constants.sh
source "${SCRIPTS_DIR}/shared-constants.sh" >/dev/null 2>&1 || true

# Re-override print_* AFTER sourcing — shared-constants.sh defines its own
# that would otherwise shadow our capturing stubs.
# shellcheck disable=SC2317
print_info() { printf '[INFO] %s\n' "$*" >>"${GH_INFO_OUTPUT}"; return 0; }
export -f print_info

# Keep wrapper tests inside this shell so the gh() function stub below captures
# both primary and REST paths. The production timeout helper may use an external
# timeout binary, which cannot execute shell functions.
# shellcheck disable=SC2317
_gh_with_timeout() { shift; "$@"; return $?; }
export -f _gh_with_timeout

# Public-write privacy scanning has dedicated coverage. Keep this REST transport
# harness focused on fallback and post-create invariants instead of requiring
# every synthetic fixture to emulate repository visibility APIs.
# shellcheck disable=SC2317
_gh_guard_public_write_args() { return 0; }

# Post-source stubs. Shell functions beat PATH binaries.
_stub_jq_filter_arg() {
	local start_index="${1:-}"
	shift
	local args=("$@")
	local i="$start_index"
	local next=0
	while [[ $i -le ${#args[@]} ]]; do
		if [[ "${args[$((i - 1))]}" == "--jq" ]]; then
			next=$((i + 1))
			printf '%s\n' "${args[$((next - 1))]:-}"
			return 0
		fi
		i=$((i + 1))
	done
	printf '\n'
	return 0
}
_stub_gh_api_collaborator_permission() {
	local status="${STUB_COLLAB_STATUS:-200}"
	if [[ "${STUB_COLLAB_APP_FAIL:-0}" == "1" && "${GH_TOKEN:-}" == "cached-app-token" ]]; then
		printf 'HTTP/2.0 403 Forbidden\n\n{"message":"Forbidden"}\n'
		return 1
	fi
	if [[ "${STUB_COLLAB_FAIL:-0}" == "1" ]]; then
		printf 'HTTP/2.0 %s Forbidden\n\n{"message":"Forbidden"}\n' "$status"
		return 1
	fi
	if [[ "$status" == "404" ]]; then
		printf 'HTTP/2.0 404 Not Found\n\n{"message":"Not Found"}\n'
		return 1
	fi
	if [[ -n "${STUB_COLLAB_RAW_RESPONSE:-}" ]]; then
		printf '%s\n' "$STUB_COLLAB_RAW_RESPONSE"
		return 0
	fi
	if [[ -n "${STUB_COLLAB_RAW_RESPONSE_FILE:-}" ]]; then
		local raw_response_line=""
		while IFS= read -r raw_response_line || [[ -n "$raw_response_line" ]]; do
			printf '%s\n' "$raw_response_line"
		done <"$STUB_COLLAB_RAW_RESPONSE_FILE"
		return 0
	fi
	printf 'HTTP/2.0 %s OK\n\n{"permission":"%s"}\n' "$status" "${STUB_COLLAB_PERMISSION:-write}"
	return 0
}
_stub_print_fixture_with_jq() {
	local fixture="$1"
	local jq_filter="$2"
	local jq_mode="$3"
	if [[ -n "$jq_filter" ]]; then
		printf '%s\n' "$fixture" | jq "$jq_mode" "$jq_filter"
		return $?
	fi
	printf '%s\n' "$fixture"
	return 0
}
_stub_gh_api_issues_list() {
	local jq_filter=""
	local fixture='[{"number":22430,"state":"open","title":"Reduce GraphQL list-call pressure","html_url":"https://github.com/owner/repo/issues/22430","updated_at":"2026-05-02T17:52:48Z","labels":[{"name":"auto-dispatch"}],"assignees":[{"login":"worker"}],"user":{"login":"maintainer"}}]'
	fixture="${STUB_ISSUE_LIST_FIXTURE:-$fixture}"
	jq_filter="$(_stub_jq_filter_arg 3 "$@")"
	_stub_print_fixture_with_jq "$fixture" "$jq_filter" -c
	return $?
}
_stub_gh_api_pr_view() {
	local jq_filter=""
	local fixture='{"number":123,"title":"stub PR"}'
	fixture="${STUB_PR_VIEW_FIXTURE:-$fixture}"
	jq_filter="$(_stub_jq_filter_arg 3 "$@")"
	_stub_print_fixture_with_jq "$fixture" "$jq_filter" -r
	return $?
}
_stub_gh_api_pr_list() {
	local path="${1:-}"
	shift
	local jq_filter=""
	local fixture='[{"number":22337,"state":"open","merged_at":null,"html_url":"https://github.com/owner/repo/pull/22337","head":{"ref":"feature/auto-20260502-135611-gh22289"},"base":{"ref":"main"}},{"number":22343,"state":"open","merged_at":null,"html_url":"https://github.com/owner/repo/pull/22343","head":{"ref":"other"},"base":{"ref":"main"}}]'
	jq_filter="$(_stub_jq_filter_arg 3 api "$path" "$@")"
	fixture="${STUB_PR_LIST_FIXTURE:-$fixture}"
	if [[ "$path" == *"head=owner%3Afeature%2Fauto-20260502-135611-gh22289"* ]]; then
		fixture='[{"number":22337,"state":"open","merged_at":null,"html_url":"https://github.com/owner/repo/pull/22337","head":{"ref":"feature/auto-20260502-135611-gh22289"},"base":{"ref":"main"}}]'
	fi
	_stub_print_fixture_with_jq "$fixture" "$jq_filter" -c
	return $?
}
_stub_gh_api_search_issues() {
	local option="$1"
	local path="${2:-$1}"
	local fixture='{"items":[{"number":22430,"state":"open","title":"Reduce GraphQL list-call pressure"}]}'
	if [[ -n "${STUB_SEARCH_RAW_RESPONSE:-}" ]]; then
		printf '%s' "$STUB_SEARCH_RAW_RESPONSE"
		return 0
	fi
	if [[ "${STUB_SEARCH_PAGINATED:-0}" == "1" && "$path" == *"page=1" ]]; then
		fixture=$(jq -cn '{items: [range(1; 101) | {number: ., state: "open", title: "PR", user: {login: "alice"}, pull_request: {merged_at: null}}]}')
	elif [[ "${STUB_SEARCH_PAGINATED:-0}" == "1" && "$path" == *"page=2" ]]; then
		fixture=$(jq -cn '{items: [range(101; 151) | {number: ., state: "open", title: "PR", user: {login: "alice"}, pull_request: {merged_at: null}}]}')
	else
		fixture="${STUB_SEARCH_FIXTURE:-$fixture}"
	fi
	if [[ "$option" == "-i" ]]; then
		printf 'HTTP/2 200\r\nX-RateLimit-Remaining: 29\r\nX-RateLimit-Resource: search\r\nX-GitHub-Request-Id: SEARCH-REQ\r\n\r\n%s\n' "$fixture"
		return 0
	fi
	printf '%s\n' "$fixture"
	return 0
}
_stub_gh_api() {
	local subcommand="${1:-}"
	local path="${2:-}"
	local remaining="${STUB_RATE_LIMIT_REMAINING:-5000}"
	if [[ "$subcommand" == "repos/owner/repo/issues/9999" && -n "${STUB_PRIMARY_ERROR:-}" ]]; then
		printf 'origin:interactive\n'
		return 0
	fi
	if [[ "$subcommand $path" == "--method GET" ]]; then
		[[ "${STUB_RECOVERY_FAIL:-0}" != "1" ]] || return 1
		if [[ "${3:-}" == "repos/owner/repo/issues" ]]; then
			printf '%s\n' "${STUB_RECOVERY_ISSUES:-[[]]}"
		else
			printf '%s\n' "${STUB_RECOVERY_PR:-}"
		fi
		return 0
	fi
	if [[ "$subcommand" == "rate_limit" ]]; then
		printf '{"resources":{"graphql":{"remaining":'
		if [[ "$remaining" =~ ^[0-9]+$ ]]; then
			printf '%s' "$remaining"
		else
			printf '"%s"' "$remaining"
		fi
		printf ',"limit":5000}}}\n'
		return 0
	fi
	if [[ "$subcommand" == "user" ]]; then
		printf 'testuser\n'
		return 0
	fi
	if [[ "$subcommand" == "-i" && "$path" =~ ^/repos/[^/]+/[^/]+/collaborators/[^/]+/permission$ ]]; then
		_stub_gh_api_collaborator_permission
		return $?
	fi
	if [[ "$subcommand" =~ ^/repos/.+/issues/[0-9]+$ ]]; then
		[[ "${STUB_ISSUE_GET_FAIL:-0}" == "1" ]] && return 1
		local jq_filter=""
		local fixture='{"number":42,"state":"open","locked":false,"labels":[{"name":"bug"}],"assignees":[]}'
		fixture="${STUB_ISSUE_VIEW_FIXTURE:-$fixture}"
		jq_filter="$(_stub_jq_filter_arg 3 api "$@")"
		if [[ "$jq_filter" == *'startswith("origin:")'* ]]; then
			local origin_fixture='{"labels":[{"name":"origin:interactive"}]}'
			fixture="${STUB_CREATE_ORIGIN_FIXTURE:-$origin_fixture}"
		fi
		_stub_print_fixture_with_jq "$fixture" "$jq_filter" -r
		return $?
	fi
	if [[ "$subcommand" =~ ^/repos/[^/]+/[^/]+/issues\? ]]; then
		_stub_gh_api_issues_list api "$@"
		return $?
	fi
	if [[ "$subcommand" =~ ^/repos/[^/]+/[^/]+/pulls/[0-9]+$ ]]; then
		_stub_gh_api_pr_view api "$@"
		return $?
	fi
	if [[ "$subcommand" =~ ^/repos/[^/]+/[^/]+/pulls\? ]]; then
		_stub_gh_api_pr_list "$subcommand" "${@:2}"
		return $?
	fi
	if [[ "$subcommand" =~ ^/search/issues || ( "$subcommand" == "-i" && "$path" =~ ^/search/issues ) ]]; then
		_stub_gh_api_search_issues "$subcommand" "$path"
		return 0
	fi
	if [[ "$subcommand" =~ ^/repos/[^/]+/[^/]+$ ]]; then
		printf '%s\n' "${STUB_REPO_DEFAULT_BRANCH:-main}"
		return 0
	fi
	if [[ "$subcommand" == "-X" || "$subcommand" =~ ^-X ]]; then
		if [[ -n "${STUB_REST_FAIL_MATCH:-}" && "$*" == *"${STUB_REST_FAIL_MATCH}"* ]]; then
			printf 'REST stub matched phase failure\n' >&2
			return 1
		fi
		if [[ "${STUB_REST_FAIL:-0}" == "1" ]]; then
			printf 'REST stub forced failure\n' >&2
			return 1
		fi
		if [[ "$*" == '-X POST /repos/owner/repo/pulls '* && -n "${STUB_PRIMARY_ERROR:-}" ]]; then
			printf 'https://github.com/owner/repo/pull/9999\n'
			return 0
		fi
		printf 'https://github.com/owner/repo/issues/9999\n'
		return 0
	fi
	return 1
}
_stub_gh_issue() {
	local subcommand="${1:-}"
	if [[ "$subcommand" != "create" && "$subcommand" != "comment" && "$subcommand" != "edit" && "$subcommand" != "view" && "$subcommand" != "list" ]]; then
		return 1
	fi
	if [[ "${STUB_PRIMARY_FAIL:-0}" == "1" ]]; then
		printf '%s\n' "${STUB_PRIMARY_ERROR:-primary stub forced failure (rate limit)}" >&2
		return 1
	fi
	if [[ "$subcommand" == "create" ]]; then
		printf 'https://github.com/owner/repo/issues/9000\n'
	fi
	return 0
}
_stub_gh_pr() {
	local subcommand="${1:-}"
	if [[ "$subcommand" != "create" && "$subcommand" != "comment" && "$subcommand" != "view" && "$subcommand" != "list" ]]; then
		return 1
	fi
	if [[ "$subcommand" == "create" && "${STUB_PRIMARY_PARTIAL_URL:-0}" == "1" ]]; then
		printf 'https://github.com/owner/repo/pull/9100\n'
		return 1
	fi
	if [[ "${STUB_PRIMARY_FAIL:-0}" == "1" ]]; then
		printf '%s\n' "${STUB_PRIMARY_ERROR:-primary stub forced failure (rate limit)}" >&2
		return 1
	fi
	if [[ "$subcommand" == "create" ]]; then
		printf 'https://github.com/owner/repo/pull/9100\n'
	elif [[ "$subcommand" == "view" ]]; then
		if [[ -n "${STUB_PR_VIEW_STDOUT+x}" ]]; then
			printf '%s' "$STUB_PR_VIEW_STDOUT"
			return 0
		fi
		printf '{"number":9101}\n'
	elif [[ "$subcommand" == "list" ]]; then
		if [[ -n "${STUB_PR_LIST_STDOUT+x}" ]]; then
			printf '%s' "$STUB_PR_LIST_STDOUT"
			return 0
		fi
		printf '[]\n'
	fi
	return 0
}
gh() {
	local command="${1:-}"
	shift || true
	printf '%s\n' "$command${*:+ $*}" >>"${GH_CALLS}"
	[[ -n "${GH_TOKEN:-}" ]] && printf '%s\n' "$GH_TOKEN" >>"${GH_APP_TOKEN_CALLS}"

	if [[ "$command" == "api" ]]; then
		_stub_gh_api "$@"
		return $?
	fi
	if [[ "$command" == "issue" ]]; then
		_stub_gh_issue "$@"
		return $?
	fi
	if [[ "$command" == "pr" ]]; then
		_stub_gh_pr "$@"
		return $?
	fi

	# gh label create / gh pr ready / other - silent success
	return 0
}
export -f gh

# Deterministic origin reconciliation used only by the common gh_create_pr
# postcondition tests below. The state mutation remains inside the wrapper's
# command-substitution shell, matching production ordering before readback.
set_origin_label() {
	local pr_number="$1"
	local repo_slug="$2"
	local origin_name="$3"
	printf 'set-origin %s %s %s\n' "$pr_number" "$repo_slug" "$origin_name" >>"$GH_CALLS"
	if [[ "${STUB_SET_ORIGIN_FAIL:-0}" == "1" ]]; then
		printf 'GraphQL: API rate limit exceeded for test identity\n' >&2
		return 1
	fi
	STUB_CREATE_ORIGIN_FIXTURE=$(jq -cn --arg name "origin:${origin_name}" '{labels: [{name: $name}]}') || return 1
	export STUB_CREATE_ORIGIN_FIXTURE
	return 0
}
export -f set_origin_label

# Stub _rest_append_sig as a no-op to prevent gh-signature-helper.sh calls
# during tests. The helper queries the OpenCode SQLite session DB which can
# be slow or blocked when the DB is locked, causing the test to hang after
# the PR fallback cases (GH#22076). The test does not assert on signature
# footer content, so a no-op stub is safe for all existing assertions.
# shellcheck disable=SC2317
_rest_append_sig() { return 0; }
export -f _rest_append_sig

# Stub jq as a shell function so tests can toggle jq failures without hiding
# unrelated system utilities from PATH.
jq() {
	if [[ "${STUB_JQ_FAIL:-0}" == "1" ]]; then
		return 1
	fi
	command jq "$@"
	return $?
}
export -f jq

printf '%sRunning gh-wrapper REST fallback tests (t2574 / GH#20243)%s\n' \
	"$TEST_BLUE" "$TEST_NC"

# Test modules (sourced into this shell to share stubs and counters).
# shellcheck source=./test-gh-wrapper-rest-fallback-writes.sh
source "${SCRIPT_DIR_TEST}/test-gh-wrapper-rest-fallback-writes.sh"
# shellcheck source=./test-gh-wrapper-rest-fallback-reads.sh
source "${SCRIPT_DIR_TEST}/test-gh-wrapper-rest-fallback-reads.sh"
# shellcheck source=./test-gh-wrapper-rest-fallback-auth-misc.sh
source "${SCRIPT_DIR_TEST}/test-gh-wrapper-rest-fallback-auth-misc.sh"

# =============================================================================
# Summary
# =============================================================================
printf '\n'
if [[ $TESTS_FAILED -eq 0 ]]; then
	printf '%s%d/%d tests passed%s\n' "$TEST_GREEN" "$TESTS_RUN" "$TESTS_RUN" "$TEST_NC"
	exit 0
else
	printf '%s%d/%d tests failed%s\n' "$TEST_RED" "$TESTS_FAILED" "$TESTS_RUN" "$TEST_NC"
	exit 1
fi
