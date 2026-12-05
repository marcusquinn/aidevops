#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# Shared harness and gh stub for test-consolidation-dispatch
# Sourced by test-consolidation-dispatch.sh (not run directly).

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

# _write_gh_stub_binary: write the stubbed gh binary to TEST_ROOT/bin/gh.
# Requires TEST_ROOT to be set. Called by setup_gh_stub.
_write_gh_stub_binary() {
	if [[ -z "${TEST_ROOT:-}" ]]; then
		printf 'Error: TEST_ROOT is not set\n' >&2
		return 1
	fi
	mkdir -p "${TEST_ROOT}/bin"
	cat >"${TEST_ROOT}/bin/gh" <<'STUB'
#!/usr/bin/env bash
# Minimal `gh` stub for consolidation tests.
# Records the call line and returns canned output.
# bash 3.2 compatible — no ;;& fall-through.
printf '%s\n' "$*" >>"${GH_LOG:-/dev/null}"

# _stub_parse_args: scan argv for `--jq <filter>` and `--state <state>` and
# set the globals JQ and STATE (empty JQ / "open" STATE when absent). Sets
# globals directly rather than emitting text for eval: real jq filters contain
# quotes, pipes and parentheses that break an eval round-trip.
_stub_parse_args() {
	local prev="" arg
	JQ=""
	STATE="open"
	for arg in "$@"; do
		[[ "$prev" == "--jq" ]] && JQ="$arg"
		[[ "$prev" == "--state" ]] && STATE="$arg"
		prev="$arg"
	done
	return 0
}

# _stub_emit: print $1 raw or piped through `jq -r $2` if filter non-empty.
_stub_emit() {
	if [[ -n "$2" ]]; then printf '%s\n' "$1" | jq -r "$2"; else printf '%s\n' "$1"; fi
	return 0
}

case "${1:-}-${2:-}" in
issue-view)
	shift 2
	local_json=""
	while [[ $# -gt 0 ]]; do
		case "$1" in
		--json) local_json="$2"; shift 2 ;;
		--jq) shift 2 ;;
		*) shift ;;
		esac
	done
	case "$local_json" in
	title) printf '%s\n' "${GH_ISSUE_VIEW_TITLE:-Parent Title}" ;;
	body) printf '%s\n' "${GH_ISSUE_VIEW_BODY:-Parent body}" ;;
	labels) printf '%s\n' "${GH_ISSUE_VIEW_LABELS:-bug,tier:standard}" ;;
	state,labels,assignees)
		[[ "${GH_ISSUE_META_FAIL:-0}" == "1" ]] && exit 1
		if [[ -n "${GH_ISSUE_META_JSON:-}" ]]; then
			printf '%s\n' "$GH_ISSUE_META_JSON"
		else
			printf '%s\n' '{"state":"OPEN","labels":[],"assignees":[]}'
		fi
		;;
	state,closedAt)
		[[ "${GH_ISSUE_VIEW_STATE_FAIL:-0}" == "1" ]] && exit 1
		if [[ -n "${GH_ISSUE_VIEW_STATE_JSON:-}" ]]; then
			printf '%s\n' "$GH_ISSUE_VIEW_STATE_JSON"
		else
			printf '%s\n' '{"state":"CLOSED","closedAt":"2020-01-01T00:00:00Z"}'
		fi
		;;
	*) printf '\n' ;;
	esac
	;;
issue-list)
	if [[ "${GH_ISSUE_LIST_FAIL:-0}" == "1" ]]; then
		exit 1
	fi
	# t2144: --state dispatch so tests can fixture open and closed child
	# lists independently (grace-window regression tests).
	_stub_parse_args "$@"
	list_json="${GH_ISSUE_LIST_CHILD_JSON:-[]}"
	[[ "$STATE" == "closed" ]] && list_json="${GH_ISSUE_LIST_CHILD_CLOSED_JSON:-[]}"
	_stub_emit "$list_json" "$JQ"
	;;
pr-list)
	# t2161: drives off GH_PR_LIST_RESOLVING_JSON. Honours --jq if used
	# (current production caller does NOT — it pipes raw JSON through jq).
	_stub_parse_args "$@"
	_stub_emit "${GH_PR_LIST_RESOLVING_JSON:-[]}" "$JQ"
	;;
issue-create)
	if [[ -n "${GH_ISSUE_CREATE_ERROR:-}" ]]; then
		printf '%s\n' "$GH_ISSUE_CREATE_ERROR" >&2
		exit 1
	fi
	printf '%s\n' "${GH_ISSUE_CREATE_URL:-https://github.com/owner/repo/issues/999}"
	;;
api-user) printf '%s\n' "${GH_SELF_LOGIN:-testuser}" ;;
api-graphql)
	[[ "${GH_GRAPH_FAIL:-0}" == "1" ]] && exit 1
	_stub_parse_args "$@"
	graph_json=$(jq -n --argjson count "${GH_GRAPH_BLOCKED_BY:-0}" '{data:{repository:{issue:{blocking:{totalCount:0},blockedBy:{totalCount:$count},subIssues:{totalCount:0},parent:null}}}}')
	_stub_emit "${GH_GRAPH_JSON:-$graph_json}" "$JQ"
	;;
api-*)
	# Lock-marker reads carry a jq filter naming the consolidation-lock
	# marker; they must see no competing runner rather than the comments.
	_stub_parse_args "$@"
	if [[ "$2" == *'/issues?state=open&per_page=100' ]]; then
		[[ "${GH_OPEN_ISSUES_FAIL:-0}" == "1" ]] && exit 1
		printf '%s\n' "${GH_OPEN_ISSUES_JSON:-[]}"
	elif [[ "$JQ" == *consolidation-lock* ]]; then
		_stub_emit "${GH_LOCK_MARKERS_JSON:-[]}" "$JQ"
	else
		printf '%s\n' "${GH_API_COMMENTS_JSON:-[]}"
	fi
	;;
issue-comment)
	while [[ $# -gt 0 ]]; do
		if [[ "$1" == --body ]]; then
			printf '%s' "$2" >"${GH_LOG}.receipt"
			break
		fi
		shift
	done
	;;
issue-edit | label-create) ;;
*) printf 'gh stub: unhandled: %s\n' "$*" >&2 ;;
esac
exit 0
STUB
	chmod +x "${TEST_ROOT}/bin/gh"
	return 0
}

# _setup_gh_stub_globals: export PATH and pulse-triage globals, then source the script.
# Requires TEST_ROOT and GH_LOG to be set. Called by setup_gh_stub.
_setup_gh_stub_globals() {
	if [[ -z "${TEST_ROOT:-}" ]]; then
		printf 'Error: TEST_ROOT is not set\n' >&2
		return 1
	fi
	export PATH="${TEST_ROOT}/bin:${PATH}"
	export GH_LOG
	export LOGFILE="${TEST_ROOT}/pulse.log"
	: >"$LOGFILE"

	# Minimal globals expected by pulse-triage.sh
	export TRIAGE_CACHE_DIR="${TEST_ROOT}/triage-cache"
	mkdir -p "$TRIAGE_CACHE_DIR"
	export ISSUE_CONSOLIDATION_COMMENT_MIN_CHARS=50
	export ISSUE_CONSOLIDATION_COMMENT_THRESHOLD=2
	export REPOS_JSON="${TEST_ROOT}/repos.json"
	printf '{"initialized_repos": []}\n' >"$REPOS_JSON"
	# Tests never sleep during the lock tiebreak re-check.
	export CONSOLIDATION_LOCK_TIEBREAK_WAIT_SEC=0

	# Source pulse-triage.sh in isolation — it's intended to be sourced
	# from pulse-wrapper.sh but the consolidation helpers are self-contained.
	# shellcheck disable=SC1091
	source "${REPO_ROOT}/.agents/scripts/pulse-triage.sh"
	# GH#40722: the fake gh serves no events endpoint, so the shared hold guard
	# would fail closed; it is covered by test-permission-grant-verification.sh.
	_consolidation_defers_for_permission_hold() { return 1; }

	# t2144: stub the gh_create_issue wrapper (defined in shared-constants.sh,
	# not sourced here) so _create_consolidation_child_issue actually reaches
	# the stubbed `gh issue create` on PATH. Without this, the wrapper is
	# undefined and the dispatch path silently fails — which has been a
	# pre-existing test flake since t2115 introduced the wrapper. Mirrors
	# the stub in tests/test-gh-wrapper-guard.sh.
	gh_create_issue() {
		gh issue create "$@"
		return $?
	}
	gh_issue_comment() {
		gh issue comment "$@"
		return $?
	}
	gh_issue_list() {
		gh issue list "$@"
		return $?
	}
	gh_pr_list() {
		gh pr list "$@"
		return $?
	}
	repo_allows_pulse_write_actions() {
		local repo_slug="$1"
		case "$repo_slug" in
		owner/repo | marcusquinn/aidevops) return 0 ;;
		*) return 1 ;;
		esac
	}
	return 0
}

# Create a stubbed `gh` binary on PATH. Canned responses are driven by
# environment variables set per test:
#   GH_ISSUE_VIEW_TITLE — string returned by `gh issue view --json title --jq .title`
#   GH_ISSUE_VIEW_BODY — string for body
#   GH_ISSUE_VIEW_LABELS — CSV returned by `--json labels --jq '[.labels[].name] | join(",")'`
#   GH_API_COMMENTS_JSON — raw JSON returned by `gh api .../comments`
#   GH_ISSUE_LIST_CHILD_JSON — JSON array used for dedup lookups
#   GH_ISSUE_CREATE_URL — URL echoed by `gh issue create` on success
setup_gh_stub() {
	TEST_ROOT=$(mktemp -d -t t1982-consol.XXXXXX)
	GH_LOG="${TEST_ROOT}/gh.log"
	: >"$GH_LOG"
	_write_gh_stub_binary
	_setup_gh_stub_globals
	return 0
}

teardown_gh_stub() {
	if [[ -n "$TEST_ROOT" && -d "$TEST_ROOT" ]]; then
		rm -rf "$TEST_ROOT"
	fi
	TEST_ROOT=""
	GH_LOG=""
	unset GH_ISSUE_VIEW_TITLE GH_ISSUE_VIEW_BODY GH_ISSUE_VIEW_LABELS GH_ISSUE_VIEW_STATE_JSON GH_ISSUE_VIEW_STATE_FAIL GH_ISSUE_META_JSON
	unset GH_API_COMMENTS_JSON GH_ISSUE_LIST_CHILD_JSON GH_ISSUE_LIST_CHILD_CLOSED_JSON GH_ISSUE_CREATE_URL
	unset GH_ISSUE_LIST_FAIL
	unset GH_OPEN_ISSUES_JSON GH_OPEN_ISSUES_FAIL GH_GRAPH_FAIL GH_GRAPH_BLOCKED_BY GH_GRAPH_JSON
	unset GH_ISSUE_META_FAIL
	unset GH_PR_LIST_RESOLVING_JSON
	unset GH_ISSUE_CREATE_ERROR _CONSOLIDATION_SOURCE_FINGERPRINT
	unset CONSOLIDATION_RECENT_CLOSE_GRACE_MIN
	return 0
}
