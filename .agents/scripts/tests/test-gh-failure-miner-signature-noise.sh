#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# Regression guard for GH#26113/GH#26127/GH#27738/GH#29522: gh-failure-miner must not
# cluster GitHub runner-echoed shell source as failure signatures.

set -u

if [[ -t 1 ]]; then
	TEST_GREEN=$'\033[0;32m'
	TEST_RED=$'\033[0;31m'
	TEST_NC=$'\033[0m'
else
	TEST_GREEN="" TEST_RED="" TEST_NC=""
fi

TESTS_RUN=0
TESTS_FAILED=0

assert_equals() {
	local label="$1" expected="$2" actual="$3"
	TESTS_RUN=$((TESTS_RUN + 1))
	if [[ "$actual" == "$expected" ]]; then
		printf '%sPASS%s: %s\n' "$TEST_GREEN" "$TEST_NC" "$label"
	else
		TESTS_FAILED=$((TESTS_FAILED + 1))
		printf '%sFAIL%s: %s\n' "$TEST_RED" "$TEST_NC" "$label"
		printf '  expected: %s\n' "$(printf '%q' "$expected")"
		printf '  actual:   %s\n' "$(printf '%q' "$actual")"
	fi
	return 0
}

assert_contains() {
	local label="$1" needle="$2" haystack="$3"
	TESTS_RUN=$((TESTS_RUN + 1))
	if [[ "$haystack" == *"$needle"* ]]; then
		printf '%sPASS%s: %s\n' "$TEST_GREEN" "$TEST_NC" "$label"
	else
		TESTS_FAILED=$((TESTS_FAILED + 1))
		printf '%sFAIL%s: %s\n' "$TEST_RED" "$TEST_NC" "$label"
		printf '  missing: %s\n' "$(printf '%q' "$needle")"
	fi
	return 0
}

assert_not_contains() {
	local label="$1" needle="$2" haystack="$3"
	TESTS_RUN=$((TESTS_RUN + 1))
	if [[ "$haystack" != *"$needle"* ]]; then
		printf '%sPASS%s: %s\n' "$TEST_GREEN" "$TEST_NC" "$label"
	else
		TESTS_FAILED=$((TESTS_FAILED + 1))
		printf '%sFAIL%s: %s\n' "$TEST_RED" "$TEST_NC" "$label"
		printf '  unexpected: %s\n' "$(printf '%q' "$needle")"
	fi
	return 0
}

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || exit 1
HELPER="$SCRIPT_DIR/gh-failure-miner-helper.sh"

if [[ ! -f "$HELPER" ]]; then
	printf '%sFATAL%s: %s not found\n' "$TEST_RED" "$TEST_NC" "$HELPER" >&2
	exit 1
fi

set -- help
# shellcheck source=/dev/null
source "$HELPER" >/dev/null

gh() {
	local first="${1:-}" second="${2:-}" endpoint="${3:-}"
	if [[ "$first" == "api" && "$endpoint" == "repos/marcusquinn/aidevops/actions/runs/29373303758/jobs" ]]; then
		printf '%s\n' '{"jobs":[{"id":1,"conclusion":"failure","check_run_url":"https://api.github.com/repos/marcusquinn/aidevops/check-runs/1","steps":[{"name":"Resolve task","conclusion":"failure"}]}]}'
		return 0
	fi
	if [[ "$first" == "api" && "$endpoint" == "repos/marcusquinn/aidevops/actions/runs/28472942857/jobs" ]]; then
		printf '%s\n' '{"jobs":[{"id":84390104069,"conclusion":"failure","check_run_url":"https://api.github.com/repos/marcusquinn/aidevops/check-runs/84390104069","steps":[{"name":"Gate result","conclusion":"failure"}]}]}'
		return 0
	fi
	if [[ "$first" == "api" && "$endpoint" == "repos/marcusquinn/aidevops/actions/runs/30898422945/jobs" ]]; then
		printf '%s\n' '{"jobs":[{"id":91958107008,"conclusion":"failure","check_run_url":"https://api.github.com/repos/marcusquinn/aidevops/check-runs/91958107008","steps":[{"name":"Enforce gate","conclusion":"failure"}]}]}'
		return 0
	fi
	if [[ "$first" == "api" && "$second" == "repos/marcusquinn/aidevops" ]]; then
		printf '%s\n' 'main'
		return 0
	fi
	if [[ "$first" == "api" && "$second" == "repos/marcusquinn/aidevops/actions/runs?created="* ]]; then
		printf '%s\n' "${GH_RUNS_JSON:-{\}}"
		return 0
	fi
	if [[ "$first" == "run" && "$second" == "view" ]]; then
		if [[ "${GH_LOG_SCENARIO:-}" == "single_red_suite" ]]; then
			printf '%s\n' $'Run all shell suites\tRun every root suite\t2027-01-01T12:21:26.5245551Z ##[error]1 red suite(s) on main; see the suite-health artifact'
			return 0
		fi
		if [[ "${GH_LOG_SCENARIO:-}" == "three_column_suite_health" ]]; then
			printf '%s\n' $'Run all shell suites on main\tUNKNOWN STEP\t2026-11-22T11:38:40.4688485Z * [new branch] planning/suite-timeout-budgets-follow-up -> origin/planning/suite-timeout-budgets-follow-up'
			printf '%s\n' $'Run all shell suites on main\tRun every root suite\t2026-11-22T12:21:26.5245551Z ##[error]116 red suites on main (storm bound 10); see the suite-health artifact'
			return 0
		fi
		if [[ "${GH_LOG_SCENARIO:-}" == "unstructured_echoed_runner_guard" ]]; then
			printf '%s\n' 'sync / Sync Issue Hygiene on PR Merge	UNKNOWN STEP	2026-08-04T20:48:14.7114649Z ^[[36;1m  echo "::error::Runner Git binary is unavailable before guard activation"^[[0m'
			printf '%s\n' 'sync / Sync Issue Hygiene on PR Merge	UNKNOWN STEP	2026-08-04T20:48:27.8644706Z ERROR: closing issue #29494 has no exact ref:GH#29494 TODO mapping'
			return 0
		fi
		if [[ "${GH_LOG_SCENARIO:-}" == "echoed_runner_guard" ]]; then
			printf 'resolve-task\tResolve task\t2026-07-14T23:00:00Z\t\033[36;1mif ! command -v git; then echo "Runner Git binary is unavailable"; exit 1; fi\033[0m\n'
			printf 'resolve-task\tResolve task\t2026-07-14T23:00:01Z\t::error::Closing issue has no exact TODO mapping\n'
			return 0
		fi
		if [[ "${GH_LOG_SCENARIO:-}" == "qlty_unstructured_source" ]]; then
			printf '%s\n' 'Qlty Smell Regression Enforce gate 2026-08-04T10:01:52.5121359Z # t2133: simplification PRs cannot use ratchet-bump — their goal is to reduce smells, not shift them.'
			printf '%s\n' $'Qlty Smell Regression\tEnforce gate\t2026-08-04T10:01:52.5242388Z\t##[error]Qlty smell regression detected (exit 1).'
			return 0
		fi
		printf 'gate / review-bot-gate\tUNKNOWN STEP\t2026-06-30T20:14:24.8559907Z\t\033[36;1m# rate-limit grace is disabled — they cannot merge on rate-limit-only.\033[0m\n'
		printf 'gate / review-bot-gate\tGate result\t2026-06-30T20:14:25.0000000Z\t::error::No AI review bots have posted a real, settled review on this PR yet.\n'
		return 0
	fi
	if [[ "$first" == "issue" && "$second" == "list" ]]; then
		if [[ "${GH_ISSUE_LIST_FAIL:-}" == "1" ]]; then
			return 1
		fi
		printf '%s\n' '[]'
		return 0
	fi
	return 1
}

signature=$(extract_failure_signature "marcusquinn/aidevops" "28472942857" "84390104069")
assert_equals "runner-echoed shell comment is skipped" "::error::No AI review bots have posted a real, settled review on this PR yet." "$signature"

GH_LOG_SCENARIO="echoed_runner_guard"
signature=$(extract_failure_signature "marcusquinn/aidevops" "29373303758" "1")
assert_equals "runner-echoed guard source cannot mask the executed failure" "::error::Closing issue has no exact TODO mapping" "$signature"

GH_LOG_SCENARIO="unstructured_echoed_runner_guard"
signature=$(extract_failure_signature "marcusquinn/aidevops" "29373303758" "1")
assert_equals "GH#29522 timestamp-prefixed runner source cannot become infrastructure evidence" "ERROR: closing issue #29494 has no exact ref:GH#29494 TODO mapping" "$signature"

GH_LOG_SCENARIO="qlty_unstructured_source"
signature=$(extract_failure_signature "marcusquinn/aidevops" "30898422945" "91958107008")
assert_equals "GH#29468 qlty source comment cannot mask structured error" "##[error]Qlty smell regression detected (exit 1)." "$signature"

GH_LOG_SCENARIO="three_column_suite_health"
signature=$(extract_failure_signature "marcusquinn/aidevops" "45018291419" "")
assert_equals "GH#39884 three-column annotation wins over checkout timeout branch" "##[error]116 red suites on main (storm bound 10); see the suite-health artifact" "$signature"
GH_LOG_SCENARIO="echoed_runner_guard"

event_file=$(mktemp)
failed_runs_json='[{"name":"Issue sync","id":1,"conclusion":"failure","details_url":"https://github.com/marcusquinn/aidevops/actions/runs/29373303758/job/1","html_url":"https://github.com/marcusquinn/aidevops/actions/runs/29373303758","completed_at":"2026-07-14T23:00:01Z","app":{"slug":"github-actions"}}]'
checks_json='{"check_runs":[{"name":"Issue sync","conclusion":"failure"},{"name":"ShellCheck","conclusion":"success"}]}'
run_logs_checked=$(process_failed_runs "$failed_runs_json" "marcusquinn/aidevops" "pr" "27738" "https://github.com/marcusquinn/aidevops/pull/27738" "27738" "abc123" "2026-07-14T23:00:01Z" "true" "0" "8" "$event_file" "$checks_json")
event_json=$(jq -s '.[0]' "$event_file")
events_json=$(jq -s '.' "$event_file")
assert_equals "executed guard fixture consumes one log fetch" "1" "$run_logs_checked"
assert_equals "executed policy failure remains the event signature" "::error::Closing issue has no exact TODO mapping" "$(printf '%s\n' "$event_json" | jq -r '.signature')"
assert_equals "executed policy failure remains non-infrastructure" "false" "$(printf '%s\n' "$event_json" | jq -r '.is_infra')"
assert_equals "non-infrastructure event has no infrastructure reason" "null" "$(printf '%s\n' "$event_json" | jq -r '.infra_reason')"
below_threshold_output=$(create_systemic_issues "$events_json" "2" "3" "true" 2>&1)
assert_contains "single policy failure cannot create an advisory below threshold" "No systemic clusters met threshold (2)." "$below_threshold_output"
rm -f "$event_file"
unset GH_LOG_SCENARIO

duplicate_events='[
  {"repo":"marcusquinn/aidevops","source_kind":"pr","source_ref":"29462","check_name":"Qlty Smell Regression","signature":"same failure","details_url":"https://example.invalid/actions/runs/1/job/2","run_id":1},
  {"repo":"marcusquinn/aidevops","source_kind":"pr","source_ref":"29467","check_name":"Qlty Smell Regression","signature":"same failure","details_url":"https://example.invalid/actions/runs/1/job/2","run_id":1}
]'
deduplicated_events=$(deduplicate_failed_events_json "$duplicate_events")
assert_equals "GH#29468 repeated notification for one check run counts once" "1" "$(printf '%s\n' "$deduplicated_events" | jq 'length')"

# GH#40269: generic smell rejection is not a shared infrastructure defect.
regression_signature="##[error]Qlty smell regression detected (exit 1). Add the 'ratchet-bump' label to override if justified (maintainer only)."
regression_events=$(printf '%s\n' "$duplicate_events" | jq --arg signature "$regression_signature" 'map(.signature = $signature)')
regression_clusters=$(build_repo_clusters_json "$regression_events")
assert_equals "repeated smell rejections remain counted" "2" "$(printf '%s\n' "$regression_clusters" | jq '.[0].count')"
assert_equals "generic smell rejection is classified PR-specific" "true" "$(printf '%s\n' "$regression_clusters" | jq -r '.[0].pr_specific')"
regression_report=$(render_report_markdown "$regression_events" 2)
assert_contains "report preserves rejected PRs as local failures" "[local] Qlty Smell Regression" "$regression_report"
assert_not_contains "report does not label expected rejection systemic" "[SYSTEMIC]" "$regression_report"
regression_summary=$(render_prefetch_summary "$regression_events" 2)
assert_contains "pulse summary keeps failed event total" "failed events: 2" "$regression_summary"
assert_contains "pulse summary excludes expected regression candidates" "systemic clusters (>= 2): 0" "$regression_summary"
assert_not_contains "issue-body omits generic regression" "## Proposed Systemic Fix" "$(render_issue_body_markdown "$regression_events" 2)"
regression_preview=$(create_systemic_issues "$regression_events" 2 3 true)
assert_contains "dry-run does not dispatch expected regression" "No systemic clusters met threshold (2)." "$regression_preview"

for tooling_signature in "Failed to run qlty smells (empty SARIF output)" "##[error]Qlty smell regression detected (exit 2)."; do
	tooling_events=$(printf '%s\n' "$regression_events" | jq --arg signature "$tooling_signature" 'map(.signature = $signature)')
	mixed_events=$(jq -n --argjson regression "$regression_events" --argjson tooling "$tooling_events" '$regression + $tooling')
	assert_contains "tooling error remains systemic in mixed report" "[SYSTEMIC] Qlty Smell Regression :: $tooling_signature" "$(render_report_markdown "$mixed_events" 2)"
	assert_contains "pulse still reports tooling candidate" "systemic clusters (>= 2): 1" "$(render_prefetch_summary "$mixed_events" 2)"
	assert_contains "issue-body selects tooling error" "$tooling_signature" "$(render_issue_body_markdown "$mixed_events" 2)"
	assert_contains "dry-run still dispatches tooling error" "DRY RUN: would create issue: Systemic CI failure: Qlty Smell Regression" "$(create_systemic_issues "$mixed_events" 2 3 true)"
done

# GH#41429: a failed open-issue lookup fails closed (distinct from "none found").
rc=0
issue_already_exists "marcusquinn/aidevops" "gh-failure-miner:x" || rc=$?
assert_equals "GH#41429 empty lookup reports none found" "1" "$rc"
GH_ISSUE_LIST_FAIL=1
rc=0
issue_already_exists "marcusquinn/aidevops" "gh-failure-miner:x" || rc=$?
assert_equals "GH#41429 failed lookup reports lookup failure" "2" "$rc"
assert_contains "GH#41429 failed lookup skips cluster" "lookup_failed (gh-failure-miner:x)" "$(should_skip_code_defect_cluster "marcusquinn/aidevops" "Check" "sig" "gh-failure-miner:x" "")"
assert_contains "GH#41429 failed duplicate check leaves issue" "duplicate_check_failed" "$(close_if_duplicate_signal "marcusquinn/aidevops" "x" "https://github.com/marcusquinn/aidevops/issues/5")"
unset GH_ISSUE_LIST_FAIL

short_annotation=$(printf '%s\n' "$regression_events" | jq 'map(.signature = "::error::Qlty smell regression detected (exit 1).")')
assert_equals "short workflow annotation remains PR-specific" "true" "$(build_repo_clusters_json "$short_annotation" | jq -r '.[0].pr_specific')"
push_regression=$(printf '%s\n' "$regression_events" | jq 'map(.source_kind = "push")')
assert_equals "same signature on default-branch push is not suppressed" "false" "$(build_repo_clusters_json "$push_regression" | jq -r '.[0].pr_specific')"

# GH#42004: the same exit-1 rejection can surface under the aggregate required-check
# job ("Qlty Regression Gate") or a workflow-run name, not only the qlty-diff job
# ("Qlty Smell Regression"). Classifying on the terminal signature alone keeps the
# aggregate view PR-specific instead of clustering repeated PR rejections as a
# systemic defect. Default-branch push sources stay unsuppressed.
aggregate_gate_events=$(printf '%s\n' "$regression_events" | jq 'map(.check_name = "Qlty Regression Gate")')
assert_equals "GH#42004 aggregate required-check job stays PR-specific" "true" "$(build_repo_clusters_json "$aggregate_gate_events" | jq -r '.[0].pr_specific')"
assert_contains "GH#42004 aggregate job rejection is not dispatched" "No systemic clusters met threshold (2)." "$(create_systemic_issues "$aggregate_gate_events" 2 3 true)"

workflow_pr_events=$(printf '%s\n' "$regression_events" | jq 'map(.source_kind = "workflow" | .source_ref = ("pull_request:" + (.source_ref | tostring)))')
assert_equals "GH#42004 workflow-run PR rejection stays PR-specific" "true" "$(build_repo_clusters_json "$workflow_pr_events" | jq -r '.[0].pr_specific')"

workflow_push_events=$(printf '%s\n' "$regression_events" | jq 'map(.source_kind = "workflow" | .source_ref = ("push:" + (.source_ref | tostring)))')
assert_equals "GH#42004 workflow-run push rejection is not suppressed" "false" "$(build_repo_clusters_json "$workflow_push_events" | jq -r '.[0].pr_specific')"

# GH#42003: the Qlty New-File Smell Gate rejects PR heads that add new source
# files shipping with smells. That is a PR-specific code defect, not a shared
# tooling failure, so repeated PR rejections must not cluster into a systemic
# issue. Helper/scan errors (for example a helper exiting 2) stay candidates.
new_file_signature="##[error]New file(s) ship with qlty smells. Apply the 'new-file-smell-ok' label AND add a '## New File Smell Justification' section to the PR description to override (maintainer only)."
new_file_events=$(printf '%s\n' "$regression_events" | jq --arg signature "$new_file_signature" 'map(.signature = $signature | .check_name = "Qlty New-File Smell Gate")')
assert_equals "GH#42003 repeated new-file rejections remain counted" "2" "$(build_repo_clusters_json "$new_file_events" | jq '.[0].count')"
assert_equals "GH#42003 new-file rejection is classified PR-specific" "true" "$(build_repo_clusters_json "$new_file_events" | jq -r '.[0].pr_specific')"
assert_contains "GH#42003 expected new-file rejection is not dispatched" "No systemic clusters met threshold (2)." "$(create_systemic_issues "$new_file_events" 2 3 true)"

new_file_short_signature="##[error]'new-file-smell-ok' label is set but the PR description is missing a '## New File Smell Justification' section. Add the section with a rationale for why the new file(s) may legitimately ship with smells, then push again."
new_file_short_events=$(printf '%s\n' "$new_file_events" | jq --arg signature "$new_file_short_signature" 'map(.signature = $signature)')
assert_equals "GH#42003 missing-justification annotation is PR-specific" "true" "$(build_repo_clusters_json "$new_file_short_events" | jq -r '.[0].pr_specific')"

new_file_push=$(printf '%s\n' "$new_file_events" | jq 'map(.source_kind = "push")')
assert_equals "GH#42003 new-file rejection on default-branch push stays unsuppressed" "false" "$(build_repo_clusters_json "$new_file_push" | jq -r '.[0].pr_specific')"

new_file_helper_error=$(printf '%s\n' "$new_file_events" | jq 'map(.signature = "##[error]Helper exited with unexpected code: 2")')
assert_equals "GH#42003 helper/scan error remains a systemic candidate" "false" "$(build_repo_clusters_json "$new_file_helper_error" | jq -r '.[0].pr_specific')"

# GH#40178 and GH#40176 were filed for the same run with different step labels.
health_payload='##[error]83 red suites on main (storm bound 10); see the suite-health artifact'
health_signature=$(normalize_signature_line $'Run all shell suites\tUNKNOWN STEP\t2026-11-24T14:49:48.6080751Z '"$health_payload")
assert_equals "GH#40178 unknown step normalizes to error payload" "$health_payload" "$health_signature"
resolved_signature=$(normalize_signature_line $'Run all shell suites\tRun every root suite\t2026-11-24T14:49:48.6080728Z '"$health_payload")
assert_equals "GH#40178 resolved step shares the unknown-step signature" "$health_signature" "$resolved_signature"
raw_signature=$(normalize_signature_line $'2026-11-25T14:49:48.6080751Z '"$health_payload")
four_column_signature=$(normalize_signature_line $'Renamed job\tRenamed step\t2026-11-26T14:49:48Z\t'"$health_payload")
assert_equals "GH#40178 raw log shares the signature across runs" "$health_signature" "$raw_signature"
assert_equals "GH#40178 four-column log shares the signature" "$health_signature" "$four_column_signature"
assert_equals "GH#40178 equivalent rows yield one issue key" "$(compute_pattern_id "marcusquinn/aidevops|Shell Suite Main Health|$health_signature")" "$(compute_pattern_id "marcusquinn/aidevops|Shell Suite Main Health|$four_column_signature")"
# GH#43388: the singular "red suite(s)" signature from GH#43385 normalizes the same way.
small_payload='##[error]2 red suite(s) on main; see the suite-health artifact'
assert_equals "GH#43388 small-count suite-health signature normalizes to payload" "$small_payload" "$(normalize_signature_line $'Run all shell suites\tRun every root suite\t2026-12-20T09:31:53.1Z '"$small_payload")"
wf_file="$(dirname "${BASH_SOURCE[0]}")/../../../.github/workflows/shell-suite-main-health.yml"
# shellcheck disable=SC2016 # literal workflow template text, must not expand
if grep -qE '^[[:space:]]*echo "::error::\$\{red\} red suite\(s\) on main; see the suite-health artifact"' "$wf_file"; then
	wf_template_found="yes"
else
	wf_template_found="no"
fi
assert_equals "GH#43388 workflow emits the small-count signature template" "yes" "$wf_template_found"
assert_equals "GH#43388 small-count signature is shared across raw and wrapped logs" "$(normalize_signature_line $'2026-12-20T09:31:53.1Z '"$small_payload")" "$(normalize_signature_line $'job\tstep\t2026-12-21T09:31:53Z\t'"$small_payload")"
assert_equals "payload timestamps are not stripped" 'error at 2026-11-24T14:49:48Z in task' "$(normalize_signature_line 'error at 2026-11-24T14:49:48Z in task')"
assert_equals "payload tabs retain trailing error details" '::error::failed reason details' "$(normalize_signature_line $'job\tstep\t2026-11-24T14:49:48Z\t::error::failed\treason\tdetails')"

tabbed_row=$'2026-11-25T14:49:48Z ##[error]comparison failed\tactual\t2026-11-24T14:49:48Z expected value'
tabbed_raw_signature=$(normalize_signature_line "$tabbed_row")
tabbed_wrapped_signature=$(normalize_signature_line $'job\tstep\t'"$tabbed_row")
assert_equals "raw payload timestamp in field 3 cannot replace error text" '##[error]comparison failed actual 2026-11-24T14:49:48Z expected value' "$tabbed_raw_signature"
assert_equals "tabbed raw and wrapped errors retain equivalent payloads" "$tabbed_raw_signature" "$tabbed_wrapped_signature"
assert_equals "tabbed raw and wrapped errors share one key" "$(compute_pattern_id "$tabbed_raw_signature")" "$(compute_pattern_id "$tabbed_wrapped_signature")"

filtered=$(filter_signature_noise_lines $'job\tUNKNOWN STEP\ttime\t\033[36;1m# comment cannot merge\033[0m\njob\tStep\ttime\treal error')
assert_equals "comment-only log lines are filtered" $'job\tStep\ttime\treal error' "$filtered"

filtered=$(filter_signature_noise_lines $'job\tUNKNOWN STEP\ttime\t+ # rate-limit grace is disabled — they cannot merge on rate-limit-only.\njob\tStep\ttime\treal error')
assert_equals "xtrace-prefixed shell comments are filtered" $'job\tStep\ttime\treal error' "$filtered"

filtered=$(filter_signature_noise_lines $'job\tStep\ttime\t\033[36;1mif missing; then echo "Runner is unavailable"; fi\033[0m\njob\tStep\ttime\t::error::real policy failure')
assert_equals "cyan runner-echoed executable source is filtered" $'job\tStep\ttime\t::error::real policy failure' "$filtered"

filtered=$(filter_signature_noise_lines $'sync / Sync Issue Hygiene on PR Merge\tUNKNOWN STEP\t2026-08-04T20:48:14.7114649Z ^[[36;1m  echo "::error::Runner Git binary is unavailable before guard activation"^[[0m\nsync / Sync Issue Hygiene on PR Merge\tUNKNOWN STEP\t2026-08-04T20:48:27.8644706Z ERROR: closing issue #29494 has no exact ref:GH#29494 TODO mapping')
assert_equals "GH#29522 three-field timestamped source is filtered" $'sync / Sync Issue Hygiene on PR Merge\tUNKNOWN STEP\t2026-08-04T20:48:27.8644706Z ERROR: closing issue #29494 has no exact ref:GH#29494 TODO mapping' "$filtered"

filtered=$(filter_signature_noise_lines $'job\tUNKNOWN STEP\t2026-11-22T11:38:40Z + # cannot merge\njob\tStep\t2026-11-22T12:21:26Z ##[error]real failure')
assert_equals "GH#39884 three-column timestamped comments are filtered" $'job\tStep\t2026-11-22T12:21:26Z ##[error]real failure' "$filtered"

filtered=$(filter_signature_noise_lines $'gate / review-bot-gate\tUNKNOWN STEP\t2026-06-30T20:14:24.8559907Z\t\033[36;1m# rate-limit grace is disabled — they cannot merge on rate-limit-only.\033[0m')
signature=$(normalize_signature_line "$filtered")
assert_equals "GH#26127 comment-only systemic signature normalizes empty" "no_error_signature_detected" "$signature"

filtered=$(filter_signature_noise_lines $'2026-06-30T20:14:24.8559907Z \033[36;1m# rate-limit grace is disabled — they cannot merge on rate-limit-only.\033[0m\n2026-06-30T20:14:25.0000000Z ::error::No AI review bots have posted a real, settled review on this PR yet.')
assert_equals "GH#26144 timestamp-prefixed shell comments are filtered" $'2026-06-30T20:14:25.0000000Z ::error::No AI review bots have posted a real, settled review on this PR yet.' "$filtered"

filtered=$(filter_signature_noise_lines $'gate / review-bot-gate\tUNKNOWN STEP\t2026-07-02T07:13:54.3733546Z\t^[[36;1m# rate-limit grace is disabled — they cannot merge on rate-limit-only.^[[0m')
signature=$(normalize_signature_line "$filtered")
assert_equals "GH#26308 caret-escaped ANSI comment-only signature normalizes empty" "no_error_signature_detected" "$signature"

signature=$(normalize_signature_line $'^[[36;1m# rate-limit grace is disabled — they cannot merge on rate-limit-only.^[[0m')
assert_equals "GH#26308 caret-escaped ANSI is stripped during normalization" "# rate-limit grace is disabled — they cannot merge on rate-limit-only." "$signature"

signature=$(normalize_signature_line $'\033[36;1m# rate-limit grace is disabled — they cannot merge on rate-limit-only.\033[0m')
assert_equals "GH#26308 raw ANSI is stripped during normalization" "# rate-limit grace is disabled — they cannot merge on rate-limit-only." "$signature"

cluster_json='{"check_name":"Pulse Unbound-Var Lint","signature":"Pulse unbound-var violations found. See PR comment for details.","count":2,"examples":[{"source_kind":"pr","source_ref":"26744","source_url":"https://example.invalid/pull/26744","run_url":"https://example.invalid/actions/runs/1","details_url":"https://example.invalid/actions/runs/1","conclusion":"failure","affected_paths":[],"annotations":[]}]}'
issue_body=$(build_issue_body "$cluster_json" "testpattern" 2 "false")
assert_contains "Pulse unbound-var guidance classifies PR-specific lint" "Pulse Unbound-Var Lint is a PR-specific shell safety gate" "$issue_body"
assert_contains "Pulse unbound-var guidance points workers at PR comment marker" "<!-- pulse-unbound-var-check -->" "$issue_body"
assert_contains "Pulse unbound-var guidance preserves focused verification" ".agents/scripts/pulse-unbound-var-check.sh --scan-files <changed pulse scripts>" "$issue_body"

weak_single_events='[{"repo":"marcusquinn/aidevops","source_kind":"pr","source_ref":"1","source_url":"https://example.invalid/pull/1","check_name":"CI","conclusion":"failure","signature":"infra:runner_log","is_infra":true,"infra_reason":"runner_log"}]'
weak_single_cluster=$(build_infra_advisory_cluster "$weak_single_events" "marcusquinn/aidevops" "2")
assert_equals "one weak log match cannot create an infrastructure advisory" "null" "$weak_single_cluster"

corroborated_events='[{"repo":"marcusquinn/aidevops","source_kind":"pr","source_ref":"1","source_url":"https://example.invalid/pull/1","check_name":"CI","conclusion":"failure","signature":"infra:runner_log","is_infra":true,"infra_reason":"runner_log"},{"repo":"marcusquinn/aidevops","source_kind":"pr","source_ref":"2","source_url":"https://example.invalid/pull/2","check_name":"CI","conclusion":"failure","signature":"infra:runner_log","is_infra":true,"infra_reason":"runner_log"}]'
corroborated_cluster=$(build_infra_advisory_cluster "$corroborated_events" "marcusquinn/aidevops" "2")
assert_equals "weak log evidence requires two distinct sources" "2" "$(printf '%s\n' "$corroborated_cluster" | jq -r '.sources | length')"
infra_body=$(build_infra_issue_body "$corroborated_cluster" "test-infra" "2")
assert_contains "infrastructure body renders observed counts" "2 matching infrastructure log events across 2 sources met the systemic threshold of 2." "$infra_body"
assert_not_contains "infrastructure body omits unsupported simultaneous-failure claim" "All checks failed simultaneously across multiple PRs/commits." "$infra_body"
assert_equals "infrastructure title names events rather than checks" "Infrastructure advisory: 2 events observed" "$(build_issue_title "multiple-checks" "2" "true")"

strong_single_events='[{"repo":"marcusquinn/aidevops","source_kind":"pr","source_ref":"3","source_url":"https://example.invalid/pull/3","check_name":"CI","conclusion":"failure","signature":"infra:billing_annotation","is_infra":true,"infra_reason":"billing_annotation"}]'
strong_single_cluster=$(build_infra_advisory_cluster "$strong_single_events" "marcusquinn/aidevops" "2")
assert_equals "structured billing annotation remains sufficient evidence" "billing_annotation" "$(printf '%s\n' "$strong_single_cluster" | jq -r '.infra_reasons[0]')"

wf_failed='{"workflow_runs":[
  {"id":3,"workflow_id":7,"name":"Issue Sync","event":"pull_request_target","status":"completed","conclusion":"failure","created_at":"2026-11-19T03:00:00Z","head_branch":"x"},
  {"id":2,"workflow_id":7,"name":"Issue Sync","event":"pull_request_target","status":"completed","conclusion":"failure","created_at":"2026-11-19T02:00:00Z","head_branch":"x"},
  {"id":1,"workflow_id":7,"name":"Issue Sync","event":"pull_request_target","status":"completed","conclusion":"failure","created_at":"2026-11-19T01:00:00Z","head_branch":"x"},
  {"id":4,"workflow_id":8,"name":"CI","event":"pull_request","status":"completed","conclusion":"failure","created_at":"2026-11-19T03:00:00Z","head_branch":"x"},
  {"id":5,"workflow_id":9,"name":"Build","event":"push","status":"completed","conclusion":"failure","created_at":"2026-11-19T03:00:00Z","head_branch":"feature"}
]}'
wf_selected=$(select_current_workflow_failures_json "$wf_failed" "main")
assert_equals "GH#39228 three failed pull_request_target runs of one workflow are selected" "3" "$(printf '%s\n' "$wf_selected" | jq 'length')"
assert_equals "GH#39228 pull_request and non-default push runs are excluded" "1" "$(printf '%s\n' "$wf_selected" | jq '[.[].workflow_id] | unique | length')"

wf_recovered=$(printf '%s\n' "$wf_failed" | jq -c '.workflow_runs += [{"id":6,"workflow_id":7,"name":"Issue Sync","event":"pull_request_target","status":"completed","conclusion":"success","created_at":"2026-11-19T04:00:00Z","head_branch":"x"}]')
wf_selected=$(select_current_workflow_failures_json "$wf_recovered" "main")
assert_equals "GH#39228 newest successful run suppresses recovered workflow" "0" "$(printf '%s\n' "$wf_selected" | jq 'length')"

# GH#41977: policy gates fail by design when policy is not met. The check-run
# path already excludes these names (GH#17831); repo-level workflow runs must
# not turn a correct maintainer-gate block into a systemic issue.
wf_policy_gate='{"workflow_runs":[
  {"id":41,"workflow_id":31,"name":"Maintainer Gate","event":"pull_request_target","status":"completed","conclusion":"failure","created_at":"2026-12-07T16:10:14Z","head_branch":"fix/sparse-config"},
  {"id":42,"workflow_id":31,"name":"Maintainer Gate","event":"pull_request_target","status":"completed","conclusion":"failure","created_at":"2026-12-07T15:53:01Z","head_branch":"fix/catalog-prose"},
  {"id":43,"workflow_id":32,"name":"CI","event":"pull_request_target","status":"completed","conclusion":"failure","created_at":"2026-12-07T16:00:00Z","head_branch":"fix/other"}
]}'
wf_selected=$(select_current_workflow_failures_json "$wf_policy_gate" "main")
assert_equals "GH#41977 maintainer-gate runs are not systemic candidates" "1" "$(printf '%s\n' "$wf_selected" | jq 'length')"
assert_equals "GH#41977 ordinary workflow run is still selected" "CI" "$(printf '%s\n' "$wf_selected" | jq -r '.[0].name')"

wf_policy_case=$(printf '%s\n' "$wf_policy_gate" | jq -c '.workflow_runs[0].name = "MAINTAINER GATE"')
wf_selected=$(select_current_workflow_failures_json "$wf_policy_case" "main")
assert_equals "GH#41977 policy-gate match is case-insensitive" "1" "$(printf '%s\n' "$wf_selected" | jq 'length')"

GH_RUNS_JSON="$wf_failed"
GH_LOG_SCENARIO="echoed_runner_guard"
e2e_events=$(AIDEVOPS_IGNORE_WORKER_RESERVE=1 extract_failed_events_json "48" "100" "marcusquinn/aidevops" "true" "8" "false")
e2e_clusters=$(build_repo_clusters_json "$e2e_events")
assert_equals "GH#39228 end-to-end report yields one workflow cluster" "1" "$(printf '%s\n' "$e2e_clusters" | jq 'length')"
assert_equals "GH#39228 cluster counts every failed run" "3" "$(printf '%s\n' "$e2e_clusters" | jq '.[0].count')"
assert_equals "GH#39228 cluster is named for the workflow" "Issue Sync" "$(printf '%s\n' "$e2e_clusters" | jq -r '.[0].check_name')"
GH_RUNS_JSON="$wf_recovered"
e2e_events=$(AIDEVOPS_IGNORE_WORKER_RESERVE=1 extract_failed_events_json "48" "100" "marcusquinn/aidevops" "true" "8" "false")
assert_equals "GH#39228 end-to-end report is empty once newest run succeeded" "0" "$(printf '%s\n' "$e2e_events" | jq 'length')"
unset GH_RUNS_JSON GH_LOG_SCENARIO

sched_runs='{"workflow_runs":[{"id":11,"workflow_id":21,"name":"Shell Suite Main Health","event":"schedule","status":"completed","conclusion":"failure","created_at":"2026-11-20T03:00:00Z","head_branch":"main"}]}'
sched_selected=$(select_current_workflow_failures_json "$sched_runs" "main")
assert_equals "GH#39472 single failed scheduled run is selected" "1" "$(printf '%s\n' "$sched_selected" | jq 'length')"
sched_events=$(GH_RUNS_JSON="$sched_runs" GH_LOG_SCENARIO=single_red_suite AIDEVOPS_IGNORE_WORKER_RESERVE=1 extract_failed_events_json "48" "100" "marcusquinn/aidevops" "true" "8" "false")
sched_clusters=$(build_repo_clusters_json "$sched_events")
assert_equals "GH#43956 scheduled report preserves the single red suite annotation" "##[error]1 red suite(s) on main; see the suite-health artifact" "$(printf '%s\n' "$sched_clusters" | jq -r '.[].signature')"
assert_equals "GH#39472 scheduled cluster is flagged" "true" "$(printf '%s\n' "$sched_clusters" | jq -r '.[0].scheduled')"
nonsched_clusters=$(build_repo_clusters_json "$(printf '%s\n' "$sched_events" | jq -c '.[0].source_ref="push:11"')")
assert_equals "GH#39472 non-scheduled single event is not flagged" "false" "$(printf '%s\n' "$nonsched_clusters" | jq -r '.[0].scheduled')"

# GH#39595: closed issue newer than every failed event suppresses refiling.
gh() {
	if [[ "${1:-}" == "issue" && "${2:-}" == "list" ]]; then
		printf '%s\n' '[{"closedAt":"2026-11-20T16:45:00Z"}]'
		return 0
	fi
	return 1
}
if closed_issue_covers_signal "marcusquinn/aidevops" "gh-failure-miner:x" "2026-11-20T12:33:00Z"; then rc=0; else rc=1; fi
assert_equals "GH#39595 closure after newest event suppresses filing" "0" "$rc"
if closed_issue_covers_signal "marcusquinn/aidevops" "gh-failure-miner:x" "2026-11-20T18:00:00Z"; then rc=0; else rc=1; fi
assert_equals "GH#39595 failure newer than closure still files" "1" "$rc"
if closed_issue_covers_signal "marcusquinn/aidevops" "gh-failure-miner:x" ""; then rc=0; else rc=1; fi
assert_equals "GH#39595 unknown event time still files" "1" "$rc"
newest_clusters=$(build_repo_clusters_json "$(printf '%s\n' "$sched_events" | jq -c '.[0].completed_at="2026-11-20T12:33:00Z"')")
assert_equals "GH#39595 cluster records newest event time" "2026-11-20T12:33:00Z" "$(printf '%s\n' "$newest_clusters" | jq -r '.[0].newest_event_at')"

printf '\nTests run: %s, failures: %s\n' "$TESTS_RUN" "$TESTS_FAILED"
if [[ "$TESTS_FAILED" -ne 0 ]]; then
	exit 1
fi
exit 0
