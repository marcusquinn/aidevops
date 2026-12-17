#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# test-stale-recovery-escalation.sh — t2008 regression guard.
#
# Asserts the stale-recovery escalation logic works end-to-end:
#
#   1. First recovery (0 prior ticks) → tick:1 posted, status:available added
#   2. Second recovery (1 prior tick) → tick:2 posted, status:available added
#   3. Third recovery (2 prior ticks = threshold) → STALE_ESCALATED emitted,
#      status:blocked applied, status:available NOT added
#   4. Open ready PR: durable progress is preserved without synthetic reset.
#   5. Open worker draft: assignment is preserved and exact-head continuation
#      is requested without NMR mutation.
#   6. Ready PR with terminal failed checks: escalate after verified read-back.
#   7. Above-threshold (3 prior ticks >= threshold=2) also escalates.
#   8. GH#40027: claims that never reached a ready lease count once per runner.
#
# Tests use the `test-recover` subcommand added to dispatch-dedup-helper.sh
# (t2008) to expose _recover_stale_assignment without sourcing complications.
#
# Stubs use environment variables to control output, not heredoc jq calls.
#
# Failure history motivating this test: GH#18356 (t1962 Phase 3, observed
# stale-recovery looping twice without a PR and requiring manual intervention).
#
# NOTE: not using `set -e` — negative assertions rely on capturing non-zero
# exits. NOTE: SCRIPT_DIR NOT readonly to avoid readonly-collision pattern
# (same as test-parent-task-guard.sh).

set -uo pipefail

TEST_SCRIPTS_DIR="$(cd "$(dirname "$0")/.." && pwd)"
TEST_RED=$'\033[0;31m'
TEST_GREEN=$'\033[0;32m'
TEST_RESET=$'\033[0m'

TESTS_RUN=0
TESTS_FAILED=0

print_result() {
	local name="$1" rc="$2" extra="${3:-}"
	TESTS_RUN=$((TESTS_RUN + 1))
	if [[ "$rc" -eq 0 ]]; then
		printf '%sPASS%s %s\n' "$TEST_GREEN" "$TEST_RESET" "$name"
	else
		printf '%sFAIL%s %s %s\n' "$TEST_RED" "$TEST_RESET" "$name" "$extra"
		TESTS_FAILED=$((TESTS_FAILED + 1))
	fi
}

# Sandbox HOME so sourcing is side-effect-free
TEST_ROOT=$(mktemp -d)
trap 'rm -rf "$TEST_ROOT"' EXIT
export HOME="${TEST_ROOT}/home"
mkdir -p "${HOME}/.aidevops/logs" "${HOME}/.aidevops/.agent-workspace/supervisor" "${HOME}/.config/aidevops"
# Public-write privacy guard fails closed without a readable repo inventory.
printf '{"initialized_repos":[]}\n' >"${HOME}/.config/aidevops/repos.json"

STUB_DIR="${TEST_ROOT}/bin"
mkdir -p "$STUB_DIR"
GH_CALLS_FILE="${TEST_ROOT}/gh_calls.log"

_write_stub_gh_preamble() {
	cat >"${STUB_DIR}/gh" <<STUB_API_EOF
#!/usr/bin/env bash
# Stub gh for test-stale-recovery-escalation.sh
printf '%s\n' "\$*" >> "${GH_CALLS_FILE}"
# Record posted bodies too, so tests can assert the audit markers.
_prev=""
for _arg in "\$@"; do
	[[ "\$_prev" != "--body-file" || ! -f "\$_arg" ]] || cat "\$_arg" >> "${GH_CALLS_FILE}"
	_prev="\$_arg"
done
STUB_API_EOF
	# Exercise the public release command and real comment/status wrappers.
	# Only the gh transport is replaced. Read-back reflects actual label deltas.
	cat >>"${STUB_DIR}/gh" <<'STUB_RELEASE'
if [[ "$1" == api && -n "${GH_TEST_RELEASE:-}" ]]; then
	case "$2" in
	user) printf 'maintainer\n'; exit 0 ;;
	*/permission) printf '%s\n' "${GH_TEST_PERMISSION:-maintain}"; exit 0 ;;
	*/issues/99999/comments) printf '%s\n' "$GH_TEST_LOCAL"; exit 0 ;;
	*/issues/99990/comments) printf '%s\n' "$GH_TEST_PARENT"; exit 0 ;;
	*/comments) printf '%s\n' "$GH_TEST_OTHER"; exit 0 ;;
	*/issues/99999) cat "$GH_TEST_RELEASE"; exit $? ;;
	-X)
		case "$3 $4" in
		"DELETE /repos/owner/repo/issues/99999/labels/"*)
			label="${4##*/}"
			jq --arg label "${label//%3A/:}" '.labels |= map(select(.name != $label))' \
				"$GH_TEST_RELEASE" >"$GH_TEST_RELEASE.tmp" || exit 1 ;;
		"POST /repos/owner/repo/issues/99999/labels")
			jq --arg label "${6#labels\[\]=}" '.labels += [{name:$label}]' \
				"$GH_TEST_RELEASE" >"$GH_TEST_RELEASE.tmp" || exit 1 ;;
		*) exit 1 ;;
		esac
		mv "$GH_TEST_RELEASE.tmp" "$GH_TEST_RELEASE"
		exit $? ;;
	esac
fi
STUB_RELEASE
	return 0
}

_write_stub_gh_api() {
	local tick_count="$1"
	local transition_visible="$2"
	_write_stub_gh_preamble || return 1
	cat >>"${STUB_DIR}/gh" <<STUB_API_EOF

# gh api .../comments --jq '... | length'
# Returns the pre-computed tick count directly (t2008 test shim)
if [[ "\$1" == "api" && "\$2" == *"/comments" ]]; then
	# GH#40027: an explicit comment history replaces the generated one.
	if [[ -f "${TEST_ROOT}/comments_override.json" ]]; then
		cat "${TEST_ROOT}/comments_override.json"
		exit 0
	fi
	python3 - "${tick_count}" <<'PY'
import json
import sys

count = int(sys.argv[1])
comments = []
for index in range(1, count + 1):
    comments.append({"created_at": f"2026-01-01T00:00:{index:02d}Z", "body": f"<!-- stale-recovery-tick:{index} -->"})
comments.append({
    "created_at": "2026-01-01T00:01:00Z",
    "body": "DISPATCH_CLAIM nonce=test runner=stale-runner ts=2026-01-01T00:01:00Z max_age_s=1 lease_token=test device=test session=issue-99999 phase=prelaunch expires_at=1",
    "user": {"login": "stale-runner"},
    "author_association": "MEMBER",
})
print(json.dumps([comments]))
PY
	exit 0
fi

# Status-label contract lookup used by set_issue_status.
if [[ "\$1" == "api" && "\$2" == *"/labels?per_page=100"* ]]; then
	printf 'status:available\t0e8a16\tTask is available for claiming\nstatus:queued\tfbca04\tWorker dispatched, not yet started\nstatus:claimed\tf9d0c4\tInteractive implementation is actively claimed\nstatus:in-progress\t1d76db\tWorker actively running\nstatus:in-review\t5319e7\tNon-draft PR ready for review/merge\nstatus:done\t6f42c1\tTask is complete\nstatus:blocked\td93f0b\tPartial work blocked; inspect reason and next action\n'
	exit 0
fi

# Current status transitions read an exact GraphQL label snapshot (GH#34003).
# Reuse the REST label fixture above rather than silently returning no data.
if [[ "\$1" == "api" && "\$2" == "graphql" && "\$*" == *'label0: label(name:'* ]]; then
	"\$0" api 'repos/owner/repo/labels?per_page=100' | jq -Rn '
		[inputs | split("\t") | {name: .[0], color: .[1], description: .[2]}]
		| to_entries | map({key: ("label" + (.key | tostring)), value: .value})
		| from_entries | {data: {repository: .}}'
	exit \$?
fi

# GH#40759: issue timeline cross-check for an empty merged-PR search.
if [[ "\$1" == "api" && "\$2" == *"/issues/99999/timeline"* ]]; then
	if [[ -f "${TEST_ROOT}/timeline_override.json" ]]; then
		cat "${TEST_ROOT}/timeline_override.json"
	else
		printf '%s\n' '[[]]'
	fi
	exit 0
fi

# Public-write privacy guard target probe: the fixture repo is public.
if [[ "\$1" == "api" && "\$2" == "repos/owner/repo" ]]; then
	printf '%s\n' false
	exit 0
fi

# REST preflight fails before the native fallback mutation. Convergence reads
# succeed only after the stub observes that mutation, matching wrapper order.
if [[ "\$1" == "api" && "\$2" == *"/issues/99999"* && "\$*" != *"--method"* ]]; then
	[[ -f "${TEST_ROOT}/transition_state" ]] || exit 1
	case "\$(cat "${TEST_ROOT}/transition_state")" in
	available)
		printf '%s\n' '{"state":"OPEN","labels":[{"name":"status:available"}],"assignees":[]}'
		;;
	blocked)
		if [[ "${transition_visible}" == "1" ]]; then
			printf '%s\n' '{"state":"OPEN","labels":[{"name":"status:blocked"}],"assignees":[]}'
		else
			printf '%s\n' '{"state":"OPEN","labels":[],"assignees":[{"login":"stale-runner"}]}'
		fi
		;;
	esac
	exit 0
fi

if [[ "\$1" == "api" && "\$2" == *"/issues/99999"* ]]; then
	exit 1
fi
STUB_API_EOF
	return 0
}

_write_stub_gh_pr_and_issue() {
	local open_pr="$1"
	local open_pr_number="$2"
	local open_pr_kind="$3"
	local transition_visible="$4"
	local second_pr_number=2
	if [[ "$open_pr_number" =~ ^[1-9][0-9]*$ ]]; then
		second_pr_number=$((open_pr_number + 1))
	fi
	cat >>"${STUB_DIR}/gh" <<STUB_PR_EOF
# gh pr list --state open ...
# Returns open PR number if configured, empty if not
if [[ "\$1" == "pr" && "\$2" == "list" ]]; then
	# GH#40759: merged-PR search fixture (default: successful empty result).
	if [[ "\$*" == *"--state merged"* && -f "${TEST_ROOT}/merged_override.json" ]]; then
		cat "${TEST_ROOT}/merged_override.json"
		exit 0
	fi
	case "${open_pr_kind}" in
	ready) printf '%s\n' '[{"number":${open_pr_number},"closingIssuesReferences":[{"number":99999,"repository":{"name":"repo","owner":{"login":"owner"}}}],"isDraft":false,"labels":[{"name":"origin:worker"}],"statusCheckRollup":[]}]' ;;
	ready_failed) printf '%s\n' '[{"number":${open_pr_number},"closingIssuesReferences":[{"number":99999,"repository":{"name":"repo","owner":{"login":"owner"}}}],"isDraft":false,"labels":[{"name":"origin:worker"}],"statusCheckRollup":[{"__typename":"CheckRun","status":"COMPLETED","conclusion":"FAILURE"}]}]' ;;
	ready_overlap_failed) printf '%s\n' '[{"number":${open_pr_number},"closingIssuesReferences":[{"number":99999,"repository":{"name":"repo","owner":{"login":"owner"}}}],"isDraft":false,"labels":[{"name":"origin:worker"}],"statusCheckRollup":[{"__typename":"CheckRun","name":"ci","workflowName":"w","status":"COMPLETED","conclusion":"CANCELLED","startedAt":"2026-01-01T10:00:00Z","completedAt":"2026-01-01T10:20:00Z"},{"__typename":"CheckRun","name":"ci","workflowName":"w","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-01-01T10:05:00Z","completedAt":"2026-01-01T10:10:00Z"}]}]' ;;
	ready_pending_newest) printf '%s\n' '[{"number":${open_pr_number},"closingIssuesReferences":[{"number":99999,"repository":{"name":"repo","owner":{"login":"owner"}}}],"isDraft":false,"labels":[{"name":"origin:worker"}],"statusCheckRollup":[{"__typename":"CheckRun","name":"ci","workflowName":"w","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-01-01T10:00:00Z","completedAt":"2026-01-01T10:20:00Z"},{"__typename":"CheckRun","name":"ci","workflowName":"w","status":"QUEUED","conclusion":null,"startedAt":null,"completedAt":null}]}]' ;;
	ready_review_infra) printf '%s\n' '[{"number":${open_pr_number},"closingIssuesReferences":[{"number":99999,"repository":{"name":"repo","owner":{"login":"owner"}}}],"isDraft":false,"labels":[{"name":"origin:worker"}],"statusCheckRollup":[{"__typename":"CheckRun","name":"gate / review-bot-gate","status":"COMPLETED","conclusion":"FAILURE"},{"__typename":"StatusContext","context":"review-bot-gate","state":"SUCCESS"}]}]' ;;
	nested_truncated)
		python3 - <<'PY'
import json

references = [
    {"number": number, "repository": {"name": "repo", "owner": {"login": "owner"}}}
    for number in range(1, 101)
]
print(json.dumps([{
    "number": ${open_pr_number},
    "closingIssuesReferences": references,
    "isDraft": False,
    "labels": [{"name": "origin:worker"}],
    "statusCheckRollup": [],
}]))
PY
		;;
	draft_checkpoint) printf '%s\n' '[{"number":${open_pr_number},"closingIssuesReferences":[{"number":99999,"repository":{"name":"repo","owner":{"login":"owner"}}}],"isDraft":true,"labels":[{"name":"origin:worker"}],"statusCheckRollup":[]}]' ;;
	protected_draft) printf '%s\n' '[{"number":${open_pr_number},"closingIssuesReferences":[{"number":99999,"repository":{"name":"repo","owner":{"login":"owner"}}}],"isDraft":true,"labels":[{"name":"origin:interactive"}],"statusCheckRollup":[]}]' ;;
	draft_bare) printf '%s\n' '[{"number":${open_pr_number},"closingIssuesReferences":[],"isDraft":true,"labels":[{"name":"origin:worker"}],"statusCheckRollup":[]}]' ;;
	recovery_for) printf '%s\n' '[{"number":${open_pr_number},"closingIssuesReferences":[],"isDraft":true,"isCrossRepository":false,"body":"Recovered dirty worktree.\nFor #99999","labels":[{"name":"origin:worker-takeover"}],"statusCheckRollup":[]}]' ;;
	recovery_for_worker) printf '%s\n' '[{"number":${open_pr_number},"closingIssuesReferences":[],"isDraft":true,"isCrossRepository":false,"body":"For #99999","labels":[{"name":"origin:worker"}],"statusCheckRollup":[]}]' ;;
	recovery_for_ready) printf '%s\n' '[{"number":${open_pr_number},"closingIssuesReferences":[],"isDraft":false,"isCrossRepository":false,"body":"For #99999","labels":[{"name":"origin:worker-takeover"}],"statusCheckRollup":[]}]' ;;
	recovery_for_cross) printf '%s\n' '[{"number":${open_pr_number},"closingIssuesReferences":[],"isDraft":true,"isCrossRepository":true,"body":"For #99999","labels":[{"name":"origin:worker-takeover"}],"statusCheckRollup":[]}]' ;;
	recovery_for_protected) printf '%s\n' '[{"number":${open_pr_number},"closingIssuesReferences":[],"isDraft":true,"isCrossRepository":false,"body":"For #99999","labels":[{"name":"origin:worker-takeover"},{"name":"no-takeover"}],"statusCheckRollup":[]}]' ;;
	# GH#38111: since GH#37915 an inline "for #N" is an explicit reference
	# (matching dispatch-dedup-pr.sh), so a bare mention has no For/Ref keyword.
	recovery_bare) printf '%s\n' '[{"number":${open_pr_number},"closingIssuesReferences":[],"isDraft":true,"isCrossRepository":false,"body":"Recovered work on #99999","labels":[{"name":"origin:worker-takeover"}],"statusCheckRollup":[]}]' ;;
	recovery_for_other_closing) printf '%s\n' '[{"number":${open_pr_number},"closingIssuesReferences":[{"number":123,"repository":{"name":"repo","owner":{"login":"owner"}}}],"isDraft":true,"isCrossRepository":false,"body":"For #99999\nResolves #123","labels":[{"name":"origin:worker-takeover"}],"statusCheckRollup":[]}]' ;;
	draft_mismatch) printf '%s\n' '[{"number":${open_pr_number},"closingIssuesReferences":[{"number":123,"repository":{"name":"repo","owner":{"login":"owner"}}}],"isDraft":true,"labels":[{"name":"origin:worker"}],"statusCheckRollup":[]}]' ;;
	draft_ambiguous) printf '%s\n' '[{"number":${open_pr_number},"closingIssuesReferences":[{"number":99999,"repository":{"name":"repo","owner":{"login":"owner"}}},{"number":123,"repository":{"name":"repo","owner":{"login":"owner"}}}],"isDraft":true,"labels":[{"name":"origin:worker"}],"statusCheckRollup":[]}]' ;;
	multiple_linked) printf '%s\n' '[{"number":${open_pr_number},"closingIssuesReferences":[{"number":99999,"repository":{"name":"repo","owner":{"login":"owner"}}}],"isDraft":true,"labels":[{"name":"origin:worker"}],"statusCheckRollup":[]},{"number":${second_pr_number},"closingIssuesReferences":[{"number":99999,"repository":{"name":"repo","owner":{"login":"owner"}}}],"isDraft":false,"labels":[{"name":"origin:worker"}],"statusCheckRollup":[]}]' ;;
	*) printf '%s\n' '[]' ;;
	esac
	exit 0
fi

# gh issue view returns the verified post-transition state; edits/comments
# remain silent successes.
if [[ "\$1" == "issue" ]]; then
	if [[ "\$2" == "edit" ]]; then
		if [[ "\$*" == *"--add-label status:blocked"* ]]; then
			printf '%s\n' blocked >"${TEST_ROOT}/transition_state"
		else
			printf '%s\n' available >"${TEST_ROOT}/transition_state"
		fi
		exit 0
	fi
	if [[ "\$2" == "view" && "\$*" == *"--json state,labels,assignees"* ]]; then
		if [[ -f "${TEST_ROOT}/transition_state" && "\$(cat "${TEST_ROOT}/transition_state")" == "blocked" ]]; then
			if [[ "${transition_visible}" == "1" ]]; then
				printf '%s\n' '{"state":"OPEN","labels":[{"name":"status:blocked"}],"assignees":[]}'
			else
				printf '%s\n' '{"state":"OPEN","labels":[],"assignees":[{"login":"stale-runner"}]}'
			fi
		else
			printf '%s\n' '{"state":"OPEN","labels":[{"name":"status:available"}],"assignees":[]}'
		fi
	fi
	exit 0
fi

exit 0
STUB_PR_EOF
	return 0
}

#######################################
# write_stub_gh: write a minimal gh stub that records calls, returns configured
# stale ticks/open PRs, and silently accepts test write operations.
# Args: $1=tick count, $2=open PR descriptor, $3=transition visible (0|1)
#######################################
write_stub_gh() {
	local tick_count="${1:-0}"
	local open_pr="${2:-}"
	local transition_visible="${3:-1}"
	local open_pr_number="${open_pr%%|*}"
	local open_pr_kind="${open_pr#*|}"
	: >"$GH_CALLS_FILE"
	rm -f "${TEST_ROOT}/transition_state"
	_write_stub_gh_api "$tick_count" "$transition_visible" || return 1
	_write_stub_gh_pr_and_issue "$open_pr" "$open_pr_number" "$open_pr_kind" \
		"$transition_visible" || return 1
	chmod +x "${STUB_DIR}/gh" || return 1
	return 0
}

OLD_PATH="$PATH"
export PATH="${STUB_DIR}:${OLD_PATH}"

#######################################
# run_recover: invoke dispatch-dedup-helper.sh test-recover with given
# tick count and open PR state. Captures output and exit code in globals
# $output and $rc.
#######################################
output=""
rc=0

run_recover() {
	local tick_count="${1:-0}"
	local open_pr="${2:-}"
	local transition_visible="${3:-1}"
	local scan_limit="${4:-1000}"
	write_stub_gh "$tick_count" "$open_pr" "$transition_visible"
	set +e
	output=$(
		STALE_ASSIGNMENT_THRESHOLD_SECONDS=0
		STALE_RECOVERY_THRESHOLD=2
		STALE_RECOVERY_OPEN_PR_SCAN_LIMIT="$scan_limit"
		export STALE_ASSIGNMENT_THRESHOLD_SECONDS STALE_RECOVERY_THRESHOLD \
			STALE_RECOVERY_OPEN_PR_SCAN_LIMIT
		"${TEST_SCRIPTS_DIR}/dispatch-dedup-helper.sh" test-recover \
			"99999" "owner/repo" "stale-runner" "test reason" 2>/dev/null
	)
	rc=$?
	set -e
	return 0
}

# =============================================================================
# Test 1 — First recovery (0 prior ticks → tick:1 comment, STALE_RECOVERED)
# =============================================================================

run_recover 0 ""

if grep -q "STALE_RECOVERED" <<<"$output"; then
	print_result "Tick 1 (0 prior ticks): STALE_RECOVERED emitted, not escalated" 0
else
	print_result "Tick 1 (0 prior ticks): STALE_RECOVERED emitted, not escalated" 1 "(got: '$output')"
fi

# gh issue comment should have been called (tick:1 posted)
if grep -q "^issue comment" "$GH_CALLS_FILE" 2>/dev/null; then
	print_result "Tick 1: tick comment call posted" 0
else
	print_result "Tick 1: tick comment call posted" 1 "(gh calls: $(head -5 "$GH_CALLS_FILE" 2>/dev/null))"
fi

# =============================================================================
# Test 2 — Second recovery reaches the global threshold and escalates
# =============================================================================

run_recover 1 ""

if grep -q "STALE_ESCALATED" <<<"$output"; then
	print_result "Tick 2 (1 prior tick): STALE_ESCALATED emitted" 0
else
	print_result "Tick 2 (1 prior tick): STALE_ESCALATED emitted" 1 "(got: '$output')"
fi

# =============================================================================
# Test 3 — Third recovery (2 prior ticks = threshold → STALE_ESCALATED)
# =============================================================================

run_recover 2 ""

if grep -q "STALE_ESCALATED" <<<"$output"; then
	print_result "Escalation (2 prior ticks >= threshold 2): STALE_ESCALATED emitted" 0
else
	print_result "Escalation (2 prior ticks >= threshold 2): STALE_ESCALATED emitted" 1 "(got: '$output')"
fi

# STALE_RECOVERED must NOT be emitted in escalation path (no re-dispatch)
if ! grep -q "STALE_RECOVERED" <<<"$output"; then
	print_result "Escalation: STALE_RECOVERED NOT emitted (no re-dispatch loop)" 0
else
	print_result "Escalation: STALE_RECOVERED NOT emitted (no re-dispatch loop)" 1 "(got: '$output')"
fi

# status:blocked must be applied without adding NMR.
if grep -q -- "--add-label status:blocked" "$GH_CALLS_FILE" 2>/dev/null && \
	! grep -q -- "--add-label needs-maintainer-review" "$GH_CALLS_FILE" 2>/dev/null; then
	print_result "Escalation: status:blocked applied without NMR" 0
else
	print_result "Escalation: status:blocked applied without NMR" 1 "(gh calls: $(head -10 "$GH_CALLS_FILE" 2>/dev/null))"
fi

# status:available must NOT be --add-label'd in escalation path
# (it's OK to appear as --remove-label; we just must not reset to available)
if ! grep -q "add-label status:available" "$GH_CALLS_FILE" 2>/dev/null; then
	print_result "Escalation: status:available NOT added (correct; only removed if present)" 0
else
	print_result "Escalation: status:available NOT added (correct; only removed if present)" 1 "(gh calls: $(cat "$GH_CALLS_FILE" 2>/dev/null))"
fi

# auto-dispatch must be removed in the same escalation mutation so a later
# status recovery cannot make this structurally blocked issue appear runnable.
if grep -q -- "--remove-label auto-dispatch" "$GH_CALLS_FILE" 2>/dev/null; then
	print_result "Escalation: auto-dispatch removed with structural block" 0
else
	print_result "Escalation: auto-dispatch removed with structural block" 1 "(gh calls: $(cat "$GH_CALLS_FILE" 2>/dev/null))"
fi

# =============================================================================
# Test 4 — Reset path: open PR detected → counter reset, STALE_RECOVERED
# =============================================================================

# 2 prior ticks, but open PR #42 is durable progress and must be preserved
run_recover 2 "42|ready"

if grep -q "STALE_PROGRESS_PRESERVED" <<<"$output"; then
	print_result "Open PR path preserves durable progress without stale recovery" 0
else
	print_result "Open PR path preserves durable progress without stale recovery" 1 "(got: '$output')"
fi

if ! grep -q "STALE_ESCALATED" <<<"$output"; then
	print_result "Reset path: STALE_ESCALATED NOT emitted" 0
else
	print_result "Reset path: STALE_ESCALATED NOT emitted" 1 "(got: '$output')"
fi

if grep -q -- "--json number,closingIssuesReferences,isDraft,isCrossRepository,headRefName,baseRefName,labels,body,statusCheckRollup" "$GH_CALLS_FILE" &&
	! grep -q -- "--search" "$GH_CALLS_FILE"; then
	print_result "Open PR lookup scans authoritative metadata without body-search filtering" 0
else
	print_result "Open PR lookup scans authoritative metadata without body-search filtering" 1 "(gh calls: $(cat "$GH_CALLS_FILE" 2>/dev/null))"
fi

# Durable PR activity replaces synthetic reset comments.
if ! grep -q "^issue comment" "$GH_CALLS_FILE" 2>/dev/null; then
	print_result "Open PR path posts no synthetic reset comment" 0
else
	print_result "Open PR path posts no synthetic reset comment" 1 "(gh calls: $(head -5 "$GH_CALLS_FILE" 2>/dev/null))"
fi

# =============================================================================
# Test 5 — Above-threshold (3 prior ticks >= threshold=2 → STALE_ESCALATED)
# =============================================================================

run_recover 3 ""

if grep -q "STALE_ESCALATED" <<<"$output"; then
	print_result "Above-threshold (3 prior ticks >= threshold 2): STALE_ESCALATED emitted" 0
else
	print_result "Above-threshold (3 prior ticks >= threshold 2): STALE_ESCALATED emitted" 1 "(got: '$output')"
fi

# =============================================================================
# Test 6 — Worker draft is preserved for exact-head continuation
# =============================================================================

run_recover 0 "77|draft_checkpoint" 1
if grep -q "STALE_PR_CONTINUATION" <<<"$output" &&
	grep -q "assignee=stale-runner" <<<"$output" && ! grep -q "^issue edit" "$GH_CALLS_FILE"; then
	print_result "Worker draft checkpoint requests continuation without issue mutation" 0
else
	print_result "Worker draft checkpoint requests continuation without issue mutation" 1 "(got: '$output')"
fi

if ! grep -q "STALE_DRAFT_ESCALATED\|status:blocked" <<<"$output"; then
	print_result "Worker draft checkpoint never enters stale structural escalation" 0
else
	print_result "Worker draft checkpoint never enters stale structural escalation" 1 "(got: '$output')"
fi

for unsafe_kind in draft_bare draft_mismatch; do
	run_recover 0 "77|${unsafe_kind}" 1
	if ! grep -q "STALE_PR_CONTINUATION" <<<"$output"; then
		print_result "${unsafe_kind} cannot authorize stale PR continuation" 0
	else
		print_result "${unsafe_kind} cannot authorize stale PR continuation" 1 "(got: '$output')"
	fi
done

# GH#34008: the pulse's own orphan-recovery draft links only through `For #N`.
# Stale recovery must classify it as draft_checkpoint and preserve it.
run_recover 0 "85|recovery_for" 1
if grep -q "STALE_PR_CONTINUATION: issue #99999 in owner/repo — PR #85" <<<"$output" &&
	grep -q "assignee=stale-runner" <<<"$output" && ! grep -q "^issue edit" "$GH_CALLS_FILE"; then
	print_result "For #N recovery draft requests exact-head continuation without reset" 0
else
	print_result "For #N recovery draft requests exact-head continuation without reset" 1 "(got: '$output')"
fi
for_open_pr=$(PATH="${STUB_DIR}:${OLD_PATH}" bash -c 'source "$1"; _stale_recovery_find_open_pr 99999 owner/repo' \
	bash "${TEST_SCRIPTS_DIR}/dispatch-dedup-stale.sh" 2>/dev/null)
if [[ "$for_open_pr" == "85|draft_checkpoint" ]]; then
	print_result "Sweep classifier sees For #N recovery draft and skips reset" 0
else
	print_result "Sweep classifier sees For #N recovery draft and skips reset" 1 "(got: '$for_open_pr')"
fi

# A worker's own `For #N` checkpoint draft is the same durable checkpoint that
# has-open-pr holds the issue for; preserve it for continuation, never reset.
run_recover 0 "87|recovery_for_worker" 1
if grep -q "STALE_PR_CONTINUATION: issue #99999 in owner/repo — PR #87" <<<"$output" &&
	! grep -q "^issue edit" "$GH_CALLS_FILE"; then
	print_result "worker For #N checkpoint draft requests exact-head continuation without reset" 0
else
	print_result "worker For #N checkpoint draft requests exact-head continuation without reset" 1 "(got: '$output')"
fi

for unsafe_kind in recovery_for_ready recovery_for_cross recovery_for_protected recovery_bare recovery_for_other_closing; do
	run_recover 0 "86|${unsafe_kind}" 1
	if ! grep -q "STALE_PR_CONTINUATION" <<<"$output"; then
		print_result "${unsafe_kind} cannot authorize stale PR continuation" 0
	else
		print_result "${unsafe_kind} cannot authorize stale PR continuation" 1 "(got: '$output')"
	fi
done

run_recover 0 "77|draft_ambiguous" 1
if grep -q "STALE_PR_LINKAGE_AMBIGUOUS" <<<"$output" &&
	! grep -q "^issue edit" "$GH_CALLS_FILE"; then
	print_result "Multi-issue closing linkage preserves progress without exact continuation" 0
else
	print_result "Multi-issue closing linkage preserves progress without exact continuation" 1 "(got: '$output')"
fi

run_recover 0 "82|multiple_linked" 1
if grep -q "STALE_PR_LINKAGE_AMBIGUOUS" <<<"$output" &&
	! grep -q "^issue edit" "$GH_CALLS_FILE"; then
	print_result "Multiple linked PRs preserve progress without selecting a continuation target" 0
else
	print_result "Multiple linked PRs preserve progress without selecting a continuation target" 1 "(got: '$output')"
fi

run_recover 0 "83|ready" 1 1
if [[ "$rc" -ne 0 ]] && grep -q "STALE_RECOVERY_UNCERTAIN" <<<"$output" &&
	! grep -q "^issue edit" "$GH_CALLS_FILE"; then
	print_result "Open PR scan bound preserves assignment when authoritative lookup may be truncated" 0
else
	print_result "Open PR scan bound preserves assignment when authoritative lookup may be truncated" 1 "(rc=$rc got: '$output')"
fi

run_recover 0 "84|nested_truncated" 1
if [[ "$rc" -ne 0 ]] && grep -q "STALE_RECOVERY_UNCERTAIN" <<<"$output" &&
	! grep -q "^issue edit" "$GH_CALLS_FILE"; then
	print_result "Nested closing-reference page bound preserves assignment when linkage may be truncated" 0
else
	print_result "Nested closing-reference page bound preserves assignment when linkage may be truncated" 1 "(rc=$rc got: '$output')"
fi

# =============================================================================
# Test 7 — Protected drafts are never mutated
# =============================================================================

run_recover 0 "78|protected_draft"
if grep -q "STALE_DRAFT_PROTECTED" <<<"$output" && ! grep -q "^issue edit" "$GH_CALLS_FILE"; then
	print_result "Protected draft blocks recovery without automated mutation" 0
else
	print_result "Protected draft blocks recovery without automated mutation" 1 "(got: '$output')"
fi

# =============================================================================
# Test 8 — Ready PR preserves durable progress for pulse CI repair
# =============================================================================

run_recover 0 "79|ready" 1
if grep -q "STALE_PROGRESS_PRESERVED" <<<"$output" && ! grep -q "needs-maintainer-review" "$GH_CALLS_FILE"; then
	print_result "Ready PR preserves durable progress without NMR escalation" 0
else
	print_result "Ready PR preserves durable progress without NMR escalation" 1 "(got: '$output')"
fi

# A later review-event workflow can exhaust its API quota after the exact-head
# commit status already passed. That infrastructure-only rerun is not a failed
# implementation checkpoint and must not trigger maintainer escalation.
run_recover 0 "80|ready_review_infra" 1
if grep -q "STALE_PROGRESS_PRESERVED" <<<"$output" && ! grep -q "needs-maintainer-review" "$GH_CALLS_FILE"; then
	print_result "Successful review status suppresses terminal infra rerun escalation" 0
else
	print_result "Successful review status suppresses terminal infra rerun escalation" 1 "(got: '$output')"
fi

# =============================================================================
# Test 9 — Terminally failed ready PR escalates only after verified transition
# =============================================================================

run_recover 0 "81|ready_failed" 1
if grep -q "STALE_READY_FAILED_ESCALATED" <<<"$output" && \
	grep -q -- "--add-label status:blocked" "$GH_CALLS_FILE" && \
	! grep -q -- "--add-label needs-maintainer-review" "$GH_CALLS_FILE"; then
	print_result "Terminal ready PR escalates after verified structural-block read-back" 0
else
	print_result "Terminal ready PR escalates after verified structural-block read-back" 1 "(got: '$output')"
fi

run_recover 0 "86|ready_overlap_failed" 1
if grep -q "STALE_READY_FAILED_ESCALATED" <<<"$output"; then
	print_result "Overlapping runs use latest completedAt (CANCELLED wins)" 0
else
	print_result "Overlapping runs use latest completedAt (CANCELLED wins)" 1 "(got: '$output')"
fi

run_recover 0 "88|ready_pending_newest" 1
if grep -q "STALE_PROGRESS_PRESERVED" <<<"$output" && ! grep -q "STALE_READY_FAILED_ESCALATED" <<<"$output"; then
	print_result "Newest pending run without timestamps masks older failure" 0
else
	print_result "Newest pending run without timestamps masks older failure" 1 "(got: '$output')"
fi

run_recover 0 "81|ready_failed" 0
if [[ "$rc" -ne 0 ]] && grep -q "STALE_PR_ESCALATION_FAILED" <<<"$output"; then
	print_result "Terminal ready PR retains ownership when structural block is invisible" 0
else
	print_result "Terminal ready PR retains ownership when structural block is invisible" 1 "(rc=$rc got: '$output')"
fi

# =============================================================================
# GH#40027 — never-launched claims count once per runner
# =============================================================================

# Args: $1 runner login, $2 ISO timestamp, $3 lease token. Prints one comment.
lf_claim() {
	local runner="$1" ts="$2" token="$3"
	jq -nc --arg r "$runner" --arg ts "$ts" --arg t "$token" '{created_at:$ts, author_association:"MEMBER", user:{login:$r},
		body:("<!-- ops:start -->\nDISPATCH_CLAIM nonce=n-" + $t + " runner=" + $r + " ts=" + $ts +
			" max_age_s=1800 lease_token=" + $t + " device=dev-" + $r + " session=issue-99999 phase=prelaunch expires_at=1\n<!-- ops:end -->")}'
	return 0
}
# Args: $1 runner login, $2 ISO timestamp, $3 lease token. Prints one comment.
lf_ready() {
	local runner="$1" ts="$2" token="$3"
	jq -nc --arg r "$runner" --arg ts "$ts" --arg t "$token" '{created_at:$ts, author_association:"MEMBER", user:{login:$r},
		body:("DISPATCH_LEASE phase=ready lease_token=" + $t + " device=dev-" + $r + " session=issue-99999 expires_at=1")}'
	return 0
}
# Args: $1 ISO timestamp, $2 marker body. Prints one tick comment.
lf_tick() {
	jq -nc --arg ts "$1" --arg b "$2" '{created_at:$ts, author_association:"MEMBER", user:{login:"sweeper"}, body:$b}'
	return 0
}
# Args: comment JSON objects. Prints one slurped page.
lf_pages() {
	printf '%s\n' "$@" | jq -sc '[.]'
	return 0
}
run_recover_with_comments() {
	local pages="$1"
	printf '%s\n' "$pages" >"${TEST_ROOT}/comments_override.json"
	run_recover 0 "" 1
	rm -f "${TEST_ROOT}/comments_override.json"
	return 0
}

LF_TICK_STALE='<!-- stale-recovery-tick:launch-failure runner=stale-runner -->'
LF_TICK_OTHER='<!-- stale-recovery-tick:launch-failure runner=other-runner -->'

run_recover_with_comments "$(lf_pages "$(lf_claim stale-runner 2026-01-01T00:00:01Z t1)")"
if grep -q "STALE_RECOVERED" <<<"$output" && grep -qF "$LF_TICK_STALE" "$GH_CALLS_FILE"; then
	print_result "Never-launched claim writes a per-runner launch-failure tick" 0
else
	print_result "Never-launched claim writes a per-runner launch-failure tick" 1 "(got: '$output')"
fi

run_recover_with_comments "$(lf_pages "$(lf_claim stale-runner 2026-01-01T00:00:01Z t1)" \
	"$(lf_tick 2026-01-01T00:30:00Z "$LF_TICK_STALE")" "$(lf_claim stale-runner 2026-01-01T01:00:00Z t2)")"
if grep -q "STALE_RECOVERED" <<<"$output" && ! grep -q -- "--add-label status:blocked" "$GH_CALLS_FILE" &&
	! grep -q -- "--remove-label auto-dispatch" "$GH_CALLS_FILE"; then
	print_result "Same runner's second launch failure does not escalate" 0
else
	print_result "Same runner's second launch failure does not escalate" 1 "(got: '$output')"
fi

run_recover_with_comments "$(lf_pages "$(lf_claim other-runner 2026-01-01T00:00:01Z t1)" \
	"$(lf_tick 2026-01-01T00:30:00Z "$LF_TICK_OTHER")" "$(lf_claim stale-runner 2026-01-01T01:00:00Z t2)")"
if grep -q "STALE_ESCALATED" <<<"$output"; then
	print_result "Launch failures by two runners still escalate at threshold" 0
else
	print_result "Launch failures by two runners still escalate at threshold" 1 "(got: '$output')"
fi

run_recover_with_comments "$(lf_pages "$(lf_tick 2026-01-01T00:30:00Z '<!-- stale-recovery-tick:1 -->')" \
	"$(lf_claim stale-runner 2026-01-01T01:00:00Z t2)" "$(lf_ready stale-runner 2026-01-01T01:01:00Z t2)")"
if grep -q "STALE_ESCALATED" <<<"$output"; then
	print_result "Claim that reached ready counts as today" 0
else
	print_result "Claim that reached ready counts as today" 1 "(got: '$output')"
fi

# =============================================================================
# GH#40759 — an empty merged-PR search is cross-checked before escalation
# =============================================================================

GH40759_TICK=$'<!-- stale-recovery-tick:1 -->\n<!-- stale-recovery-checked-through:2026-01-01T00:29:00Z -->'
# Args: $1 author association for the merge marker. Prints slurped pages.
gh40759_pages() {
	local association="$1"
	lf_pages "$(lf_tick 2026-01-01T00:30:00Z "$GH40759_TICK")" \
		"$(lf_tick 2026-01-01T00:40:00Z '<!-- PARTIAL_PARENT_CLOSEOUT:PR#900 -->' | jq -c --arg a "$association" '.author_association = $a')" \
		"$(lf_claim stale-runner 2026-01-01T01:00:00Z t2)" "$(lf_ready stale-runner 2026-01-01T01:01:00Z t2)"
	return 0
}
gh40759_no_escalation() {
	! grep -q "STALE_ESCALATED" <<<"$output" && ! grep -q -- "--add-label status:blocked" "$GH_CALLS_FILE"
}

run_recover_with_comments "$(gh40759_pages MEMBER)"
if grep -q "STALE_RECOVERED" <<<"$output" && gh40759_no_escalation &&
	grep -qF '<!-- stale-recovery-progress:merged-pr -->' "$GH_CALLS_FILE" &&
	grep -qF '<!-- stale-recovery-merged-lookup since=2026-01-01T00:29:00Z count=0 matched=0 pr=none fallback=marker:900 -->' "$GH_CALLS_FILE"; then
	print_result "Empty merged search + trusted partial-closeout marker restarts the count" 0
else
	print_result "Empty merged search + trusted partial-closeout marker restarts the count" 1 "(got: '$output')"
fi

run_recover_with_comments "$(gh40759_pages NONE)"
if grep -q "STALE_ESCALATED" <<<"$output" &&
	grep -qF '<!-- stale-recovery-merged-lookup since=2026-01-01T00:29:00Z count=0 matched=0 pr=none fallback=none -->' "$GH_CALLS_FILE"; then
	print_result "Untrusted marker does not credit progress; escalation records the lookup" 0
else
	print_result "Untrusted marker does not credit progress; escalation records the lookup" 1 "(got: '$output')"
fi

jq -nc '[[{event:"cross-referenced", source:{issue:{number:901, body:"Partial work.\nFor #99999",
	repository:{full_name:"owner/repo"}, pull_request:{merged_at:"2026-01-01T00:45:00Z"}}}}]]' >"${TEST_ROOT}/timeline_override.json"
run_recover_with_comments "$(gh40759_pages NONE)"
rm -f "${TEST_ROOT}/timeline_override.json"
if grep -q "STALE_RECOVERED" <<<"$output" && gh40759_no_escalation &&
	grep -qF 'fallback=timeline:901 -->' "$GH_CALLS_FILE"; then
	print_result "Empty merged search + merged timeline cross-reference restarts the count" 0
else
	print_result "Empty merged search + merged timeline cross-reference restarts the count" 1 "(got: '$output')"
fi

jq -nc '[{number:902, body:"For #99999", mergedAt:"2026-01-01T00:50:00Z"}]' >"${TEST_ROOT}/merged_override.json"
run_recover_with_comments "$(gh40759_pages NONE)"
rm -f "${TEST_ROOT}/merged_override.json"
if grep -q "STALE_RECOVERED" <<<"$output" && gh40759_no_escalation &&
	grep -qF 'count=1 matched=1 pr=902 fallback=none -->' "$GH_CALLS_FILE"; then
	print_result "Matching For #N merged PR restarts the count and records the lookup" 0
else
	print_result "Matching For #N merged PR restarts the count and records the lookup" 1 "(got: '$output')"
fi

export PATH="$OLD_PATH"

# Release accounting is independent of the status-label contract fixture above.
# An untrusted forged marker must not erase the historic tick count.
# shellcheck source=../dispatch-dedup-stale.sh
source "${TEST_SCRIPTS_DIR}/dispatch-dedup-stale.sh"
ticks='[[{"created_at":"2026-01-01T00:00:01Z","body":"<!-- stale-recovery-tick:1 -->"},{"created_at":"2026-01-01T00:00:02Z","body":"<!-- stale-recovery-tick:2 -->"},{"created_at":"2026-01-01T00:00:03Z","body":"<!-- stale-recovery-release:verified -->","author_association":"NONE"}]]'
if [[ "$(_stale_recovery_count_ticks_from_pages "$ticks")" == 2 ]]; then
	print_result "Untrusted release marker cannot reset ticks" 0
else
	print_result "Untrusted release marker cannot reset ticks" 1
fi
ticks='[[{"created_at":"2026-01-01T00:00:01Z","body":"<!-- stale-recovery-tick:1 -->"},{"created_at":"2026-01-01T00:00:02Z","body":"<!-- stale-recovery-tick:2 -->"},{"created_at":"2026-01-01T00:00:03Z","body":"<!-- stale-recovery-release:verified -->","author_association":"OWNER"},{"created_at":"2026-01-01T00:00:04Z","body":"<!-- stale-recovery-tick:1 -->"}]]'
if [[ "$(_stale_recovery_count_ticks_from_pages "$ticks")" == 1 ]]; then
	print_result "Maintainer release resets only prior ticks" 0
else
	print_result "Maintainer release resets only prior ticks" 1
fi
# Merged-PR progress marker restarts the count at 1 (tick, progress, next tick = 2 < escalation of old 3).
ticks='[[{"created_at":"2026-01-01T00:00:01Z","body":"<!-- stale-recovery-tick:1 -->"},{"created_at":"2026-01-01T00:00:02Z","body":"<!-- stale-recovery-tick:1 -->\n<!-- stale-recovery-progress:merged-pr -->"}]]'
if [[ "$(_stale_recovery_count_ticks_from_pages "$ticks")" == 1 ]]; then
	print_result "Merged-PR progress marker restarts tick count" 0
else
	print_result "Merged-PR progress marker restarts tick count" 1
fi
if merged_pr=$(gh() { printf '%s' '[{"number":7,"body":"Resolves: o/r#42","mergedAt":"2026-01-01T00:30:00Z"},{"number":8,"body":"Resolves: #421","mergedAt":"2026-01-01T00:40:00Z"},{"number":9,"body":"Resolves: x/y#42","mergedAt":"2026-01-01T00:50:00Z"}]'; }; _stale_recovery_find_merged_pr_since 42 o/r "2026-01-01T00:00:00Z") && [[ "$merged_pr" == 7 ]]; then
	print_result "Merged PR referencing issue after tick is found" 0
else
	print_result "Merged PR referencing issue after tick is found" 1 "(got '$merged_pr')"
fi

ticks='[[{"created_at":"2026-01-01T00:00:10Z","body":"<!-- stale-recovery-tick:1 -->\n<!-- stale-recovery-checked-through:2026-01-01T00:00:05Z -->"}]]'
if [[ "$(_stale_recovery_latest_tick_ts_from_pages "$ticks")" == "2026-01-01T00:00:05Z" ]]; then
	print_result "Tick retains the pre-search progress cutoff" 0
else
	print_result "Tick retains the pre-search progress cutoff" 1
fi
ticks='[[{"created_at":"2026-01-01T00:00:10Z","body":"<!-- stale-recovery-tick:1 -->"}]]'
if [[ "$(_stale_recovery_latest_tick_ts_from_pages "$ticks")" == "2026-01-01T00:00:10Z" ]]; then
	print_result "Legacy tick falls back to comment timestamp" 0
else
	print_result "Legacy tick falls back to comment timestamp" 1
fi
if merged_pr=$(gh() { jq -n '[range(0;101) | {number: ., body: (if . == 100 then "For #42" else "other" end), mergedAt: "2026-01-01T00:30:00Z"}]'; return 0; }; _stale_recovery_find_merged_pr_since 42 o/r "2026-01-01T00:00:00Z") && [[ "$merged_pr" == 100 ]]; then
	print_result "Merged search checks results beyond the first page" 0
else
	print_result "Merged search checks results beyond the first page" 1
fi
if (gh() { jq -n '[range(0;1000) | {number: ., body: "other", mergedAt: "2026-01-01T00:30:00Z"}]'; return 0; }; _stale_recovery_find_merged_pr_since 42 o/r "2026-01-01T00:00:00Z"); then
	print_result "Capped merged search without a match fails closed" 1
else
	print_result "Capped merged search without a match fails closed" 0
fi
if result=$(_stale_recovery_final_evidence_recheck() { return 0; }; _stale_recovery_find_merged_pr_since() { printf 7; return 0; }; set_issue_status() { printf MUTATED; return 0; }; _stale_recovery_escalate 42 o/r runner stale 2 2 dispatch 2026-01-01T00:00:00Z) && [[ "$result" == *STALE_PROGRESS_PRESERVED* && "$result" != *MUTATED* ]]; then
	print_result "Final merged progress recheck prevents escalation" 0
else
	print_result "Final merged progress recheck prevents escalation" 1 "$result"
fi

# Args: $1 test name, $2 actual value, $3 expected value.
lf_check() {
	local name="$1" got="$2" want="$3"
	if [[ "$got" == "$want" ]]; then
		print_result "$name" 0
	else
		print_result "$name" 1 "(got '$got' want '$want')"
	fi
	return 0
}

# GH#40759: second-source progress checks behind an empty merged search.
gh40759_marker_pages='[[{"created_at":"2026-01-01T00:10:00Z","author_association":"MEMBER","body":"<!-- PARTIAL_PARENT_CLOSEOUT:PR#5 -->"},{"created_at":"2026-01-01T00:40:00Z","author_association":"COLLABORATOR","body":"CLAIM_RELEASED reason=worker_merged_partial runner=r\nMERGED_PARTIAL_DELIVERY key=55:abc123"},{"created_at":"2026-01-01T00:50:00Z","author_association":"MEMBER","body":"CLAIM_RELEASED reason=worker_merged_partial_no_progress runner=r\nMERGED_PARTIAL_DELIVERY key=56:def456"},{"created_at":"2026-01-01T00:55:00Z","author_association":"NONE","body":"<!-- PARTIAL_PARENT_CLOSEOUT:PR#57 -->"}]]'
lf_check "Trusted merged-delivery marker after the tick is progress" \
	"$(_stale_recovery_merged_marker_pr_since "$gh40759_marker_pages" 2026-01-01T00:30:00Z)" 55
lf_check "Merge markers before the tick are not progress" \
	"$(_stale_recovery_merged_marker_pr_since "$gh40759_marker_pages" 2026-01-01T00:56:00Z)" ""
rolling_pages='[[{"created_at":"2026-01-01T00:01:00Z","updated_at":"2026-01-01T00:50:00Z","author_association":"MEMBER","body":"<!-- PARTIAL_PARENT_CLOSEOUT:ROLLING -->\n<!-- PARTIAL_PARENT_CLOSEOUT:PR#81 -->\n<!-- PARTIAL_PARENT_CLOSEOUT:PR#82 -->"}],[{"created_at":"2026-01-01T00:20:00Z","updated_at":"2026-01-01T00:55:00Z","author_association":"OWNER","body":"<!-- PARTIAL_PARENT_CLOSEOUT:PR#83 -->"}]]'
lf_check "A rolling PATCH credits the last marker, not a later edit to an ordinary receipt" \
	"$(_stale_recovery_merged_marker_pr_since "$rolling_pages" 2026-01-01T00:30:00Z)" 82
lf_check "An untrusted rolling edit never credits merge progress" \
	"$(_stale_recovery_merged_marker_pr_since "${rolling_pages/MEMBER/NONE}" 2026-01-01T00:30:00Z)" ""
lf_check "Continuation audit marker is progress" \
	"$(_stale_recovery_merged_marker_pr_since '[[{"created_at":"2026-01-01T00:40:00Z","author_association":"OWNER","body":"<!-- aidevops:ops kind=merged-partial-continuation pr=77 -->"}]]' 2026-01-01T00:30:00Z)" 77
lf_check "Merged search stats report count and matches" \
	"$(gh() { printf '%s' '[{"number":7,"body":"For #42","mergedAt":"2026-01-01T00:30:00Z"},{"number":8,"body":"see #42","mergedAt":"2026-01-01T00:40:00Z"}]'; }; _stale_recovery_find_merged_pr_since 42 o/r 2026-01-01T00:00:00Z stats)" "match=7 count=2 matched=1"
gh40759_timeline='[[{"event":"cross-referenced","source":{"issue":{"number":11,"body":"see #42","repository":{"full_name":"o/r"},"pull_request":{"merged_at":"2026-01-01T00:40:00Z"}}}},{"event":"cross-referenced","source":{"issue":{"number":12,"body":"For #42","repository":{"full_name":"x/y"},"pull_request":{"merged_at":"2026-01-01T00:41:00Z"}}}},{"event":"cross-referenced","source":{"issue":{"number":13,"body":"For #42","repository_url":"https://api.github.com/repos/o/r","pull_request":{"merged_at":null}}}},{"event":"cross-referenced","source":{"issue":{"number":14,"body":"Ref #42","repository_url":"https://api.github.com/repos/O/R","pull_request":{"merged_at":"2026-01-01T00:42:00Z"}}}}]]'
lf_check "Timeline finds only a merged same-repo referencing PR" \
	"$(gh() { printf '%s' "$gh40759_timeline"; }; _stale_recovery_timeline_merged_pr_since 42 o/r 2026-01-01T00:30:00Z)" 14
if (gh() { return 1; }; _stale_recovery_progress_fallback 42 o/r 2026-01-01T00:30:00Z '[[]]'); then
	print_result "Failed timeline read without a marker fails closed" 1
else
	print_result "Failed timeline read without a marker fails closed" 0
fi
if result=$(_stale_recovery_final_evidence_recheck() { return 0; }; _stale_recovery_find_merged_pr_since() { printf 'match= count=0 matched=0'; return 0; }
	_stale_recovery_fetch_comments_pages() { printf '%s' "$gh40759_marker_pages"; return 0; }
	set_issue_status() { printf MUTATED; return 0; }; _stale_recovery_escalate 42 o/r runner stale 2 2 dispatch 2026-01-01T00:30:00Z) &&
	[[ "$result" == *"STALE_PROGRESS_PRESERVED"*"#55 found by marker"* && "$result" != *MUTATED* ]]; then
	print_result "Final recheck credits a merge marker when the search is empty" 0
else
	print_result "Final recheck credits a merge marker when the search is empty" 1 "$result"
fi
if result=$(_stale_recovery_final_evidence_recheck() { return 0; }; _stale_recovery_find_merged_pr_since() { printf 'match= count=0 matched=0'; return 0; }
	_stale_recovery_fetch_comments_pages() { return 0; }
	set_issue_status() { printf MUTATED; return 0; }; _stale_recovery_escalate 42 o/r runner stale 2 2 dispatch 2026-01-01T00:30:00Z); then
	print_result "Final recheck without readable comments preserves the assignment" 1 "$result"
elif [[ "$result" == *STALE_RECOVERY_UNCERTAIN* && "$result" != *MUTATED* ]]; then
	print_result "Final recheck without readable comments preserves the assignment" 0
else
	print_result "Final recheck without readable comments preserves the assignment" 1 "$result"
fi

# GH#40027: launch-failure tick accounting and the never-launched predicate.
lf_check "Launch-failure ticks by one runner count once" \
	"$(_stale_recovery_count_ticks_from_pages "$(lf_pages "$(lf_tick 2026-01-01T00:00:01Z "$LF_TICK_STALE")" \
		"$(lf_tick 2026-01-01T00:00:02Z "$LF_TICK_STALE")")")" 1
lf_check "Launch-failure ticks count per runner beside numeric ticks" \
	"$(_stale_recovery_count_ticks_from_pages "$(lf_pages "$(lf_tick 2026-01-01T00:00:01Z '<!-- stale-recovery-tick:1 -->')" \
		"$(lf_tick 2026-01-01T00:00:02Z "$LF_TICK_STALE")" "$(lf_tick 2026-01-01T00:00:03Z "$LF_TICK_OTHER")")")" 3
lf_check "Maintainer release resets launch-failure runners" \
	"$(_stale_recovery_count_ticks_from_pages "$(lf_pages "$(lf_tick 2026-01-01T00:00:01Z "$LF_TICK_STALE")" \
		"$(lf_tick 2026-01-01T00:00:02Z '<!-- stale-recovery-release:verified -->')")")" 0
lf_check "Progress marker on a launch-failure tick restarts at that runner" \
	"$(_stale_recovery_count_ticks_from_pages "$(lf_pages "$(lf_tick 2026-01-01T00:00:01Z '<!-- stale-recovery-tick:1 -->')" \
		"$(lf_tick 2026-01-01T00:00:02Z "${LF_TICK_OTHER}"$'\n<!-- stale-recovery-progress:merged-pr -->')")")" 1
lf_pages_counted=$(lf_pages "$(lf_tick 2026-01-01T00:00:01Z "$LF_TICK_STALE")")
if _stale_recovery_launch_failure_counted_from_pages "$lf_pages_counted" stale-runner &&
	! _stale_recovery_launch_failure_counted_from_pages "$lf_pages_counted" other-runner; then
	print_result "Counted launch-failure runner is reported per login" 0
else
	print_result "Counted launch-failure runner is reported per login" 1
fi
lf_check "Latest tick timestamp prefers numeric ticks over launch-failure ticks (GH#42304)" \
	"$(_stale_recovery_latest_tick_ts_from_pages "$(lf_pages "$(lf_tick 2026-01-01T00:00:01Z '<!-- stale-recovery-tick:1 -->')" \
		"$(lf_tick 2026-01-01T00:00:09Z "$LF_TICK_STALE")")")" 2026-01-01T00:00:01Z
lf_check "Latest tick timestamp falls back to launch-failure ticks alone" \
	"$(_stale_recovery_latest_tick_ts_from_pages "$(lf_pages "$(lf_tick 2026-01-01T00:00:09Z "$LF_TICK_STALE")")")" 2026-01-01T00:00:09Z
# GH#42304 timeline: tick 1 (checked-through T0), merged partial PR, never-launched
# claim, launch-failure tick. The lookup bound must stay at T0, not the claim.
gh42304_tick1=$(lf_tick 2026-01-01T00:02:00Z $'<!-- stale-recovery-tick:1 -->\n<!-- stale-recovery-checked-through:2026-01-01T00:01:00Z -->')
gh42304_lf=$(lf_tick 2026-01-01T05:00:00Z $'<!-- stale-recovery-tick:launch-failure runner=stale-runner -->\n<!-- stale-recovery-checked-through:2026-01-01T04:59:00Z -->')
gh42304_pages=$(lf_pages "$gh42304_tick1" "$gh42304_lf")
lf_check "Never-launched claim does not move the merged-PR lookup bound past tick 1" \
	"$(_stale_recovery_progress_since "$(_stale_recovery_latest_tick_ts_from_pages "$gh42304_pages")" 2026-01-01T04:30:15Z)" 2026-01-01T00:01:00Z
lf_check "Never-launched claim names its runner" \
	"$(_stale_recovery_launch_failure_runner_from_pages "$(lf_pages "$(lf_claim stale-runner 2026-01-01T00:00:01Z t1)")" stale-runner)" stale-runner
lf_check "Ready lease means the claim launched" \
	"$(_stale_recovery_launch_failure_runner_from_pages "$(lf_pages "$(lf_claim stale-runner 2026-01-01T00:00:01Z t1)" \
		"$(lf_ready stale-runner 2026-01-01T00:00:05Z t1)")" stale-runner)" ""
lf_check "Ready lease from another login is not launch evidence" \
	"$(_stale_recovery_launch_failure_runner_from_pages "$(lf_pages "$(lf_claim stale-runner 2026-01-01T00:00:01Z t1)" \
		"$(lf_ready other-runner 2026-01-01T00:00:05Z t1)")" stale-runner)" stale-runner
lf_check "Ready lease for an earlier lease does not cover the latest claim" \
	"$(_stale_recovery_launch_failure_runner_from_pages "$(lf_pages "$(lf_claim stale-runner 2026-01-01T00:00:01Z t1)" \
		"$(lf_ready stale-runner 2026-01-01T00:00:05Z t1)" "$(lf_claim stale-runner 2026-01-01T01:00:00Z t2)")" stale-runner)" stale-runner
lf_check "Newer interactive claim keeps ordinary counting" \
	"$(_stale_recovery_launch_failure_runner_from_pages "$(lf_pages "$(lf_claim stale-runner 2026-01-01T00:00:01Z t1)" \
		"$(lf_tick 2026-01-01T00:00:05Z '> Interactive session claimed by maintainer')")" stale-runner)" ""
lf_check "Legacy claim without a lease keeps ordinary counting" \
	"$(_stale_recovery_launch_failure_runner_from_pages "$(lf_pages "$(jq -nc '{created_at:"2026-01-01T00:00:01Z", author_association:"MEMBER",
		user:{login:"stale-runner"}, body:"DISPATCH_CLAIM nonce=n1 runner=stale-runner ts=2026-01-01T00:00:01Z max_age_s=1800"}')")" stale-runner)" ""
lf_check "Claim posted by another login keeps ordinary counting" \
	"$(_stale_recovery_launch_failure_runner_from_pages "$(lf_claim stale-runner 2026-01-01T00:00:01Z t1 |
		jq -c '[[.user.login = "forger"]]')" stale-runner)" ""
lf_check "Untrusted claim author keeps ordinary counting" \
	"$(_stale_recovery_launch_failure_runner_from_pages "$(lf_claim stale-runner 2026-01-01T00:00:01Z t1 |
		jq -c '[[.author_association = "NONE"]]')" stale-runner)" ""
lf_check "Claim runner outside the stale assignees keeps ordinary counting" \
	"$(_stale_recovery_launch_failure_runner_from_pages "$(lf_pages "$(lf_claim other-runner 2026-01-01T00:00:01Z t1)")" stale-runner)" ""

for initial_state in blocked available; do
	release_result=$(GH_TEST_STATE="$initial_state" bash -c '
	source "$1" help >/dev/null
	gh() {
		case "$2" in
		user) printf "maintainer\n" ;;
		*/permission) printf "%s\n" "${GH_TEST_PERMISSION:-admin}" ;;
		*/comments) printf "%s\n" '\''[[{"created_at":"2026-01-01T00:00:02Z","body":"<!-- stale-recovery-tick:escalated -->"}]]'\'' ;;
		*/issues/99999)
			if [[ "${GH_TEST_STATE:-blocked}" == available ]]; then
				printf "%s\n" "{\"state\":\"open\",\"labels\":[{\"name\":\"status:available\"}${GH_TEST_DISPATCH:-}],\"assignees\":[]}"
			else
				printf "%s\n" '\''{"state":"open","labels":[{"name":"status:blocked"}],"assignees":[]}'\''
			fi ;;
		esac
	}
	gh_issue_comment() { printf "COMMENT\n" >&2; return 0; }
	set_issue_status() { printf "STATUS\n" >&2; GH_TEST_STATE=available; GH_TEST_DISPATCH=",{\"name\":\"auto-dispatch\"}"; return 0; }
	_ddh_release_stale_recovery 99999 owner/repo reviewed
' bash "${TEST_SCRIPTS_DIR}/dispatch-dedup-helper.sh" 2>&1)
	if [[ "$release_result" == *COMMENT* && "$release_result" == *STATUS* ]]; then
		print_result "Reviewed release from ${initial_state} posts audit marker before label change" 0
	else
		print_result "Reviewed release from ${initial_state} posts audit marker before label change" 1 "$release_result"
	fi
done

# GH#42779: a consolidated successor that inherited the t2008 fuse has no
# escalation marker of its own; its _Supersedes line references the parent's.
gh42779_body='_Supersedes #99990 — this issue is the consolidated spec._'
gh42779_labels='status:blocked,needs-ai-recovery,consolidated'
gh42779_escalated='[[{"created_at":"2026-01-01T00:00:01Z","author_association":"COLLABORATOR","body":"<!-- stale-recovery-tick:escalated (threshold=2) -->"}]]'
gh42779_retry='[[{"created_at":"2026-01-01T00:00:02Z","user":{"login":"maintainer"},"author_association":"COLLABORATOR","body":"<!-- stale-recovery-release:verified -->"}]]'
gh42779_circuit='[[{"body":"<!-- worker-recovery-loop:blocked -->"}]]'

gh42779_release() {
	local labels="$1" parent_pages="$2" local_pages="${3:-[[]]}" body="${4:-$gh42779_body}" other="${5:-[[]]}"
	local issue="${TEST_ROOT}/successor.json"
	write_stub_gh 0 || return 1
	jq -nc --arg labels "$labels" --arg body "$body" \
		'{state:"open",assignees:[],body:$body,labels:($labels | split(",") | map({name:.}))}' >"$issue" || return 1
	PATH="${STUB_DIR}:${OLD_PATH}" GH_TEST_RELEASE="$issue" GH_TEST_PARENT="$parent_pages" \
		GH_TEST_LOCAL="$local_pages" GH_TEST_OTHER="$other" \
		"${TEST_SCRIPTS_DIR}/dispatch-dedup-helper.sh" release-stale-recovery 99999 owner/repo reviewed
	return $?
}

gh42779_refuses() {
	local name="$1" result=""
	shift
	if result=$(gh42779_release "$@" 2>&1) || [[ "$result" != *release-stale-recovery:* ]] ||
		grep -Eq '^issue (comment|edit)|^api -X ' "$GH_CALLS_FILE"; then
		print_result "$name" 1 "$result"
	else
		print_result "$name" 0
	fi
	return 0
}

if release_result=$(gh42779_release "$gh42779_labels" "$gh42779_escalated" 2>&1) &&
	[[ "$release_result" == *STALE_RECOVERY_RELEASED* ]] &&
	awk '/inherited from superseded #99990/ {audit=NR} /^api -X / && !first {first=NR}
		END {exit !(audit && first > audit)}' "$GH_CALLS_FILE" &&
	jq -e '[.labels[].name] | sort == ["auto-dispatch","consolidated","status:available"]' "${TEST_ROOT}/successor.json" >/dev/null; then
	print_result "Consolidated successor releases the parent's inherited escalation (GH#42779)" 0
else
	print_result "Consolidated successor releases the parent's inherited escalation (GH#42779)" 1 "$release_result"
fi
if release_result=$(gh42779_release "$gh42779_labels" "$gh42779_escalated" "$gh42779_retry" 2>&1) &&
	[[ "$release_result" == *STALE_RECOVERY_RELEASED* ]] && ! grep -q '^issue comment' "$GH_CALLS_FILE"; then
	print_result "Same maintain collaborator can retry a failed status change without another audit" 0
else
	print_result "Same maintain collaborator can retry a failed status change without another audit" 1 "$release_result"
fi
gh42779_multi=$(printf '_Supersedes #%s - this issue is the consolidated spec._\n' 10 20 30 40 50 99990)
if release_result=$(gh42779_release "$gh42779_labels" "$gh42779_escalated" '[[]]' "$gh42779_multi" 2>&1) &&
	[[ "$release_result" == *STALE_RECOVERY_RELEASED* ]]; then
	print_result "Escalation beyond the fifth parent is found" 0
else
	print_result "Escalation beyond the fifth parent is found" 1 "$release_result"
fi
gh42779_refuses "Independent parent circuit prevents release" "$gh42779_labels" \
	"$(jq -sc 'add' <<<"$gh42779_escalated $gh42779_circuit")"
gh42779_refuses "A second parent circuit prevents release" "$gh42779_labels" "$gh42779_escalated" \
	'[[]]' "${gh42779_body}"$'\n_Supersedes #99991 - this issue is the consolidated spec._' "$gh42779_circuit"
gh42779_refuses "Released parent escalation is not inherited" "$gh42779_labels" \
	"$(jq -sc 'add' <<<"$gh42779_escalated $gh42779_retry")"
gh42779_refuses "Untrusted parent cannot supply evidence" "$gh42779_labels" "${gh42779_escalated/COLLABORATOR/NONE}"
gh42779_refuses "Different maintainer cannot borrow a retry" "$gh42779_labels" "$gh42779_escalated" "${gh42779_retry/maintainer/other}"
gh42779_refuses "Inherited dependency hold is not released" "$gh42779_labels,needs-dependency" "$gh42779_escalated"
gh42779_refuses "Unconsolidated issue cannot borrow an escalation" "${gh42779_labels/consolidated/unconsolidated}" "$gh42779_escalated"

# =============================================================================
# Summary
# =============================================================================
echo
if [[ "$TESTS_FAILED" -eq 0 ]]; then
	printf '%sAll %d tests passed%s\n' "$TEST_GREEN" "$TESTS_RUN" "$TEST_RESET"
	exit 0
else
	printf '%s%d / %d tests failed%s\n' "$TEST_RED" "$TESTS_FAILED" "$TESTS_RUN" "$TEST_RESET"
	exit 1
fi
