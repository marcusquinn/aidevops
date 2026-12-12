#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# test-consolidation-skip-resolved.sh — regression tests for t3050
#
# Covers the pre-flight resolved-parent gate added to
# _dispatch_issue_consolidation:
#   1. Gate 1: dispatch-blocked:committed-to-main label triggers skip
#   2. Gate 2: terminal completion labels trigger skip after accidental reopen
#   3. Gate 3: a structurally linked merged closing PR triggers skip
#   4. Gate 4: state=CLOSED + stateReason=NOT_PLANNED triggers skip
#   5. Gate 5a: ≥80% of #NNN refs in body are merged PRs triggers skip
#   6. Gate 5b: <80% of #NNN refs are merged PRs proceeds (returns 1)
#   7. Default proceed: no gate fires when parent is OPEN with no merged children
#   8. Fail-open: gh API error proceeds rather than skipping
#   9. Self-reference exclusion: parent's own #N not counted in Gate 5
#   10. Skip marker comment is posted via _gh_idempotent_comment
#
# Strategy: source pulse-triage.sh with a stubbed `gh` binary on PATH that
# records every invocation and returns canned responses driven by env vars.

set -euo pipefail

# NB: use a test-scoped variable name. pulse-triage.sh resolves its
# sub-libraries via $SCRIPT_DIR (post sub-library split, GH#21558). If we
# reuse that name in the test scope, sourcing pulse-triage.sh inherits
# our path and fails to locate pulse-triage-{cache,evaluation,dispatch}.sh.
TEST_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
REPO_ROOT="$(cd "${TEST_SCRIPT_DIR}/../../.." && pwd)" || exit 1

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

# _write_gh_stub: write a `gh` stub that responds to:
#   - issue view --json state,stateReason,labels,body
#       returns JSON from $GH_ISSUE_JSON
#   - api repos/<slug>/pulls/<n> --jq .merged_at
#       returns merged_at from $GH_PR_<n>_MERGED_AT (per-PR)
#   - issue comment / issue edit / label-create / api graphql
#       no-op (records call only)
_write_gh_stub() {
	mkdir -p "${TEST_ROOT}/bin"
	cat >"${TEST_ROOT}/bin/gh" <<'STUB'
#!/usr/bin/env bash
# Minimal `gh` stub for t3050 pre-flight gate tests.
printf '%s\n' "$*" >>"${GH_LOG:-/dev/null}"

case "${1:-}-${2:-}" in
issue-view)
	# Drives off GH_ISSUE_JSON. Honours --jq if used.
	prev="" jq=""
	for arg in "$@"; do
		[[ "$prev" == "--jq" ]] && jq="$arg"
		prev="$arg"
	done
	if [[ -n "${GH_ISSUE_VIEW_FAIL:-}" ]]; then
		printf 'API error: stub forced failure\n' >&2
		exit 1
	fi
	if [[ -n "$jq" ]]; then
		printf '%s\n' "${GH_ISSUE_JSON:-{\}}" | jq -r "$jq"
	else
		printf '%s\n' "${GH_ISSUE_JSON:-{\}}"
	fi
	;;
api-*)
	# Two endpoint families:
	#   repos/<slug>/pulls/<n>          → merged_at lookup (Gate 3)
	#   repos/<slug>/issues/<n>/comments → existing comments list (idempotent comment)
	endpoint=""
	prev="" jq=""
	for arg in "${@:2}"; do
		[[ "$prev" == "--jq" ]] && jq="$arg"
		[[ -z "$endpoint" && "$arg" != -* && "$prev" != "--jq" ]] && endpoint="$arg"
		prev="$arg"
	done
	case "$endpoint" in
	*/events*)
		# GH#33306: reopen-time lookup. The caller's --jq extracts
		# created_at of `reopened` events; emit the fixture directly.
		if [[ -n "${GH_EVENTS_FAIL:-}" ]]; then
			printf 'API error: stub forced events failure\n' >&2
			exit 1
		fi
		[[ -n "${GH_ISSUE_REOPENED_AT:-}" ]] && printf '%s\n' "$GH_ISSUE_REOPENED_AT"
		;;
	*/comments)
		# Empty array → no existing marker → idempotent comment will post.
		printf '[]\n'
		;;
	*/pulls/*)
		pr_num=$(printf '%s' "$endpoint" | grep -oE '[0-9]+$')
		var_name="GH_PR_${pr_num}_MERGED_AT"
		merged_at="${!var_name:-}"
		if [[ -n "$jq" ]]; then
			printf '%s\n' "$merged_at"
		else
			printf '{"merged_at": "%s"}\n' "$merged_at"
		fi
		;;
	*)
		printf '\n'
		;;
	esac
	;;
issue-comment | issue-edit | label-create)
	# No-op. Recorded in GH_LOG above.
	;;
*)
	printf 'gh stub: unhandled: %s\n' "$*" >&2
	exit 1
	;;
esac
exit 0
STUB
	chmod +x "${TEST_ROOT}/bin/gh"
	return 0
}

setup_stub() {
	TEST_ROOT=$(mktemp -d -t t3050-skipres.XXXXXX)
	GH_LOG="${TEST_ROOT}/gh.log"
	: >"$GH_LOG"
	_write_gh_stub
	export PATH="${TEST_ROOT}/bin:${PATH}"
	export GH_LOG
	export LOGFILE="${TEST_ROOT}/pulse.log"
	: >"$LOGFILE"

	# Minimal globals expected by pulse-triage.sh / pulse-triage-dispatch.sh.
	export TRIAGE_CACHE_DIR="${TEST_ROOT}/triage-cache"
	mkdir -p "$TRIAGE_CACHE_DIR"
	export ISSUE_CONSOLIDATION_COMMENT_MIN_CHARS=50
	export ISSUE_CONSOLIDATION_COMMENT_THRESHOLD=2

	# shellcheck disable=SC1091
	source "${REPO_ROOT}/.agents/scripts/pulse-triage.sh"

	# Stub the gh_issue_comment wrapper (defined in shared-gh-wrappers.sh,
	# not sourced here) so _gh_idempotent_comment actually reaches the
	# stubbed `gh` binary on PATH. Mirrors the gh_create_issue stub in
	# tests/test-consolidation-dispatch.sh.
	gh_issue_comment() {
		gh issue comment "$@"
	}
	gh_pr_comment() {
		gh pr comment "$@"
	}
	return 0
}

teardown_stub() {
	if [[ -n "$TEST_ROOT" && -d "$TEST_ROOT" ]]; then
		rm -rf "$TEST_ROOT"
	fi
	TEST_ROOT=""
	GH_LOG=""
	unset GH_ISSUE_JSON GH_ISSUE_VIEW_FAIL GH_ISSUE_REOPENED_AT GH_EVENTS_FAIL
	# Clear any per-PR merged_at fixtures from prior tests.
	# bash 3.2 compatible — use compgen.
	for var in $(compgen -v | grep -E '^GH_PR_[0-9]+_MERGED_AT$' || true); do
		unset "$var"
	done
	return 0
}

# Helper: build a parent-issue JSON response for the gh stub.
_make_issue_json() {
	local state="$1"
	local state_reason="$2"
	local labels_csv="$3"
	local body="$4"
	local closing_pr="${5:-}"
	# Build labels array from CSV.
	local labels_json
	labels_json=$(printf '%s' "$labels_csv" | jq -Rc 'split(",") | map(select(length > 0) | {name: .})')
	jq -n --arg state "$state" --arg sr "$state_reason" --arg closing_pr "$closing_pr" \
		--argjson labels "$labels_json" --arg body "$body" \
		'{state: $state, stateReason: $sr, labels: $labels, body: $body,
		  closedByPullRequestsReferences: (if $closing_pr == "" then [] else [{number: ($closing_pr | tonumber)}] end)}'
	return 0
}

test_gate2_terminal_completion_label() {
	setup_stub
	GH_ISSUE_JSON=$(_make_issue_json "OPEN" "" \
		"auto-dispatch,solved:worker,file-size-debt" "Solved issue accidentally reopened.")
	export GH_ISSUE_JSON

	local rc=0
	_consolidation_skip_if_resolved 150 "owner/repo" || rc=$?

	if [[ "$rc" -eq 0 ]] && grep -q 'terminal completion label' "$LOGFILE" 2>/dev/null; then
		print_result "Gate 2: solved label on reopened issue → skip" 0
	else
		print_result "Gate 2: solved label on reopened issue → skip" 1 \
			"rc=$rc; pulse log: $(cat "$LOGFILE")"
	fi
	teardown_stub
	return 0
}

test_gate3_merged_closing_pr() {
	setup_stub
	GH_ISSUE_JSON=$(_make_issue_json "OPEN" "" "auto-dispatch,file-size-debt" \
		"No narrative PR references." "29702")
	export GH_ISSUE_JSON GH_PR_29702_MERGED_AT="2026-08-07T08:21:59Z"

	local rc=0
	_consolidation_skip_if_resolved 151 "owner/repo" || rc=$?

	if [[ "$rc" -eq 0 ]] && grep -q 'merged closing PR #29702' "$LOGFILE" 2>/dev/null; then
		print_result "Gate 3: structurally linked merged closing PR → skip" 0
	else
		print_result "Gate 3: structurally linked merged closing PR → skip" 1 \
			"rc=$rc; pulse log: $(cat "$LOGFILE")"
	fi
	teardown_stub
	return 0
}

# GH#33306: merged closing PR after the latest reopen still proves the
# current lifecycle is resolved.
test_gate3_merged_after_reopen_skips() {
	setup_stub
	GH_ISSUE_JSON=$(_make_issue_json "OPEN" "" "auto-dispatch,file-size-debt" \
		"No narrative PR references." "29703")
	export GH_ISSUE_JSON GH_PR_29703_MERGED_AT="2026-09-02T10:00:00Z"
	export GH_ISSUE_REOPENED_AT="2026-09-01T10:00:00Z"

	local rc=0
	_consolidation_skip_if_resolved 152 "owner/repo" || rc=$?

	if [[ "$rc" -eq 0 ]] && grep -q 'merged closing PR #29703' "$LOGFILE" 2>/dev/null; then
		print_result "Gate 3: merged after latest reopen → skip" 0
	else
		print_result "Gate 3: merged after latest reopen → skip" 1 \
			"rc=$rc; pulse log: $(cat "$LOGFILE")"
	fi
	teardown_stub
	return 0
}

# GH#33306: live #28838 shape — PR merged in an earlier lifecycle, issue
# reopened later. Gate 3 must proceed instead of skipping consolidation.
test_gate3_merged_before_reopen_proceeds() {
	setup_stub
	GH_ISSUE_JSON=$(_make_issue_json "OPEN" "" "auto-dispatch,file-size-debt" \
		"No narrative PR references." "28842")
	export GH_ISSUE_JSON GH_PR_28842_MERGED_AT="2026-07-29T02:50:56Z"
	export GH_ISSUE_REOPENED_AT=$'2026-08-15T00:00:00Z\n2026-10-01T07:41:47Z'

	local rc=0
	_consolidation_skip_if_resolved 28838 "owner/repo" || rc=$?

	if [[ "$rc" -eq 1 ]] && ! grep -q 'merged closing PR #28842' "$LOGFILE" 2>/dev/null &&
		grep -q 'predate latest reopen' "$LOGFILE" 2>/dev/null; then
		print_result "Gate 3: merged before latest reopen → proceed" 0
	else
		print_result "Gate 3: merged before latest reopen → proceed" 1 \
			"rc=$rc; pulse log: $(cat "$LOGFILE")"
	fi
	teardown_stub
	return 0
}

# GH#33306: reopen lookup failure fails open (Gate 3 does not skip).
test_gate3_reopen_lookup_error_fails_open() {
	setup_stub
	GH_ISSUE_JSON=$(_make_issue_json "OPEN" "" "auto-dispatch" \
		"No narrative PR references." "29704")
	export GH_ISSUE_JSON GH_PR_29704_MERGED_AT="2026-08-07T08:21:59Z"
	export GH_EVENTS_FAIL=1 AIDEVOPS_DDPR_LOOKUP_RETRY_DELAY=0

	local rc=0
	_consolidation_skip_if_resolved 153 "owner/repo" || rc=$?

	if [[ "$rc" -eq 1 ]] && grep -q 'reopen lookup failed' "$LOGFILE" 2>/dev/null; then
		print_result "Gate 3: reopen lookup error → fail open" 0
	else
		print_result "Gate 3: reopen lookup error → fail open" 1 \
			"rc=$rc; pulse log: $(cat "$LOGFILE")"
	fi
	unset AIDEVOPS_DDPR_LOOKUP_RETRY_DELAY
	teardown_stub
	return 0
}

# -----------------------------------------------------------------------------
# Test 1: Gate 1 — committed-to-main label triggers skip
# -----------------------------------------------------------------------------
test_gate1_committed_to_main_label() {
	setup_stub
	GH_ISSUE_JSON=$(_make_issue_json "OPEN" "" \
		"bug,dispatch-blocked:committed-to-main,tier:standard" \
		"Some body without #refs.")
	export GH_ISSUE_JSON

	local rc=0
	_consolidation_skip_if_resolved 100 "owner/repo" || rc=$?

	if [[ "$rc" -eq 0 ]] && grep -q 'dispatch-blocked:committed-to-main' "$LOGFILE" 2>/dev/null \
		&& grep -q 't3050' "$LOGFILE" 2>/dev/null; then
		print_result "Gate 1: committed-to-main label → skip + log line" 0
	else
		print_result "Gate 1: committed-to-main label → skip + log line" 1 \
			"rc=$rc, expected 0; pulse log: $(cat "$LOGFILE")"
	fi

	teardown_stub
	return 0
}

# -----------------------------------------------------------------------------
# Test 2: Gate 2 — CLOSED + NOT_PLANNED triggers skip
# -----------------------------------------------------------------------------
test_gate2_closed_not_planned() {
	setup_stub
	GH_ISSUE_JSON=$(_make_issue_json "CLOSED" "NOT_PLANNED" \
		"bug,tier:standard" "Closed as won't fix.")
	export GH_ISSUE_JSON

	local rc=0
	_consolidation_skip_if_resolved 200 "owner/repo" || rc=$?

	if [[ "$rc" -eq 0 ]] && grep -q 'CLOSED/NOT_PLANNED' "$LOGFILE" 2>/dev/null; then
		print_result "Gate 2: CLOSED/NOT_PLANNED → skip + log line" 0
	else
		print_result "Gate 2: CLOSED/NOT_PLANNED → skip + log line" 1 \
			"rc=$rc, expected 0; pulse log: $(cat "$LOGFILE")"
	fi

	teardown_stub
	return 0
}

# -----------------------------------------------------------------------------
# Test 3: Gate 2 — CLOSED but stateReason=COMPLETED does NOT skip
# -----------------------------------------------------------------------------
test_gate2_closed_completed_proceeds() {
	setup_stub
	GH_ISSUE_JSON=$(_make_issue_json "CLOSED" "COMPLETED" \
		"bug" "Closed because we shipped it.")
	export GH_ISSUE_JSON

	local rc=0
	_consolidation_skip_if_resolved 201 "owner/repo" || rc=$?

	# Closed/completed has no merged refs → Gate 3 also doesn't fire → proceed (rc=1).
	if [[ "$rc" -eq 1 ]]; then
		print_result "Gate 2: CLOSED/COMPLETED → proceed (no skip)" 0
	else
		print_result "Gate 2: CLOSED/COMPLETED → proceed (no skip)" 1 \
			"rc=$rc, expected 1"
	fi

	teardown_stub
	return 0
}

# -----------------------------------------------------------------------------
# Test 4: Gate 3 — ≥80% of body #refs are merged PRs triggers skip
# Body references #501, #502, #503, #504, #505 (5 total). 4 merged = 80%.
# -----------------------------------------------------------------------------
test_gate3_high_merge_rate_skips() {
	setup_stub
	GH_ISSUE_JSON=$(_make_issue_json "OPEN" "" "bug" \
		"Tracking child PRs: #501, #502, #503, #504, #505 should resolve this.")
	export GH_ISSUE_JSON GH_PR_501_MERGED_AT="2026-04-28T10:00:00Z"
	export GH_PR_502_MERGED_AT="2026-04-28T11:00:00Z"
	export GH_PR_503_MERGED_AT="2026-04-28T12:00:00Z"
	export GH_PR_504_MERGED_AT="2026-04-28T13:00:00Z"
	# #505 not merged (no env var → empty merged_at).

	local rc=0
	_consolidation_skip_if_resolved 500 "owner/repo" || rc=$?

	if [[ "$rc" -eq 0 ]] && grep -qE '4/5 child PRs merged' "$LOGFILE" 2>/dev/null; then
		print_result "Gate 3: 4/5 (80%) merged → skip + ratio in log" 0
	else
		print_result "Gate 3: 4/5 (80%) merged → skip + ratio in log" 1 \
			"rc=$rc, expected 0; pulse log: $(cat "$LOGFILE")"
	fi

	teardown_stub
	return 0
}

# -----------------------------------------------------------------------------
# Test 5: Gate 3 — <80% merged proceeds (rc=1)
# Body references #601-#605 (5 total). 3 merged = 60%.
# -----------------------------------------------------------------------------
test_gate3_low_merge_rate_proceeds() {
	setup_stub
	GH_ISSUE_JSON=$(_make_issue_json "OPEN" "" "bug" \
		"Tracking: #601 #602 #603 #604 #605")
	export GH_ISSUE_JSON GH_PR_601_MERGED_AT="2026-04-28T10:00:00Z"
	export GH_PR_602_MERGED_AT="2026-04-28T11:00:00Z"
	export GH_PR_603_MERGED_AT="2026-04-28T12:00:00Z"
	# #604, #605 not merged.

	local rc=0
	_consolidation_skip_if_resolved 600 "owner/repo" || rc=$?

	if [[ "$rc" -eq 1 ]]; then
		print_result "Gate 3: 3/5 (60%) merged → proceed" 0
	else
		print_result "Gate 3: 3/5 (60%) merged → proceed" 1 \
			"rc=$rc, expected 1"
	fi

	teardown_stub
	return 0
}

# -----------------------------------------------------------------------------
# Test 6: Default proceed — no gate fires when OPEN with no merged children
# -----------------------------------------------------------------------------
test_default_proceeds() {
	setup_stub
	GH_ISSUE_JSON=$(_make_issue_json "OPEN" "" "bug,tier:standard" \
		"Pure narrative body. No #refs at all.")
	export GH_ISSUE_JSON

	local rc=0
	_consolidation_skip_if_resolved 700 "owner/repo" || rc=$?

	if [[ "$rc" -eq 1 ]]; then
		print_result "Default: OPEN, no refs, no triggering label → proceed" 0
	else
		print_result "Default: OPEN, no refs, no triggering label → proceed" 1 \
			"rc=$rc, expected 1"
	fi

	teardown_stub
	return 0
}

# -----------------------------------------------------------------------------
# Test 7: Fail-open — gh API error proceeds (rc=1)
# -----------------------------------------------------------------------------
test_api_error_fails_open() {
	setup_stub
	export GH_ISSUE_VIEW_FAIL=1

	local rc=0
	_consolidation_skip_if_resolved 800 "owner/repo" || rc=$?

	if [[ "$rc" -eq 1 ]] && grep -q 'API error' "$LOGFILE" 2>/dev/null; then
		print_result "Fail-open: gh API error → proceed (rc=1) + log line" 0
	else
		print_result "Fail-open: gh API error → proceed (rc=1) + log line" 1 \
			"rc=$rc, expected 1; pulse log: $(cat "$LOGFILE")"
	fi

	unset GH_ISSUE_VIEW_FAIL
	teardown_stub
	return 0
}

# -----------------------------------------------------------------------------
# Test 8: Self-reference exclusion — parent's own #N not counted in Gate 3
# Parent #900 body says "see #900 for context, plus #901 #902" — only #901, #902 count.
# Both merged → 2/2 = 100% merged → skip.
# -----------------------------------------------------------------------------
test_self_reference_excluded() {
	setup_stub
	GH_ISSUE_JSON=$(_make_issue_json "OPEN" "" "bug" \
		"See #900 for full context. Resolved by #901 and #902.")
	export GH_ISSUE_JSON GH_PR_901_MERGED_AT="2026-04-28T10:00:00Z"
	export GH_PR_902_MERGED_AT="2026-04-28T11:00:00Z"

	local rc=0
	_consolidation_skip_if_resolved 900 "owner/repo" || rc=$?

	# 2/2 = 100% (≥80%) → skip. If self-ref leaked, we'd get 2/3 = 66% → proceed.
	if [[ "$rc" -eq 0 ]] && grep -qE '2/2 child PRs merged' "$LOGFILE" 2>/dev/null; then
		print_result "Self-reference exclusion: parent #N not counted in Gate 3" 0
	else
		print_result "Self-reference exclusion: parent #N not counted in Gate 3" 1 \
			"rc=$rc; pulse log: $(cat "$LOGFILE")"
	fi

	teardown_stub
	return 0
}

# -----------------------------------------------------------------------------
# Test 9: _consolidation_count_merged_children — direct unit test
# -----------------------------------------------------------------------------
test_count_merged_children_direct() {
	setup_stub
	export GH_PR_1001_MERGED_AT="2026-04-28T10:00:00Z"
	export GH_PR_1003_MERGED_AT="2026-04-28T12:00:00Z"
	# #1002 not merged.

	local out merged total
	out=$(_consolidation_count_merged_children 1000 "owner/repo" \
		"Refs: #1001, #1002, #1003")
	merged=$(printf '%s' "$out" | awk '{print $1}')
	total=$(printf '%s' "$out" | awk '{print $2}')

	if [[ "$merged" == "2" && "$total" == "3" ]]; then
		print_result "_consolidation_count_merged_children: 2/3 merged" 0
	else
		print_result "_consolidation_count_merged_children: 2/3 merged" 1 \
			"got merged=$merged total=$total, expected 2/3"
	fi

	teardown_stub
	return 0
}

# Exercise the real consolidation handoff and scope-gate continuation. The
# unrelated instrumentation, capacity and ownership readers are isolated;
# the pre-flight Gate 5 and _dispatch_issue_consolidation remain real.
test_dispatch_skip_handoff() {
	setup_stub
	# shellcheck disable=SC1091
	source "${REPO_ROOT}/.agents/scripts/pulse-dispatch-core.sh"
	_issue_needs_consolidation() { return 0; }
	_consolidation_dispatch_defers_for_manual_hold() {
		[[ "${TEST_MANUAL_HOLD:-0}" == 1 ]]
	}
	_consolidation_dispatch_defers_for_active_ownership() { return 1; }
	# GH#40722 hold guard is covered by test-permission-grant-verification.sh.
	_consolidation_defers_for_permission_hold() { return 1; }
	_ensure_consolidation_labels() { return 0; }
	_consolidation_resolving_pr_exists() { return 1; }
	_consolidation_child_exists() { [[ "${TEST_CHILD_EXISTS:-0}" == 1 ]]; }
	_ds_now_ns() { printf '0\n'; }
	_ds_stage_start() { return 0; }
	_ds_record() { return 0; }
	_issue_targets_large_files() { return 1; }
	_footprint_check_overlap() { return 0; }

	local rc=0
	GH_ISSUE_JSON=$(_make_issue_json "OPEN" "" "bug,auto-dispatch" \
		"Framework trust-boundary reference #17671, not a child issue.")
	export GH_ISSUE_JSON GH_PR_17671_MERGED_AT="2026-07-29T02:50:56Z"
	_dispatch_dedup_scope_gates 33057 "owner/repo" "$REPO_ROOT" "$GH_ISSUE_JSON" || rc=$?
	if [[ "$rc" -eq 0 && "${_CONSOLIDATION_DISPATCH_OUTCOME:-}" == preflight_skipped ]] &&
		grep -q '1/1 child PRs merged' "$LOGFILE" &&
		grep -q 'continuing dispatch gates' "$LOGFILE"; then
		print_result "Gate 5 pre-flight skip continues implementation dispatch" 0
	else
		print_result "Gate 5 pre-flight skip continues implementation dispatch" 1 "rc=$rc outcome=${_CONSOLIDATION_DISPATCH_OUTCOME:-unset}"
	fi

	# A real pre-flight miss with an already-existing child still defers.
	: >"$LOGFILE"
	GH_ISSUE_JSON=$(_make_issue_json "OPEN" "" "bug,auto-dispatch" "No references.")
	export GH_ISSUE_JSON TEST_CHILD_EXISTS=1
	rc=0
	_dispatch_dedup_scope_gates 33058 "owner/repo" "$REPO_ROOT" "$GH_ISSUE_JSON" || rc=$?
	if [[ "$rc" -eq 1 && -z "${_CONSOLIDATION_DISPATCH_OUTCOME:-}" ]] &&
		grep -q 'needs comment consolidation' "$LOGFILE"; then
		print_result "existing consolidation child still defers" 0
	else
		print_result "existing consolidation child still defers" 1 "rc=$rc outcome=${_CONSOLIDATION_DISPATCH_OUTCOME:-unset}"
	fi

	# An ownership hold must not be mistaken for a pre-flight skip.
	: >"$LOGFILE"
	export TEST_MANUAL_HOLD=1
	rc=0
	_dispatch_dedup_scope_gates 33059 "owner/repo" "$REPO_ROOT" "$GH_ISSUE_JSON" || rc=$?
	if [[ "$rc" -eq 1 && -z "${_CONSOLIDATION_DISPATCH_OUTCOME:-}" ]] &&
		grep -q 'needs comment consolidation' "$LOGFILE"; then
		print_result "manual hold still defers" 0
	else
		print_result "manual hold still defers" 1 "rc=$rc outcome=${_CONSOLIDATION_DISPATCH_OUTCOME:-unset}"
	fi

	# #35605: later cycles see "no new child needed" plus the pending report;
	# implementation dispatch on the parent must still defer.
	: >"$LOGFILE"
	_issue_needs_consolidation() {
		_CONSOLIDATION_CHILD_PENDING=1
		return 1
	}
	rc=0
	_dispatch_dedup_scope_gates 33060 "owner/repo" "$REPO_ROOT" "$GH_ISSUE_JSON" || rc=$?
	if [[ "$rc" -eq 1 ]] && grep -q 'consolidation child in flight' "$LOGFILE"; then
		print_result "in-flight consolidation child defers parent dispatch" 0
	else
		print_result "in-flight consolidation child defers parent dispatch" 1 "rc=$rc"
	fi
	unset TEST_MANUAL_HOLD TEST_CHILD_EXISTS
	teardown_stub
	return 0
}

# GH#42755: a consolidation-task candidate skips the footprint overlap check
# (no deferral, no reservation); an ordinary candidate still defers.
test_footprint_skips_consolidation_task() {
	setup_stub
	# shellcheck disable=SC1091
	source "${REPO_ROOT}/.agents/scripts/pulse-dispatch-core.sh"
	_issue_needs_consolidation() {
		_CONSOLIDATION_CHILD_PENDING=0
		return 1
	}
	_ds_now_ns() { printf '0\n'; }
	_ds_stage_start() { return 0; }
	_ds_record() { return 0; }
	_issue_targets_large_files() { return 1; }
	local rc=0
	local fp_calls="${TEST_ROOT}/footprint-calls.log"
	: >"$fp_calls"
	_footprint_check_overlap() {
		printf '%s\n' "$1" >>"$fp_calls"
		printf -v "$4" '%s' 'FOOTPRINT_OVERLAP (issue=#1 files=src/components/OrderActions.tsx)'
		return 0
	}
	: >"$LOGFILE"
	GH_ISSUE_JSON=$(_make_issue_json "OPEN" "" "consolidation-task,auto-dispatch" "Consolidation packet")
	rc=0
	_dispatch_dedup_scope_gates 33061 "owner/repo" "$REPO_ROOT" "$GH_ISSUE_JSON" || rc=$?
	if [[ "$rc" -eq 0 && ! -s "$fp_calls" ]] && grep -q 'footprint skipped for #33061' "$LOGFILE"; then
		print_result "consolidation-task candidate skips footprint overlap gate" 0
	else
		print_result "consolidation-task candidate skips footprint overlap gate" 1 "rc=$rc calls=$(wc -l <"$fp_calls")"
	fi
	: >"$LOGFILE"
	GH_ISSUE_JSON=$(_make_issue_json "OPEN" "" "bug,auto-dispatch" "Ordinary implementation")
	rc=0
	_dispatch_dedup_scope_gates 33062 "owner/repo" "$REPO_ROOT" "$GH_ISSUE_JSON" || rc=$?
	if [[ "$rc" -eq 1 ]] && grep -q '33062' "$fp_calls" && grep -q 'FOOTPRINT_OVERLAP' "$LOGFILE"; then
		print_result "ordinary candidate still deferred by footprint overlap" 0
	else
		print_result "ordinary candidate still deferred by footprint overlap" 1 "rc=$rc"
	fi
	teardown_stub
	return 0
}

# GH#39503: measured-resolved file-size debt is closed before any lock.
_fsd_body() {
	printf '%s' '<!-- aidevops:generator=large-file-simplification-gate cited_file=.agents/scripts/x.sh threshold=2000 -->'
	return 0
}

test_file_size_debt_resolved_closes() {
	setup_stub
	GH_ISSUE_JSON=$(_make_issue_json "OPEN" "" "needs-consolidation,file-size-debt" "$(_fsd_body)")
	export GH_ISSUE_JSON
	_large_file_gate_close_resolved_debt_issues() {
		printf 'close %s\n' "$1" >>"$GH_LOG"
		return 0
	}
	local rc=0
	_consolidation_skip_if_resolved 31068 "owner/repo" || rc=$?
	if [[ "$rc" -eq 0 ]] && grep -q '^close 31068$' "$GH_LOG" && grep -q 'GH#39503' "$LOGFILE"; then
		print_result "file-size debt measured below threshold → closed/skip" 0
	else
		print_result "file-size debt measured below threshold → closed/skip" 1 "rc=$rc"
	fi
	unset -f _large_file_gate_close_resolved_debt_issues
	teardown_stub
	return 0
}

test_file_size_debt_still_over_proceeds() {
	setup_stub
	GH_ISSUE_JSON=$(_make_issue_json "OPEN" "" "needs-consolidation,file-size-debt" "$(_fsd_body)")
	export GH_ISSUE_JSON
	# Covers still-over-threshold and unmeasurable counts: both return 1.
	_large_file_gate_close_resolved_debt_issues() {
		return 1
	}
	local rc=0
	_consolidation_skip_if_resolved 31068 "owner/repo" || rc=$?
	if [[ "$rc" -eq 1 ]] && ! grep -q 'GH#39503' "$LOGFILE"; then
		print_result "file-size debt still over/unmeasurable → proceed" 0
	else
		print_result "file-size debt still over/unmeasurable → proceed" 1 "rc=$rc"
	fi
	unset -f _large_file_gate_close_resolved_debt_issues
	teardown_stub
	return 0
}

# -----------------------------------------------------------------------------
# Run all tests
# -----------------------------------------------------------------------------
main() {
	printf 'Running t3050 consolidator pre-flight gate tests\n\n'
	test_gate1_committed_to_main_label
	test_gate2_terminal_completion_label
	test_gate3_merged_closing_pr
	test_gate3_merged_after_reopen_skips
	test_gate3_merged_before_reopen_proceeds
	test_gate3_reopen_lookup_error_fails_open
	test_gate2_closed_not_planned
	test_gate2_closed_completed_proceeds
	test_gate3_high_merge_rate_skips
	test_gate3_low_merge_rate_proceeds
	test_default_proceeds
	test_api_error_fails_open
	test_self_reference_excluded
	test_count_merged_children_direct
	test_dispatch_skip_handoff
	test_footprint_skips_consolidation_task
	test_file_size_debt_resolved_closes
	test_file_size_debt_still_over_proceeds

	printf '\n----\nTests run: %d, failed: %d\n' "$TESTS_RUN" "$TESTS_FAILED"
	if [[ "$TESTS_FAILED" -gt 0 ]]; then
		exit 1
	fi
	exit 0
}

main "$@"
