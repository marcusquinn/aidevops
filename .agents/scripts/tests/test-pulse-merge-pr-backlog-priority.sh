#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# test-pulse-merge-pr-backlog-priority.sh — GH#22303 regression guard.
#
# Verifies the deterministic merge pass classifies open PR backlog states and
# sorts near-merge/fix-needed PRs before lower-value backlog buckets. No live
# GitHub API calls are made.

set -u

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

assert_eq() {
	local label="$1" expected="$2" actual="$3"
	TESTS_RUN=$((TESTS_RUN + 1))
	if [[ "$expected" == "$actual" ]]; then
		printf '%sPASS%s: %s\n' "$TEST_GREEN" "$TEST_NC" "$label"
	else
		TESTS_FAILED=$((TESTS_FAILED + 1))
		printf '%sFAIL%s: %s\n' "$TEST_RED" "$TEST_NC" "$label"
		printf '  expected: %s\n' "$expected"
		printf '  actual:   %s\n' "$actual"
	fi
	return 0
}

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MODULE="$SCRIPT_DIR/pulse-merge-process.sh"
TEST_TMPDIR=$(mktemp -d "${TMPDIR:-/tmp}/test-pulse-merge-pr-backlog-XXXXXX")
trap 'rm -rf "$TEST_TMPDIR"' EXIT
export LOGFILE="$TEST_TMPDIR/pulse.log"
export STOP_FLAG="$TEST_TMPDIR/stop.flag"

# shellcheck source=/dev/null
source "$MODULE"
set +e
set +o pipefail 2>/dev/null || true

REFRESHED_REVIEW_DECISION="CHANGES_REQUESTED"
REFRESH_SHOULD_FAIL=0
: >"${TEST_TMPDIR}/review-refresh.log"
_pmp_rest_review_decision_from_reviews() {
	local pr_number="$1" repo_slug="$2"
	[[ -n "$pr_number$repo_slug" ]]
	printf '%s|%s\n' "$pr_number" "$repo_slug" >>"${TEST_TMPDIR}/review-refresh.log"
	[[ "$REFRESH_SHOULD_FAIL" -eq 0 ]] || return 1
	printf '%s\n' "$REFRESHED_REVIEW_DECISION"
	return 0
}

gh() {
	local subcommand="$1"
	[[ -n "$subcommand" ]]
	return 1
}

_pulse_merge_ready_pr_json_fields() {
	printf '%s' 'number,state,author,title,isDraft,labels,updatedAt,headRefOid,headRefName,baseRefName,createdAt'
	return 0
}

printf '%s=== GH#22303: PR backlog priority tests ===%s\n' "$TEST_BLUE" "$TEST_NC"

merge_ready_pr='{"number":1,"mergeable":"MERGEABLE","reviewDecision":"APPROVED","isDraft":false,"labels":[],"statusCheckRollup":[{"status":"COMPLETED","conclusion":"SUCCESS"}]}'
legacy_success_pr='{"number":6,"mergeable":"MERGEABLE","reviewDecision":"APPROVED","isDraft":false,"labels":[],"statusCheckRollup":[{"state":"SUCCESS"}]}'
checks_in_progress_pr='{"number":2,"mergeable":"MERGEABLE","reviewDecision":"APPROVED","isDraft":false,"labels":[],"statusCheckRollup":[{"status":"IN_PROGRESS","conclusion":null}]}'
small_fix_pr='{"number":3,"mergeable":"MERGEABLE","reviewDecision":"APPROVED","isDraft":false,"labels":[{"name":"origin:worker"}],"statusCheckRollup":[{"status":"COMPLETED","conclusion":"FAILURE"}]}'
unknown_review_failed_pr='{"number":7,"mergeable":"MERGEABLE","reviewDecision":null,"isDraft":false,"labels":[{"name":"origin:worker"}],"statusCheckRollup":[{"status":"COMPLETED","conclusion":"FAILURE"}]}'
unknown_review_passing_pr='{"number":8,"mergeable":"MERGEABLE","reviewDecision":null,"isDraft":false,"labels":[],"statusCheckRollup":[{"status":"COMPLETED","conclusion":"SUCCESS"}]}'
missing_number_pr='{"mergeable":"MERGEABLE","reviewDecision":"9","isDraft":false,"labels":[],"statusCheckRollup":[{"status":"COMPLETED","conclusion":"SUCCESS"}]}'
dirty_pr='{"number":4,"mergeable":"CONFLICTING","reviewDecision":"APPROVED","isDraft":false,"labels":[],"statusCheckRollup":[]}'
human_pr='{"number":5,"mergeable":"MERGEABLE","reviewDecision":"CHANGES_REQUESTED","isDraft":false,"labels":[],"statusCheckRollup":[{"status":"COMPLETED","conclusion":"SUCCESS"}]}'

assert_eq "1a: mergeable green PR classifies as merge-ready" \
	"merge-ready" "$(_pmp_classify_pr_backlog_state "$merge_ready_pr")"
assert_eq "1a.1: legacy success status context classifies as merge-ready" \
	"merge-ready" "$(_pmp_classify_pr_backlog_state "$legacy_success_pr")"
assert_eq "1b: pending checks classify as checks-in-progress" \
	"checks-in-progress" "$(_pmp_classify_pr_backlog_state "$checks_in_progress_pr")"
assert_eq "1c: failed checks classify as small-fix-needed" \
	"small-fix-needed" "$(_pmp_classify_pr_backlog_state "$small_fix_pr")"
: >"${TEST_TMPDIR}/review-refresh.log"
REFRESHED_REVIEW_DECISION="CHANGES_REQUESTED"
REFRESH_SHOULD_FAIL=0
enriched_review_json=$(_pmp_enrich_prs_with_review_decisions "owner/repo" "[$unknown_review_passing_pr]")
enriched_review_pr=$(printf '%s' "$enriched_review_json" | jq -c '.[0]')
assert_eq "1c.1: passing checks with refreshed CHANGES_REQUESTED classify as human-approval-needed" \
	"human-approval-needed" "$(_pmp_classify_pr_backlog_state "$enriched_review_pr")"
assert_eq "1c.2: passing unknown reviewDecision performs one authoritative enrichment refresh" \
	"1" "$(wc -l <"${TEST_TMPDIR}/review-refresh.log" | tr -d '[:space:]')"
: >"${TEST_TMPDIR}/review-refresh.log"
enriched_review_json=$(_pmp_enrich_prs_with_review_decisions "owner/repo" "[$missing_number_pr]")
assert_eq "1c.2.1: missing PR number does not shift reviewDecision into the number field" \
	"0" "$(wc -l <"${TEST_TMPDIR}/review-refresh.log" | tr -d '[:space:]')"
assert_eq "1c.2.2: missing PR number preserves the original review decision" \
	"9" "$(printf '%s' "$enriched_review_json" | jq -r '.[0].reviewDecision')"
: >"${TEST_TMPDIR}/review-refresh.log"
REFRESHED_REVIEW_DECISION="NONE"
enriched_review_json=$(_pmp_enrich_prs_with_review_decisions "owner/repo" "[$unknown_review_passing_pr]")
enriched_review_pr=$(printf '%s' "$enriched_review_json" | jq -c '.[0]')
assert_eq "1c.3: passing checks with refreshed NONE classify as merge-ready" \
	"merge-ready" "$(_pmp_classify_pr_backlog_state "$enriched_review_pr")"
REFRESH_SHOULD_FAIL=1
enriched_review_json=$(_pmp_enrich_prs_with_review_decisions "owner/repo" "[$unknown_review_passing_pr]")
enriched_review_pr=$(printf '%s' "$enriched_review_json" | jq -c '.[0]')
assert_eq "1c.4: failed review refresh preserves conservative human-approval classification" \
	"human-approval-needed" "$(_pmp_classify_pr_backlog_state "$enriched_review_pr")"
assert_eq "1c.5: failed review refresh preserves UNKNOWN state" \
	"UNKNOWN" "$(printf '%s' "$enriched_review_pr" | jq -r '.reviewDecision')"
REFRESH_SHOULD_FAIL=0
: >"${TEST_TMPDIR}/review-refresh.log"
enriched_review_json=$(_pmp_enrich_prs_with_review_decisions "owner/repo" "[$merge_ready_pr,$unknown_review_failed_pr,$unknown_review_passing_pr]")
_pmp_log_pr_backlog_counts "owner/repo" "$enriched_review_json"
_pmp_sort_prs_by_backlog_priority "$enriched_review_json" "owner/repo" >/dev/null
assert_eq "1c.6: log plus sort do not repeat per-pass authoritative refreshes" \
	"2" "$(wc -l <"${TEST_TMPDIR}/review-refresh.log" | tr -d '[:space:]')"
assert_eq "1c.7: enrichment preserves an existing known review decision" \
	"APPROVED" "$(printf '%s' "$enriched_review_json" | jq -r '.[0].reviewDecision')"
assert_eq "1d: conflicting PR classifies as dirty-conflicted" \
	"dirty-conflicted" "$(_pmp_classify_pr_backlog_state "$dirty_pr")"
assert_eq "1e: changes requested classifies as human-approval-needed" \
	"human-approval-needed" "$(_pmp_classify_pr_backlog_state "$human_pr")"

unsorted_json="[$human_pr,$dirty_pr,$checks_in_progress_pr,$small_fix_pr,$merge_ready_pr]"
sorted_numbers=$(_pmp_sort_prs_by_backlog_priority "$unsorted_json" | jq -r '[.[].number] | join(",")')
assert_eq "2: backlog sort processes merge-ready then fix-needed before lower-value buckets" \
	"1,3,2,4,5" "$sorted_numbers"

second_ready=$(printf '%s' "$merge_ready_pr" | jq -c '.number = 6')
_pulse_merge_queue_priority_keys() { printf '|6|5|'; return 0; }
sorted_numbers=$(_pmp_sort_prs_by_backlog_priority "[$human_pr,$dirty_pr,$checks_in_progress_pr,$small_fix_pr,$merge_ready_pr,$second_ready]" owner/repo | jq -r '[.[].number] | join(",")')
assert_eq "2b: dirty hints break ties without overriding readiness priorities" \
	"6,1,3,2,4,5" "$sorted_numbers"
unset -f _pulse_merge_queue_priority_keys

# GH#39019: a cached unchanged no-op verdict sorts after clean PRs; a changed head clears it.
export PULSE_MERGE_UNCHANGED_STATE_DIR="$TEST_TMPDIR/unchanged-state"
_pmu_record_pr_evaluation owner/repo "$merge_ready_pr" 1
assert_eq "2e: cached negative verdict sorts a blocked PR after an unevaluated merge-ready PR" \
	"6,3,1" "$(_pmp_sort_prs_by_backlog_priority "[$merge_ready_pr,$second_ready,$small_fix_pr]" owner/repo | jq -r '[.[].number] | join(",")')"
changed_ready=$(printf '%s' "$merge_ready_pr" | jq -c '.statusCheckRollup = [{"status":"COMPLETED","conclusion":"SUCCESS","name":"new"}]')
assert_eq "2f: changed PR state discards the cached negative verdict" \
	"1,6,3" "$(_pmp_sort_prs_by_backlog_priority "[$changed_ready,$second_ready,$small_fix_pr]" owner/repo | jq -r '[.[].number] | join(",")')"

# GH#39281: bounded CI-repair lane. Up to PULSE_MERGE_CI_REPAIR_LANE_LIMIT
# failing PRs without a CI-repair lease for their head sort ahead of
# merge-ready work; the cursor's resume PR and served heads are not promoted.
export AIDEVOPS_CI_REPAIR_STATE_DIR="$TEST_TMPDIR/ci-pr-repair"
export PULSE_MERGE_PR_CURSOR_FILE="$TEST_TMPDIR/pr-cursor"
ci_ready=$(printf '%s' "$merge_ready_pr" | jq -c '.number = 41 | .headRefOid = "sha41"')
ci_fix_a=$(printf '%s' "$small_fix_pr" | jq -c '.number = 31 | .headRefOid = "sha31"')
ci_fix_b=$(printf '%s' "$small_fix_pr" | jq -c '.number = 32 | .headRefOid = "sha32"')
ci_fix_c=$(printf '%s' "$small_fix_pr" | jq -c '.number = 33 | .headRefOid = "sha33"')
ci_input="[$ci_ready,$ci_fix_a,$ci_fix_b,$ci_fix_c]"
ci_sort() { _pmp_sort_prs_by_backlog_priority "$ci_input" owner/repo | jq -r '[.[] | "\(.number)\(if ._pulseCiRepairLane then "*" else "" end)"] | join(",")'; }
assert_eq "2g: CI-repair lane promotes up to two leaseless failing PRs ahead of merge-ready work" "31*,32*,41,33" "$(ci_sort)"
mkdir -p "$AIDEVOPS_CI_REPAIR_STATE_DIR/$(_pmp_ci_repair_repo_hash owner/repo)-31-sha31"
assert_eq "2h: a CI-repair lease for the current head excludes the PR" "32*,33*,41,31" "$(ci_sort)"
printf '%s\n' 'owner/repo|3|41|32' >"$PULSE_MERGE_PR_CURSOR_FILE"
printf '%s\n' 'owner/repo|33|sha33' >"${PULSE_MERGE_PR_CURSOR_FILE}.lane-ci-served"
assert_eq "2i: the cursor's resume PR and heads served this walk are not promoted" "41,31,32,33" "$(ci_sort)"
rm -f "$PULSE_MERGE_PR_CURSOR_FILE" "${PULSE_MERGE_PR_CURSOR_FILE}.lane-ci-served"
assert_eq "2j: PULSE_MERGE_CI_REPAIR_LANE_LIMIT=0 disables the lane" "41,31,32,33" "$(PULSE_MERGE_CI_REPAIR_LANE_LIMIT=0 ci_sort)"
printf '%s\n' 'owner/repo|33|sha33' >"${PULSE_MERGE_PR_CURSOR_FILE}.lane-ci-served"
assert_eq "2k: stale served records are ignored before a fresh walk" "32*,33*,41,31" "$(ci_sort)"
rm -f "${PULSE_MERGE_PR_CURSOR_FILE}.lane-ci-served"
mkdir -p "$AIDEVOPS_CI_REPAIR_STATE_DIR/owner_repo-32-sha32-legacy"
assert_eq "2l: a legacy CI-repair lease for the current head excludes the PR" "33*,41,31,32" "$(ci_sort)"
_pmp_record_lane_served owner/repo "$(printf '%s' "$ci_ready" | jq -c '. + {_pulseCiRepairLane:true}')"
assert_eq "2m: an evaluated lane item is recorded even when no longer failing" "owner/repo|41|sha41" "$(cat "${PULSE_MERGE_PR_CURSOR_FILE}.lane-ci-served")"
rm -f "${PULSE_MERGE_PR_CURSOR_FILE}.lane-ci-served" "${PULSE_MERGE_PR_CURSOR_FILE}.lane-served"
unset -f ci_sort
unset AIDEVOPS_CI_REPAIR_STATE_DIR PULSE_MERGE_PR_CURSOR_FILE

# GH#43591: head-matched permanent t2449-blocked PRs classify as
# human-approval-needed and are excluded from the CI-repair lane.
export PULSE_T2449_BLOCK_STATE_DIR="$TEST_TMPDIR/t2449-blocks"
mkdir -p "$PULSE_T2449_BLOCK_STATE_DIR"
t2449_head="91bbe4e3d3f67927c32b1c3dfc50990d3e2ab873"
t2449_new_head="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
t2449_now=$(date +%s)
t2449_pr=$(printf '%s' "$small_fix_pr" | jq -c --arg h "$t2449_head" '.number = 43529 | .headRefOid = $h')
printf '%s\t%s\t%s\n' "$t2449_head" "untrusted_issue_author_no_crypto_approval" "$t2449_now" >"$PULSE_T2449_BLOCK_STATE_DIR/owner--repo--pr-43529"
assert_eq "2n: head-matched permanent t2449-blocked PR classifies as human-approval-needed" \
	"human-approval-needed" "$(_pmp_classify_pr_backlog_state "$t2449_pr" owner/repo)"
assert_eq "2o: head-matched permanent t2449-blocked PR is excluded from CI-repair lane" \
	"41,43529" "$(_pmp_sort_prs_by_backlog_priority "[$t2449_pr,$ci_ready]" owner/repo | jq -r '[.[] | "\(.number)\(if ._pulseCiRepairLane then "*" else "" end)"] | join(",")')"
t2449_pushed=$(printf '%s' "$t2449_pr" | jq -c --arg h "$t2449_new_head" '.headRefOid = $h')
assert_eq "2p: new head SHA clears permanent t2449 backlog demotion" \
	"small-fix-needed" "$(_pmp_classify_pr_backlog_state "$t2449_pushed" owner/repo)"
printf '%s\t%s\t%s\n' "$t2449_head" "untrusted_issue_author_no_crypto_approval" "$((t2449_now - 8000))" >"$PULSE_T2449_BLOCK_STATE_DIR/owner--repo--pr-43529"
assert_eq "2q: expired t2449 permanent-block marker restores small-fix-needed" \
	"small-fix-needed" "$(_pmp_classify_pr_backlog_state "$t2449_pr" owner/repo)"
unset PULSE_T2449_BLOCK_STATE_DIR

_pulse_merge_queue_priority_keys() { printf '|99|'; return 0; }
gh_pr_view() {
	local pr_number="$1"
	[[ "$pr_number" == 99 ]] || return 1
	printf '%s\n' '{"number":99,"state":"OPEN","mergeable":"CONFLICTING","reviewDecision":"APPROVED","isDraft":false,"labels":[],"statusCheckRollup":[]}'
	return 0
}
queued_json=$(_pmp_include_queued_pr_targets owner/repo "[$merge_ready_pr]")
assert_eq "2c: due exact retry target outside the broad list is prepended" \
	"99,1" "$(printf '%s' "$queued_json" | jq -r '[.[].number] | join(",")')"
assert_eq "2d: due exact retry target is processed before ordinary backlog priorities" \
	"99,1" "$(_pmp_sort_prs_by_backlog_priority "$queued_json" owner/repo | jq -r '[.[].number] | join(",")')"
unset -f _pulse_merge_queue_priority_keys gh_pr_view

# Exercise the real generation-aware queue with an isolated database and API
# fixtures. No live queue or GitHub mutations are permitted in this test.
# shellcheck source=/dev/null
source "$SCRIPT_DIR/pulse-merge-dirty-queue.sh"
export AIDEVOPS_PULSE_MERGE_DIRTY_QUEUE_ENABLED=1
export AIDEVOPS_PULSE_MERGE_DIRTY_QUEUE_DIR="$TEST_TMPDIR/dirty-queue"
export DRY_RUN=0
gh_pr_view() {
	local pr_number="$1" response_state="$TERMINAL_STATE"
	printf 'read\n' >>"$TEST_TMPDIR/terminal-reads"
	if [[ $(wc -l <"$TEST_TMPDIR/terminal-reads") -gt 1 ]]; then
		response_state="$REFRESH_STATE"
		[[ "$response_state" != API_ERROR ]] || return 1
		if [[ "$response_state" == NEW_EVENT ]]; then
			_pulse_merge_queue_enqueue owner/repo "$pr_number" >/dev/null
			response_state=MERGED
		fi
	fi
	printf '{"number":%s,"state":"%s"}\n' "$pr_number" "$response_state"
	return 0
}
for terminal_case in MERGED CLOSED REOPENED API_ERROR NEW_EVENT UNKNOWN; do
	# Separate queues avoid retry backoff from one case affecting another.
	export AIDEVOPS_PULSE_MERGE_DIRTY_QUEUE_DIR="$TEST_TMPDIR/dirty-$terminal_case"
	TERMINAL_STATE=MERGED
	REFRESH_STATE="$terminal_case"
	[[ "$terminal_case" != REOPENED ]] || REFRESH_STATE=OPEN
	[[ "$terminal_case" != UNKNOWN ]] || TERMINAL_STATE=UNKNOWN
	: >"$TEST_TMPDIR/terminal-reads"
	_pulse_merge_queue_enqueue owner/repo 99 >/dev/null
	queued_json=$(_pmp_include_queued_pr_targets owner/repo "[$merge_ready_pr]")
	assert_eq "terminal $terminal_case never enters the merge list" \
		"1" "$(printf '%s' "$queued_json" | jq -r '[.[].number] | join(",")')"
	# Inspect rows rather than due priority: a failed refresh may defer retries.
	queue_rows=$(python3 -c 'import sqlite3, sys; print(sqlite3.connect(sys.argv[1]).execute("SELECT count(*) FROM work").fetchone()[0])' \
		"$AIDEVOPS_PULSE_MERGE_DIRTY_QUEUE_DIR/work.sqlite3")
	expected_rows=1
	case "$terminal_case" in MERGED | CLOSED) expected_rows=0 ;; esac
	assert_eq "terminal $terminal_case preserves only unfinished/new generations" "$expected_rows" "$queue_rows"
done
unset -f _pulse_merge_queue_priority_keys gh_pr_view

: >"$LOGFILE"
_pmp_log_pr_backlog_counts "owner/repo" "$unsorted_json"
log_line=$(grep 'PR backlog owner/repo:' "$LOGFILE" 2>/dev/null || true)
assert_eq "3: backlog log exposes all category counts" \
	"[pulse-wrapper] PR backlog owner/repo: total=5, merge-ready=1, checks-in-progress=1, small-fix-needed=1, dirty-conflicted=1, human-approval-needed=1, other=0" \
	"$log_line"

if [[ "$TESTS_FAILED" -eq 0 ]]; then
	printf '\n%sAll %d PR backlog priority tests passed.%s\n' "$TEST_GREEN" "$TESTS_RUN" "$TEST_NC"
	exit 0
fi

printf '\n%s%d/%d PR backlog priority tests failed.%s\n' "$TEST_RED" "$TESTS_FAILED" "$TESTS_RUN" "$TEST_NC"
exit 1
