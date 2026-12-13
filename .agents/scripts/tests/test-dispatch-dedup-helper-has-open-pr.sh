#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit
HELPER_SCRIPT="${SCRIPT_DIR}/../dispatch-dedup-helper.sh"

readonly TEST_RED='\033[0;31m'
readonly TEST_GREEN='\033[0;32m'
readonly TEST_RESET='\033[0m'

TESTS_RUN=0
TESTS_FAILED=0

TEST_ROOT=""
GH_FIXTURE_FILE=""
GH_PR_VIEW_FIXTURE_FILE=""
GH_GRAPHQL_CALL_LOG=""
SNAPSHOT_DIAG_LOG=""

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

# GH#18644: extracted from setup_test_env so the latter stays under the
# 100-line function complexity gate. The stub handles `gh pr list` (by
# repo/state/search key) and `gh pr view` (by PR number + json field).
_write_gh_stub() {
	local stub_path="$1"
	cat >"$stub_path" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

	# Response-metered GraphQL replacements for the two rich native PR-list shapes.
if [[ "${1:-}" == "api" && "${2:-}" == "graphql" ]]; then
	query_text=""
	query_string=""
	query_owner=""
	query_name=""
	query_number=""
	query_cursor=""
	shift 2
	for argument in "$@"; do
		case "$argument" in
		query=*) query_text="${argument#query=}" ;;
		queryString=*) query_string="${argument#queryString=}" ;;
		owner=*) query_owner="${argument#owner=}" ;;
		name=*) query_name="${argument#name=}" ;;
		number=*) query_number="${argument#number=}" ;;
		cursor=*) query_cursor="${argument#cursor=}" ;;
		esac
	done
	if [[ -n "${GH_GRAPHQL_CALL_LOG:-}" ]]; then
		printf '%s|%s|%s\n' \
			"${AIDEVOPS_GH_GRAPHQL_COST_FROM_RESPONSE:-}" \
			"${AIDEVOPS_GH_ROUTE_DECISION:-}" \
			"$query_text" >>"$GH_GRAPHQL_CALL_LOG"
	fi
	graphql_cost="2"
	if [[ "${GH_GRAPHQL_MISSING_COST:-0}" == "1" || "${GH_PR_LIST_FAIL:-0}" == "1" ]]; then
		graphql_cost="null"
	fi
	if [[ -n "${GH_CALL_LOG:-}" ]]; then
		printf 'graphql|%s|%s\n' "${AIDEVOPS_GH_ROUTE_DECISION:-}" "$graphql_cost" >>"$GH_CALL_LOG"
	fi
	if [[ "${GH_PR_LIST_FAIL:-0}" == "1" ]]; then
		exit "${GH_PR_LIST_FAIL_RC:-1}"
	fi
EOF
	_append_gh_stub_search "$stub_path"
	_append_gh_stub_graphql_tail "$stub_path"
	_append_gh_stub_native_reads "$stub_path"
	_append_gh_stub_view "$stub_path"
	chmod +x "$stub_path"
	return 0
}

_append_gh_stub_search() {
	local stub_path="$1"
	cat >>"$stub_path" <<'EOF'
	if [[ "$query_text" == *"search(type: ISSUE"* ]]; then
		local_repo="${query_string#repo:}"
		local_repo="${local_repo%% *}"
		local_search=""
		if [[ "$query_string" =~ \#([0-9]+) ]]; then
			local_search="#${BASH_REMATCH[1]}"
		fi
		fixture_payload="[]"
		compound_key="${local_repo}|open|${local_search}"
		while IFS= read -r line; do
			[[ -n "$line" ]] || continue
			fixture_key="${line%|*}"
			if [[ "$fixture_key" == "$compound_key" ]]; then
				fixture_payload="${line##*|}"
				break
			fi
		done <"${GH_FIXTURE_FILE}"
		# Like GitHub, derive closing references from body keywords unless the
		# fixture supplies them; PRs are same-repository unless stated (GH#38124).
		jq -cn --argjson nodes "$fixture_payload" --argjson cost "$graphql_cost" --arg repo "$local_repo" '
			($repo | split("/")) as $slug |
			def closing_refs($body):
				[($body // "") | scan("(?i)(?:^|[^a-z0-9_])(?:close[sd]?|fix(?:e[sd])?|resolve[sd]?)[ \\t]+#([1-9][0-9]*)") |
					.[0] | tonumber] | unique |
				map({number: ., repository: {name: $slug[1], owner: {login: $slug[0]}}});
			{
				data: {
					search: {
						nodes: ($nodes | map(. as $pr | {
							__typename: "PullRequest",
							number: $pr.number,
							title: ($pr.title // null), body: ($pr.body // null),
							isDraft: ($pr.isDraft // false),
							reviewDecision: ($pr.reviewDecision // null),
							mergeStateStatus: ($pr.mergeStateStatus // null),
							mergeable: ($pr.mergeable // null),
							changedFiles: $pr.changedFiles,
							isCrossRepository: ($pr.isCrossRepository // false),
							headRefName: ($pr.headRefName // ""),
							createdAt: ($pr.createdAt // null), author: ($pr.author // null),
							closingIssuesReferences: {nodes: ($pr.closingIssuesReferences // closing_refs($pr.body))},
							files: {
								nodes: ($pr.files // []),
								pageInfo: {hasNextPage: ($pr.filesHasNextPage // false)}
							},
							labels: {
								nodes: ($pr.labels // []),
								pageInfo: {hasNextPage: ($pr.labelsHasNextPage // false)}
							}
						}))
					},
					rateLimit: {cost: $cost}
				}
			}'
		exit 0
	fi
EOF
	return 0
}

_append_gh_stub_graphql_tail() {
	local stub_path="$1"
	cat >>"$stub_path" <<'EOF'
	# GH#42832: rich open-PR snapshot read (one per canonical generation).
	if [[ "$query_text" == *"pullRequests(first: 20"* ]]; then
		jq -cn --argjson nodes "${GH_OPEN_SNAPSHOT_NODES:-[]}" --argjson cost "$graphql_cost" \
			'{data:{repository:{pullRequests:{pageInfo:{hasNextPage:false},nodes:$nodes}},rateLimit:{cost:$cost}}}'
		exit 0
	fi
	if [[ "$query_text" == *"commits(first: 100, after:"* ]]; then
		if [[ "${GH_COMMIT_DENIAL_PAGE:-0}" == 1 ]]; then
			printf '%s\n' '{"errors":[{"type":"FORBIDDEN","message":"private diagnostic must not escape","path":["repository","pullRequest","commits","nodes",0]}]}'
			exit 1
		fi
		page_json="${GH_OPEN_COMMIT_PAGE_JSON:-}"
		[[ -n "$page_json" ]] || page_json='{"commits":[],"hasNextPage":false,"endCursor":null}'
		jq -cn --argjson page "$page_json" --argjson cost "$graphql_cost" '
			{data:{repository:{pullRequest:{commits:{
				nodes:[($page.commits // [])[] | {commit:{messageHeadline:(.messageHeadline // "")}}],
				pageInfo:{hasNextPage:($page.hasNextPage // false),endCursor:($page.endCursor // null)}
			}}},rateLimit:{cost:$cost}}}'
		exit 0
	fi
	if [[ "$query_text" == *"commits(first: 100)"* ]]; then
		if [[ "${GH_COMMIT_DENIAL:-0}" == 1 ]]; then
			printf '%s\n' '{"data":{"repository":{"pullRequests":{"nodes":[{"number":99,"commits":{"nodes":[null]}}]}},"rateLimit":{"cost":1}},"errors":[{"type":"FORBIDDEN","message":"private diagnostic must not escape","path":["repository","pullRequests","nodes",0,"commits","nodes",0]}]}'
			exit "${GH_COMMIT_DENIAL_RC:-1}"
		fi
		jq -cn --argjson nodes "${GH_OPEN_COMMITS_JSON:-[]}" --argjson cost "$graphql_cost" '
			{
				data: {
					repository: {
						pullRequests: {
							nodes: ($nodes | map(. as $pr | {
								number: $pr.number,
								title: ($pr.title // null),
								isDraft: ($pr.isDraft // false),
								changedFiles: $pr.changedFiles,
								files: ($pr | if has("files") then {nodes: .files, pageInfo: {hasNextPage: (.filesHasNextPage // false)}} else null end),
								commits: {
									nodes: [($pr.commits // [])[] | {commit: {messageHeadline: (.messageHeadline // "")}}],
									pageInfo: {
										hasNextPage: ($pr.hasNextPage // false),
										endCursor: ($pr.endCursor // null)
									}
								}
							}))
						}
					},
					rateLimit: {cost: $cost}
				}
			}'
		exit 0
	fi

	printf 'unsupported GraphQL query in test stub for %s/%s\n' "$query_owner" "$query_name" >&2
	exit 1
fi
EOF
	return 0
}

_append_gh_stub_native_reads() {
	local stub_path="$1"
	cat >>"$stub_path" <<'EOF'
# gh api repos/R/issues/N/events — returns GH_ISSUE_EVENTS_JSON (GH#33071).
if [[ "${1:-}" == "api" ]]; then
	events_path=""
	events_jq="."
	shift
	while [[ $# -gt 0 ]]; do
		case "$1" in
		--jq) events_jq="${2:-.}"; shift 2 ;;
		--paginate | --slurp) shift ;;
		*) events_path="$1"; shift ;;
		esac
	done
	if [[ "$events_path" =~ ^repos/[^/]+/[^/]+/issues/[0-9]+/comments ]]; then
		[[ -n "${GH_ISSUE_COMMENTS_JSON:-}" ]] || exit 1
		printf '%s' "$GH_ISSUE_COMMENTS_JSON"; exit 0
	fi
	if [[ "$events_path" =~ ^repos/[^/]+/[^/]+/issues/[0-9]+/events ]]; then
		[[ "${GH_ISSUE_EVENTS_FAIL:-0}" == "1" ]] && exit 1
		printf '%s' "${GH_ISSUE_EVENTS_JSON:-[]}" | jq -r "$events_jq"
		exit 0
	fi
	printf 'unsupported gh api path in test stub: %s\n' "$events_path" >&2
	exit 1
fi

# gh pr list — returns fixture JSON for (repo, state, search) lookup.
if [[ "${1:-}" == "pr" && "${2:-}" == "list" ]]; then
	local_repo=""
	local_state=""
	local_search=""
	shift 2
	while [[ $# -gt 0 ]]; do
		case "$1" in
		--repo) local_repo="${2:-}"; shift 2 ;;
		--state) local_state="${2:-}"; shift 2 ;;
		--search) local_search="${2:-}"; shift 2 ;;
		*) shift ;;
		esac
	done
	if [[ -n "${GH_CALL_LOG:-}" ]]; then
		printf 'pr-list|%s|unknown\n' "$local_state" >>"$GH_CALL_LOG"
	fi
	if [[ "${GH_PR_LIST_FAIL:-0}" == "1" ]]; then
		exit "${GH_PR_LIST_FAIL_RC:-1}"
	fi
	if [[ -z "$local_repo" || -z "$local_state" || -z "$local_search" ]]; then
		printf '[]\n'
		exit 0
	fi
	compound_key="${local_repo}|${local_state}|${local_search}"
	while IFS= read -r line; do
		[[ -n "$line" ]] || continue
		fixture_key="${line%|*}"
		fixture_payload="${line##*|}"
		if [[ "$fixture_key" == "$compound_key" ]]; then
			printf '%s\n' "$fixture_payload"
			exit 0
		fi
	done <"${GH_FIXTURE_FILE}"
	printf '[]\n'
	exit 0
fi
EOF
	return 0
}

_append_gh_stub_view() {
	local stub_path="$1"
	cat >>"$stub_path" <<'EOF'
# gh pr view <number> --repo R --json body|title --jq '.body|.title'
# Fixture line format: "<pr_number>|<field>|<payload>". Payload may
# contain '|' — we split on the first two delimiters only.
if [[ "${1:-}" == "pr" && "${2:-}" == "view" ]]; then
	pr_num="${3:-}"
	field=""
	shift 3 2>/dev/null || true
	while [[ $# -gt 0 ]]; do
		case "$1" in
		--json) field="${2:-}"; shift 2 ;;
		--jq) shift 2 ;;
		--repo) shift 2 ;;
		*) shift ;;
		esac
	done
	[[ -z "$pr_num" || -z "$field" ]] && exit 1
	if [[ -f "${GH_PR_VIEW_FIXTURE_FILE}" ]]; then
		while IFS= read -r line; do
			[[ -n "$line" ]] || continue
			fixture_pr="${line%%|*}"
			rest="${line#*|}"
			fixture_field="${rest%%|*}"
			fixture_payload="${rest#*|}"
			if [[ "$fixture_pr" == "$pr_num" && "$fixture_field" == "$field" ]]; then
				printf '%s\n' "$fixture_payload"
				exit 0
			fi
		done <"${GH_PR_VIEW_FIXTURE_FILE}"
	fi
	printf '\n'
	exit 0
fi

printf 'unsupported gh invocation in test stub: %s\n' "$*" >&2
exit 1
EOF
	return 0
}

setup_test_env() {
	TEST_ROOT=$(mktemp -d)
	GH_FIXTURE_FILE="${TEST_ROOT}/gh-pr-list-fixtures.txt"
	GH_PR_VIEW_FIXTURE_FILE="${TEST_ROOT}/gh-pr-view-fixtures.txt"
	GH_GRAPHQL_CALL_LOG="${TEST_ROOT}/gh-graphql-calls.log"

	mkdir -p "${TEST_ROOT}/bin"
	export PATH="${TEST_ROOT}/bin:${PATH}"
	export GH_FIXTURE_FILE
	export GH_PR_VIEW_FIXTURE_FILE
	export GH_GRAPHQL_CALL_LOG
	export AIDEVOPS_DDPR_LOOKUP_RETRY_DELAY=0
	export AIDEVOPS_DDPR_PERMISSION_CACHE_DIR="${TEST_ROOT}/permission-cache"
	export AIDEVOPS_GH_SECONDARY_COOLDOWN_FILE="${TEST_ROOT}/gh-secondary-cooldown.json"
	export AIDEVOPS_GH_SECONDARY_COOLDOWN_EVENTS_FILE="${TEST_ROOT}/gh-cooldown-events.jsonl"
	export AIDEVOPS_GH_READ_RAMP_STATE_FILE="${TEST_ROOT}/gh-read-ramp-state.tsv"

	_write_gh_stub "${TEST_ROOT}/bin/gh"

	printf '' >"${GH_FIXTURE_FILE}"
	printf '' >"${GH_PR_VIEW_FIXTURE_FILE}"
	printf '' >"${GH_GRAPHQL_CALL_LOG}"
	return 0
}

teardown_test_env() {
	if [[ -n "$TEST_ROOT" && -d "$TEST_ROOT" ]]; then
		rm -rf "$TEST_ROOT"
	fi
	unset AIDEVOPS_GH_SECONDARY_COOLDOWN_FILE AIDEVOPS_GH_SECONDARY_COOLDOWN_EVENTS_FILE \
		AIDEVOPS_GH_READ_RAMP_STATE_FILE
	return 0
}

set_gh_fixtures() {
	local fixtures="$1"
	printf '%s\n' "$fixtures" >"${GH_FIXTURE_FILE}"
	return 0
}

set_gh_pr_view_fixtures() {
	local fixtures="$1"
	printf '%s\n' "$fixtures" >"${GH_PR_VIEW_FIXTURE_FILE}"
	return 0
}

test_has_open_pr_detects_closing_keyword() {
	# Check 2 (body search): fetch up to 20 PRs with "#N in:body" and
	# filter locally. Body is included in the pr list JSON; no gh pr view call.
	set_gh_fixtures 'marcusquinn/aidevops|merged|#4527 in:body|[{"number":1145,"body":"Closes #4527. Implements the fix."}]'

	local output=""
	if output=$("$HELPER_SCRIPT" has-open-pr 4527 marcusquinn/aidevops 't4527: prevent duplicate dispatch'); then
		case "$output" in
		*'merged PR #1145 references issue #4527 via keyword'*)
			print_result "has-open-pr detects merged PR via closing keyword" 0
			return 0
			;;
		esac
		print_result "has-open-pr detects merged PR via closing keyword" 1 "Unexpected output: ${output}"
		return 0
	fi

	print_result "has-open-pr detects merged PR via closing keyword" 1 "Expected merged PR evidence for issue #4527"
	return 0
}

test_has_open_pr_detects_task_id_fallback() {
	# Check 3 (task-id title match) now requires the merged PR body to
	# contain a closing-keyword reference to our specific issue number.
	# Bare "#NNN" body references are no longer sufficient (GH#18641).
	# Body must be included in the pr list JSON (no separate gh pr view call).
	set_gh_fixtures 'marcusquinn/aidevops|merged|t063.1 in:title|[{"number":1059,"body":"Closes #9999. The webapp duplicate-dispatch guard."}]'

	local output=""
	if output=$("$HELPER_SCRIPT" has-open-pr 9999 marcusquinn/aidevops 't063.1: fix webapp duplicate PR dispatch'); then
		case "$output" in
		*'merged PR #1059 found by task id t063.1 in title'*)
			print_result "has-open-pr detects merged PR via task-id fallback" 0
			return 0
			;;
		esac
		print_result "has-open-pr detects merged PR via task-id fallback" 1 "Unexpected output: ${output}"
		return 0
	fi

	print_result "has-open-pr detects merged PR via task-id fallback" 1 "Expected merged PR evidence via task-id fallback"
	return 0
}

test_has_open_pr_detects_response_metered_commit_reference() {
	local output=""
	export GH_OPEN_COMMITS_JSON='[{"number":1060,"title":"Implement exact quota attribution","isDraft":false,"commits":[{"messageHeadline":"Fixes #10000 with response-owned cost"}]}]'
	printf '' >"$GH_GRAPHQL_CALL_LOG"

	if output=$("$HELPER_SCRIPT" has-open-pr 10000 marcusquinn/aidevops 't10000: exact quota attribution'); then
		unset GH_OPEN_COMMITS_JSON
		if [[ "$output" == *"open PR #1060 has commits targeting issue #10000"* ]] && \
			grep -qF '1|dispatch-dedup-open-commits-exact-cost|' "$GH_GRAPHQL_CALL_LOG" && \
			grep -qF 'rateLimit { cost }' "$GH_GRAPHQL_CALL_LOG"; then
			print_result "has-open-pr meters open-commit GraphQL from its response" 0
			return 0
		fi
		print_result "has-open-pr meters open-commit GraphQL from its response" 1 \
			"output=${output}"
		return 0
	fi

	unset GH_OPEN_COMMITS_JSON
	print_result "has-open-pr meters open-commit GraphQL from its response" 1 \
		"Expected commit evidence for issue #10000"
	return 0
}

test_has_open_pr_paginates_only_oversized_pr_commit_evidence() {
	local output=""
	export GH_OPEN_COMMITS_JSON='[
		{"number":1062,"title":"Unrelated oversized PR","isDraft":false,"commits":[{"messageHeadline":"ordinary first page"}],"hasNextPage":true,"endCursor":"cursor-100"},
		{"number":1063,"title":"Other complete PR","isDraft":false,"commits":[{"messageHeadline":"ordinary complete commit"}]}
	]'
	export GH_OPEN_COMMIT_PAGE_JSON='{"commits":[{"messageHeadline":"Fixes #10002 on a later page"}],"hasNextPage":false,"endCursor":null}'
	printf '' >"$GH_GRAPHQL_CALL_LOG"

	if output=$("$HELPER_SCRIPT" has-open-pr 10002 marcusquinn/aidevops 't10002: bounded commit pagination'); then
		unset GH_OPEN_COMMITS_JSON GH_OPEN_COMMIT_PAGE_JSON
		if [[ "$output" == *"open PR #1062 has commits targeting issue #10002"* ]] &&
			grep -qF '1|dispatch-dedup-open-commit-page-exact-cost|' "$GH_GRAPHQL_CALL_LOG"; then
			print_result "has-open-pr contains oversized commit evidence to the affected PR" 0
			return 0
		fi
		print_result "has-open-pr contains oversized commit evidence to the affected PR" 1 "output=${output}"
		return 0
	fi

	unset GH_OPEN_COMMITS_JSON GH_OPEN_COMMIT_PAGE_JSON
	print_result "has-open-pr contains oversized commit evidence to the affected PR" 1 \
		"Expected later-page commit evidence without repository-wide uncertainty"
	return 0
}

test_has_open_pr_allows_owner_repo_same_name() {
	local output=""
	export GH_OPEN_COMMITS_JSON='[{"number":1061,"title":"Same-name repo fix","isDraft":false,"commits":[{"messageHeadline":"Fixes #10001 in same-name owner repo"}]}]'
	printf '' >"$GH_GRAPHQL_CALL_LOG"

	if output=$("$HELPER_SCRIPT" has-open-pr 10001 sameapp/sameapp 't10001: same-name repo dispatch dedup'); then
		unset GH_OPEN_COMMITS_JSON
		if [[ "$output" == *"open PR #1061 has commits targeting issue #10001"* ]] && \
			grep -qF '1|dispatch-dedup-open-commits-exact-cost|' "$GH_GRAPHQL_CALL_LOG"; then
			print_result "has-open-pr supports owner/repo slugs with identical names" 0
			return 0
		fi
		print_result "has-open-pr supports owner/repo slugs with identical names" 1 "output=${output}"
		return 0
	fi

	unset GH_OPEN_COMMITS_JSON
	print_result "has-open-pr supports owner/repo slugs with identical names" 1 \
		"Expected same-name repo slug to reach open-commit PR lookup"
	return 0
}

test_has_open_pr_returns_nonzero_without_match() {
	set_gh_fixtures ''
	set_gh_pr_view_fixtures ''

	if "$HELPER_SCRIPT" has-open-pr 7777 marcusquinn/aidevops 't7777: no merged pr yet'; then
		print_result "has-open-pr returns nonzero when no evidence exists" 1 "Expected nonzero exit when no merged PR evidence exists"
		return 0
	fi

	print_result "has-open-pr returns nonzero when no evidence exists" 0
	return 0
}

# GH#18641: planning-only PR bodies use `For #NNN` instead of `Closes #NNN`
# so the brief PR does NOT auto-close the real implementation issue. Check 3
# must NOT treat `For #NNN` as dispatch-blocking evidence, otherwise every
# brief PR permanently blocks dispatch on its own follow-up issue.
test_has_open_pr_ignores_planning_for_reference() {
	# Body is included in the pr list JSON (no separate gh pr view call).
	set_gh_fixtures 'marcusquinn/aidevops|merged|t2047 in:title|[{"number":18627,"body":"Files the brief for **t2047**. Pure planning, no code changes.\n\nFor #18624\nFor #18599"}]'

	if "$HELPER_SCRIPT" has-open-pr 18624 marcusquinn/aidevops 't2047: task-id collision guard'; then
		print_result "has-open-pr ignores planning-only 'For #NNN' reference" 1 \
			"Expected exit 1: brief PR with 'For #18624' must not block dispatch"
		return 0
	fi

	print_result "has-open-pr ignores planning-only 'For #NNN' reference" 0
	return 0
}

# GH#18641: same convention with `Ref #NNN` phrasing must also be ignored.
test_has_open_pr_ignores_planning_ref_reference() {
	# Body is included in the pr list JSON (no separate gh pr view call).
	set_gh_fixtures 'marcusquinn/aidevops|merged|t2038 in:title|[{"number":18524,"body":"Research brief for t2038.\n\nRef #18521\nRef #18522"}]'

	if "$HELPER_SCRIPT" has-open-pr 18522 marcusquinn/aidevops 't2038: research branch protection bypass'; then
		print_result "has-open-pr ignores planning-only 'Ref #NNN' reference" 1 \
			"Expected exit 1: research brief with 'Ref #18522' must not block dispatch"
		return 0
	fi

	print_result "has-open-pr ignores planning-only 'Ref #NNN' reference" 0
	return 0
}

# GH#18641: a PR whose body contains BOTH a closing keyword for a different
# issue AND a planning reference for ours must still NOT block dispatch on
# ours — the closing keyword must match OUR issue number specifically.
test_has_open_pr_requires_close_keyword_for_our_issue() {
	# Body is included in the pr list JSON (no separate gh pr view call).
	set_gh_fixtures 'marcusquinn/aidevops|merged|t2037 in:title|[{"number":18524,"body":"Files briefs.\n\nCloses #18521\nFor #18522"}]'

	if "$HELPER_SCRIPT" has-open-pr 18522 marcusquinn/aidevops 't2037: inline gate refactor'; then
		print_result "has-open-pr requires close keyword for OUR issue, not another" 1 \
			"Expected exit 1: 'Closes #18521' closes a different issue; 'For #18522' is planning-only for ours"
		return 0
	fi

	print_result "has-open-pr requires close keyword for OUR issue, not another" 0
	return 0
}

# t2085: Layer 4 dedup must detect OPEN PRs that put `Resolves #N` in the
# PR body (the framework convention via full-loop-helper.sh commit-and-pr).
# Without this check, the dedup helper is blind to every routine
# implementation PR — Check 1 matches commit subjects + PR title, neither
# of which carries the closing keyword under the framework convention.
# Trigger incident: cross-runner race on issue #18779 → PR #18906.
test_has_open_pr_detects_open_body_closing_keyword() {
	# Check 1b: "#N in:body" search with body in the pr list JSON.
	# No separate gh pr view call; jq filters locally with the closing regex.
	set_gh_fixtures 'marcusquinn/aidevops|open|#18779 in:body|[{"number":18906,"body":"Resolves #18779. Decompose four interconnected opencode plugin files."}]'

	local output=""
	if output=$("$HELPER_SCRIPT" has-open-pr 18779 marcusquinn/aidevops 't2071: decompose opencode plugin cluster'); then
		case "$output" in
		*'open PR #18906 closes issue #18779 via keyword in body'*)
			print_result "has-open-pr detects OPEN PR via body closing keyword (t2085)" 0
			return 0
			;;
		esac
		print_result "has-open-pr detects OPEN PR via body closing keyword (t2085)" 1 "Unexpected output: ${output}"
		return 0
	fi

	print_result "has-open-pr detects OPEN PR via body closing keyword (t2085)" 1 "Expected open PR evidence for issue #18779"
	return 0
}

test_has_open_pr_blocks_draft_body_closing_keyword() {
	set_gh_fixtures 'marcusquinn/aidevops|open|#18779|[{"number":18906,"title":"Worker checkpoint for #18779","body":"Resolves #18779. Incomplete worker checkpoint.","isDraft":true,"reviewDecision":"REVIEW_REQUIRED","mergeStateStatus":"UNKNOWN"}]
marcusquinn/aidevops|open|#18779 in:body|[{"number":18906,"body":"Resolves #18779. Incomplete worker checkpoint.","isDraft":true}]'

	local output=""
	if output=$("$HELPER_SCRIPT" has-open-pr 18779 marcusquinn/aidevops 't2071: incomplete checkpoint'); then
		if [[ "$output" == *"draft PR #18906 is a durable checkpoint"* ]]; then
			print_result "has-open-pr blocks competing dispatch for draft checkpoint" 0
			return 0
		fi
		print_result "has-open-pr blocks competing dispatch for draft checkpoint" 1 "Unexpected output: ${output}"
		return 0
	fi

	print_result "has-open-pr blocks competing dispatch for draft checkpoint" 1 \
		"Expected durable draft checkpoint to block ordinary redispatch"
	return 0
}

test_has_open_pr_distinguishes_body_mentions_from_references() {
	local is_draft body title output rc expected
	for is_draft in true false; do
		for body in 'The results phase (#33653) stays open.' 'For #33653.' 'Refs: owner/repo#33653.' 'GH#33653' 'Resolves GH#33653'; do
			title="Implement another issue"
			expected=0
			# GH#41395: a bare GH#N body citation is prose, not a reference.
			[[ "$body" == 'The results phase (#33653) stays open.' || "$body" == 'GH#33653' ]] && expected=1
			# GH#38124: a worker draft blocks only when continuation can adopt it.
			# Slug-qualified and GH#N body references are context the shared
			# predicate rejects, so blocking on them would stall the issue.
			if [[ "$is_draft" == true && "$body" != 'For #33653.' ]]; then
				expected=1
			fi
			set_gh_fixtures "marcusquinn/aidevops|open|#33653|[{\"number\":33654,\"title\":\"${title}\",\"body\":\"${body}\",\"isDraft\":${is_draft},\"reviewDecision\":\"APPROVED\",\"mergeStateStatus\":\"CLEAN\",\"labels\":[{\"name\":\"origin:worker\"}]}]"
			rc=0
			output=$("$HELPER_SCRIPT" has-open-pr 33653 marcusquinn/aidevops 'body reference regression' 2>&1) || rc=$?
			if [[ "$rc" -eq "$expected" ]]; then
				print_result "has-open-pr body reference (draft=${is_draft}): ${body}" 0
			else
				print_result "has-open-pr body reference (draft=${is_draft}): ${body}" 1 "Expected rc=${expected}, got rc=${rc}: ${output}"
			fi
		done
		# Bare title references remain valid even when the body is only prose.
		set_gh_fixtures "marcusquinn/aidevops|open|#33653|[{\"number\":33654,\"title\":\"Implement #33653\",\"body\":\"The results phase (#33653) stays open.\",\"isDraft\":${is_draft},\"reviewDecision\":\"APPROVED\",\"mergeStateStatus\":\"CLEAN\"}]"
		if "$HELPER_SCRIPT" has-open-pr 33653 marcusquinn/aidevops 'bare title regression' >/dev/null; then
			print_result "has-open-pr preserves bare title reference (draft=${is_draft})" 0
		else
			print_result "has-open-pr preserves bare title reference (draft=${is_draft})" 1
		fi
	done
	# GH#41395: a protected (interactive, held) draft that only cites GH#N in
	# prose must not hold issue N; a keyworded link still makes it a checkpoint.
	local protected_labels='[{"name":"origin:interactive"},{"name":"hold-for-review"}]'
	for body in 'Refs #33650. Self-test: known TypeError (GH#33653); left as known issue.|1' \
		'Refs #33653.|0' 'For #33653|0' 'Resolves #33653.|0'; do
		expected="${body##*|}"
		body="${body%|*}"
		set_gh_fixtures "marcusquinn/aidevops|open|#33653|[{\"number\":33654,\"title\":\"Implement another issue\",\"body\":\"${body}\",\"isDraft\":true,\"reviewDecision\":\"REVIEW_REQUIRED\",\"mergeStateStatus\":\"UNKNOWN\",\"labels\":${protected_labels}}]"
		rc=0
		output=$("$HELPER_SCRIPT" has-open-pr 33653 marcusquinn/aidevops 'protected draft body regression' 2>&1) || rc=$?
		if [[ "$rc" -eq "$expected" ]]; then
			print_result "has-open-pr protected draft body: ${body}" 0
		else
			print_result "has-open-pr protected draft body: ${body}" 1 "Expected rc=${expected}, got rc=${rc}: ${output}"
		fi
	done
	return 0
}

test_has_open_pr_marks_worker_draft_for_stale_routing() {
	set_gh_fixtures 'marcusquinn/aidevops|open|#18780|[{"number":18907,"title":"Worker checkpoint for #18780","body":"Resolves #18780. Incomplete worker checkpoint.","isDraft":true,"reviewDecision":"REVIEW_REQUIRED","mergeStateStatus":"UNKNOWN","labels":[{"name":"origin:worker"}]}]'

	local output=""
	if output=$("$HELPER_SCRIPT" has-open-pr 18780 marcusquinn/aidevops 'worker draft checkpoint'); then
		if [[ "$output" == WORKER_DRAFT_CHECKPOINT:* ]]; then
			print_result "has-open-pr marks worker draft for stale routing" 0
			return 0
		fi
		print_result "has-open-pr marks worker draft for stale routing" 1 "Unexpected output: ${output}"
		return 0
	fi

	print_result "has-open-pr marks worker draft for stale routing" 1 \
		"Expected worker draft checkpoint to block ordinary redispatch"
	return 0
}

test_has_open_pr_inline_for_matches_continuation_predicate() {
	local body='Partial data checkpoint; publication remain pending. For #18790'
	set_gh_fixtures "marcusquinn/aidevops|open|#18790|[{\"number\":18917,\"title\":\"Worker checkpoint\",\"body\":\"${body}\",\"isDraft\":true,\"reviewDecision\":\"REVIEW_REQUIRED\",\"mergeStateStatus\":\"UNKNOWN\",\"labels\":[{\"name\":\"origin:worker\"}]}]"

	local pr_json output=""
	pr_json=$(jq -n --arg body "$body" '{body:$body,isDraft:true,isCrossRepository:false,closingIssuesReferences:[],labels:[{name:"origin:worker"}]}')
	if output=$("$HELPER_SCRIPT" has-open-pr 18790 marcusquinn/aidevops 'inline checkpoint') &&
		[[ "$output" == WORKER_DRAFT_CHECKPOINT:* ]] &&
		bash -c 'source "$1" && _pr_checkpoint_nonclosing_draft_links_issue "$2" 18790' _ \
			"${SCRIPT_DIR}/../pr-checkpoint-target-lib.sh" "$pr_json"; then
		print_result "has-open-pr and continuation agree on inline 'For #N' draft" 0
		return 0
	fi
	print_result "has-open-pr and continuation agree on inline 'For #N' draft" 1 "Unexpected output: ${output}"
	return 0
}

# Args: $1=label, $2=issue, $3=checkpoint | unlinked:<reason>
_assert_worker_draft_route() {
	local label="$1" issue="$2" expected="$3"
	local stdout="" stderr="" rc=0 matched=false
	local stderr_file="${TEST_ROOT}/worker-draft-route.err"
	stdout=$("$HELPER_SCRIPT" has-open-pr "$issue" marcusquinn/aidevops 'worker draft route' 2>"$stderr_file") || rc=$?
	stderr=$(<"$stderr_file")
	case "$expected" in
	checkpoint)
		[[ "$rc" -eq 0 && "$stdout" == WORKER_DRAFT_CHECKPOINT:* ]] && matched=true
		;;
	unlinked:*)
		[[ "$rc" -eq 1 && -z "$stdout" &&
			"$stderr" == *"WORKER_DRAFT_CHECKPOINT_UNLINKED: issue=#${issue} pr=#"*"reason=${expected#unlinked:};"* ]] && matched=true
		;;
	esac
	if [[ "$matched" == true ]]; then
		print_result "$label" 0
		return 0
	fi
	print_result "$label" 1 "rc=${rc} stdout=${stdout} stderr=${stderr}"
	return 0
}

# GH#38124: dedup blocks a worker draft only for the issue continuation adopts.
test_has_open_pr_worker_draft_routes_follow_continuation() {
	local fixture_prefix='{"number":18920,"title":"Worker checkpoint","isDraft":true,"labels":[{"name":"origin:worker"}],'
	local related="${fixture_prefix}"'"body":"For #18791\n\n## Related\n\nRef #18792"}'
	set_gh_fixtures "marcusquinn/aidevops|open|#18791|[${related}]"$'\n'"marcusquinn/aidevops|open|#18792|[${related}]"
	_assert_worker_draft_route "related draft: For target keeps its checkpoint" 18791 checkpoint
	_assert_worker_draft_route "related draft: Ref target dispatches normally" 18792 unlinked:related_reference

	local body='For #18793 data phase.\nFor #18794 publication phase.' ambiguous=""
	ambiguous="${fixture_prefix}\"headRefName\":\"feature/auto-20261113-000000-gh18794-r2\",\"body\":\"${body}\"}"
	set_gh_fixtures "marcusquinn/aidevops|open|#18793|[${ambiguous}]"$'\n'"marcusquinn/aidevops|open|#18794|[${ambiguous}]"
	_assert_worker_draft_route "ambiguous draft: dispatch identity keeps its checkpoint" 18794 checkpoint
	_assert_worker_draft_route "ambiguous draft: other For target dispatches normally" 18793 unlinked:related_reference
	local pr_json=""
	pr_json=$(jq -c '{body,isDraft,labels,headRefName,isCrossRepository:false,closingIssuesReferences:[]}' <<<"$ambiguous")
	if bash -c 'source "$1" && _pr_checkpoint_nonclosing_draft_links_issue "$2" 18794 &&
		! _pr_checkpoint_nonclosing_draft_links_issue "$2" 18793' _ \
		"${SCRIPT_DIR}/../pr-checkpoint-target-lib.sh" "$pr_json"; then
		print_result "continuation adopts the ambiguous draft only for its dispatch identity" 0
	else
		print_result "continuation adopts the ambiguous draft only for its dispatch identity" 1 "pr=${pr_json}"
	fi

	# A numeric-boundary miss (gh187940) proves no identity: neither issue blocks.
	ambiguous="${fixture_prefix}\"headRefName\":\"feature/auto-20261113-000000-gh187940\",\"body\":\"${body}\"}"
	set_gh_fixtures "marcusquinn/aidevops|open|#18793|[${ambiguous}]"$'\n'"marcusquinn/aidevops|open|#18794|[${ambiguous}]"
	_assert_worker_draft_route "unproven ambiguous draft does not block its first target" 18793 unlinked:ambiguous
	_assert_worker_draft_route "unproven ambiguous draft does not block its second target" 18794 unlinked:ambiguous
	return 0
}

# GH#41084: an unlabeled draft is worker-owned only when a trusted unedited
# lease window, PR author and dispatch head ref prove it.
# Args: $1=label, $2=author, $3=createdAt, $4=comment updated_at, $5=checkpoint|protected
_assert_unlabeled_draft_provenance() {
	local label="$1" author="$2" created="$3" updated="$4" expected="$5"
	local branch="${6:-feature/auto-20261202-100000-gh18950}"
	local expires="" output="" rc=0 kind="protected"
	expires=$(jq -rn '"2026-12-02T10:30:00Z" | fromdateiso8601')
	GH_ISSUE_COMMENTS_JSON=$(jq -cn --arg exp "$expires" --arg upd "$updated" '[[
		{id:1,node_id:"IC_1",user:{login:"runner-a"},author_association:"MEMBER",
		 created_at:"2026-12-02T10:00:00Z",updated_at:$upd,
		 body:("DISPATCH_LEASE phase=prelaunch lease_token=tok1 device=d session=issue-18950 expires_at=" + $exp + " ts=x attempt_id=a")}
	]]')
	export GH_ISSUE_COMMENTS_JSON
	local pr
	pr=$(jq -cn --arg author "$author" --arg created "$created" --arg branch "$branch" \
		'{number:18950,title:"Worker checkpoint",body:"For #18950",isDraft:true,labels:[],
		  headRefName:$branch,createdAt:$created,author:{login:$author}}')
	set_gh_fixtures "marcusquinn/aidevops|open|#18950|[${pr}]"
	output=$("$HELPER_SCRIPT" has-open-pr 18950 marcusquinn/aidevops 'unlabeled draft provenance') || rc=$?
	[[ "$output" == WORKER_DRAFT_CHECKPOINT:* ]] && kind="checkpoint"
	unset GH_ISSUE_COMMENTS_JSON
	if [[ "$rc" -eq 0 && "$kind" == "$expected" &&
		("$expected" == checkpoint || "$output" == "draft PR #18950 is a durable checkpoint"*) ]]; then
		print_result "$label" 0
	else
		print_result "$label" 1 "rc=${rc} kind=${kind}: ${output}"
	fi
	return 0
}

test_has_open_pr_classifies_unlabeled_draft_by_lease_provenance() {
	local ts="2026-12-02T10:00:00Z"
	_assert_unlabeled_draft_provenance "unlabeled draft inside the runner lease window is a worker checkpoint" \
		runner-a "2026-12-02T10:10:00Z" "$ts" checkpoint
	_assert_unlabeled_draft_provenance "unlabeled draft by another author stays protected" \
		someone-else "2026-12-02T10:10:00Z" "$ts" protected
	_assert_unlabeled_draft_provenance "unlabeled draft created outside the lease window stays protected" \
		runner-a "2026-12-02T11:00:00Z" "$ts" protected
	_assert_unlabeled_draft_provenance "edited lease comment gives no provenance" \
		runner-a "2026-12-02T10:10:00Z" "2026-12-02T10:05:00Z" protected
	_assert_unlabeled_draft_provenance "unlabeled draft on a non-dispatch branch stays protected" \
		runner-a "2026-12-02T10:10:00Z" "$ts" protected "manual/gh18950"
	_assert_unlabeled_draft_provenance "unlabeled draft on a branch predating the lease stays protected" \
		runner-a "2026-12-02T10:10:00Z" "$ts" protected "feature/auto-20261201-100000-gh18950"
	return 0
}

test_has_open_pr_keeps_protected_draft_unroutable() {
	set_gh_fixtures 'marcusquinn/aidevops|open|#18781|[{"number":18908,"title":"Interactive checkpoint for #18781","body":"Resolves #18781. Held for review.","isDraft":true,"reviewDecision":"REVIEW_REQUIRED","mergeStateStatus":"UNKNOWN","labels":[{"name":"origin:interactive"}]}]'

	local output=""
	if output=$("$HELPER_SCRIPT" has-open-pr 18781 marcusquinn/aidevops 'protected draft checkpoint'); then
		if [[ "$output" == *"draft PR #18908 is a durable checkpoint"* && "$output" != WORKER_DRAFT_CHECKPOINT:* ]]; then
			print_result "has-open-pr keeps protected draft out of stale routing" 0
			return 0
		fi
		print_result "has-open-pr keeps protected draft out of stale routing" 1 "Unexpected output: ${output}"
		return 0
	fi

	print_result "has-open-pr keeps protected draft out of stale routing" 1 \
		"Expected protected draft checkpoint to block ordinary redispatch"
	return 0
}

# t19293 (GH#39919): a linked worker draft held only by hold-for-review is
# reported as self-held and still blocks; any other protection stays plain.
test_has_open_pr_reports_self_held_worker_draft() {
	local labels_case="" labels="" expected="" output="" rc=0 block=""
	block="draft PR #18911 is a durable checkpoint for issue #18782; ordinary redispatch is blocked"
	for labels_case in \
		'[{"name":"origin:worker"},{"name":"hold-for-review"}]|held' \
		'[{"name":"origin:worker"},{"name":"hold-for-review"},{"name":"no-auto-dispatch"}]|plain' \
		'[{"name":"origin:interactive"},{"name":"hold-for-review"}]|plain' \
		'[{"name":"hold-for-review"}]|plain'; do
		labels="${labels_case%|*}"
		expected="${labels_case##*|}"
		set_gh_fixtures "marcusquinn/aidevops|open|#18782|[{\"number\":18911,\"title\":\"Worker checkpoint\",\"body\":\"For #18782\",\"isDraft\":true,\"reviewDecision\":\"REVIEW_REQUIRED\",\"mergeStateStatus\":\"UNKNOWN\",\"labels\":${labels}}]"
		rc=0
		output=$("$HELPER_SCRIPT" has-open-pr 18782 marcusquinn/aidevops 'self-held draft') || rc=$?
		if [[ "$expected" == held ]]; then
			[[ "$rc" -eq 0 && "$output" == "WORKER_DRAFT_SELF_HELD: ${block}" ]] && expected=ok
		else
			[[ "$rc" -eq 0 && "$output" == "$block" ]] && expected=ok
		fi
		if [[ "$expected" == ok ]]; then
			print_result "has-open-pr self-held classification for labels ${labels}" 0
		else
			print_result "has-open-pr self-held classification for labels ${labels}" 1 "rc=${rc}: ${output}"
		fi
	done
	return 0
}

# GH#34233: a seed draft (label seed-pr + exact marker) is not a checkpoint.
test_has_open_pr_ignores_seed_draft_only_for_its_issue() {
	local seed_labels='[{"name":"origin:interactive"},{"name":"seed-pr"}]' output="" rc=0
	set_gh_fixtures "marcusquinn/aidevops|open|#18783|[{\"number\":18909,\"title\":\"GH#18783: seed companion files\",\"body\":\"<!-- aidevops:seed-pr issue=18783 -->\\nFor #18783\",\"isDraft\":true,\"reviewDecision\":\"REVIEW_REQUIRED\",\"mergeStateStatus\":\"UNKNOWN\",\"labels\":${seed_labels}}]"
	output=$("$HELPER_SCRIPT" has-open-pr 18783 marcusquinn/aidevops 'seeded issue') || rc=$?
	if [[ "$rc" -eq 1 ]]; then
		print_result "has-open-pr does not block on the issue's own seed draft" 0
	else
		print_result "has-open-pr does not block on the issue's own seed draft" 1 "rc=${rc}: ${output}"
	fi
	# A marker for another issue keeps the ordinary draft-checkpoint block.
	set_gh_fixtures "marcusquinn/aidevops|open|#18783|[{\"number\":18909,\"title\":\"GH#18783: seed companion files\",\"body\":\"<!-- aidevops:seed-pr issue=18784 -->\\nFor #18783\",\"isDraft\":true,\"reviewDecision\":\"REVIEW_REQUIRED\",\"mergeStateStatus\":\"UNKNOWN\",\"labels\":${seed_labels}}]"
	output=$("$HELPER_SCRIPT" has-open-pr 18783 marcusquinn/aidevops 'foreign seed marker') || true
	if [[ "$output" == *"draft PR #18909 is a durable checkpoint"* ]]; then
		print_result "has-open-pr still blocks a seed-labelled draft without this issue's marker" 0
	else
		print_result "has-open-pr still blocks a seed-labelled draft without this issue's marker" 1 "output: ${output}"
	fi
	return 0
}

test_has_open_pr_fails_closed_when_sibling_lookup_fails() {
	export GH_PR_LIST_FAIL=1
	local output=""
	local rc=0
	output=$("$HELPER_SCRIPT" has-open-pr 18782 marcusquinn/aidevops 'lookup uncertainty') || rc=$?
	unset GH_PR_LIST_FAIL

	if [[ "$rc" -eq 0 && "$output" == *"PR_LOOKUP_RESULT=uncertain reason=api_request_failed scope=open_siblings"* &&
		"$output" == *"PR_LOOKUP_UNCERTAIN:"* ]]; then
		print_result "has-open-pr fails closed when sibling lookup is uncertain" 0
		return 0
	fi

	print_result "has-open-pr fails closed when sibling lookup is uncertain" 1 \
		"rc=${rc} output=${output}"
	return 0
}

test_has_open_pr_recovers_after_lookup_uncertainty() {
	export GH_PR_LIST_FAIL=1
	local uncertain_output=""
	local recovered_output=""
	local uncertain_rc=0
	local recovered_rc=0
	uncertain_output=$("$HELPER_SCRIPT" has-open-pr 18786 marcusquinn/aidevops 'lookup recovery') || uncertain_rc=$?
	unset GH_PR_LIST_FAIL
	set_gh_fixtures ''
	recovered_output=$("$HELPER_SCRIPT" has-open-pr 18786 marcusquinn/aidevops 'lookup recovery') || recovered_rc=$?

	if [[ "$uncertain_rc" -eq 0 && "$uncertain_output" == *"PR_LOOKUP_RESULT=uncertain"* &&
		"$recovered_rc" -eq 1 && -z "$recovered_output" ]]; then
		print_result "has-open-pr becomes dispatchable after a valid empty lookup" 0
		return 0
	fi

	print_result "has-open-pr becomes dispatchable after a valid empty lookup" 1 \
		"uncertain_rc=${uncertain_rc} uncertain=${uncertain_output} recovered_rc=${recovered_rc} recovered=${recovered_output}"
	return 0
}

test_has_open_pr_classifies_sanitized_lookup_failures() {
	local timeout_output=""
	local cooldown_output=""
	local timeout_rc=0
	local cooldown_rc=0
	export GH_PR_LIST_FAIL=1
	export GH_PR_LIST_FAIL_RC=124
	timeout_output=$("$HELPER_SCRIPT" has-open-pr 18787 marcusquinn/aidevops 'timeout classification') || timeout_rc=$?
	export GH_PR_LIST_FAIL_RC=75
	cooldown_output=$("$HELPER_SCRIPT" has-open-pr 18788 marcusquinn/aidevops 'cooldown classification') || cooldown_rc=$?
	unset GH_PR_LIST_FAIL GH_PR_LIST_FAIL_RC

	if [[ "$timeout_rc" -eq 0 && "$timeout_output" == *"reason=timeout scope=open_siblings"* &&
		"$cooldown_rc" -eq 0 && "$cooldown_output" == *"reason=local_budget_or_cooldown scope=open_siblings"* ]]; then
		print_result "has-open-pr emits sanitized timeout and local-budget diagnostics" 0
		return 0
	fi

	print_result "has-open-pr emits sanitized timeout and local-budget diagnostics" 1 \
		"timeout_rc=${timeout_rc} timeout=${timeout_output} cooldown_rc=${cooldown_rc} cooldown=${cooldown_output}"
	return 0
}

test_has_open_pr_fails_closed_without_response_owned_cost() {
	export GH_GRAPHQL_MISSING_COST=1
	local output=""
	local rc=0
	output=$("$HELPER_SCRIPT" has-open-pr 18783 marcusquinn/aidevops 'missing response-owned cost') || rc=$?
	unset GH_GRAPHQL_MISSING_COST

	if [[ "$rc" -eq 0 && "$output" == PR_LOOKUP_UNCERTAIN:* ]]; then
		print_result "has-open-pr fails closed without response-owned GraphQL cost" 0
		return 0
	fi

	print_result "has-open-pr fails closed without response-owned GraphQL cost" 1 \
		"rc=${rc} output=${output}"
	return 0
}

test_has_open_pr_fails_closed_on_partial_sibling_connections() {
	local fixture='marcusquinn/aidevops|open|#18784|[{"number":18909,"title":"Interactive checkpoint for #18784","body":"For #18784","isDraft":true,"labels":[{"name":"origin:interactive"}],"labelsHasNextPage":true}]'
	set_gh_fixtures "$fixture"
	local output=""
	local rc=0
	output=$("$HELPER_SCRIPT" has-open-pr 18784 marcusquinn/aidevops 'partial sibling labels') || rc=$?
	if [[ "$rc" -ne 0 || "$output" != PR_LOOKUP_UNCERTAIN:* ]]; then
		print_result "has-open-pr rejects partial sibling labels" 1 "rc=${rc} output=${output}"
		return 0
	fi

	print_result "has-open-pr rejects partial sibling labels" 0
	return 0
}

# t18670: a partial file page (over 100 changed files) is decided, not uncertain.
# The draft still blocks as a checkpoint; only the uncertainty is gone.
test_has_open_pr_decides_draft_with_partial_sibling_files() {
	set_gh_fixtures 'marcusquinn/aidevops|open|#18785|[{"number":18910,"title":"Checkpoint for #18785","body":"For #18785","isDraft":true,"changedFiles":595,"filesHasNextPage":true}]'
	local output=""
	local rc=0
	output=$("$HELPER_SCRIPT" has-open-pr 18785 marcusquinn/aidevops 'partial sibling files') || rc=$?
	if [[ "$rc" -eq 0 && "$output" == *"draft PR #18910 is a durable checkpoint for issue #18785"* &&
		"$output" != *PR_LOOKUP_UNCERTAIN* ]]; then
		print_result "has-open-pr decides a draft sibling with partial files" 0
	else
		print_result "has-open-pr decides a draft sibling with partial files" 1 "rc=${rc} output=${output}"
	fi
	return 0
}

# t18670: search matches PRs that mention the issue anywhere. A large open PR
# that does not reference the issue in its title or body must not block it.
test_has_open_pr_allows_past_oversized_unrelated_sibling() {
	set_gh_fixtures 'marcusquinn/aidevops|open|#18786|[{"number":18911,"title":"Sync platform users into the CRM","body":"For #18700","isDraft":false,"reviewDecision":"REVIEW_REQUIRED","mergeStateStatus":"CLEAN","mergeable":"MERGEABLE","changedFiles":595,"files":[{"path":"src/a.ts"}],"filesHasNextPage":true}]'
	local output=""
	local rc=0
	output=$("$HELPER_SCRIPT" has-open-pr 18786 marcusquinn/aidevops 'oversized unrelated sibling') || rc=$?
	if [[ "$rc" -eq 1 && "$output" != *PR_LOOKUP_UNCERTAIN* ]]; then
		print_result "has-open-pr allows dispatch past an oversized unrelated sibling" 0
	else
		print_result "has-open-pr allows dispatch past an oversized unrelated sibling" 1 "rc=${rc} output=${output}"
	fi
	return 0
}

# t18670: a truncated file page is never exempt as planning-only, even when its
# first page and changedFiles alone would look complete and planning-only.
test_has_open_pr_blocks_truncated_planning_looking_sibling() {
	set_gh_fixtures 'marcusquinn/aidevops|open|#18787|[{"number":18912,"title":"Planning first page","body":"For #18787.","isDraft":false,"reviewDecision":"APPROVED","mergeStateStatus":"CLEAN","changedFiles":2,"files":[{"path":"TODO.md"},{"path":"todo/tasks/t18787-brief.md"}],"filesHasNextPage":true}]'
	local output=""
	local rc=0
	output=$("$HELPER_SCRIPT" has-open-pr 18787 marcusquinn/aidevops 'truncated planning-looking sibling') || rc=$?
	if [[ "$rc" -eq 0 && "$output" == *"open PR #18912 is approved or mergeable for issue #18787"* ]]; then
		print_result "has-open-pr keeps a truncated planning-looking sibling owning" 0
	else
		print_result "has-open-pr keeps a truncated planning-looking sibling owning" 1 "rc=${rc} output=${output}"
	fi
	return 0
}

# t2085: planning-only OPEN PR bodies use `For #N` / `Ref #N` instead of a
# closing keyword. The new open-body check must NOT treat those as evidence,
# matching the existing planning-aware semantics already enforced by
# Check 3 for merged PRs (GH#18641).
test_has_open_pr_ignores_open_body_planning_for_reference() {
	# No keyword-search hits at all — the brief PR body uses "For #18779" not
	# any closing keyword, so the gh search-by-keyword stage finds nothing.
	# Verify that none of the keyword variants produce a positive match.
	set_gh_fixtures ''
	set_gh_pr_view_fixtures ''

	if "$HELPER_SCRIPT" has-open-pr 18779 marcusquinn/aidevops 't2071: planning brief'; then
		print_result "has-open-pr ignores OPEN PR with planning-only 'For #N' (t2085)" 1 \
			"Expected exit 1: a brief PR with only 'For #18779' must not block dispatch"
		return 0
	fi

	print_result "has-open-pr ignores OPEN PR with planning-only 'For #N' (t2085)" 0
	return 0
}

# t2085: a PR whose body contains a closing keyword for a DIFFERENT issue
# but mentions our issue without a closing keyword must NOT block dispatch
# on our issue. The post-filter regex must match OUR issue number
# specifically. (Mirrors GH#18641 semantics for the open-state code path.)
test_has_open_pr_requires_open_close_keyword_for_our_issue() {
	# GitHub full-text search may return a PR that mentions #18779 in context
	# but closes a different issue. The fixture simulates this: body contains
	# "Closes #18999" and references #18779 in passing. The jq post-filter
	# must reject it because no closing keyword targets #18779 specifically.
	set_gh_fixtures 'marcusquinn/aidevops|open|#18779 in:body|[{"number":18950,"body":"Closes #18999. This PR is unrelated to #18779; the search just full-text matched."}]'

	if "$HELPER_SCRIPT" has-open-pr 18779 marcusquinn/aidevops 't2071: opencode decomposition'; then
		print_result "has-open-pr requires open-PR close keyword for OUR issue (t2085)" 1 \
			"Expected exit 1: PR closes #18999, not #18779; full-text search hit must be filtered"
		return 0
	fi

	print_result "has-open-pr requires open-PR close keyword for OUR issue (t2085)" 0
	return 0
}

test_has_open_pr_blocks_approved_mergeable_sibling() {
	# Check 0: a ready sibling PR may reference the issue with `For #N`
	# instead of a closing keyword (common for parent/phase work). When it is
	# approved and mergeable, redispatch would only create a duplicate worker.
	set_gh_fixtures 'marcusquinn/aidevops|open|#23250|[{"number":23288,"title":"Implement dispatch dedup sibling guard","body":"For #23250. Adds the worker redispatch guard.","isDraft":false,"reviewDecision":"APPROVED","mergeStateStatus":"CLEAN"}]'

	local output=""
	if output=$("$HELPER_SCRIPT" has-open-pr 23250 marcusquinn/aidevops 't3500: dispatch sibling dedup'); then
		case "$output" in
		*'open PR #23288 is approved or mergeable for issue #23250'*)
			print_result "has-open-pr blocks approved mergeable sibling PR" 0
			return 0
			;;
		esac
		print_result "has-open-pr blocks approved mergeable sibling PR" 1 "Unexpected output: ${output}"
		return 0
	fi

	print_result "has-open-pr blocks approved mergeable sibling PR" 1 "Expected approved/mergeable sibling PR to block redispatch"
	return 0
}

test_has_open_pr_allows_healthy_planning_only_sibling() {
	set_gh_fixtures 'marcusquinn/aidevops|open|#23257|[{"number":23299,"title":"Publish planning brief","body":"For #23257. Planning only.","isDraft":false,"reviewDecision":"APPROVED","mergeStateStatus":"CLEAN","changedFiles":2,"files":[{"path":"TODO.md"},{"path":"todo/tasks/t23257-brief.md"}]}]'

	if "$HELPER_SCRIPT" has-open-pr 23257 marcusquinn/aidevops 't3507: implement planned work'; then
		print_result "has-open-pr allows dispatch past healthy planning-only sibling" 1 \
			"Expected complete TODO.md/todo/** file scope to remain non-owning"
		return 0
	fi

	print_result "has-open-pr allows dispatch past healthy planning-only sibling" 0
	return 0
}

test_has_open_pr_blocks_mixed_or_incomplete_sibling_scope() {
	set_gh_fixtures 'marcusquinn/aidevops|open|#23258|[{"number":23300,"title":"Mixed implementation","body":"For #23258.","isDraft":false,"reviewDecision":"APPROVED","mergeStateStatus":"CLEAN","changedFiles":2,"files":[{"path":"TODO.md"},{"path":".agents/scripts/fix.sh"}]},{"number":23301,"title":"Incomplete metadata","body":"For #23258.","isDraft":false,"reviewDecision":"APPROVED","mergeStateStatus":"CLEAN","changedFiles":2,"files":[{"path":"TODO.md"}]}]'

	local output=""
	if output=$("$HELPER_SCRIPT" has-open-pr 23258 marcusquinn/aidevops 't3508: preserve implementation ownership'); then
		if [[ "$output" == *"open PR #23300 is approved or mergeable"* ]]; then
			print_result "has-open-pr blocks mixed implementation and incomplete scope" 0
			return 0
		fi
	fi

	print_result "has-open-pr blocks mixed implementation and incomplete scope" 1 "Unexpected output: ${output}"
	return 0
}

test_has_open_pr_blocks_approved_sibling_without_merge_state() {
	# Approved siblings can briefly have UNKNOWN merge state while GitHub computes
	# mergeability. They should still suppress redispatch unless explicitly
	# blocked/conflicting, because an approved sibling is already in the merge path.
	set_gh_fixtures 'marcusquinn/aidevops|open|#23255|[{"number":23295,"title":"Approved sibling","body":"For #23255. Adds the worker redispatch guard.","isDraft":false,"reviewDecision":"APPROVED","mergeStateStatus":"UNKNOWN"}]'

	local output=""
	if output=$("$HELPER_SCRIPT" has-open-pr 23255 marcusquinn/aidevops 't3505: approved sibling dedup'); then
		case "$output" in
		*'open PR #23295 is approved or mergeable for issue #23255'*)
			print_result "has-open-pr blocks approved sibling while merge state computes" 0
			return 0
			;;
		esac
		print_result "has-open-pr blocks approved sibling while merge state computes" 1 "Unexpected output: ${output}"
		return 0
	fi

	print_result "has-open-pr blocks approved sibling while merge state computes" 1 "Expected approved sibling PR to block redispatch"
	return 0
}

test_has_open_pr_blocks_mergeable_sibling_without_approval() {
	# A clean/mergeable sibling is already healthy enough for normal review/merge
	# progression. Dispatching another worker would race the in-flight PR.
	set_gh_fixtures 'marcusquinn/aidevops|open|#23256|[{"number":23296,"title":"Mergeable sibling","body":"For #23256. Adds the worker redispatch guard.","isDraft":false,"reviewDecision":"REVIEW_REQUIRED","mergeStateStatus":"CLEAN","mergeable":"MERGEABLE"}]'

	local output=""
	if output=$("$HELPER_SCRIPT" has-open-pr 23256 marcusquinn/aidevops 't3506: mergeable sibling dedup'); then
		case "$output" in
		*'open PR #23296 is approved or mergeable for issue #23256'*)
			print_result "has-open-pr blocks mergeable sibling without approval" 0
			return 0
			;;
		esac
		print_result "has-open-pr blocks mergeable sibling without approval" 1 "Unexpected output: ${output}"
		return 0
	fi

	print_result "has-open-pr blocks mergeable sibling without approval" 1 "Expected mergeable sibling PR to block redispatch"
	return 0
}

test_has_open_pr_blocks_refs_colon_healthy_sibling() {
	# Check 0 supports common reference variants used by PR bodies, including
	# plural `Refs` and colon punctuation after the keyword.
	set_gh_fixtures 'marcusquinn/aidevops|open|#23252|[{"number":23292,"title":"Implement dispatch dedup refs guard","body":"Refs: #23252. Adds the worker redispatch guard.","isDraft":false,"reviewDecision":"APPROVED","mergeStateStatus":"CLEAN"}]'

	local output=""
	if output=$("$HELPER_SCRIPT" has-open-pr 23252 marcusquinn/aidevops 't3502: dispatch sibling refs dedup'); then
		case "$output" in
		*'open PR #23292 is approved or mergeable for issue #23252'*)
			print_result "has-open-pr blocks approved sibling using Refs: #N" 0
			return 0
			;;
		esac
		print_result "has-open-pr blocks approved sibling using Refs: #N" 1 "Unexpected output: ${output}"
		return 0
	fi

	print_result "has-open-pr blocks approved sibling using Refs: #N" 1 "Expected approved sibling with Refs: #23252 to block redispatch"
	return 0
}

test_has_open_pr_blocks_behind_healthy_sibling() {
	# BEHIND PRs are still valid siblings that the merge path can rebase; they
	# should block duplicate redispatch when already approved and non-draft.
	set_gh_fixtures 'marcusquinn/aidevops|open|#23253|[{"number":23293,"title":"Implement dispatch dedup behind guard","body":"Ref #23253. Adds the worker redispatch guard.","isDraft":false,"reviewDecision":"APPROVED","mergeStateStatus":"BEHIND"}]'

	local output=""
	if output=$("$HELPER_SCRIPT" has-open-pr 23253 marcusquinn/aidevops 't3503: dispatch sibling behind dedup'); then
		case "$output" in
		*'open PR #23293 is approved or mergeable for issue #23253'*)
			print_result "has-open-pr blocks approved BEHIND sibling PR" 0
			return 0
			;;
		esac
		print_result "has-open-pr blocks approved BEHIND sibling PR" 1 "Unexpected output: ${output}"
		return 0
	fi

	print_result "has-open-pr blocks approved BEHIND sibling PR" 1 "Expected approved BEHIND sibling PR to block redispatch"
	return 0
}

test_has_open_pr_allows_when_no_healthy_sibling() {
	# Changes-requested, conflicting, or unknown ready siblings are not durable
	# draft checkpoints and are not candidates the merge path can finish safely.
	set_gh_fixtures 'marcusquinn/aidevops|open|#23251|[{"number":23290,"title":"Needs changes","body":"For #23251.","isDraft":false,"reviewDecision":"CHANGES_REQUESTED","mergeStateStatus":"CLEAN"},{"number":23291,"title":"Conflicting sibling","body":"For #23251.","isDraft":false,"reviewDecision":"APPROVED","mergeStateStatus":"DIRTY"},{"number":23297,"title":"Unknown sibling","body":"For #23251.","isDraft":false,"reviewDecision":"REVIEW_REQUIRED","mergeStateStatus":"UNKNOWN"}]'

	if "$HELPER_SCRIPT" has-open-pr 23251 marcusquinn/aidevops 't3501: allow unhealthy sibling recovery'; then
		print_result "has-open-pr allows dispatch when no healthy sibling exists" 1 \
			"Expected exit 1: changes-requested/conflicting/unknown ready siblings must not block redispatch"
		return 0
	fi

	print_result "has-open-pr allows dispatch when no healthy sibling exists" 0
	return 0
}

# GH#39760: a ready orphan-recovery PR holds the worker's unmerged progress
# while checks run (BLOCKED); a conflicted one, or a For #N PR without the
# recovery marker, must not hold the issue.
test_has_open_pr_blocks_pending_recovery_sibling() {
	local marker='\n\n<!-- aidevops:orphan-recovery worker_branch_orphan session=issue-39760 -->'
	local state body expected label rc output
	for state in BLOCKED DIRTY UNMARKED; do
		body="Orphan recovery PR.\n\nFor #39760${marker}"
		expected=0
		label="pending recovery PR blocks redispatch"
		if [[ "$state" == DIRTY ]]; then
			expected=1
			label="conflicted recovery PR releases the issue"
		elif [[ "$state" == UNMARKED ]]; then
			body="Phase work.\n\nFor #39760"
			expected=1
			label="pending For #N PR without recovery marker does not block"
		fi
		set_gh_fixtures "marcusquinn/aidevops|open|#39760|[{\"number\":39761,\"title\":\"GH#39760: chore: auto-recover orphaned worker branch\",\"body\":\"${body}\",\"isDraft\":false,\"reviewDecision\":\"REVIEW_REQUIRED\",\"mergeStateStatus\":\"${state/UNMARKED/BLOCKED}\",\"labels\":[{\"name\":\"origin:worker-takeover\"}]}]"
		rc=0
		output=$("$HELPER_SCRIPT" has-open-pr 39760 marcusquinn/aidevops 'recovery sibling regression' 2>&1) || rc=$?
		if [[ "$rc" -eq "$expected" ]] && { [[ "$expected" -ne 0 ]] || [[ "$output" == *"open recovery PR #39761 holds unmerged worker progress"* ]]; }; then
			print_result "has-open-pr ${label}" 0
		else
			print_result "has-open-pr ${label}" 1 "Expected rc=${expected}, got rc=${rc}: ${output}"
		fi
	done
	return 0
}

# GH#41083: a ready orphan-recovery or healthy PR that GitHub reports with zero
# changed files carries nothing the base lacks, so it must not hold its open
# issue. A non-empty diff, or one with missing change metadata, still holds it.
test_has_open_pr_ignores_empty_diff_sibling() {
	local marker='\n\n<!-- aidevops:orphan-recovery worker_local_branch_unpushed session=issue-41083 -->'
	local case_name changed files expected label rc output
	for case_name in empty-recovery empty-healthy nonempty-recovery unknown-recovery; do
		changed=0
		files='[]'
		expected=1
		label="empty-diff recovery PR does not hold the issue"
		case "$case_name" in
		empty-healthy) label="empty-diff healthy PR does not hold the issue" ;;
		nonempty-recovery)
			changed=1
			files='[{"path":"src/a.ts"}]'
			expected=0
			label="non-empty recovery PR still holds the issue"
			;;
		unknown-recovery)
			changed=null
			expected=0
			label="recovery PR with unknown change count still holds the issue"
			;;
		esac
		if [[ "$case_name" == empty-healthy ]]; then
			set_gh_fixtures "marcusquinn/aidevops|open|#41083|[{\"number\":41084,\"title\":\"Phase work\",\"body\":\"For #41083\",\"isDraft\":false,\"reviewDecision\":\"APPROVED\",\"mergeStateStatus\":\"CLEAN\",\"changedFiles\":${changed},\"files\":${files}}]"
		else
			set_gh_fixtures "marcusquinn/aidevops|open|#41083|[{\"number\":41084,\"title\":\"GH#41083: chore: auto-recover orphaned worker branch\",\"body\":\"Orphan recovery PR.\\n\\nFor #41083${marker}\",\"isDraft\":false,\"reviewDecision\":\"REVIEW_REQUIRED\",\"mergeStateStatus\":\"BLOCKED\",\"changedFiles\":${changed},\"files\":${files},\"labels\":[{\"name\":\"origin:worker-takeover\"}]}]"
		fi
		rc=0
		output=$("$HELPER_SCRIPT" has-open-pr 41083 marcusquinn/aidevops 'empty diff regression' 2>&1) || rc=$?
		if [[ "$rc" -eq "$expected" ]]; then
			print_result "has-open-pr ${label}" 0
		else
			print_result "has-open-pr ${label}" 1 "Expected rc=${expected}, got rc=${rc}: ${output}"
		fi
	done
	return 0
}

# GH#41083: the open-commits check must not hold the issue for an empty-diff PR
# whose title or commit headline names it, but must for a non-empty diff.
test_has_open_pr_open_commits_ignores_empty_diff() {
	local case_name changed files expected rc output
	for case_name in empty nonempty unknown; do
		changed=0
		files='[]'
		expected=1
		case "$case_name" in
		nonempty)
			changed=1
			files='[{"path":"src/a.ts"}]'
			expected=0
			;;
		unknown) expected=0 ;;
		esac
		set_gh_fixtures ""
		if [[ "$case_name" == unknown ]]; then
			export GH_OPEN_COMMITS_JSON='[{"number":41090,"title":"Merge base","isDraft":false,"commits":[{"messageHeadline":"Fixes #41083 recovery"}]}]'
		else
			export GH_OPEN_COMMITS_JSON="[{\"number\":41090,\"title\":\"Merge base\",\"isDraft\":false,\"changedFiles\":${changed},\"files\":${files},\"commits\":[{\"messageHeadline\":\"Fixes #41083 recovery\"}]}]"
		fi
		rc=0
		output=$("$HELPER_SCRIPT" has-open-pr 41083 marcusquinn/aidevops 'open commits empty diff') || rc=$?
		unset GH_OPEN_COMMITS_JSON
		if [[ "$rc" -eq "$expected" ]]; then
			print_result "has-open-pr open-commits check (${case_name} diff) rc=${expected}" 0
		else
			print_result "has-open-pr open-commits check (${case_name} diff) rc=${expected}" 1 "Expected rc=${expected}, got rc=${rc}: ${output}"
		fi
	done
	return 0
}

test_has_open_pr_ignores_embedded_bare_sibling_reference() {
	# Check 0 must require a leading boundary for every issue-reference
	# alternative, including bare GH#N/#N forms. Without that boundary, an
	# approved sibling whose title or body embeds "#23254" inside another token
	# would incorrectly block redispatch.
	set_gh_fixtures 'marcusquinn/aidevops|open|#23254|[{"number":23294,"title":"Release v1.0#23254 metadata","body":"Changelog token build#23254 only; no issue reference.","isDraft":false,"reviewDecision":"APPROVED","mergeStateStatus":"CLEAN"}]'

	if "$HELPER_SCRIPT" has-open-pr 23254 marcusquinn/aidevops 't3504: embedded sibling ref guard'; then
		print_result "has-open-pr ignores embedded bare sibling reference" 1 \
			"Expected exit 1: embedded #23254 must not block redispatch without a leading boundary"
		return 0
	fi

	print_result "has-open-pr ignores embedded bare sibling reference" 0
	return 0
}

test_has_open_pr_ignores_adjacent_issue_number_sibling_reference() {
	# GitHub full-text search can return adjacent issue numbers. Check 0 must
	# require a trailing boundary so a healthy PR for #232541 does not block
	# redispatch for issue #23254.
	set_gh_fixtures 'marcusquinn/aidevops|open|#23254|[{"number":23298,"title":"Implement unrelated issue #232541","body":"For #232541. Adds unrelated worker changes.","isDraft":false,"reviewDecision":"APPROVED","mergeStateStatus":"CLEAN"}]'

	if "$HELPER_SCRIPT" has-open-pr 23254 marcusquinn/aidevops 't3504: adjacent sibling ref guard'; then
		print_result "has-open-pr ignores adjacent issue-number sibling reference" 1 \
			"Expected exit 1: #232541 must not block redispatch for #23254"
		return 0
	fi

	print_result "has-open-pr ignores adjacent issue-number sibling reference" 0
	return 0
}

# Existing collision case (GH#18041 / t1957) must still allow dispatch:
# different task used the same ID, merged PR closes some unrelated issue.
test_has_open_pr_allows_dispatch_on_task_id_collision() {
	# Body is included in the pr list JSON (no separate gh pr view call).
	set_gh_fixtures 'marcusquinn/aidevops|merged|t500 in:title|[{"number":1200,"body":"Closes #555. Unrelated work that reused task ID t500."}]'

	if "$HELPER_SCRIPT" has-open-pr 9999 marcusquinn/aidevops 't500: different work for issue #9999'; then
		print_result "has-open-pr allows dispatch on task-id collision" 1 \
			"Expected exit 1: merged PR closes a different issue via task-id collision"
		return 0
	fi

	print_result "has-open-pr allows dispatch on task-id collision" 0
	return 0
}

# GH#33071: a closing PR merged before the issue's latest reopen belongs to
# an earlier lifecycle (e.g. file-size-debt reopened by the large-file gate).
readonly REOPEN_EVENTS_FIXTURE='[{"event":"closed","created_at":"2026-07-29T03:12:57Z"},{"event":"reopened","created_at":"2026-09-27T08:44:15Z"},{"event":"closed","created_at":"2026-09-27T12:48:30Z"},{"event":"reopened","created_at":"2026-09-28T05:23:16Z"}]'

test_has_open_pr_allows_reopened_issue_after_merged_close() {
	set_gh_fixtures 'marcusquinn/aidevops|merged|#28839 in:body|[{"number":28845,"body":"Resolves #28839","mergedAt":"2026-07-29T03:12:56Z"}]
marcusquinn/aidevops|merged|t28839 in:title|[{"number":28845,"body":"Resolves #28839","mergedAt":"2026-07-29T03:12:56Z"}]'
	export GH_ISSUE_EVENTS_JSON="$REOPEN_EVENTS_FIXTURE"
	local output="" rc=0
	output=$("$HELPER_SCRIPT" has-open-pr 28839 marcusquinn/aidevops 't28839: file-size-debt') || rc=$?
	unset GH_ISSUE_EVENTS_JSON

	if [[ "$rc" -eq 1 && -z "$output" ]]; then
		print_result "has-open-pr allows reopened issue whose closing PRs predate the reopen" 0
		return 0
	fi
	print_result "has-open-pr allows reopened issue whose closing PRs predate the reopen" 1 \
		"rc=${rc} output=${output}"
	return 0
}

test_has_open_pr_blocks_merge_after_latest_reopen() {
	set_gh_fixtures 'marcusquinn/aidevops|merged|#28839 in:body|[{"number":28845,"body":"Resolves #28839","mergedAt":"2026-07-29T03:12:56Z"},{"number":33072,"body":"Resolves #28839","mergedAt":"2026-09-29T19:58:07Z"}]'
	export GH_ISSUE_EVENTS_JSON="$REOPEN_EVENTS_FIXTURE"
	local output="" rc=0
	output=$("$HELPER_SCRIPT" has-open-pr 28839 marcusquinn/aidevops 'file-size-debt') || rc=$?
	unset GH_ISSUE_EVENTS_JSON

	if [[ "$rc" -eq 0 && "$output" == *"merged PR #33072 references issue #28839 via keyword"* ]]; then
		print_result "has-open-pr blocks when a closing PR merged after the latest reopen" 0
		return 0
	fi
	print_result "has-open-pr blocks when a closing PR merged after the latest reopen" 1 \
		"rc=${rc} output=${output}"
	return 0
}

test_has_open_pr_fails_closed_when_reopen_lookup_fails() {
	set_gh_fixtures 'marcusquinn/aidevops|merged|#28839 in:body|[{"number":28845,"body":"Resolves #28839","mergedAt":"2026-07-29T03:12:56Z"}]'
	export GH_ISSUE_EVENTS_FAIL=1
	local output="" rc=0
	output=$("$HELPER_SCRIPT" has-open-pr 28839 marcusquinn/aidevops 'file-size-debt') || rc=$?
	unset GH_ISSUE_EVENTS_FAIL

	if [[ "$rc" -eq 0 && "$output" == *"PR_LOOKUP_RESULT=uncertain reason=api_request_failed scope=merged_body_reopen"* ]]; then
		print_result "has-open-pr fails closed when the reopen lookup fails" 0
		return 0
	fi
	print_result "has-open-pr fails closed when the reopen lookup fails" 1 "rc=${rc} output=${output}"
	return 0
}

test_has_open_pr_blocks_superseded_consolidated_issue() {
	set_gh_fixtures 'marcusquinn/aidevops|merged|#26241|[{"number":26266,"title":"For #26241: split mixed PR view fields","body":"## Summary\n\n- Split mixed gh_pr_view requests into REST and GraphQL subsets.\n\nFor #26241\n\n## Testing\n\n- .agents/scripts/tests/test-gh-wrapper-rest-fallback.sh"}]'
	export ISSUE_META_JSON='{"body":"_Supersedes #26241 — this issue is the consolidated spec._"}'

	local output=""
	if output=$("$HELPER_SCRIPT" has-open-pr 26274 marcusquinn/aidevops 'consolidated: split mixed gh_pr_view REST/GQL fields'); then
		unset ISSUE_META_JSON
		case "$output" in
		*'merged PR #26266 references superseded issue #26241 for consolidated issue #26274'*)
			print_result "has-open-pr blocks superseded consolidated issue satisfied by merged PR" 0
			return 0
			;;
		esac
		print_result "has-open-pr blocks superseded consolidated issue satisfied by merged PR" 1 "Unexpected output: ${output}"
		return 0
	fi

	unset ISSUE_META_JSON
	print_result "has-open-pr blocks superseded consolidated issue satisfied by merged PR" 1 \
		"Expected merged PR evidence via superseded issue reference"
	return 0
}

test_has_open_pr_blocks_crlf_superseded_consolidated_issue() {
	set_gh_fixtures 'marcusquinn/aidevops|merged|#26241|[{"number":26266,"title":"For #26241: split mixed PR view fields","body":"For #26241. Implements the fix."}]'
	export ISSUE_META_JSON='{"body":"_Supersedes #26241 — this issue is the consolidated spec._\r\n"}'

	local output=""
	if output=$("$HELPER_SCRIPT" has-open-pr 26274 marcusquinn/aidevops 'consolidated: split mixed gh_pr_view REST/GQL fields'); then
		unset ISSUE_META_JSON
		case "$output" in
		*'merged PR #26266 references superseded issue #26241 for consolidated issue #26274'*)
			print_result "has-open-pr accepts CRLF supersedes marker" 0
			return 0
			;;
		esac
	fi

	unset ISSUE_META_JSON
	print_result "has-open-pr accepts CRLF supersedes marker" 1 "Unexpected output: ${output}"
	return 0
}

test_has_open_pr_allows_successor_only_scope() {
	set_gh_fixtures 'marcusquinn/aidevops|merged|#26241|[{"number":26266,"title":"For #26241: split mixed PR view fields","body":"For #26241. Implements the earlier phase."}]'
	export ISSUE_META_JSON='{"body":"_Supersedes #26241 — this issue is the consolidated spec._\n\n## What\n\nImplement the remaining mixed REST/GQL field-split phase."}'

	if "$HELPER_SCRIPT" has-open-pr 26274 marcusquinn/aidevops 'consolidated: remaining mixed fields'; then
		unset ISSUE_META_JSON
		print_result "has-open-pr allows consolidated successor-only scope" 1 \
			"Expected component PR evidence not to suppress explicit remaining work"
		return 0
	fi

	unset ISSUE_META_JSON
	print_result "has-open-pr allows consolidated successor-only scope" 0
	return 0
}

test_has_open_pr_allows_partial_multi_component_coverage() {
	set_gh_fixtures $'marcusquinn/aidevops|merged|#30001|[{"number":30101,"title":"Fix #30001","body":"Implements #30001."}]\nmarcusquinn/aidevops|merged|#30002|[]'
	export ISSUE_META_JSON='{"body":"_Supersedes #30001 — this issue is the consolidated spec._\n_Supersedes #30002 — this issue is the consolidated spec._"}'

	if "$HELPER_SCRIPT" has-open-pr 30100 marcusquinn/aidevops 'consolidated: combine two components'; then
		unset ISSUE_META_JSON
		print_result "has-open-pr allows partial multi-component coverage" 1 \
			"Expected one uncovered superseded component to remain dispatchable"
		return 0
	fi

	unset ISSUE_META_JSON
	print_result "has-open-pr allows partial multi-component coverage" 0
	return 0
}

test_has_open_pr_blocks_complete_multi_component_coverage() {
	set_gh_fixtures $'marcusquinn/aidevops|merged|#30001|[{"number":30101,"title":"Fix #30001","body":"Implements #30001."}]\nmarcusquinn/aidevops|merged|#30002|[{"number":30102,"title":"Fix #30002","body":"Implements #30002."}]'
	export ISSUE_META_JSON='{"body":"_Supersedes #30001 — this issue is the consolidated spec._\n_Supersedes #30002 — this issue is the consolidated spec._\n\n<!-- aidevops:origin:worker -->\n<!-- aidevops:sig -->\n---\n[aidevops.sh](https://aidevops.sh) generated footer"}'

	local output=""
	if output=$("$HELPER_SCRIPT" has-open-pr 30100 marcusquinn/aidevops 'consolidated: combine two completed components'); then
		unset ISSUE_META_JSON
		case "$output" in
		*'PR #30101 for #30001, PR #30102 for #30002'*'consolidated issue #30100'*)
			print_result "has-open-pr blocks complete multi-component coverage" 0
			return 0
			;;
		esac
		print_result "has-open-pr blocks complete multi-component coverage" 1 "Unexpected output: ${output}"
		return 0
	fi

	unset ISSUE_META_JSON
	print_result "has-open-pr blocks complete multi-component coverage" 1 \
		"Expected complete superseded-component evidence to block dispatch"
	return 0
}

test_has_open_pr_ignores_planning_only_superseded_reference() {
	set_gh_fixtures 'marcusquinn/aidevops|merged|#26241|[{"number":26260,"title":"For #26241: planning brief","body":"Files the brief for the follow-up. Pure planning, no code changes.\n\nFor #26241"}]'
	export ISSUE_META_JSON='{"body":"_Supersedes #26241 — this issue is the consolidated spec._"}'

	if "$HELPER_SCRIPT" has-open-pr 26274 marcusquinn/aidevops 'consolidated: split mixed gh_pr_view REST/GQL fields'; then
		unset ISSUE_META_JSON
		print_result "has-open-pr ignores planning-only superseded references" 1 \
			"Expected planning-only merged PR to allow dispatch"
		return 0
	fi

	unset ISSUE_META_JSON
	print_result "has-open-pr ignores planning-only superseded references" 0
	return 0
}

test_has_open_pr_ignores_dependency_bump_superseded_references() {
	set_gh_fixtures 'marcusquinn/aidevops|merged|#26241|[{"number":26261,"title":"chore(ci): bump actions/download-artifact from 4.3.0 to 8.0.1","body":"Upstream changes include #26241.","author":{"login":"renovate[bot]"}},{"number":26262,"title":"chore(deps): bump the production-dependencies group with 4 updates","body":"Dependabot release notes mention #26241.","author":{"login":"dependabot[bot]"}}]'
	export ISSUE_META_JSON='{"body":"_Supersedes #26241 — this issue is the consolidated spec._"}'

	if "$HELPER_SCRIPT" has-open-pr 26274 marcusquinn/aidevops 'consolidated: split mixed gh_pr_view REST/GQL fields'; then
		unset ISSUE_META_JSON
		print_result "has-open-pr ignores dependency-bump superseded references" 1 \
			"Expected Renovate and Dependabot changelog references to allow dispatch"
		return 0
	fi

	unset ISSUE_META_JSON
	print_result "has-open-pr ignores dependency-bump superseded references" 0
	return 0
}

test_has_open_pr_ignores_app_login_dependency_bump_references() {
	set_gh_fixtures 'marcusquinn/aidevops|merged|#26241|[{"number":26261,"title":"chore(ci): bump actions/download-artifact from 4.3.0 to 8.0.1","body":"Upstream changes include #26241.","author":{"login":"app/renovate"}},{"number":26262,"title":"chore(deps): bump the production-dependencies group with 4 updates","body":"Dependabot release notes mention #26241.","author":{"login":"app/dependabot"}}]'
	export ISSUE_META_JSON='{"body":"_Supersedes #26241 — this issue is the consolidated spec._"}'

	if "$HELPER_SCRIPT" has-open-pr 26274 marcusquinn/aidevops 'consolidated: split mixed gh_pr_view REST/GQL fields'; then
		unset ISSUE_META_JSON
		print_result "has-open-pr ignores app/ login dependency-bump references" 1 \
			"Expected app/renovate and app/dependabot bump references to allow dispatch"
		return 0
	fi

	unset ISSUE_META_JSON
	print_result "has-open-pr ignores app/ login dependency-bump references" 0
	return 0
}

test_has_open_pr_preserves_non_bot_bump_implementation() {
	set_gh_fixtures 'marcusquinn/aidevops|merged|#26241|[{"number":26263,"title":"chore(deps): bump parser from 1.0.0 to 2.0.0","body":"Implements the parser migration for #26241.","author":{"login":"maintainer"}}]'
	export ISSUE_META_JSON='{"body":"_Supersedes #26241 — this issue is the consolidated spec._"}'

	local output=""
	if output=$("$HELPER_SCRIPT" has-open-pr 26274 marcusquinn/aidevops 'consolidated: parser migration'); then
		unset ISSUE_META_JSON
		case "$output" in
		*'merged PR #26263 references superseded issue #26241 for consolidated issue #26274'*)
			print_result "has-open-pr preserves non-bot dependency-title implementation evidence" 0
			return 0
			;;
		esac
	fi
	unset ISSUE_META_JSON
	print_result "has-open-pr preserves non-bot dependency-title implementation evidence" 1 "Unexpected output: ${output}"
	return 0
}

test_has_open_pr_preserves_bump_wording_in_implementation_body() {
	set_gh_fixtures 'marcusquinn/aidevops|merged|#26241|[{"number":26264,"title":"fix: migrate parser safely","body":"Implements #26241 and can bump parser from 1.0.0 to 2.0.0 without data loss.","author":{"login":"dependabot[bot]"}}]'
	export ISSUE_META_JSON='{"body":"_Supersedes #26241 — this issue is the consolidated spec._"}'

	local output=""
	if output=$("$HELPER_SCRIPT" has-open-pr 26274 marcusquinn/aidevops 'consolidated: parser migration'); then
		unset ISSUE_META_JSON
		case "$output" in
		*'merged PR #26264 references superseded issue #26241 for consolidated issue #26274'*)
			print_result "has-open-pr preserves implementation bodies containing bump wording" 0
			return 0
			;;
		esac
	fi
	unset ISSUE_META_JSON
	print_result "has-open-pr preserves implementation bodies containing bump wording" 1 "Unexpected output: ${output}"
	return 0
}

test_has_open_pr_ignores_consolidation_task_historical_reference() {
	set_gh_fixtures 'marcusquinn/aidevops|merged|#18670|[{"number":18676,"title":"Fix origin labels","body":"For #18670. Implements the earlier fix."}]'
	# shellcheck disable=SC2016 # Literal backticks are part of the issue-body fixture.
	export ISSUE_META_JSON='{"labels":[{"name":"consolidation-task"}],"body":"## What to do\n\nStart the merged body with: `_Supersedes #27799 — this issue is the consolidated spec._`\n\n**Note (GH#18670):** consolidated issues require origin:worker."}'

	if "$HELPER_SCRIPT" has-open-pr 27848 marcusquinn/aidevops 'consolidation-task: merge thread on #27799 into single spec'; then
		unset ISSUE_META_JSON
		print_result "has-open-pr ignores historical references in consolidation tasks" 1 \
			"Expected operational consolidation-task metadata to bypass consolidated-spec PR dedup"
		return 0
	fi

	unset ISSUE_META_JSON
	print_result "has-open-pr ignores historical references in consolidation tasks" 0
	return 0
}

test_has_open_pr_requires_canonical_supersedes_marker() {
	set_gh_fixtures 'marcusquinn/aidevops|merged|#27799|[{"number":27824,"title":"For #27799: implement wrapper fix","body":"For #27799. Implements the fix."}]'
	# shellcheck disable=SC2016 # Literal backticks are part of the issue-body fixture.
	export ISSUE_META_JSON='{"body":"## What to do\n\nStart the merged body with: `_Supersedes #27799 — this issue is the consolidated spec._`"}'

	if "$HELPER_SCRIPT" has-open-pr 27868 marcusquinn/aidevops 'consolidation-task: merge thread on #27802 into single spec'; then
		unset ISSUE_META_JSON
		print_result "has-open-pr requires canonical supersedes marker position" 1 \
			"Expected an instructional inline marker to remain dispatchable"
		return 0
	fi

	unset ISSUE_META_JSON
	print_result "has-open-pr requires canonical supersedes marker position" 0
	return 0
}

test_commit_permission_cooldown() {
	local output="" before="" after="" cache_file="" rc=0
	set_gh_fixtures ''
	export GH_COMMIT_DENIAL=1
	export AIDEVOPS_DDPR_CAPABILITY_CONTEXT="permission-test"
	printf '' >"$GH_GRAPHQL_CALL_LOG"
	output=$("$HELPER_SCRIPT" has-open-pr 70001 example/repo) || rc=$?
	if [[ "$rc" == 0 && "$output" == *"reason=commit_permission_denied"* && "$output" != *"private diagnostic"* ]] &&
		[[ $(grep -cF '1|dispatch-dedup-open-commits-exact-cost|' "$GH_GRAPHQL_CALL_LOG") -eq 1 ]]; then
		print_result "nested FORBIDDEN is sanitized and not immediately retried" 0
	else
		print_result "nested FORBIDDEN is sanitized and not immediately retried" 1 "$output"
	fi
	before=$(wc -l <"$GH_GRAPHQL_CALL_LOG")
	output=$("$HELPER_SCRIPT" has-open-pr 70002 example/repo) || true
	after=$(wc -l <"$GH_GRAPHQL_CALL_LOG")
	if [[ "$before" == "$after" && "$output" == *"reason=commit_permission_denied"* ]]; then
		print_result "unchanged denial suppresses scans across candidates" 0
	else
		print_result "unchanged denial suppresses scans across candidates" 1 "$output"
	fi
	unset GH_COMMIT_DENIAL
	if "$HELPER_SCRIPT" has-open-pr 70002 example/other; then
		print_result "repository denial does not suppress another repository" 1
	else
		print_result "repository denial does not suppress another repository" 0
	fi
	export AIDEVOPS_DDPR_CAPABILITY_CONTEXT="permission-success-exit"
	export GH_COMMIT_DENIAL=1 GH_COMMIT_DENIAL_RC=0
	rc=0
	output=$("$HELPER_SCRIPT" has-open-pr 70002 example/repo) || rc=$?
	if [[ "$rc" == 0 && "$output" == *"reason=commit_permission_denied"* ]]; then
		print_result "partial FORBIDDEN with zero transport status still blocks" 0
	else
		print_result "partial FORBIDDEN with zero transport status still blocks" 1 "$output"
	fi
	unset GH_COMMIT_DENIAL GH_COMMIT_DENIAL_RC
	export AIDEVOPS_DDPR_CAPABILITY_CONTEXT="transport-test" GH_PR_LIST_FAIL=1
	output=$("$HELPER_SCRIPT" has-open-pr 70002 example/repo) || true
	if [[ "$output" == *"reason=api_request_failed"* && "$output" != *"commit_permission_denied"* ]]; then
		print_result "transport failure is not a permission denial" 0
	else
		print_result "transport failure is not a permission denial" 1 "$output"
	fi
	unset GH_PR_LIST_FAIL
	if "$HELPER_SCRIPT" has-open-pr 70002 example/repo; then
		print_result "transient transport recovery needs no capability change" 1
	else
		print_result "transient transport recovery needs no capability change" 0
	fi
	export AIDEVOPS_DDPR_CAPABILITY_CONTEXT="permission-repaired"
	if "$HELPER_SCRIPT" has-open-pr 70002 example/repo; then
		print_result "context change enables guarded read, not automatic clearance" 1
	else
		print_result "context change enables guarded read, not automatic clearance" 0
	fi
	export AIDEVOPS_DDPR_CAPABILITY_CONTEXT="permission-test"
	for cache_file in "$AIDEVOPS_DDPR_PERMISSION_CACHE_DIR"/*.json; do
		jq '.denied_at = 0' "$cache_file" >"${cache_file}.expired"
		mv "${cache_file}.expired" "$cache_file"
	done
	if "$HELPER_SCRIPT" has-open-pr 70002 example/repo; then
		print_result "expired denial allows complete evidence read" 1
	else
		print_result "expired denial allows complete evidence read" 0
	fi
	export GH_COMMIT_DENIAL_PAGE=1
	export GH_OPEN_COMMITS_JSON='[{"number":99,"hasNextPage":true,"endCursor":"next","commits":[]}]'
	output=$("$HELPER_SCRIPT" has-open-pr 70003 example/repo) || true
	if [[ "$output" == *"reason=commit_permission_denied"* ]]; then
		print_result "subsequent commit page denial remains fail-closed" 0
	else
		print_result "subsequent commit page denial remains fail-closed" 1 "$output"
	fi
	unset GH_COMMIT_DENIAL_PAGE GH_OPEN_COMMITS_JSON AIDEVOPS_DDPR_CAPABILITY_CONTEXT
	return 0
}

# GH#42832: same-cycle open-PR evidence budget. Two different candidates in one
# unchanged repository cycle, measured per route and pool against the live path.
_snapshot_write_envelope() {
	local path="$1" updated="$2" generation="$3"
	jq -n --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg updated "$updated" --arg generation "$generation" '
		{repository: "example/snap", collection: "prs", complete: true,
			schema: "aidevops-pulse-snapshot/v1", auth_scope: "test", invalidation_generation: "initial",
			projection: "number,title,labels,updatedAt,assignees,createdAt,author,headRefOid,headRefName",
			generation: $generation, timestamp: $ts,
			items: [{number: 501, headRefOid: "abc501", updatedAt: $updated}]}' >"$path"
	return 0
}

_snapshot_rich_nodes() {
	local updated="$1" commits_truncated="${2:-false}"
	jq -cn --arg updated "$updated" --argjson truncated "$commits_truncated" '[{
		number: 501, title: "Implement feature", body: "Resolves #602", isDraft: false,
		createdAt: "2026-12-12T00:00:00Z", headRefOid: "abc501", updatedAt: $updated,
		reviewDecision: null, mergeStateStatus: "BLOCKED", mergeable: "UNKNOWN", changedFiles: 1,
		isCrossRepository: false, headRefName: "feature/x", author: {login: "worker"},
		closingIssuesReferences: {nodes: [], pageInfo: {hasNextPage: false}},
		files: {nodes: [{path: "src/a.sh"}], pageInfo: {hasNextPage: false}},
		labels: {nodes: [], pageInfo: {hasNextPage: false}},
		commits: {nodes: [{commit: {messageHeadline: "ordinary change"}}], pageInfo: {hasNextPage: $truncated}}
	}]'
	return 0
}

# Runs candidates 601 (no evidence) and 602 (open body evidence) sequentially.
# Args: snapshot file ("" = live path, "-" = handoff with no snapshot)
# Outputs: "<rc601>|<rc602>|<602 output>"; diagnostics go to SNAPSHOT_DIAG_LOG.
_snapshot_run_cycle() {
	local snapshot_file="$1" rc601=0 rc602=0 out602=""
	if [[ -z "$snapshot_file" ]]; then
		unset AIDEVOPS_DDPR_OPEN_SNAPSHOT_FILE
	elif [[ "$snapshot_file" == "-" ]]; then
		export AIDEVOPS_DDPR_OPEN_SNAPSHOT_FILE=""
	else
		export AIDEVOPS_DDPR_OPEN_SNAPSHOT_FILE="$snapshot_file"
	fi
	"$HELPER_SCRIPT" has-open-pr 601 example/snap 'snapshot candidate one' >/dev/null 2>>"$SNAPSHOT_DIAG_LOG" || rc601=$?
	out602=$("$HELPER_SCRIPT" has-open-pr 602 example/snap 'snapshot candidate two' 2>>"$SNAPSHOT_DIAG_LOG") || rc602=$?
	unset AIDEVOPS_DDPR_OPEN_SNAPSHOT_FILE
	printf '%s|%s|%s' "$rc601" "$rc602" "$out602"
	return 0
}

# Count each page on its own route. Sum only response-owned points, never
# assign a cost to opaque native searches or an unmetered GraphQL response.
_snapshot_counts() {
	awk -F '|' '
		{ count[$2]++ }
		$3 ~ /^[0-9]+$/ { points += $3; next }
		{ unknown++ }
		END {
			printf "snapshot=%d siblings=%d commits=%d pages=%d open_body=%d merged=%d points=%d unknown=%d",
				count["dispatch-dedup-snapshot-exact-cost"], count["dispatch-dedup-open-siblings-exact-cost"],
				count["dispatch-dedup-open-commits-exact-cost"], count["dispatch-dedup-open-commit-page-exact-cost"],
				count["open"], count["merged"], points, unknown
		}' "$GH_CALL_LOG"
	return 0
}

_snapshot_reset_logs() {
	printf '' >"$GH_GRAPHQL_CALL_LOG"
	printf '' >"$GH_CALL_LOG"
	printf '' >"$SNAPSHOT_DIAG_LOG"
	return 0
}

# Asserts one mode: identical decisions and exact per-route counts.
_snapshot_assert_mode() {
	local label="$1" result="$2" expected_counts="$3" counts=""
	counts=$(_snapshot_counts)
	printf '       %s: %s\n' "$label" "$counts"
	if [[ "$result" == "1|0|open PR #501 closes issue #602 via keyword in body" && "$counts" == "$expected_counts" ]]; then
		print_result "open snapshot budget: ${label}" 0
	else
		print_result "open snapshot budget: ${label}" 1 "result=${result} counts=${counts} expected=${expected_counts}"
	fi
	return 0
}

_snapshot_assert_reasons() {
	local label="$1" expected="$2" actual=""
	actual=$(sed -n 's/^DDPR_OPEN_SNAPSHOT route=\([a-z]*\) reason=\([a-z_]*\) class=\([a-z_]*\) repo=example\/snap$/\1:\2:\3/p' \
		"$SNAPSHOT_DIAG_LOG" | paste -sd, -)
	if [[ "$actual" == "$expected" ]]; then
		print_result "open snapshot diagnostics: ${label}" 0
	else
		print_result "open snapshot diagnostics: ${label}" 1 "actual=${actual} expected=${expected}"
	fi
	return 0
}

test_open_snapshot_same_cycle_request_budget() {
	local envelope="${TEST_ROOT}/prs-envelope.json" result="" cache_file=""
	export AIDEVOPS_TEMP_DIR="${TEST_ROOT}/tmp"
	export GH_CALL_LOG="${TEST_ROOT}/gh-calls.log"
	SNAPSHOT_DIAG_LOG="${TEST_ROOT}/snapshot-diag.log"
	cache_file="${AIDEVOPS_TEMP_DIR}/dispatch-pr-snapshots/example--snap.json"
	mkdir -p "$AIDEVOPS_TEMP_DIR"
	set_gh_fixtures 'example/snap|open|#602|[{"number":501,"title":"Implement feature","body":"Resolves #602","isDraft":false,"mergeStateStatus":"BLOCKED","changedFiles":1,"files":[{"path":"src/a.sh"}],"headRefName":"feature/x"}]
example/snap|open|#602 in:body|[{"number":501,"body":"Resolves #602","isDraft":false}]'
	export GH_OPEN_COMMITS_JSON='[{"number":501,"title":"Implement feature","isDraft":false,"changedFiles":1,"files":[{"path":"src/a.sh"}],"commits":[{"messageHeadline":"ordinary change"}]}]'

	# Live path: the authoritative reference decisions.
	_snapshot_reset_logs
	result=$(_snapshot_run_cycle "")
	_snapshot_assert_mode "live path" "$result" "snapshot=0 siblings=2 commits=2 pages=0 open_body=2 merged=2 points=8 unknown=4"
	_snapshot_reset_logs
	result=$(_snapshot_run_cycle "-")
	_snapshot_assert_mode "no canonical snapshot stays live" "$result" "snapshot=0 siblings=2 commits=2 pages=0 open_body=2 merged=2 points=8 unknown=4"
	_snapshot_assert_reasons "missing snapshot is a legitimate fallback" \
		"live:no_snapshot:legitimate_fallback,live:no_snapshot:legitimate_fallback"

	# Matching rich read: fetched once, reused by the second candidate.
	_snapshot_write_envelope "$envelope" "2026-12-13T01:00:00Z" g1
	export GH_OPEN_SNAPSHOT_NODES
	GH_OPEN_SNAPSHOT_NODES=$(_snapshot_rich_nodes "2026-12-13T01:00:00Z")
	_snapshot_reset_logs
	result=$(_snapshot_run_cycle "$envelope")
	_snapshot_assert_mode "valid snapshot reused" "$result" "snapshot=1 siblings=0 commits=0 pages=0 open_body=0 merged=2 points=2 unknown=2"
	_snapshot_assert_reasons "fetch then reuse" "snapshot:fetched:required,snapshot:cache_hit:reuse"

	# Changed since prefetch: rejected once, then every sibling candidate goes
	# straight to the live readers instead of repeating the rejected rich read.
	_snapshot_write_envelope "$envelope" "2026-12-13T02:00:00Z" g2
	GH_OPEN_SNAPSHOT_NODES=$(_snapshot_rich_nodes "2026-12-13T03:00:00Z")
	_snapshot_reset_logs
	result=$(_snapshot_run_cycle "$envelope")
	_snapshot_assert_mode "changed snapshot rejected once" "$result" "snapshot=1 siblings=2 commits=2 pages=0 open_body=2 merged=2 points=10 unknown=4"
	_snapshot_assert_reasons "rejection is remembered for this generation" \
		"live:changed:legitimate_fallback,live:rejected_cached:legitimate_fallback"

	# A new generation is never covered by an older rejection; partial nested
	# pages still reject and fall back without an inferred empty result.
	GH_OPEN_SNAPSHOT_NODES=$(_snapshot_rich_nodes "2026-12-13T03:00:00Z" true)
	_snapshot_write_envelope "$envelope" "2026-12-13T03:00:00Z" g3
	local commits="$GH_OPEN_COMMITS_JSON"
	GH_OPEN_COMMITS_JSON=$(jq -c '.[0] += {hasNextPage:true,endCursor:"next"}' <<<"$commits")
	export GH_OPEN_COMMIT_PAGE_JSON='{"commits":[{"messageHeadline":"later change"}],"hasNextPage":false}'
	_snapshot_reset_logs
	result=$(_snapshot_run_cycle "")
	_snapshot_assert_mode "paginated live reference" "$result" "snapshot=0 siblings=2 commits=2 pages=2 open_body=2 merged=2 points=12 unknown=4"
	_snapshot_reset_logs
	result=$(_snapshot_run_cycle "$envelope")
	_snapshot_assert_mode "partial snapshot of new generation" "$result" "snapshot=1 siblings=2 commits=2 pages=2 open_body=2 merged=2 points=14 unknown=4"
	_snapshot_assert_reasons "partial still paginates" \
		"live:partial:legitimate_fallback,live:rejected_cached:legitimate_fallback"
	GH_OPEN_COMMITS_JSON="$commits"
	unset GH_OPEN_COMMIT_PAGE_JSON

	# Change only the auth scope. A malformed rich read must not become a
	# remembered rejection, even though the outer connection is intact.
	local scoped="${TEST_ROOT}/other-scope.json"
	jq '.auth_scope = "other"' "$envelope" >"$scoped"
	GH_OPEN_SNAPSHOT_NODES=$(jq -c 'del(.[0].commits.pageInfo)' <<<"$GH_OPEN_SNAPSHOT_NODES")
	_snapshot_reset_logs
	result=$(_snapshot_run_cycle "$scoped")
	_snapshot_assert_mode "malformed reads stay retryable across scopes" "$result" "snapshot=2 siblings=2 commits=2 pages=0 open_body=2 merged=2 points=12 unknown=4"
	_snapshot_assert_reasons "invalid is not partial" \
		"live:response_invalid:transient_fallback,live:response_invalid:transient_fallback"

	# A damaged derivative is a miss, never evidence.
	GH_OPEN_SNAPSHOT_NODES=$(_snapshot_rich_nodes "2026-12-13T03:00:00Z")
	printf '{"_ddpr_snapshot_key":"damaged","data":' >"$cache_file"
	_snapshot_reset_logs
	result=$(_snapshot_run_cycle "$envelope")
	_snapshot_assert_mode "damaged derivative refetches" "$result" "snapshot=1 siblings=0 commits=0 pages=0 open_body=0 merged=2 points=2 unknown=2"

	_snapshot_assert_transient_and_concurrent "$envelope" "$cache_file"
	unset GH_OPEN_COMMITS_JSON GH_OPEN_SNAPSHOT_NODES GH_CALL_LOG AIDEVOPS_TEMP_DIR
	return 0
}

# Args: canonical envelope path, private derivative path
_snapshot_assert_transient_and_concurrent() {
	local envelope="$1" cache_file="$2"
	# A transient failure is never remembered and never permits dispatch.
	_snapshot_write_envelope "$envelope" "2026-12-13T03:00:00Z" g-transient
	_snapshot_reset_logs
	local transient_out="" transient_rc=0 cache_before=""
	cache_before=$(<"$cache_file")
	export AIDEVOPS_DDPR_OPEN_SNAPSHOT_FILE="$envelope" GH_PR_LIST_FAIL=1
	transient_out=$("$HELPER_SCRIPT" has-open-pr 601 example/snap 'transient one' 2>>"$SNAPSHOT_DIAG_LOG") || transient_rc=$?
	unset AIDEVOPS_DDPR_OPEN_SNAPSHOT_FILE GH_PR_LIST_FAIL
	if [[ "$transient_rc" == 0 && "$transient_out" == *"PR_LOOKUP_RESULT=uncertain"* &&
		"$(<"$cache_file")" == "$cache_before" ]] &&
		grep -qx 'DDPR_OPEN_SNAPSHOT route=live reason=fetch_failed class=transient_fallback repo=example/snap' "$SNAPSHOT_DIAG_LOG"; then
		print_result "open snapshot budget: transient failure stays uncached and blocks" 0
	else
		print_result "open snapshot budget: transient failure stays uncached and blocks" 1 \
			"rc=${transient_rc} out=${transient_out}"
	fi

	# Concurrent candidates: identical decisions, at most one read each.
	_snapshot_write_envelope "$envelope" "2026-12-13T03:00:00Z" g4
	_snapshot_reset_logs
	export AIDEVOPS_DDPR_OPEN_SNAPSHOT_FILE="$envelope"
	local rc_a=0 rc_b=0 out_b=""
	"$HELPER_SCRIPT" has-open-pr 601 example/snap 'concurrent one' >"${TEST_ROOT}/concurrent-a.out" 2>>"$SNAPSHOT_DIAG_LOG" &
	local pid_a=$!
	out_b=$("$HELPER_SCRIPT" has-open-pr 602 example/snap 'concurrent two' 2>>"$SNAPSHOT_DIAG_LOG") || rc_b=$?
	wait "$pid_a" || rc_a=$?
	unset AIDEVOPS_DDPR_OPEN_SNAPSHOT_FILE
	local concurrent_reads=""
	concurrent_reads=$(grep -cF '|dispatch-dedup-snapshot-exact-cost|' "$GH_GRAPHQL_CALL_LOG" || true)
	if [[ "$rc_a" == 1 && "$rc_b" == 0 && "$out_b" == "open PR #501 closes issue #602 via keyword in body" &&
		"$concurrent_reads" -ge 1 && "$concurrent_reads" -le 2 ]] && jq -e '._ddpr_snapshot_key | length == 64' "$cache_file" >/dev/null; then
		print_result "open snapshot budget: concurrent candidates keep decisions" 0
	else
		print_result "open snapshot budget: concurrent candidates keep decisions" 1 \
			"rc_a=${rc_a} rc_b=${rc_b} out_b=${out_b} reads=${concurrent_reads}"
	fi
	return 0
}

main() {
	trap teardown_test_env EXIT
	setup_test_env

	test_has_open_pr_detects_closing_keyword
	test_has_open_pr_detects_task_id_fallback
	test_has_open_pr_detects_response_metered_commit_reference
	test_has_open_pr_paginates_only_oversized_pr_commit_evidence
	test_has_open_pr_allows_owner_repo_same_name
	test_has_open_pr_returns_nonzero_without_match
	test_has_open_pr_ignores_planning_for_reference
	test_has_open_pr_ignores_planning_ref_reference
	test_has_open_pr_requires_close_keyword_for_our_issue
	test_has_open_pr_allows_dispatch_on_task_id_collision
	test_has_open_pr_allows_reopened_issue_after_merged_close
	test_has_open_pr_blocks_merge_after_latest_reopen
	test_has_open_pr_fails_closed_when_reopen_lookup_fails
	test_has_open_pr_detects_open_body_closing_keyword
	test_has_open_pr_blocks_draft_body_closing_keyword
	test_has_open_pr_distinguishes_body_mentions_from_references
	test_has_open_pr_marks_worker_draft_for_stale_routing
	test_has_open_pr_inline_for_matches_continuation_predicate
	test_has_open_pr_worker_draft_routes_follow_continuation
	test_has_open_pr_classifies_unlabeled_draft_by_lease_provenance
	test_has_open_pr_keeps_protected_draft_unroutable
	test_has_open_pr_reports_self_held_worker_draft
	test_has_open_pr_ignores_seed_draft_only_for_its_issue
	test_has_open_pr_fails_closed_when_sibling_lookup_fails
	test_has_open_pr_recovers_after_lookup_uncertainty
	test_has_open_pr_classifies_sanitized_lookup_failures
	test_has_open_pr_fails_closed_without_response_owned_cost
	test_has_open_pr_fails_closed_on_partial_sibling_connections
	test_has_open_pr_decides_draft_with_partial_sibling_files
	test_has_open_pr_allows_past_oversized_unrelated_sibling
	test_has_open_pr_blocks_truncated_planning_looking_sibling
	test_has_open_pr_ignores_open_body_planning_for_reference
	test_has_open_pr_requires_open_close_keyword_for_our_issue
	test_has_open_pr_blocks_approved_mergeable_sibling
	test_has_open_pr_allows_healthy_planning_only_sibling
	test_has_open_pr_blocks_mixed_or_incomplete_sibling_scope
	test_has_open_pr_blocks_approved_sibling_without_merge_state
	test_has_open_pr_blocks_mergeable_sibling_without_approval
	test_has_open_pr_blocks_refs_colon_healthy_sibling
	test_has_open_pr_blocks_behind_healthy_sibling
	test_has_open_pr_allows_when_no_healthy_sibling
	test_has_open_pr_blocks_pending_recovery_sibling
	test_has_open_pr_ignores_empty_diff_sibling
	test_has_open_pr_open_commits_ignores_empty_diff
	test_has_open_pr_ignores_embedded_bare_sibling_reference
	test_has_open_pr_ignores_adjacent_issue_number_sibling_reference
	test_has_open_pr_blocks_superseded_consolidated_issue
	test_has_open_pr_blocks_crlf_superseded_consolidated_issue
	test_has_open_pr_allows_successor_only_scope
	test_has_open_pr_allows_partial_multi_component_coverage
	test_has_open_pr_blocks_complete_multi_component_coverage
	test_has_open_pr_ignores_planning_only_superseded_reference
	test_has_open_pr_ignores_dependency_bump_superseded_references
	test_has_open_pr_ignores_app_login_dependency_bump_references
	test_has_open_pr_preserves_non_bot_bump_implementation
	test_has_open_pr_preserves_bump_wording_in_implementation_body
	test_has_open_pr_ignores_consolidation_task_historical_reference
	test_has_open_pr_requires_canonical_supersedes_marker
	test_commit_permission_cooldown
	test_open_snapshot_same_cycle_request_budget

	printf '\nRan %s tests, %s failed.\n' "$TESTS_RUN" "$TESTS_FAILED"
	if [[ "$TESTS_FAILED" -gt 0 ]]; then
		return 1
	fi
	return 0
}

main "$@"
