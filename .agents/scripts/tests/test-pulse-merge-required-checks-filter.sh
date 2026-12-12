#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# Tests for t2104 / GH#19040 and t3514: pulse-merge-process.sh
# _pr_required_checks_pass must delegate to REST-backed required-context
# verification rather than `gh pr view --json statusCheckRollup` (all checks
# attached to the PR head), so that:
#
#   1. Post-merge advisory failures (e.g. "Sync Issue Hygiene on PR Merge"
#      which is expected to fail under the t2029 protected-main limitation)
#      do NOT block the merge pass.
#   2. Non-required advisory checks are ignored.
#   3. Required failures still correctly block the merge.
#   4. Pending/queued/expected required checks are non-terminal for CI repair
#      routing; skipped required checks still allow the merge.
#   5. API errors fail-closed (a bubbling gh failure must never auto-merge).
#   6. Merge-read gh calls are routed through the timeout wrapper.
#
# Regression root cause: PR #19023 (GH#18787) had all required checks green
# but statusCheckRollup contained a FAILURE entry from the post-merge
# "Sync Issue Hygiene on PR Merge" workflow — the deterministic merge pass
# skipped the PR and required manual maintainer intervention.
#
# Strategy: extract _pr_required_checks_pass plus its required-context helpers
# from pulse-merge-process.sh, eval them, and exercise against a mock `gh` stub
# keyed on $MOCK_GH_MODE.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit
# _pr_required_checks_pass was moved to pulse-merge-process.sh
# (GH#21595, t3030).
MERGE_SCRIPT="${SCRIPT_DIR}/../pulse-merge-process.sh"
REQUIRED_CHECKS_SCRIPT="${SCRIPT_DIR}/../pulse-merge-required-checks.sh"

readonly TEST_RED=$'\033[0;31m'
readonly TEST_GREEN=$'\033[0;32m'
readonly TEST_RESET=$'\033[0m'

TESTS_RUN=0
TESTS_FAILED=0
TEST_ROOT=""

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

# Prepare a mock `gh` on PATH that records every invocation and returns canned
# REST branch-protection/check-run responses keyed on $MOCK_GH_MODE:
#   all_pass        — required check-runs conclude success
#   one_fail        — one required check-run concludes failure
#   one_cancel      — one required check-run concludes cancelled
#   action_required — one required check-run requires action
#   empty_required  — branch protection has no required contexts
#   pending_only    — required check-run has no conclusion yet
#   queued_only     — required check-run is queued with no conclusion yet
#   expected_only   — required status context is expected/not reported yet
#   skipping_only   — required check-run concludes skipped
#   empty_required_pending_fallback — branch/ruleset APIs expose no contexts,
#      but the exact PR-check read reports a pending required check
#   empty_required_stale_maintainer_gate_fallback — branch/ruleset APIs expose
#      no contexts, the exact PR-check read has a stale pending maintainer-gate
#      status, and the current head's maintainer-gate CheckRun is successful
#   pr_checks_empty_failure — PR-level required checks exits non-zero with no JSON
#   ruleset_review_malformed_optional — ruleset detail has unexpected shapes
#   ruleset_review_stale_head_dismiss — stale approval under dismiss-on-push
#   ruleset_review_current_head_last_push — current-head approval under last-push policy
#   ruleset_review_current_head_dismissed — current-head approval is later dismissed
#   ruleset_review_unknown_freshness — matching ruleset omits freshness policy
#   ruleset_review_latest_changes_requested — latest review revokes approval
#   ruleset_review_paginated_approved — later REST page restores approval
#   ruleset_review_author_only — only the PR author approved
#   ruleset_review_malformed_response — REST reviews payload is not page arrays
#   ruleset_review_malformed_element — a REST reviews page contains a non-object
#   ruleset_review_fetch_error — REST reviews endpoint fails
#   ruleset_review_local_deferral — local admission rejects the REST read
#   rulesets_private_plan_unavailable — exact feature-unavailable 403 resolves
#      to an empty repository-ruleset context set
#   rulesets_generic_forbidden — generic 403 remains an API failure
#   error           — branch-protection API exits non-zero
setup_test_env() {
	TEST_ROOT=$(mktemp -d)
	mkdir -p "${TEST_ROOT}/bin"
	export PATH="${TEST_ROOT}/bin:${PATH}"
	export LOGFILE="${TEST_ROOT}/pulse.log"
	export GH_CALL_LOG="${TEST_ROOT}/gh-calls.log"
	export GH_ROUTE_LOG="${TEST_ROOT}/gh-routes.log"
	export MOCK_GH_MODE="all_pass"
	: >"$LOGFILE"
	: >"$GH_CALL_LOG"
	: >"$GH_ROUTE_LOG"

	cat >"${TEST_ROOT}/bin/gh" <<'EOF'
#!/usr/bin/env bash
# Mock gh for test-pulse-merge-required-checks-filter.sh
# Records every top-level invocation and returns canned REST responses for
# branch-protection required-context verification.
printf '%s\n' "$*" >>"${GH_CALL_LOG}"
printf '%s|%s\n' "${AIDEVOPS_GH_ROUTE_DECISION:-}" "$*" >>"${GH_ROUTE_LOG}"

apply_jq() {
	local json="$1"
	shift
	jq_expr=""
	prev=""
	for arg in "$@"; do
		if [[ "$prev" == "--jq" ]]; then
			jq_expr="$arg"
			break
		fi
		prev="$arg"
	done
	if [[ -n "$jq_expr" ]]; then
		printf '%s' "$json" | jq -r "$jq_expr"
		return 0
	fi
	printf '%s\n' "$json"
	return 0
}

if [[ "$1" == "api" && "$2" == repos/* && "$*" == *"/rulesets/"* ]]; then
	branch_identity='"id":101,"target":"branch","enforcement":"active"'
	case "${MOCK_GH_MODE:-all_pass}" in
	classic404_union)
		apply_jq "{${branch_identity},\"conditions\":{\"ref_name\":{\"include\":[\"refs/heads/main\"]}},\"rules\":[{\"type\":\"required_status_checks\",\"parameters\":{\"required_status_checks\":[{\"context\":\"required-c\"}]}}]}" "$@"
		;;
	ruleset_review_only_missing | ruleset_review_only_approved | ruleset_review_latest_changes_requested | ruleset_review_paginated_approved | ruleset_review_author_only | ruleset_review_malformed_response | ruleset_review_malformed_element | ruleset_review_fetch_error | ruleset_review_local_deferral)
		apply_jq "{${branch_identity},\"conditions\":{\"ref_name\":{\"include\":[\"refs/heads/main\"]}},\"rules\":[{\"type\":\"pull_request\",\"parameters\":{\"required_approving_review_count\":1,\"dismiss_stale_reviews_on_push\":false,\"require_last_push_approval\":false}}]}" "$@"
		;;
	ruleset_review_stale_head_dismiss | ruleset_review_current_head_dismissed)
		apply_jq "{${branch_identity},\"conditions\":{\"ref_name\":{\"include\":[\"refs/heads/main\"]}},\"rules\":[{\"type\":\"pull_request\",\"parameters\":{\"required_approving_review_count\":1,\"dismiss_stale_reviews_on_push\":true,\"require_last_push_approval\":false}}]}" "$@"
		;;
	ruleset_review_current_head_last_push)
		apply_jq "{${branch_identity},\"conditions\":{\"ref_name\":{\"include\":[\"refs/heads/main\"]}},\"rules\":[{\"type\":\"pull_request\",\"parameters\":{\"required_approving_review_count\":2,\"dismiss_stale_reviews_on_push\":false,\"require_last_push_approval\":true}}]}" "$@"
		;;
	ruleset_review_unknown_freshness)
		apply_jq "{${branch_identity},\"conditions\":{\"ref_name\":{\"include\":[\"refs/heads/main\"]}},\"rules\":[{\"type\":\"pull_request\",\"parameters\":{\"required_approving_review_count\":1}}]}" "$@"
		;;
	ruleset_mixed_review_status)
		apply_jq "{${branch_identity},\"conditions\":{\"ref_name\":{\"include\":[\"refs/heads/main\"]}},\"rules\":[{\"type\":\"pull_request\",\"parameters\":{\"required_approving_review_count\":1,\"dismiss_stale_reviews_on_push\":false,\"require_last_push_approval\":false}},{\"type\":\"required_status_checks\",\"parameters\":{\"required_status_checks\":[{\"context\":\"required-a\"}]}}]}" "$@"
		;;
	ruleset_review_zero)
		apply_jq "{${branch_identity},\"conditions\":{\"ref_name\":{\"include\":[\"refs/heads/main\"]}},\"rules\":[{\"type\":\"pull_request\",\"parameters\":{\"required_approving_review_count\":0,\"dismiss_stale_reviews_on_push\":false,\"require_last_push_approval\":false}}]}" "$@"
		;;
	ruleset_review_malformed_optional)
		apply_jq "{${branch_identity},\"conditions\":{\"ref_name\":\"unexpected\"},\"rules\":[{\"type\":\"pull_request\",\"parameters\":\"unexpected\"}]}" "$@"
		;;
	*)
		apply_jq "{${branch_identity},\"conditions\":{\"ref_name\":{\"include\":[]}},\"rules\":[]}" "$@"
		;;
	esac
	exit 0
fi

if [[ "$1" == "api" && "$2" == repos/* && "$*" == *"/rulesets"* ]]; then
	case "${MOCK_GH_MODE:-all_pass}" in
	classic404_union)
		apply_jq '[{"id":101,"enforcement":"active","target":"branch"}]' "$@"
		;;
	rulesets_private_plan_unavailable)
		printf '%s\n' 'gh: Upgrade to GitHub Pro or make this repository public to enable this feature. (HTTP 403)' >&2
		exit 1
		;;
	rulesets_generic_forbidden)
		printf '%s\n' 'gh: HTTP 403: Resource not accessible by integration' >&2
		exit 1
		;;
	ruleset_review_only_missing | ruleset_review_only_approved | ruleset_mixed_review_status | ruleset_review_zero | ruleset_review_malformed_optional | ruleset_review_latest_changes_requested | ruleset_review_paginated_approved | ruleset_review_author_only | ruleset_review_malformed_response | ruleset_review_malformed_element | ruleset_review_fetch_error | ruleset_review_local_deferral | ruleset_review_stale_head_dismiss | ruleset_review_current_head_last_push | ruleset_review_current_head_dismissed | ruleset_review_unknown_freshness)
		apply_jq '[{"id":101,"enforcement":"active","target":"branch"}]' "$@"
		;;
	*)
		apply_jq '[]' "$@"
		;;
	esac
	exit 0
fi

if [[ "$1" == "api" && "$2" == repos/*/pulls/*/reviews* ]]; then
	case "${MOCK_GH_MODE:-all_pass}" in
	ruleset_review_only_approved | ruleset_mixed_review_status)
		printf '%s\n' '[[{"id":1,"state":"APPROVED","submitted_at":"2026-06-01T00:00:00Z","user":{"login":"reviewer"}}]]'
		;;
	ruleset_review_latest_changes_requested)
		printf '%s\n' '[[{"id":1,"state":"APPROVED","submitted_at":"2026-06-01T00:00:00Z","user":{"login":"reviewer"}}],[{"id":2,"state":"CHANGES_REQUESTED","submitted_at":"2026-06-02T00:00:00Z","user":{"login":"reviewer"}}]]'
		;;
	ruleset_review_paginated_approved)
		printf '%s\n' '[[{"id":1,"state":"CHANGES_REQUESTED","submitted_at":"2026-06-01T00:00:00Z","user":{"login":"reviewer"}}],[{"id":2,"state":"APPROVED","submitted_at":"2026-06-02T00:00:00Z","user":{"login":"reviewer"}}]]'
		;;
	ruleset_review_stale_head_dismiss)
		printf '%s\n' '[[{"id":3,"state":"APPROVED","commit_id":"old-head","submitted_at":"2026-06-03T00:00:00Z","user":{"login":"reviewer"}}]]'
		;;
	ruleset_review_current_head_last_push)
		printf '%s\n' '[[{"id":4,"state":"APPROVED","commit_id":"old-head","submitted_at":"2026-06-03T00:00:00Z","user":{"login":"reviewer-one"}},{"id":5,"state":"APPROVED","commit_id":"abc123def456789000000000000000000000abcd","submitted_at":"2026-06-04T00:00:00Z","user":{"login":"reviewer-two"}}]]'
		;;
	ruleset_review_current_head_dismissed)
		printf '%s\n' '[[{"id":6,"state":"APPROVED","commit_id":"abc123def456789000000000000000000000abcd","submitted_at":"2026-06-03T00:00:00Z","user":{"login":"reviewer"}},{"id":7,"state":"DISMISSED","commit_id":"abc123def456789000000000000000000000abcd","submitted_at":"2026-06-04T00:00:00Z","user":{"login":"reviewer"}}]]'
		;;
	ruleset_review_author_only)
		printf '%s\n' '[[{"id":1,"state":"APPROVED","body":"PRIVATE-REVIEW-BODY","submitted_at":"2026-06-01T00:00:00Z","user":{"login":"author"}}]]'
		;;
	ruleset_review_malformed_response)
		printf '%s\n' '{"reviews":[]}'
		;;
	ruleset_review_malformed_element)
		printf '%s\n' '[[{"id":1,"state":"APPROVED","submitted_at":"2026-06-01T00:00:00Z","user":{"login":"reviewer"}},null]]'
		;;
	ruleset_review_fetch_error)
		printf 'gh: mock reviews endpoint error\n' >&2
		exit 1
		;;
	ruleset_review_local_deferral)
		printf '%s\n' '[gh-transport] error_kind=github-api-read-deferred attempted=false deferred_by=local_admission route=pulse-ruleset-reviews-rest' >&2
		exit 75
		;;
	*)
		printf '%s\n' '[[]]'
		;;
	esac
	exit 0
fi

if [[ "$1" == "api" && "$2" == repos/* && "$*" != *"/branches/"* \
	&& "$*" != *"/commits/"* && "$*" != *"/rulesets"* ]]; then
	apply_jq '{"default_branch":"main"}' "$@"
	exit 0
fi

if [[ "$1" == "api" && "$*" == *"protection/required_status_checks"* ]]; then
	# GH#42763: per-branch requirements. Default branch is "main"; the allowed
	# long-lived non-default PR base is "lts".
	case "${MOCK_GH_MODE:-all_pass}" in
	base_default_only)
		if [[ "$*" == *"/branches/main/"* ]]; then
			apply_jq '{"contexts":["Format","Lint","Typecheck","Unit Tests"]}' "$@"
		else
			apply_jq '{"contexts":[]}' "$@"
		fi
		exit 0
		;;
	base_target_*)
		if [[ "$*" == *"/branches/lts/"* ]]; then
			apply_jq '{"contexts":["target-a"]}' "$@"
		else
			apply_jq '{"contexts":[]}' "$@"
		fi
		exit 0
		;;
	esac
	case "${MOCK_GH_MODE:-all_pass}" in
	classic404_*)
		if [[ "${MOCK_CLASSIC_PRIVATE_PLAN:-false}" == true ]]; then
			printf '%s\n' 'gh: Upgrade to GitHub Pro or make this repository public to enable this feature. (HTTP 403)' >&2
		elif [[ "${MOCK_CLASSIC_BODY_ONLY:-false}" == true ]]; then
			# GH#36866: transport dropped stderr; only the JSON body remains.
			printf '%s\n' '{"message":"Branch not protected","status":"404"}'
		elif [[ "${MOCK_CLASSIC_REAL_404:-false}" == true ]]; then
			# GH#37026: native gh shape — JSON body on stdout, status on stderr.
			printf '%s' '{"message":"Branch not protected","documentation_url":"https://docs.github.com/rest","status":"404"}'
			printf '%s\n' 'gh: Branch not protected (HTTP 404)' >&2
		elif [[ "${MOCK_CLASSIC_UNCLASSIFIED:-false}" == true ]]; then
			# GH#37026: a transport layer failed without any 404 marker.
			printf '%s\n' 'gh: mock transport failure' >&2
		elif [[ "${MOCK_CLASSIC_DEFERRED:-false}" == true ]]; then
			printf '%s\n' '[gh-transport] error_kind=github-api-read-deferred attempted=false deferred_by=local_admission retry_at=unknown reason="mock"' >&2
			exit 75
		else
			printf '%s\n' 'gh: HTTP 404: Not Found' >&2
		fi
		exit 1
		;;
	empty_required | empty_required_pending_fallback | empty_required_stale_maintainer_gate_fallback | empty_required_current_pending_maintainer_gate_fallback)
		apply_jq '{"contexts":[]}' "$@"
		exit 0
		;;
	error)
		printf 'gh: mock branch-protection error\n' >&2
		exit 1
		;;
	*)
		apply_jq '{"contexts":["required-a","required-b"]}' "$@"
		exit 0
		;;
	esac
fi

if [[ "$1" == "api" && "$2" == repos/*/branches/main ]]; then
	case "${MOCK_GH_MODE:-all_pass}" in
	classic404_unprotected) apply_jq '{"protected":false}' "$@" ;;
	classic404_unknown) apply_jq '{"protected":true}' "$@" ;;
	classic404_malformed) apply_jq '{"protected":true,"protection":{"required_status_checks":{"contexts":"required-a"}}}' "$@" ;;
	classic404_false_contexts) apply_jq '{"protected":true,"protection":{"required_status_checks":{"contexts":false,"checks":[]}}}' "$@" ;;
	classic404_false_checks) apply_jq '{"protected":true,"protection":{"required_status_checks":{"contexts":[],"checks":false}}}' "$@" ;;
	classic404_checks_only) apply_jq '{"protected":true,"protection":{"required_status_checks":{"checks":[{"context":"required-b"}]}}}' "$@" ;;
	classic404_unavailable)
		printf '%s\n' 'gh: HTTP 503: Service Unavailable' >&2
		exit 1 ;;
	classic404_*) apply_jq '{"protected":true,"protection":{"required_status_checks":{"contexts":["required-a"],"checks":[{"context":"required-b","app_id":1}]}}}' "$@" ;;
	esac
	exit 0
fi

if [[ "$1" == "pr" && "$2" == "view" && "$*" == *"baseRefName"* ]]; then
	# GH#42763: PR base lookup. MOCK_PR_BASE=FAIL errors; EMPTY returns "".
	case "${MOCK_PR_BASE:-main}" in
	FAIL)
		printf '%s\n' 'gh: mock base lookup failure' >&2
		exit 1
		;;
	EMPTY) apply_jq '{"baseRefName":""}' "$@" ;;
	*) apply_jq "{\"baseRefName\":\"${MOCK_PR_BASE:-main}\"}" "$@" ;;
	esac
	exit 0
fi

if [[ "$1" == "pr" && "$2" == "view" && "$*" == *"headRefOid"* ]]; then
	apply_jq '{"headRefOid":"abc123def456789000000000000000000000abcd"}' "$@"
	exit 0
fi

if [[ "$1" == "api" && "$*" == *"/check-runs"* ]]; then
	local_json=""
	case "${MOCK_GH_MODE:-all_pass}" in
	all_pass | empty_required | classic404_pass)
		local_json='{"check_runs":[
			{"name":"required-a","conclusion":"success","status":"completed"},
			{"name":"required-b","conclusion":"success","status":"completed"},
			{"name":"Sync Issue Hygiene on PR Merge","conclusion":"failure","status":"completed"}
		]}'
		;;
	empty_required_stale_maintainer_gate_fallback | empty_required_current_pending_maintainer_gate_fallback)
		local_json='{"check_runs":[
			{"name":"gate / Maintainer Review & Assignee Gate","conclusion":"success","status":"completed"},
			{"name":"Complexity Analysis","conclusion":"success","status":"completed"}
		]}'
		;;
	one_fail | classic404_fail)
		local_json='{"check_runs":[
			{"name":"required-a","conclusion":"success","status":"completed"},
			{"name":"required-b","conclusion":"failure","status":"completed"}
		]}'
		;;
	one_cancel)
		local_json='{"check_runs":[
			{"name":"required-a","conclusion":"success","status":"completed"},
			{"name":"required-b","conclusion":"cancelled","status":"completed"}
		]}'
		;;
	action_required)
		local_json='{"check_runs":[
			{"name":"required-a","conclusion":"success","status":"completed"},
			{"name":"required-b","conclusion":"action_required","status":"completed"}
		]}'
		;;
	pending_only | classic404_pending)
		local_json='{"check_runs":[
			{"name":"required-a","conclusion":null,"status":"in_progress"},
			{"name":"required-b","conclusion":"success","status":"completed"}
		]}'
		;;
	queued_only)
		local_json='{"check_runs":[
			{"name":"required-a","conclusion":null,"status":"queued"},
			{"name":"required-b","conclusion":"success","status":"completed"}
		]}'
		;;
	base_default_only | base_target_missing)
		local_json='{"check_runs":[
			{"name":"unrelated-ok","conclusion":"success","status":"completed"}
		]}'
		;;
	base_target_pending)
		local_json='{"check_runs":[
			{"name":"target-a","conclusion":null,"status":"in_progress"}
		]}'
		;;
	base_target_failed)
		local_json='{"check_runs":[
			{"name":"target-a","conclusion":"failure","status":"completed"}
		]}'
		;;
	base_target_pass)
		local_json='{"check_runs":[
			{"name":"target-a","conclusion":"success","status":"completed"}
		]}'
		;;
	expected_only)
		local_json='{"check_runs":[
			{"name":"required-b","conclusion":"success","status":"completed"}
		]}'
		;;
	skipping_only)
		local_json='{"check_runs":[
			{"name":"required-a","conclusion":"skipped","status":"completed"},
			{"name":"required-b","conclusion":"success","status":"completed"}
		]}'
		;;
	*)
		local_json='{"check_runs":[]}'
		;;
	esac
	apply_jq "$local_json" "$@"
	exit 0
fi

if [[ "$1" == "api" && "$*" == *"/commits/"* && "$*" == *"/status"* ]]; then
	if [[ "${MOCK_GH_MODE:-all_pass}" == "empty_required_current_pending_maintainer_gate_fallback" ]]; then
		apply_jq '{"statuses":[{"context":"maintainer-gate","state":"pending"}]}' "$@"
		exit 0
	fi
	apply_jq '{"statuses":[]}' "$@"
	exit 0
fi

# Unhandled gh invocations: silent success (we don't care about them here)
exit 0
EOF
	chmod +x "${TEST_ROOT}/bin/gh"
	return 0
}

test_required_checks_gh_reads_are_timeout_wrapped() {
	local required_checks_script="${REQUIRED_CHECKS_SCRIPT:-}"

	if [[ -z "$required_checks_script" ]]; then
		printf 'ERROR: REQUIRED_CHECKS_SCRIPT is empty or not set\n' >&2
		print_result "required-check gh reads use timeout wrapper" 1
		return 0
	fi

	if [[ ! -f "$required_checks_script" ]]; then
		printf 'ERROR: REQUIRED_CHECKS_SCRIPT file does not exist or is not a regular file: %s\n' "$required_checks_script" >&2
		print_result "required-check gh reads use timeout wrapper" 1
		return 0
	fi

	if { awk '{ if (sub(/\\$/, "")) { printf "%s", $0 } else { print } }' "$required_checks_script" |
		sed -E 's/_pmrc_gh_read[[:space:]]+gh[[:space:]]+(api|pr[[:space:]]+checks)//g' |
		grep -nE '^[[:space:]]*[^#]*(^|[[:space:]])gh[[:space:]]+(api|pr[[:space:]]+checks)([[:space:]]|$)'; } >/dev/null 2>&1; then
		print_result "required-check gh reads use timeout wrapper" 1
	else
		print_result "required-check gh reads use timeout wrapper" 0
	fi
	return 0
}

teardown_test_env() {
	if [[ -n "$TEST_ROOT" && -d "$TEST_ROOT" ]]; then
		rm -rf "$TEST_ROOT"
	fi
	return 0
}

eval_function_from_file() {
	local fn_name="$1"
	local source_file="$2"
	local fn_src=""
	fn_src=$(awk -v name="$fn_name" '
		$0 ~ "^" name "\\(\\) \\{" { capture = 1 }
		capture { print }
		capture && /^}$/ { capture = 0; exit }
	' "$source_file")
	if [[ -z "$fn_src" ]]; then
		printf 'ERROR: could not extract %s from %s\n' "$fn_name" "$source_file" >&2
		return 1
	fi
	# shellcheck disable=SC1090  # dynamic source from extracted helper
	eval "$fn_src"
	return 0
}

# Extract _pr_required_checks_pass plus its helper stack into the current shell.
define_function_under_test() {
	local checks_lib="${SCRIPT_DIR}/../shared-gh-wrappers-checks.sh"
	if [[ ! -f "$checks_lib" ]]; then
		printf 'ERROR: shared-gh-wrappers-checks.sh not found at %s\n' "$checks_lib" >&2
		return 1
	fi
	# shellcheck disable=SC1090  # dynamic source from sibling lib
	source "$checks_lib"
	# Load the required-check module constants before evaluating selected
	# functions in isolation; extracted functions reference the PMRC_* contract.
	# shellcheck disable=SC1090  # dynamic source from sibling lib
	source "$REQUIRED_CHECKS_SCRIPT"
	gh_pr_checks_exact_json() {
		local repo_slug="$1"
		local pr_number="$2"
		local selection_mode="$3"
		: "$repo_slug" "$pr_number" "$selection_mode"
		case "${MOCK_GH_MODE:-all_pass}" in
		empty_required_pending_fallback)
			printf '%s\n' '[
				{"name":"ShellCheck (macos-latest)","state":"PENDING","bucket":"pending"},
				{"name":"maintainer-gate","state":"SUCCESS","bucket":"pass"}
			]'
			return 8
			;;
		empty_required_stale_maintainer_gate_fallback | empty_required_current_pending_maintainer_gate_fallback)
			printf '%s\n' '[
				{"name":"Complexity Analysis","state":"SUCCESS","bucket":"pass"},
				{"name":"maintainer-gate","state":"PENDING","bucket":"pending"}
			]'
			return 8
			;;
		pr_checks_empty_failure)
			printf '%s\n' 'exact check read unavailable' >&2
			return 2
			;;
		*)
			printf "%s\n" "no required checks reported on the 'fixture-branch' branch" >&2
			return 1
			;;
		esac
	}
	gh_pr_view() {
		if gh pr view "$@"; then
			return 0
		fi
		return 1
	}

	eval_function_from_file _check_required_checks_passing "$MERGE_SCRIPT" || return 1
	eval_function_from_file _pr_required_checks_pass "$MERGE_SCRIPT" || return 1
	eval_function_from_file _pmrc_gh_read "$REQUIRED_CHECKS_SCRIPT" || return 1
	eval_function_from_file _pmrc_pr_base_required_contexts "$REQUIRED_CHECKS_SCRIPT" || return 1
	eval_function_from_file _check_required_pr_checks_passing_fallback "$REQUIRED_CHECKS_SCRIPT" || return 1
	eval_function_from_file _ruleset_required_review_policy_for_default_branch "$REQUIRED_CHECKS_SCRIPT" || return 1
	eval_function_from_file _ruleset_required_review_count_for_default_branch "$REQUIRED_CHECKS_SCRIPT" || return 1
	eval_function_from_file _check_ruleset_required_reviews_passing "$REQUIRED_CHECKS_SCRIPT" || return 1
	eval_function_from_file _check_required_checks_has_terminal_failure "$REQUIRED_CHECKS_SCRIPT" || return 1
	eval_function_from_file _check_required_checks_have_pending_or_in_progress "$REQUIRED_CHECKS_SCRIPT" || return 1
	return 0
}

assert_function_returns() {
	local expected_rc="$1"
	local label="$2"
	local actual_rc=0
	_pr_required_checks_pass "19023" "marcusquinn/aidevops" || actual_rc=$?
	if [[ "$actual_rc" -eq "$expected_rc" ]]; then
		print_result "$label" 0
	else
		print_result "$label" 1 "Expected rc=$expected_rc, got rc=$actual_rc"
	fi
	return 0
}

assert_passing_check_returns() {
	local expected_rc="$1"
	local label="$2"
	local actual_rc=0
	_check_required_checks_passing "marcusquinn/aidevops" "19023" || actual_rc=$?
	if [[ "$actual_rc" -eq "$expected_rc" ]]; then
		print_result "$label" 0
	else
		print_result "$label" 1 "Expected rc=$expected_rc, got rc=$actual_rc"
	fi
	return 0
}

assert_pr_checks_fallback_returns() {
	local expected_rc="$1"
	local expected_output="$2"
	local label="$3"
	local actual_rc=0
	local actual_output=""
	actual_output=$(_check_required_pr_checks_passing_fallback "marcusquinn/aidevops" "19023") || actual_rc=$?
	if [[ "$actual_rc" -eq "$expected_rc" && "$actual_output" == "$expected_output" ]]; then
		print_result "$label" 0
	else
		print_result "$label" 1 "Expected rc=$expected_rc output='$expected_output', got rc=$actual_rc output='$actual_output'"
	fi
	return 0
}

assert_ruleset_review_gate_returns() {
	local expected_rc="$1"
	local label="$2"
	local expected_head_sha="${3:-abc123def456789000000000000000000000abcd}"
	local actual_rc=0
	_check_ruleset_required_reviews_passing "marcusquinn/aidevops" "19023" "author" "$expected_head_sha" || actual_rc=$?
	if [[ "$actual_rc" -eq "$expected_rc" ]]; then
		print_result "$label" 0
	else
		print_result "$label" 1 "Expected rc=$expected_rc, got rc=$actual_rc"
	fi
	return 0
}

assert_ruleset_review_policy_output() {
	local expected_output="$1"
	local label="$2"
	local actual_output=""
	actual_output=$(_ruleset_required_review_policy_for_default_branch "marcusquinn/aidevops" "main") || actual_output="ERR"
	if [[ "$actual_output" == "$expected_output" ]]; then
		print_result "$label" 0
	else
		print_result "$label" 1 "Expected output='$expected_output', got output='$actual_output'"
	fi
	return 0
}

assert_ruleset_review_count_output() {
	local expected_output="$1"
	local label="$2"
	local rulesets_json="${3:-}"
	local actual_output=""
	actual_output=$(_ruleset_required_review_count_for_default_branch "marcusquinn/aidevops" "main" "$rulesets_json") || actual_output="ERR"
	if [[ "$actual_output" == "$expected_output" ]]; then
		print_result "$label" 0
	else
		print_result "$label" 1 "Expected output='$expected_output', got output='$actual_output'"
	fi
	return 0
}

assert_gh_call_absent() {
	local pattern="$1"
	local label="$2"
	if grep -Fxq -- "$pattern" "$GH_CALL_LOG" 2>/dev/null; then
		print_result "$label" 1 "Unexpected gh invocation: $pattern"
	else
		print_result "$label" 0
	fi
	return 0
}

assert_gh_call_contains() {
	local pattern="$1"
	local label="$2"
	if grep -Fq -- "$pattern" "$GH_CALL_LOG" 2>/dev/null; then
		print_result "$label" 0
	else
		print_result "$label" 1 "Expected gh invocation containing: $pattern"
	fi
	return 0
}

assert_ruleset_contexts_output() {
	local expected_output="$1"
	local label="$2"
	local actual_output=""
	actual_output=$(_required_contexts_from_rulesets_for_default_branch "marcusquinn/aidevops" "main") || actual_output="ERR"
	if [[ "$actual_output" == "$expected_output" ]]; then
		print_result "$label" 0
	else
		print_result "$label" 1 "Expected output='$expected_output', got output='$actual_output'"
	fi
	return 0
}

assert_log_contains() {
	local pattern="$1"
	local label="$2"
	if grep -q -- "$pattern" "$LOGFILE" 2>/dev/null; then
		print_result "$label" 0
	else
		print_result "$label" 1 "Expected log line matching: $pattern"
	fi
	return 0
}

assert_log_empty() {
	local label="$1"
	if [[ ! -s "$LOGFILE" ]]; then
		print_result "$label" 0
	else
		local contents
		contents=$(cat "$LOGFILE")
		print_result "$label" 1 "Expected empty log, got: $contents"
	fi
	return 0
}

assert_gh_call_uses_rest_check_runs() {
	local label="$1"
	if grep -q -- "/check-runs" "$GH_CALL_LOG" 2>/dev/null; then
		print_result "$label" 0
	else
		print_result "$label" 1 "Expected REST check-runs invocation"
	fi
	return 0
}

test_all_pass_allows_merge() {
	: >"$GH_CALL_LOG"
	: >"$LOGFILE"
	export MOCK_GH_MODE="all_pass"
	assert_function_returns 0 "all required checks passing → merge allowed"
	assert_gh_call_uses_rest_check_runs "all_pass: REST check-runs called"
	assert_log_contains "no terminal failed required contexts" \
		"all_pass: pass message logged"
	return 0
}

test_post_merge_advisory_failure_ignored() {
	# Simulates the GH#18787 regression: statusCheckRollup would have
	# flagged "Sync Issue Hygiene on PR Merge" as FAILURE, but
	# branch-protection required contexts exclude that advisory workflow, so it
	# is invisible to the required-context gate.
	# all_pass mock represents that state: two required checks, both pass.
	: >"$GH_CALL_LOG"
	: >"$LOGFILE"
	export MOCK_GH_MODE="all_pass"
	assert_function_returns 0 "post-merge advisory failure (outside required set) → merge allowed (GH#18787 regression)"
	return 0
}

test_required_failure_blocks_merge() {
	: >"$GH_CALL_LOG"
	: >"$LOGFILE"
	export MOCK_GH_MODE="one_fail"
	assert_function_returns 1 "one required check-run failure → merge blocked"
	assert_log_contains "terminal failed required context" \
		"one_fail: required-context failure logged"
	assert_log_contains "REST required checks have terminal failure" \
		"one_fail: wrapper skip reason logged"
	return 0
}

test_required_cancel_blocks_merge() {
	: >"$GH_CALL_LOG"
	: >"$LOGFILE"
	export MOCK_GH_MODE="one_cancel"
	assert_function_returns 1 "required check-run cancelled → merge blocked"
	assert_log_contains "terminal failed required context" \
		"one_cancel: required-context failure logged"
	return 0
}

test_required_action_required_is_non_terminal() {
	: >"$GH_CALL_LOG"
	: >"$LOGFILE"
	export MOCK_GH_MODE="action_required"
	assert_function_returns 0 "required check-run action_required → no CI repair routing"
	assert_log_contains "no terminal failed required contexts" \
		"action_required: non-terminal classification logged"
	return 0
}

test_empty_required_set_allows_merge() {
	# Repo has no required checks defined in branch protection — nothing
	# is failing, so the gate must allow the merge.
	: >"$GH_CALL_LOG"
	: >"$LOGFILE"
	export MOCK_GH_MODE="empty_required"
	assert_function_returns 0 "empty required-checks set → merge allowed"
	assert_log_contains "no required contexts" \
		"empty_required: empty-context pass logged"
	return 0
}

test_empty_required_pending_fallback_blocks_ready_merge() {
	# GH#24311: branch/ruleset APIs can expose no contexts while GitHub's
	# PR-level required-check view still has pending required checks. The strict
	# passing gate must not count such a PR as merge-ready / zero-progress-eligible.
	: >"$GH_CALL_LOG"
	: >"$LOGFILE"
	export MOCK_GH_MODE="empty_required_pending_fallback"
	assert_passing_check_returns 1 "empty branch contexts + pending PR required check → strict passing gate blocks"
	assert_log_contains "PR-level required checks are not passing" \
		"empty_required_pending_fallback: fallback skip reason logged"
	return 0
}

test_empty_required_stale_maintainer_gate_fallback_allows_merge() {
	# GH#26894: maintainer-gate can leave a legacy commit status pending after
	# its current-head CheckRun has completed successfully. That stale alias must
	# not hold an otherwise ready worker PR in the zero-progress denominator.
	: >"$GH_CALL_LOG"
	: >"$LOGFILE"
	export MOCK_GH_MODE="empty_required_stale_maintainer_gate_fallback"
	assert_passing_check_returns 0 "empty branch contexts + stale maintainer-gate status with passing CheckRun → allowed"
	return 0
}

test_empty_required_current_pending_maintainer_gate_fallback_blocks_merge() {
	# GH#26899: if the current head still has a pending maintainer-gate status
	# context, GitHub can reject admin merge even though the maintainer-gate
	# CheckRun succeeded. Treat that as active, not stale, so pulse defers instead
	# of counting repeated failed admin merge attempts as zero-progress cycles.
	: >"$GH_CALL_LOG"
	: >"$LOGFILE"
	export MOCK_GH_MODE="empty_required_current_pending_maintainer_gate_fallback"
	assert_passing_check_returns 1 "empty branch contexts + current pending maintainer-gate status → strict passing gate blocks"
	assert_log_contains "PR-level required checks are not passing" \
		"current pending maintainer-gate: fallback skip reason logged"
	return 0
}

test_pr_checks_empty_success_outputs_json_array() {
	: >"$GH_CALL_LOG"
	: >"$LOGFILE"
	export MOCK_GH_MODE="all_pass"
	assert_pr_checks_fallback_returns 0 "[]" "empty PR required-checks success → fallback emits JSON array"
	return 0
}

test_pr_checks_empty_failure_fails_closed() {
	: >"$GH_CALL_LOG"
	: >"$LOGFILE"
	export MOCK_GH_MODE="pr_checks_empty_failure"
	assert_pr_checks_fallback_returns 2 "" "empty PR required-checks failure → fallback fails closed"
	return 0
}

test_pending_required_blocks_merge() {
	# t3567 semantics: pending required checks are not terminal failures, so the
	# CI repair/close/requeue gate must not fire while GitHub is still running CI.
	: >"$GH_CALL_LOG"
	: >"$LOGFILE"
	export MOCK_GH_MODE="pending_only"
	assert_function_returns 0 "pending required check → no CI repair routing"
	assert_log_contains "no terminal failed required contexts" \
		"pending_required: non-terminal classification logged"
	return 0
}

test_queued_required_is_non_terminal() {
	: >"$GH_CALL_LOG"
	: >"$LOGFILE"
	export MOCK_GH_MODE="queued_only"
	assert_function_returns 0 "queued required check → no CI repair routing"
	assert_log_contains "no terminal failed required contexts" \
		"queued_required: non-terminal classification logged"
	return 0
}

test_expected_required_is_non_terminal() {
	: >"$GH_CALL_LOG"
	: >"$LOGFILE"
	export MOCK_GH_MODE="expected_only"
	assert_function_returns 0 "expected required check → no CI repair routing"
	assert_log_contains "no terminal failed required contexts" \
		"expected_required: non-terminal classification logged"
	return 0
}

test_skipping_required_allows_merge() {
	# Skipping = the required check didn't run (conditional job skipped).
	# Not a failure, not counted.
	: >"$GH_CALL_LOG"
	: >"$LOGFILE"
	export MOCK_GH_MODE="skipping_only"
	assert_function_returns 0 "skipping required check → merge allowed"
	return 0
}

test_terminal_classifier_uses_supplied_head() {
	: >"$GH_CALL_LOG"
	: >"$LOGFILE"
	export MOCK_GH_MODE="one_fail"
	local actual_rc=0
	_check_required_checks_has_terminal_failure "marcusquinn/aidevops" "19023" "review-head-terminal" || actual_rc=$?
	if [[ "$actual_rc" -ne 0 ]]; then
		print_result "terminal classifier binds checks to supplied head" 1 "Expected rc=0, got rc=${actual_rc}"
	elif ! grep -Fq -- "/commits/review-head-terminal/check-runs" "$GH_CALL_LOG"; then
		print_result "terminal classifier binds checks to supplied head" 1 "Expected supplied SHA in REST check-run call"
	elif grep -Fq -- "--json headRefOid" "$GH_CALL_LOG"; then
		print_result "terminal classifier binds checks to supplied head" 1 "Unexpected volatile headRefOid lookup"
	else
		print_result "terminal classifier binds checks to supplied head" 0
	fi
	return 0
}

# GH#42763: run a PR-level predicate for a given PR base and assert its rc.
# Args: $1=expected rc, $2=label, $3=mode, $4=PR base (main|lts|FAIL|EMPTY),
#       $5=function (passing|terminal)
assert_base_aware_returns() {
	local expected_rc="$1" label="$2" mode="$3" pr_base="$4" fn="$5"
	local actual_rc=0
	: >"$LOGFILE"
	export MOCK_GH_MODE="$mode" MOCK_PR_BASE="$pr_base"
	if [[ "$fn" == "passing" ]]; then
		_check_required_checks_passing "marcusquinn/aidevops" "19023" "abc123def456789000000000000000000000abcd" >/dev/null || actual_rc=$?
	else
		_check_required_checks_has_terminal_failure "marcusquinn/aidevops" "19023" "abc123def456789000000000000000000000abcd" || actual_rc=$?
	fi
	unset MOCK_PR_BASE
	if [[ "$actual_rc" -eq "$expected_rc" ]]; then
		print_result "$label" 0
	else
		print_result "$label" 1 "Expected rc=$expected_rc, got rc=$actual_rc"
	fi
	return 0
}

test_pr_base_aware_required_contexts() {
	local cache_dir="${TEST_ROOT}/contexts-cache"
	mkdir -p "$cache_dir"
	export AIDEVOPS_PULSE_REQUIRED_CONTEXTS_CACHE_DIR="$cache_dir"

	# Default branch requires four contexts; the PR targets unprotected "lts".
	# Prime the default-branch lookup first, in the same cache lifetime.
	export MOCK_GH_MODE="base_default_only"
	local primed=""
	primed=$(_required_contexts_for_default_branch "marcusquinn/aidevops") || primed="ERR"
	if [[ "$primed" == *Unit\ Tests* ]]; then
		print_result "base-aware: default-branch lookup primed with four contexts" 0
	else
		print_result "base-aware: default-branch lookup primed with four contexts" 1 "got '$primed'"
	fi
	assert_base_aware_returns 0 "base-aware: unprotected non-default base not stalled by default contexts" \
		base_default_only lts passing
	assert_base_aware_returns 1 "base-aware: unprotected non-default base has no terminal failure" \
		base_default_only lts terminal
	assert_base_aware_returns 1 "base-aware: default-base PR still blocked by four never-reported contexts" \
		base_default_only main passing
	rm -rf "$cache_dir"

	# Reverse: only the non-default target requires a context.
	mkdir -p "$cache_dir"
	assert_base_aware_returns 0 "base-aware: target-required check passing allows merge" \
		base_target_pass lts passing
	assert_base_aware_returns 1 "base-aware: target-required check missing blocks (default requires none)" \
		base_target_missing lts passing
	assert_base_aware_returns 1 "base-aware: target-required check pending blocks" \
		base_target_pending lts passing
	assert_base_aware_returns 1 "base-aware: target-required check failed blocks" \
		base_target_failed lts passing
	assert_base_aware_returns 0 "base-aware: terminal classifier flags failed target check" \
		base_target_failed lts terminal
	assert_base_aware_returns 1 "base-aware: terminal classifier ignores pending target check" \
		base_target_pending lts terminal
	assert_base_aware_returns 1 "base-aware: terminal classifier ignores missing target check" \
		base_target_missing lts terminal
	assert_base_aware_returns 1 "base-aware: default-base PR is not gated by target-only context" \
		base_target_failed main terminal
	rm -rf "$cache_dir"

	# Unknown base and rules lookup failure must fail closed, never pass.
	assert_base_aware_returns 1 "base-aware: base lookup failure fails closed (passing)" \
		base_default_only FAIL passing
	assert_base_aware_returns 1 "base-aware: empty base fails closed (passing)" \
		base_default_only EMPTY passing
	assert_base_aware_returns 2 "base-aware: base lookup failure defers terminal classifier" \
		base_default_only FAIL terminal
	assert_base_aware_returns 1 "base-aware: rules lookup failure fails closed (passing)" \
		rulesets_generic_forbidden lts passing
	assert_base_aware_returns 2 "base-aware: rules lookup failure defers terminal classifier" \
		rulesets_generic_forbidden lts terminal

	unset AIDEVOPS_PULSE_REQUIRED_CONTEXTS_CACHE_DIR
	export MOCK_GH_MODE="all_pass"
	return 0
}

test_pending_classifier_uses_supplied_head() {
	: >"$GH_CALL_LOG"
	: >"$LOGFILE"
	export MOCK_GH_MODE="pending_only"
	local actual_rc=0
	_check_required_checks_have_pending_or_in_progress "marcusquinn/aidevops" "19023" "review-head-pending" || actual_rc=$?
	if [[ "$actual_rc" -ne 0 ]]; then
		print_result "pending classifier binds checks to supplied head" 1 "Expected rc=0, got rc=${actual_rc}"
	elif ! grep -Fq -- "/commits/review-head-pending/check-runs" "$GH_CALL_LOG"; then
		print_result "pending classifier binds checks to supplied head" 1 "Expected supplied SHA in REST check-run call"
	elif grep -Fq -- "--json headRefOid" "$GH_CALL_LOG"; then
		print_result "pending classifier binds checks to supplied head" 1 "Unexpected volatile headRefOid lookup"
	else
		print_result "pending classifier binds checks to supplied head" 0
	fi
	return 0
}

test_ruleset_review_only_missing_blocks_merge() {
	: >"$GH_CALL_LOG"
	: >"$LOGFILE"
	export MOCK_GH_MODE="ruleset_review_only_missing"
	assert_ruleset_review_count_output "1" "ruleset-only pull_request approval count extracted"
	assert_ruleset_review_gate_returns 1 "ruleset-only missing approval → merge blocked (GH#24577)"
	assert_log_contains "0/1 ruleset-required approval" \
		"ruleset-only missing approval: skip reason logged"
	assert_log_contains "diagnostic transport=success pages=1 reviews=0 state_changing=0 expected_head_state_changing=0 payload_bytes=4" \
		"ruleset-only missing approval: privacy-safe response shape logged"
	if grep -Fq -- "pulse-ruleset-reviews-rest|api repos/marcusquinn/aidevops/pulls/19023/reviews?per_page=100 --paginate --slurp" "$GH_ROUTE_LOG"; then
		print_result "ruleset review fetch has stable REST route attribution" 0
	else
		print_result "ruleset review fetch has stable REST route attribution" 1 "Expected pulse-ruleset-reviews-rest attribution"
	fi
	return 0
}

test_ruleset_review_count_accepts_prefetched_rulesets_json() {
	: >"$GH_CALL_LOG"
	: >"$LOGFILE"
	export MOCK_GH_MODE="ruleset_review_only_missing"
	assert_ruleset_review_count_output "1" \
		"pre-fetched rulesets JSON skips rulesets list fetch" \
		'[{"id":101,"enforcement":"active","target":"branch"}]'
	assert_gh_call_absent "api repos/marcusquinn/aidevops/rulesets" \
		"pre-fetched rulesets JSON avoids redundant rulesets list API call"
	return 0
}

test_ruleset_review_only_approved_allows_merge() {
	: >"$GH_CALL_LOG"
	: >"$LOGFILE"
	export MOCK_GH_MODE="ruleset_review_only_approved"
	assert_ruleset_review_gate_returns 0 "ruleset-only satisfied approval → merge allowed (GH#24577)"
	assert_log_contains "satisfies 1/1 ruleset-required approval" \
		"ruleset-only satisfied approval: pass logged"
	assert_gh_call_contains "pulls/19023/reviews?per_page=100 --paginate --slurp" \
		"ruleset approval gate uses paginated REST reviews endpoint"
	assert_gh_call_absent "pr view 19023 --repo marcusquinn/aidevops --json reviews" \
		"ruleset approval gate avoids GraphQL review fetch"
	return 0
}

test_ruleset_stale_head_approval_rejected_when_dismiss_on_push() {
	: >"$GH_CALL_LOG"
	: >"$LOGFILE"
	export MOCK_GH_MODE="ruleset_review_stale_head_dismiss"
	assert_ruleset_review_policy_output $'1\t1' "dismiss-on-push policy requires all approvals on current head"
	assert_ruleset_review_gate_returns 1 "old-head approval rejected under dismiss-on-push freshness policy"
	assert_log_contains "including 0/1 required on expected head" \
		"stale approval rejection records current-head evidence"
	return 0
}

test_ruleset_current_head_approval_accepted_when_last_push_required() {
	: >"$GH_CALL_LOG"
	: >"$LOGFILE"
	export MOCK_GH_MODE="ruleset_review_current_head_last_push"
	assert_ruleset_review_policy_output $'2\t1' "last-push policy requires one of two approvals on current head"
	assert_ruleset_review_gate_returns 0 "current-head approval satisfies last-push freshness policy"
	return 0
}

test_ruleset_current_head_dismissed_approval_rejected() {
	: >"$GH_CALL_LOG"
	: >"$LOGFILE"
	export MOCK_GH_MODE="ruleset_review_current_head_dismissed"
	assert_ruleset_review_gate_returns 1 "dismissed current-head approval does not satisfy freshness policy"
	return 0
}

test_ruleset_unknown_freshness_policy_fails_closed() {
	: >"$GH_CALL_LOG"
	: >"$LOGFILE"
	export MOCK_GH_MODE="ruleset_review_unknown_freshness"
	assert_ruleset_review_policy_output "ERR" "missing ruleset freshness fields fail policy parsing"
	assert_ruleset_review_gate_returns 1 "unknown ruleset freshness evidence fails closed"
	assert_log_contains "pull-request policy parse failed" \
		"unknown freshness evidence records fail-closed policy error"
	return 0
}

test_ruleset_latest_review_state_controls_approval() {
	: >"$GH_CALL_LOG"
	: >"$LOGFILE"
	export MOCK_GH_MODE="ruleset_review_latest_changes_requested"
	assert_ruleset_review_gate_returns 1 "latest CHANGES_REQUESTED revokes prior approval"
	assert_log_contains "0/1 ruleset-required approval" \
		"latest review state: revoked approval logged"
	return 0
}

test_ruleset_paginated_latest_approval_allows_merge() {
	: >"$GH_CALL_LOG"
	: >"$LOGFILE"
	export MOCK_GH_MODE="ruleset_review_paginated_approved"
	assert_ruleset_review_gate_returns 0 "later REST page approval supersedes prior change request"
	return 0
}

test_ruleset_author_approval_does_not_count() {
	: >"$GH_CALL_LOG"
	: >"$LOGFILE"
	export MOCK_GH_MODE="ruleset_review_author_only"
	assert_ruleset_review_gate_returns 1 "PR author approval does not satisfy ruleset"
	if grep -Fq -- "PRIVATE-REVIEW-BODY" "$LOGFILE"; then
		print_result "ruleset review diagnostics omit review bodies" 1 "Private fixture body leaked into diagnostics"
	else
		print_result "ruleset review diagnostics omit review bodies" 0
	fi
	return 0
}

test_ruleset_malformed_reviews_fail_closed() {
	: >"$GH_CALL_LOG"
	: >"$LOGFILE"
	export MOCK_GH_MODE="ruleset_review_malformed_response"
	assert_ruleset_review_gate_returns 1 "malformed REST review pages fail closed"
	assert_log_contains "review parse failed" \
		"malformed REST review pages: parse failure logged"
	return 0
}

test_ruleset_malformed_review_element_fails_closed() {
	: >"$GH_CALL_LOG"
	: >"$LOGFILE"
	export MOCK_GH_MODE="ruleset_review_malformed_element"
	assert_ruleset_review_gate_returns 1 "non-object REST review element fails closed"
	assert_log_contains "review parse failed" \
		"non-object REST review element: parse failure logged"
	return 0
}

test_ruleset_review_fetch_error_fails_closed() {
	: >"$GH_CALL_LOG"
	: >"$LOGFILE"
	export MOCK_GH_MODE="ruleset_review_fetch_error"
	assert_ruleset_review_gate_returns 1 "REST review fetch error fails closed"
	assert_log_contains "review fetch failed" \
		"REST review fetch error: failure logged"
	return 0
}

test_ruleset_review_local_deferral_propagates_diagnostic() {
	: >"$GH_CALL_LOG"
	: >"$LOGFILE"
	export MOCK_GH_MODE="ruleset_review_local_deferral"
	local actual_rc=0 diagnostics=""
	diagnostics=$(_check_ruleset_required_reviews_passing "marcusquinn/aidevops" "19023" "author" "abc123def456789000000000000000000000abcd" 2>&1) || actual_rc=$?
	if [[ "$actual_rc" -ne 1 ]]; then
		print_result "ruleset review local deferral fails closed" 1 "Expected rc=1, got rc=${actual_rc}"
	elif [[ "$diagnostics" != *"error_kind=github-api-read-deferred attempted=false deferred_by=local_admission"* ]]; then
		print_result "ruleset review local deferral propagates admission diagnostic" 1 "Missing authoritative local-deferral diagnostic"
	else
		print_result "ruleset review local deferral propagates admission diagnostic" 0
	fi
	assert_log_contains "transport=failed" \
		"ruleset review local deferral records failed transport without raw response"
	return 0
}

test_ruleset_mixed_review_status_preserves_both_gates() {
	: >"$GH_CALL_LOG"
	: >"$LOGFILE"
	export MOCK_GH_MODE="ruleset_mixed_review_status"
	assert_ruleset_review_count_output "1" "mixed ruleset review count extracted"
	assert_ruleset_contexts_output "required-a" "mixed ruleset status context still extracted"
	assert_ruleset_review_gate_returns 0 "mixed ruleset satisfied approval → review gate allows"
	return 0
}

test_ruleset_review_zero_does_not_require_approval() {
	: >"$GH_CALL_LOG"
	: >"$LOGFILE"
	export MOCK_GH_MODE="ruleset_review_zero"
	assert_ruleset_review_count_output "0" "ruleset pull_request count zero extracted as no gate"
	assert_ruleset_review_gate_returns 0 "ruleset approval count zero → merge allowed (GH#24577)"
	return 0
}

test_ruleset_review_malformed_optional_fails_closed() {
	: >"$GH_CALL_LOG"
	: >"$LOGFILE"
	export MOCK_GH_MODE="ruleset_review_malformed_optional"
	assert_ruleset_review_count_output "ERR" "malformed ruleset detail fails approval policy parsing"
	assert_ruleset_review_gate_returns 1 "malformed ruleset detail fails closed"
	assert_log_contains "ruleset detail 101 parse failed" \
		"malformed ruleset detail records fail-closed schema error"
	return 0
}

test_rulesets_empty_list_resolves_empty() {
	: >"$GH_CALL_LOG"
	: >"$LOGFILE"
	export MOCK_GH_MODE="all_pass"
	assert_ruleset_contexts_output "" "successful empty rulesets list resolves to empty contexts"
	assert_log_empty "successful empty rulesets list writes no failure evidence"
	return 0
}

test_rulesets_private_plan_unavailable_resolves_empty() {
	: >"$GH_CALL_LOG"
	: >"$LOGFILE"
	export MOCK_GH_MODE="rulesets_private_plan_unavailable"
	assert_ruleset_contexts_output "" "private-plan rulesets 403 resolves to empty contexts"
	assert_log_contains "rulesets unavailable.*private plan (HTTP 403).*empty contexts" \
		"private-plan rulesets 403 writes narrow classification evidence"
	return 0
}

test_rulesets_generic_forbidden_fails_closed() {
	: >"$GH_CALL_LOG"
	: >"$LOGFILE"
	export MOCK_GH_MODE="rulesets_generic_forbidden"
	assert_ruleset_contexts_output "ERR" "generic rulesets 403 remains fail-closed"
	assert_log_contains "rulesets list failed.*caller will fail closed" \
		"generic rulesets 403 writes fail-closed evidence"
	return 0
}

test_classic_settings_404_branch_evidence() {
	local mode="" contexts="" rc=0 expected="" expected_rc=0 first="" second=""
	for mode in pass pending fail union checks_only unprotected unknown malformed false_contexts false_checks unavailable; do
		export MOCK_GH_MODE="classic404_${mode}"
		rc=0
		contexts=$(_required_contexts_for_default_branch "owner/repo") || rc=$?
		expected_rc=0
		case "$mode" in
		pass | pending | fail) expected=$'required-a\nrequired-b' ;;
		union) expected=$'required-a\nrequired-b\nrequired-c' ;;
		checks_only) expected="required-b" ;;
		unprotected) expected="" ;;
		*) expected=""; expected_rc=1 ;;
		esac
		if [[ "$contexts" == "$expected" && "$rc" -eq "$expected_rc" ]]; then
			print_result "classic settings 404: ${mode} preserves branch evidence" 0
		else
			print_result "classic settings 404: ${mode} preserves branch evidence" 1 "rc=${rc} contexts=${contexts}"
		fi
	done
	export MOCK_GH_MODE="classic404_pass"
	assert_passing_check_returns 0 "protected branch with settings 404 and passing checks allows merge"
	export MOCK_GH_MODE="classic404_pending"
	assert_passing_check_returns 1 "protected branch with settings 404 and pending checks blocks merge"
	export MOCK_GH_MODE="classic404_fail"
	assert_passing_check_returns 1 "protected branch with settings 404 and failing checks blocks merge"

	mkdir -p "${TEST_ROOT}/contexts-cache"
	export AIDEVOPS_PULSE_REQUIRED_CONTEXTS_CACHE_DIR="${TEST_ROOT}/contexts-cache"
	for mode in unknown malformed false_contexts false_checks unavailable; do
		export MOCK_GH_MODE="classic404_${mode}"
		rc=0
		contexts=$(_required_contexts_for_default_branch "owner/repo") || rc=$?
		if [[ "$rc" -eq 1 && ! -f "${AIDEVOPS_PULSE_REQUIRED_CONTEXTS_CACHE_DIR}/owner_repo.rc" ]]; then
			print_result "${mode} classic requirements are not cached as empty success" 0
		else
			print_result "${mode} classic requirements are not cached as empty success" 1
		fi
	done
	export MOCK_GH_MODE="classic404_pass"
	first=$(_required_contexts_for_default_branch "owner/repo")
	export MOCK_GH_MODE="classic404_unavailable"
	second=$(_required_contexts_for_default_branch "owner/repo")
	if [[ "$first" == $'required-a\nrequired-b' && "$second" == "$first" ]]; then
		print_result "cached fallback retains nonempty protected-branch requirements" 0
	else
		print_result "cached fallback retains nonempty protected-branch requirements" 1
	fi
	unset AIDEVOPS_PULSE_REQUIRED_CONTEXTS_CACHE_DIR
	export MOCK_CLASSIC_PRIVATE_PLAN=true
	for mode in pass unprotected unknown; do
		export MOCK_GH_MODE="classic404_${mode}"
		rc=0
		contexts=$(_required_contexts_for_default_branch "owner/repo") || rc=$?
		if [[ "$mode" == pass && "$rc" -eq 0 && "$contexts" == $'required-a\nrequired-b' ]] ||
			[[ "$mode" == unprotected && "$rc" -eq 0 && -z "$contexts" ]] ||
			[[ "$mode" == unknown && "$rc" -eq 1 && -z "$contexts" ]]; then
			print_result "private-plan settings 403 preserves ${mode} branch evidence" 0
		else
			print_result "private-plan settings 403 preserves ${mode} branch evidence" 1
		fi
	done
	unset MOCK_CLASSIC_PRIVATE_PLAN
	export MOCK_CLASSIC_BODY_ONLY=true
	for mode in pass unprotected; do
		export MOCK_GH_MODE="classic404_${mode}"
		rc=0
		contexts=$(_required_contexts_for_default_branch "owner/repo") || rc=$?
		if [[ "$mode" == pass && "$rc" -eq 0 && "$contexts" == $'required-a\nrequired-b' ]] ||
			[[ "$mode" == unprotected && "$rc" -eq 0 && -z "$contexts" ]]; then
			print_result "body-only 404 (stderr dropped) classified for ${mode} (GH#36866)" 0
		else
			print_result "body-only 404 (stderr dropped) classified for ${mode} (GH#36866)" 1
		fi
	done
	unset MOCK_CLASSIC_BODY_ONLY
	return 0
}

# GH#37026: run _required_contexts_for_default_branch twice through the real
# _gh_with_timeout transport (cooldown preflight, capture, replay, cooldown
# recording) instead of the bare-command fallback in _pmrc_gh_read. A second
# call exposes any cooldown or admission state recorded by the first.
_required_contexts_via_real_transport_twice() {
	local flag="$1"
	local mode="$2"
	(
		export HOME="${TEST_ROOT}/transport-home"
		mkdir -p "$HOME"
		export "${flag}=true"
		export MOCK_GH_MODE="$mode"
		# The boot/recovery read ramp depends on host uptime; keep it
		# deterministic. Cooldown preflight and recording stay active.
		export AIDEVOPS_GH_READ_RAMP_ENABLED=0
		unset AIDEVOPS_PULSE_REQUIRED_CONTEXTS_CACHE_DIR
		# shellcheck source=../shared-constants.sh
		source "${SCRIPT_DIR}/../shared-constants.sh"
		# shellcheck source=../shared-gh-wrappers.sh
		source "${SCRIPT_DIR}/../shared-gh-wrappers.sh"
		declare -F _gh_with_timeout >/dev/null 2>&1 || exit 3
		local call="" rc=0 contexts=""
		for call in 1 2; do
			rc=0
			contexts=$(_required_contexts_for_default_branch "owner/repo" 2>/dev/null) || rc=$?
			printf 'call%s rc=%s contexts=%s;' "$call" "$rc" "$(printf '%s' "$contexts" | tr '\n' ',')"
		done
	)
	return $?
}

test_classic_settings_failure_through_real_transport() {
	local flag="" mode="" expected_call="" actual="" protection_reads=0
	for flag in MOCK_CLASSIC_REAL_404 MOCK_CLASSIC_UNCLASSIFIED; do
		for mode in pass unprotected unknown; do
			: >"$LOGFILE"
			: >"$GH_CALL_LOG"
			case "$mode" in
			pass) expected_call="rc=0 contexts=required-a,required-b" ;;
			unprotected) expected_call="rc=0 contexts=" ;;
			*) expected_call="rc=1 contexts=" ;;
			esac
			actual=$(_required_contexts_via_real_transport_twice "$flag" "classic404_${mode}") || actual="subshell-failed rc=$?"
			protection_reads=$(grep -c 'protection/required_status_checks' "$GH_CALL_LOG" || true)
			if [[ "$actual" == "call1 ${expected_call};call2 ${expected_call};" && "$protection_reads" -eq 2 ]]; then
				print_result "real transport ${flag#MOCK_CLASSIC_} ${mode}: classic failure resolves via branch metadata twice (GH#37026)" 0
			else
				print_result "real transport ${flag#MOCK_CLASSIC_} ${mode}: classic failure resolves via branch metadata twice (GH#37026)" 1 \
					"got '${actual}' protection_reads=${protection_reads}"
			fi
		done
	done
	: >"$LOGFILE"
	_required_contexts_via_real_transport_twice MOCK_CLASSIC_UNCLASSIFIED classic404_unprotected >/dev/null || true
	assert_log_contains "branch metadata resolved classic requirements (GH#37026)" \
		"unclassified classic failure records branch-metadata recovery"
	if grep -q "branch protection API failed" "$LOGFILE"; then
		print_result "recovered classic failure is not logged as API failure" 1
	else
		print_result "recovered classic failure is not logged as API failure" 0
	fi

	: >"$LOGFILE"
	: >"$GH_CALL_LOG"
	actual=$(_required_contexts_via_real_transport_twice MOCK_CLASSIC_DEFERRED classic404_pass) || actual="subshell-failed"
	if [[ "$actual" == "call1 rc=1 contexts=;call2 rc=1 contexts=;" ]] &&
		! grep -q 'branches/main$' "$GH_CALL_LOG" &&
		grep -q "branch protection read deferred locally" "$LOGFILE" &&
		! grep -q "branch protection API failed" "$LOGFILE"; then
		print_result "local deferral fails closed as a deferral without extra reads (GH#37026)" 0
	else
		print_result "local deferral fails closed as a deferral without extra reads (GH#37026)" 1 "got '${actual}'"
	fi
	return 0
}

test_gh_api_error_fails_closed() {
	# gh exits 1 → the function MUST return 1 (fail-closed). A bubbling
	# gh error must never auto-merge when --admin would bypass branch
	# protection.
	: >"$GH_CALL_LOG"
	: >"$LOGFILE"
	export MOCK_GH_MODE="error"
	assert_function_returns 1 "required-context API error → merge blocked (fail-closed)"
	assert_log_contains "branch protection API failed" \
		"error: skip reason logged"
	assert_log_contains "REST required checks could not be classified" \
		"error: wrapper skip reason logged"
	return 0
}

main() {
	trap teardown_test_env EXIT
	setup_test_env

	if ! define_function_under_test; then
		printf 'FATAL: function extraction failed\n' >&2
		return 1
	fi

	test_all_pass_allows_merge
	test_post_merge_advisory_failure_ignored
	test_required_failure_blocks_merge
	test_required_cancel_blocks_merge
	test_required_action_required_is_non_terminal
	test_empty_required_set_allows_merge
	test_empty_required_pending_fallback_blocks_ready_merge
	test_pr_checks_empty_success_outputs_json_array
	test_pr_checks_empty_failure_fails_closed
	test_pending_required_blocks_merge
	test_queued_required_is_non_terminal
	test_expected_required_is_non_terminal
	test_skipping_required_allows_merge
	test_terminal_classifier_uses_supplied_head
	test_pending_classifier_uses_supplied_head
	test_pr_base_aware_required_contexts
	test_ruleset_review_only_missing_blocks_merge
	test_ruleset_review_count_accepts_prefetched_rulesets_json
	test_ruleset_review_only_approved_allows_merge
	test_ruleset_stale_head_approval_rejected_when_dismiss_on_push
	test_ruleset_current_head_approval_accepted_when_last_push_required
	test_ruleset_current_head_dismissed_approval_rejected
	test_ruleset_unknown_freshness_policy_fails_closed
	test_ruleset_latest_review_state_controls_approval
	test_ruleset_paginated_latest_approval_allows_merge
	test_ruleset_author_approval_does_not_count
	test_ruleset_malformed_reviews_fail_closed
	test_ruleset_malformed_review_element_fails_closed
	test_ruleset_review_fetch_error_fails_closed
	test_ruleset_review_local_deferral_propagates_diagnostic
	test_ruleset_mixed_review_status_preserves_both_gates
	test_ruleset_review_zero_does_not_require_approval
	test_ruleset_review_malformed_optional_fails_closed
	test_rulesets_empty_list_resolves_empty
	test_rulesets_private_plan_unavailable_resolves_empty
	test_rulesets_generic_forbidden_fails_closed
	test_classic_settings_404_branch_evidence
	test_classic_settings_failure_through_real_transport
	test_gh_api_error_fails_closed
	test_required_checks_gh_reads_are_timeout_wrapped
	test_empty_required_stale_maintainer_gate_fallback_allows_merge
	test_empty_required_current_pending_maintainer_gate_fallback_blocks_merge

	printf '\nRan %s tests, %s failed.\n' "$TESTS_RUN" "$TESTS_FAILED"
	if [[ "$TESTS_FAILED" -gt 0 ]]; then
		return 1
	fi
	return 0
}

main "$@"
