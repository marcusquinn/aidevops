#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# Tests for _interactive_pr_is_stale() and _interactive_pr_trigger_handover()
# (t2189).
#
# An origin:interactive PR that has sat idle past AIDEVOPS_IDLE_INTERACTIVE_HANDOVER_SECONDS
# without any active-session signal (no claim stamp, no status:* label on linked
# issue) must be handover-eligible so the worker pipeline (CI fix, conflict fix,
# review fix) can drive it to merge. The helpers isolate the staleness signal
# and the idempotent label+comment action.
#
# These tests exercise both helpers in isolation with a mock `gh` stub. No
# real repository is touched.

# Note: set -e removed intentionally. The test harness deliberately invokes
# helpers that return non-zero (e.g., _interactive_pr_is_stale returning 1 when
# a PR is fresh); under set -e those calls would abort the whole script before
# `$?` could be captured. Each test captures the return code explicitly.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit
# GH#19836: functions are split across two modules now.
#   _interactive_pr_is_stale + _interactive_pr_trigger_handover → pulse-merge-conflict.sh
#   _extract_linked_issue                                        → pulse-merge.sh (still)
MERGE_SCRIPT="${SCRIPT_DIR}/../pulse-merge.sh"
# shellcheck source=../gh-closing-reference-lib.sh
source "${SCRIPT_DIR}/../gh-closing-reference-lib.sh"
# shellcheck source=../shared-gh-commit-cache.sh
source "${SCRIPT_DIR}/../shared-gh-commit-cache.sh"
CONFLICT_SCRIPT="${SCRIPT_DIR}/../pulse-merge-conflict.sh"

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

# Mock state files reset between tests. The mock gh reads these to
# produce canned responses; tests mutate them to drive scenarios.
#   labels.txt            — pr labels (comma-separated, newline-terminated)
#   updated.txt           — PR updatedAt ISO timestamp
#   head-commit.txt       — head commit ISO timestamp used for idle age
#   issue-state.txt       — "open" or "closed"
#   issue-labels-json.txt — JSON array of label names on linked issue
#   title.txt             — PR title (used by _extract_linked_issue fallback)
#   body.txt              — PR body (used by _extract_linked_issue primary)
reset_mock_state() {
	: >"$GH_LOG"
	: >"$LOGFILE"
	printf 'origin:interactive' >"${TEST_ROOT}/labels.txt"
	# Default: 48h ago → idle
	local epoch_48h
	epoch_48h=$(( $(date +%s) - 48 * 3600 ))
	# Portable ISO-8601 UTC emit
	if date -u -r "$epoch_48h" "+%Y-%m-%dT%H:%M:%SZ" >/dev/null 2>&1; then
		date -u -r "$epoch_48h" "+%Y-%m-%dT%H:%M:%SZ" >"${TEST_ROOT}/updated.txt"
		date -u -r "$epoch_48h" "+%Y-%m-%dT%H:%M:%SZ" >"${TEST_ROOT}/head-commit.txt"
	else
		date -u -d "@$epoch_48h" "+%Y-%m-%dT%H:%M:%SZ" >"${TEST_ROOT}/updated.txt"
		date -u -d "@$epoch_48h" "+%Y-%m-%dT%H:%M:%SZ" >"${TEST_ROOT}/head-commit.txt"
	fi
	printf 'open' >"${TEST_ROOT}/issue-state.txt"
	printf '[]' >"${TEST_ROOT}/issue-labels-json.txt"
	printf 't2189: test PR' >"${TEST_ROOT}/title.txt"
	printf 'Resolves #42' >"${TEST_ROOT}/body.txt"
	# Clean up any stamp files left by prior tests
	rm -rf "${TEST_ROOT}/interactive-claims"
	mkdir -p "${TEST_ROOT}/interactive-claims"
	# GH#38291 idle-session fixtures: registry owner row, bus record, notices.
	rm -f "${TEST_ROOT}/registry-owner.txt" "${TEST_ROOT}/bus-show.json" "${TEST_ROOT}/bus-send.log" \
		"${TEST_ROOT}/issue-assignees-json.txt"
	_INTERACTIVE_PR_IDLE_SESSION_EVIDENCE=""
	return 0
}

_iso_hours_ago() {
	local hours="$1"
	local epoch=$(( $(date +%s) - hours * 3600 ))
	if date -u -r "$epoch" "+%Y-%m-%dT%H:%M:%SZ" >/dev/null 2>&1; then
		date -u -r "$epoch" "+%Y-%m-%dT%H:%M:%SZ"
	else
		date -u -d "@$epoch" "+%Y-%m-%dT%H:%M:%SZ"
	fi
	return 0
}

# GH#38291: one claim stamp → registry owner → session-bus record chain.
#   $1 bus status, $2 session idle hours, $3 bus issue JSON, $4 bus pr JSON,
#   $5 registry owner pid (default: the stamp pid 4242)
write_idle_session_fixture() {
	local status="$1" idle_hours="$2" bus_issue="$3" bus_pr="$4" registry_pid="${5:-4242}"
	local last_activity=$(( $(date +%s) - idle_hours * 3600 ))
	printf '{"issue":42,"slug":"owner/repo","worktree_path":"%s","pid":4242}\n' \
		"${TEST_ROOT}/wt-owner" >"${TEST_ROOT}/interactive-claims/owner-repo-42.json"
	printf '%s|ses_idleowner|||2026-11-14T06:00:00Z|start\n' "$registry_pid" >"${TEST_ROOT}/registry-owner.txt"
	printf '{"session_id":"ses_idleowner","pid":4242,"status":"%s","last_activity_epoch":%s,"issue":%s,"pr":%s}\n' \
		"$status" "$last_activity" "$bus_issue" "$bus_pr" >"${TEST_ROOT}/bus-show.json"
	printf '["status:in-review"]' >"${TEST_ROOT}/issue-labels-json.txt"
	return 0
}

setup_test_env() {
	TEST_ROOT=$(mktemp -d)
	mkdir -p "${TEST_ROOT}/bin"
	export PATH="${TEST_ROOT}/bin:${PATH}"
	export LOGFILE="${TEST_ROOT}/pulse.log"
	: >"$LOGFILE"
	GH_LOG="${TEST_ROOT}/gh-calls.log"
	: >"$GH_LOG"
	export TEST_ROOT GH_LOG CLAIM_STAMP_DIR="${TEST_ROOT}/interactive-claims"

	# Install the mock gh stub from fixtures/ (kept out of this file to keep
	# setup_test_env under the 100-line function-complexity threshold).
	local mock_src="${SCRIPT_DIR}/fixtures/mock-gh-interactive-handover.sh"
	if [[ ! -f "$mock_src" ]]; then
		printf 'ERROR: mock gh fixture not found at %s\n' "$mock_src" >&2
		return 1
	fi
	cp "$mock_src" "${TEST_ROOT}/bin/gh"
	chmod +x "${TEST_ROOT}/bin/gh"

	# GH#38291: fake session bus — `show` replays bus-show.json (missing file =
	# unknown session), `send` records the notice.
	cat >"${TEST_ROOT}/bin/fake-session-bus.sh" <<'BUS'
#!/usr/bin/env bash
case "${1:-}" in
show) [[ -f "${TEST_ROOT}/bus-show.json" ]] || exit 1; cat "${TEST_ROOT}/bus-show.json" ;;
send) printf '%s\n' "$*" >>"${TEST_ROOT}/bus-send.log" ;;
*) exit 1 ;;
esac
BUS
	chmod +x "${TEST_ROOT}/bin/fake-session-bus.sh"
	export AIDEVOPS_SESSION_BUS_HELPER="${TEST_ROOT}/bin/fake-session-bus.sh"
	return 0
}

teardown_test_env() {
	if [[ -n "$TEST_ROOT" && -d "$TEST_ROOT" ]]; then
		rm -rf "$TEST_ROOT"
	fi
	return 0
}

# Extract helpers under test and eval them in this shell.
define_helpers_under_test() {
	gh_pr_view() {
		gh pr view "$@"
		return $?
	}

	local is_stale_src
	is_stale_src=$(awk '/^_interactive_pr_is_stale\(\) \{/,/^\}$/ { print }' "$CONFLICT_SCRIPT")
	if [[ -z "$is_stale_src" ]]; then
		printf 'ERROR: could not extract _interactive_pr_is_stale from %s\n' "$CONFLICT_SCRIPT" >&2
		return 1
	fi
	# shellcheck disable=SC1090
	eval "$is_stale_src"

	local handover_src
	handover_src=$(awk '/^_interactive_pr_trigger_handover\(\) \{/,/^\}$/ { print }' "$CONFLICT_SCRIPT")
	if [[ -z "$handover_src" ]]; then
		printf 'ERROR: could not extract _interactive_pr_trigger_handover from %s\n' "$CONFLICT_SCRIPT" >&2
		return 1
	fi
	# shellcheck disable=SC1090
	eval "$handover_src"

	local extract_src
	extract_src=$(awk '/^_extract_linked_issue\(\) \{/,/^\}$/ { print }' "$MERGE_SCRIPT")
	if [[ -z "$extract_src" ]]; then
		printf 'ERROR: could not extract _extract_linked_issue from %s\n' "$MERGE_SCRIPT" >&2
		return 1
	fi
	# shellcheck disable=SC1090
	eval "$extract_src"

	# Stub _gh_idempotent_comment — records a call and returns success.
	_gh_idempotent_comment() {
		printf '_gh_idempotent_comment pr=%s repo=%s marker=%s\n' "$1" "$2" "$3" >>"${TEST_ROOT}/idempotent-comments.log"
		return 0
	}

	# Stale detection and owner notice helpers with registry/timeout dependencies.
	local fn fn_src
	for fn in _interactive_pr_check_activity_age _interactive_pr_session_bus _interactive_pr_idle_session_evidence \
		_interactive_pr_published_dead_claim _interactive_pr_session_gates _interactive_pr_notify_idle_owner; do
		fn_src=$(awk -v name="$fn" '$0 ~ "^" name "\\(\\) \\{" { on = 1 } on { print } on && /^\}$/ { on = 0 }' "$CONFLICT_SCRIPT")
		if [[ -z "$fn_src" ]]; then
			printf 'ERROR: could not extract %s from %s\n' "$fn" "$CONFLICT_SCRIPT" >&2
			return 1
		fi
		# shellcheck disable=SC1090
		eval "$fn_src"
	done
	timeout_sec() {
		shift
		"$@"
		return $?
	}
	check_worktree_owner_snapshot() {
		local wt_path="$1"
		[[ -f "${TEST_ROOT}/registry-owner.txt" && "$wt_path" == "${TEST_ROOT}/wt-owner" ]] || return 0
		cat "${TEST_ROOT}/registry-owner.txt"
		return 0
	}
	return 0
}

# =============================================================================
# Tests — _interactive_pr_is_stale
# =============================================================================

test_A_fresh_pr_returns_not_stale() {
	reset_mock_state
	# Override: PR updated 2h ago — fresh
	local epoch_2h
	epoch_2h=$(( $(date +%s) - 2 * 3600 ))
	if date -u -r "$epoch_2h" "+%Y-%m-%dT%H:%M:%SZ" >/dev/null 2>&1; then
		date -u -r "$epoch_2h" "+%Y-%m-%dT%H:%M:%SZ" >"${TEST_ROOT}/updated.txt"
		date -u -r "$epoch_2h" "+%Y-%m-%dT%H:%M:%SZ" >"${TEST_ROOT}/head-commit.txt"
	else
		date -u -d "@$epoch_2h" "+%Y-%m-%dT%H:%M:%SZ" >"${TEST_ROOT}/updated.txt"
		date -u -d "@$epoch_2h" "+%Y-%m-%dT%H:%M:%SZ" >"${TEST_ROOT}/head-commit.txt"
	fi
	AIDEVOPS_INTERACTIVE_PR_HANDOVER_MODE=enforce _interactive_pr_is_stale "100" "owner/repo"
	local rc=$?
	if [[ "$rc" -eq 1 ]]; then
		print_result "A: fresh PR (2h old) returns not-stale" 0
	else
		print_result "A: fresh PR (2h old) returns not-stale" 1 "Expected 1, got $rc"
	fi
	return 0
}

test_A2_automation_updated_pr_uses_idle_head_commit() {
	reset_mock_state
	# Simulate an automated comment/label touching PR updatedAt while the branch
	# itself has not changed. Handover must key off the head commit age.
	local epoch_2h
	epoch_2h=$(( $(date +%s) - 2 * 3600 ))
	if date -u -r "$epoch_2h" "+%Y-%m-%dT%H:%M:%SZ" >/dev/null 2>&1; then
		date -u -r "$epoch_2h" "+%Y-%m-%dT%H:%M:%SZ" >"${TEST_ROOT}/updated.txt"
	else
		date -u -d "@$epoch_2h" "+%Y-%m-%dT%H:%M:%SZ" >"${TEST_ROOT}/updated.txt"
	fi
	AIDEVOPS_INTERACTIVE_PR_HANDOVER_MODE=enforce _interactive_pr_is_stale "100" "owner/repo"
	local rc=$?
	if [[ "$rc" -eq 0 ]]; then
		print_result "A2: fresh automation updatedAt does not mask idle head commit" 0
	else
		print_result "A2: fresh automation updatedAt does not mask idle head commit" 1 "Expected 0, got $rc"
	fi
	return 0
}

test_B_stamp_present_returns_not_stale() {
	reset_mock_state
	# Create a stamp for the linked issue #42 in slug owner/repo → slug_flat=owner-repo
	echo '{"pid":12345}' >"${TEST_ROOT}/interactive-claims/owner-repo-42.json"
	AIDEVOPS_INTERACTIVE_PR_HANDOVER_MODE=enforce _interactive_pr_is_stale "100" "owner/repo"
	local rc=$?
	if [[ "$rc" -eq 1 ]]; then
		print_result "B: live claim stamp blocks handover" 0
	else
		print_result "B: live claim stamp blocks handover" 1 "Expected 1, got $rc"
	fi
	return 0
}

test_C_active_status_label_returns_not_stale() {
	reset_mock_state
	printf '["status:in-review"]' >"${TEST_ROOT}/issue-labels-json.txt"
	AIDEVOPS_INTERACTIVE_PR_HANDOVER_MODE=enforce _interactive_pr_is_stale "100" "owner/repo"
	local rc=$?
	if [[ "$rc" -eq 1 ]]; then
		print_result "C: linked issue with status:in-review blocks handover" 0
	else
		print_result "C: linked issue with status:in-review blocks handover" 1 "Expected 1, got $rc"
	fi
	return 0
}

test_D_idle_no_stamp_no_status_returns_stale() {
	reset_mock_state
	# Defaults: 48h old, open issue, no status labels, no stamp
	AIDEVOPS_INTERACTIVE_PR_HANDOVER_MODE=enforce _interactive_pr_is_stale "100" "owner/repo"
	local rc=$?
	if [[ "$rc" -eq 0 ]]; then
		print_result "D: idle PR with no stamp and no active status returns stale" 0
	else
		print_result "D: idle PR with no stamp and no active status returns stale" 1 "Expected 0, got $rc"
	fi
	return 0
}

test_D2_updated_at_stale_skips_head_commit_lookup() {
	reset_mock_state
	# Defaults: updatedAt is already 48h old, so the PR is stale without the
	# additional commit API lookup. This keeps handover scans cheap when the
	# cheaper PR metadata signal is sufficient.
	AIDEVOPS_INTERACTIVE_PR_HANDOVER_MODE=enforce _interactive_pr_is_stale "100" "owner/repo"
	local rc=$?
	if [[ "$rc" -ne 0 ]]; then
		print_result "D2: stale updatedAt returns stale without head commit lookup" 1 "Expected 0, got $rc"
		return 0
	fi
	if grep -q "/commits/" "$GH_LOG"; then
		print_result "D2: stale updatedAt skips head commit lookup" 1 "Unexpected commit API call: $(cat "$GH_LOG")"
		return 0
	fi
	print_result "D2: stale updatedAt skips head commit lookup" 0
	return 0
}

test_orphan_age_probe() {
	reset_mock_state
	local rc=0
	(
		_extract_linked_issue() { return 0; }
		AIDEVOPS_INTERACTIVE_PR_HANDOVER_MODE=enforce _interactive_pr_is_stale 100 owner/repo "" "" "" 1 || exit 1
		# Ordinary handover cannot skip issue/claim gates; detection never writes.
		if AIDEVOPS_INTERACTIVE_PR_HANDOVER_MODE=enforce _interactive_pr_is_stale 100 owner/repo; then exit 1; fi
		if AIDEVOPS_INTERACTIVE_PR_HANDOVER_MODE=detect _interactive_pr_is_stale 100 owner/repo "" "" "" 1; then exit 1; fi
		_extract_linked_issue() { return 1; }
		if AIDEVOPS_INTERACTIVE_PR_HANDOVER_MODE=enforce _interactive_pr_is_stale 100 owner/repo "" "" "" 1; then exit 1; fi
		exit 0
	) || rc=$?
	print_result "orphan age probe is explicit, enforce-only and fails closed on metadata errors" "$rc"
	return 0
}

test_E_missing_origin_interactive_returns_not_stale() {
	reset_mock_state
	printf 'origin:worker,enhancement' >"${TEST_ROOT}/labels.txt"
	AIDEVOPS_INTERACTIVE_PR_HANDOVER_MODE=enforce _interactive_pr_is_stale "100" "owner/repo"
	local rc=$?
	if [[ "$rc" -eq 1 ]]; then
		print_result "E: PR without origin:interactive returns not-stale" 0
	else
		print_result "E: PR without origin:interactive returns not-stale" 1 "Expected 1, got $rc"
	fi
	return 0
}

test_F_mode_off_returns_not_stale_unconditionally() {
	reset_mock_state
	# Mode off should short-circuit even when all other gates pass
	AIDEVOPS_INTERACTIVE_PR_HANDOVER_MODE=off _interactive_pr_is_stale "100" "owner/repo"
	local rc=$?
	if [[ "$rc" -eq 1 ]]; then
		print_result "F: mode=off returns not-stale unconditionally" 0
	else
		print_result "F: mode=off returns not-stale unconditionally" 1 "Expected 1, got $rc"
	fi
	return 0
}

test_G_mode_detect_logs_and_returns_stale() {
	reset_mock_state
	AIDEVOPS_INTERACTIVE_PR_HANDOVER_MODE=detect _interactive_pr_is_stale "100" "owner/repo"
	local rc=$?
	if [[ "$rc" -ne 0 ]]; then
		print_result "G: mode=detect returns stale signal on idle PR" 1 "Expected 0, got $rc"
		return 0
	fi
	if ! grep -q "would-handover: PR #100 in owner/repo" "$LOGFILE"; then
		print_result "G: mode=detect logs would-handover line" 1 "Expected log line not found"
		return 0
	fi
	print_result "G: mode=detect logs would-handover + returns stale" 0
	return 0
}

test_G2_no_takeover_label_returns_not_stale() {
	reset_mock_state
	# Add no-takeover to the PR labels — staleness check should short-circuit
	printf 'origin:interactive,no-takeover' >"${TEST_ROOT}/labels.txt"
	AIDEVOPS_INTERACTIVE_PR_HANDOVER_MODE=enforce _interactive_pr_is_stale "100" "owner/repo"
	local rc=$?
	if [[ "$rc" -eq 1 ]]; then
		print_result "G2: no-takeover label returns not-stale from _interactive_pr_is_stale (GH#19864)" 0
	else
		print_result "G2: no-takeover label returns not-stale from _interactive_pr_is_stale (GH#19864)" 1 "Expected 1, got $rc"
	fi
	# Verify log message
	if ! grep -q "no-takeover label.*skipping handover" "$LOGFILE"; then
		print_result "G2: no-takeover label logs skip reason" 1 \
			"Expected 'no-takeover label' skip message in LOGFILE. Got: $(cat "$LOGFILE")"
		return 0
	fi
	return 0
}

# =============================================================================
# Tests — _interactive_pr_trigger_handover
# =============================================================================

test_H_mode_detect_is_noop() {
	reset_mock_state
	: >"${TEST_ROOT}/idempotent-comments.log"
	AIDEVOPS_INTERACTIVE_PR_HANDOVER_MODE=detect _interactive_pr_trigger_handover "100" "owner/repo"
	# Should not issue any label-add or comment call
	if grep -q "issue edit" "$GH_LOG"; then
		print_result "H: mode=detect does not apply label" 1 "issue edit seen in mock log"
		return 0
	fi
	if [[ -s "${TEST_ROOT}/idempotent-comments.log" ]]; then
		print_result "H: mode=detect does not post comment" 1 "comment call recorded"
		return 0
	fi
	print_result "H: mode=detect is a no-op" 0
	return 0
}

test_I_mode_enforce_applies_label_and_posts_comment() {
	reset_mock_state
	: >"${TEST_ROOT}/idempotent-comments.log"
	AIDEVOPS_INTERACTIVE_PR_HANDOVER_MODE=enforce _interactive_pr_trigger_handover "100" "owner/repo"
	# Mock records label add when it sees origin:worker-takeover
	if ! grep -q "issue edit 100 --repo owner/repo --add-label origin:worker-takeover" "$GH_LOG"; then
		print_result "I: mode=enforce applies origin:worker-takeover label" 1 \
			"Expected label add in gh log. Got: $(cat "$GH_LOG")"
		return 0
	fi
	# _gh_idempotent_comment stub records one call
	if ! grep -q "marker=<!-- pulse-interactive-handover -->" "${TEST_ROOT}/idempotent-comments.log"; then
		print_result "I: mode=enforce posts handover comment" 1 \
			"Expected marker in comment log"
		return 0
	fi
	print_result "I: mode=enforce applies label and posts one comment" 0
	return 0
}

test_J_enforce_is_idempotent_when_label_already_present() {
	reset_mock_state
	# Pre-apply label — trigger_handover should short-circuit
	printf 'origin:interactive,origin:worker-takeover' >"${TEST_ROOT}/labels.txt"
	: >"${TEST_ROOT}/idempotent-comments.log"
	AIDEVOPS_INTERACTIVE_PR_HANDOVER_MODE=enforce _interactive_pr_trigger_handover "100" "owner/repo"
	# Should NOT call issue edit again
	if grep -q "issue edit" "$GH_LOG"; then
		print_result "J: idempotent — no re-add when label already present" 1 \
			"Unexpected issue edit call: $(cat "$GH_LOG")"
		return 0
	fi
	# Should NOT post a second comment
	if [[ -s "${TEST_ROOT}/idempotent-comments.log" ]]; then
		print_result "J: idempotent — no second comment" 1 "Unexpected comment call"
		return 0
	fi
	print_result "J: idempotent when label already present" 0
	return 0
}

# =============================================================================
# t2383 Fix 1: no-takeover label opt-out halts handover trigger
# =============================================================================

test_K_no_takeover_label_blocks_handover() {
	reset_mock_state
	# Add no-takeover to the PR labels
	printf 'origin:interactive,no-takeover' >"${TEST_ROOT}/labels.txt"
	: >"${TEST_ROOT}/idempotent-comments.log"
	AIDEVOPS_INTERACTIVE_PR_HANDOVER_MODE=enforce _interactive_pr_trigger_handover "100" "owner/repo"
	# Should NOT call issue edit to add the label
	if grep -q "issue edit.*--add-label.*origin:worker-takeover" "$GH_LOG"; then
		print_result "K: no-takeover label blocks handover label application" 1 \
			"Unexpected label add call: $(cat "$GH_LOG")"
		return 0
	fi
	# Should NOT post a comment
	if [[ -s "${TEST_ROOT}/idempotent-comments.log" ]]; then
		print_result "K: no-takeover label blocks handover comment" 1 "Unexpected comment call"
		return 0
	fi
	# Should have a log entry about the skip
	if ! grep -q "no-takeover label.*skipping handover" "$LOGFILE"; then
		print_result "K: no-takeover label logs skip reason" 1 \
			"Expected 'no-takeover label' skip message in LOGFILE. Got: $(cat "$LOGFILE")"
		return 0
	fi
	print_result "K: no-takeover label halts handover trigger" 0
	return 0
}

# =============================================================================
# t2383 Fix 2: invalid seconds value returns not-stale safely
# =============================================================================

test_L_invalid_seconds_returns_not_stale() {
	reset_mock_state
	# "24h" is non-numeric — should not crash bash arithmetic
	AIDEVOPS_IDLE_INTERACTIVE_HANDOVER_SECONDS="24h" \
	AIDEVOPS_INTERACTIVE_PR_HANDOVER_MODE=enforce \
		_interactive_pr_is_stale "100" "owner/repo"
	local rc=$?
	if [[ "$rc" -ne 1 ]]; then
		print_result "L: invalid seconds ('24h') returns not-stale" 1 "Expected 1, got $rc"
		return 0
	fi
	if ! grep -q "invalid AIDEVOPS_IDLE_INTERACTIVE_HANDOVER_SECONDS" "$LOGFILE"; then
		print_result "L: invalid seconds logs validation error" 1 \
			"Expected validation error in LOGFILE. Got: $(cat "$LOGFILE")"
		return 0
	fi
	print_result "L: invalid seconds returns not-stale with log message" 0
	return 0
}

test_L2_zero_seconds_returns_not_stale() {
	reset_mock_state
	AIDEVOPS_IDLE_INTERACTIVE_HANDOVER_SECONDS="0" \
	AIDEVOPS_INTERACTIVE_PR_HANDOVER_MODE=enforce \
		_interactive_pr_is_stale "100" "owner/repo"
	local rc=$?
	if [[ "$rc" -ne 1 ]]; then
		print_result "L2: zero seconds returns not-stale" 1 "Expected 1, got $rc"
		return 0
	fi
	print_result "L2: zero seconds returns not-stale" 0
	return 0
}

test_L3_empty_seconds_uses_default_12h() {
	reset_mock_state
	# Empty seconds and an unset mode use the defaults: 43200 (12h) and enforce.
	# The PR is 48h old (reset_mock_state default), so it should return stale (0).
	local rc=0
	AIDEVOPS_IDLE_INTERACTIVE_HANDOVER_SECONDS="" \
	AIDEVOPS_INTERACTIVE_PR_HANDOVER_MODE="" \
		_interactive_pr_is_stale "100" "owner/repo" || rc=$?
	if [[ "$rc" -ne 0 ]]; then
		print_result "L3: empty seconds and mode fall back to 12h enforce (stale)" 1 "Expected 0 (stale), got $rc"
		return 0
	fi
	if grep -q "would-handover: PR #100" "$LOGFILE" 2>/dev/null; then
		print_result "L3: empty seconds and mode fall back to 12h enforce (stale)" 1 "Default mode logged detect-only would-handover"
		return 0
	fi
	print_result "L3: empty seconds and mode fall back to 12h enforce (stale)" 0
	return 0
}

test_L4_negative_seconds_returns_not_stale() {
	reset_mock_state
	AIDEVOPS_IDLE_INTERACTIVE_HANDOVER_SECONDS="-5" \
	AIDEVOPS_INTERACTIVE_PR_HANDOVER_MODE=enforce \
		_interactive_pr_is_stale "100" "owner/repo"
	local rc=$?
	if [[ "$rc" -ne 1 ]]; then
		print_result "L4: negative seconds returns not-stale" 1 "Expected 1, got $rc"
		return 0
	fi
	print_result "L4: negative seconds returns not-stale" 0
	return 0
}

# =============================================================================
# GH#38291: idle-session evidence satisfies Gates 2/3 for a live-PID claim
# =============================================================================

_stale_rc() {
	local rc=0
	AIDEVOPS_INTERACTIVE_PR_HANDOVER_MODE=enforce _interactive_pr_is_stale "100" "owner/repo" || rc=$?
	printf '%s' "$rc"
	return 0
}

test_M1_idle_session_claim_returns_stale() {
	reset_mock_state
	write_idle_session_fixture idle 7 null null
	local rc=0
	AIDEVOPS_INTERACTIVE_PR_HANDOVER_MODE=enforce _interactive_pr_is_stale "100" "owner/repo" || rc=$?
	if [[ "$rc" -eq 0 && "$_INTERACTIVE_PR_IDLE_SESSION_EVIDENCE" == "100|owner/repo|ses_idleowner|"* ]] \
		&& grep -q 'held by idle session ses_idleowner' "$LOGFILE"; then
		print_result "M1: stamp + status label held by an idle session (7h) returns stale with evidence" 0
	else
		print_result "M1: stamp + status label held by an idle session (7h) returns stale with evidence" 1 \
			"rc=${rc}, evidence=${_INTERACTIVE_PR_IDLE_SESSION_EVIDENCE}, log=$(tr '\n' ';' <"$LOGFILE")"
	fi
	return 0
}

test_M2_fail_closed_session_evidence_cases() {
	local busy recent on_issue on_pr unknown pid_mismatch no_owner bus_pid_mismatch disabled
	reset_mock_state; write_idle_session_fixture busy 7 null null; busy=$(_stale_rc)
	reset_mock_state; write_idle_session_fixture idle 1 null null; recent=$(_stale_rc)
	reset_mock_state; write_idle_session_fixture idle 7 42 null; on_issue=$(_stale_rc)
	reset_mock_state; write_idle_session_fixture idle 7 null 100; on_pr=$(_stale_rc)
	reset_mock_state; write_idle_session_fixture idle 7 null null; rm -f "${TEST_ROOT}/bus-show.json"; unknown=$(_stale_rc)
	reset_mock_state; write_idle_session_fixture idle 7 null null 9999; pid_mismatch=$(_stale_rc)
	reset_mock_state; write_idle_session_fixture idle 7 null null; rm -f "${TEST_ROOT}/registry-owner.txt"; no_owner=$(_stale_rc)
	reset_mock_state; write_idle_session_fixture idle 7 null null
	sed 's/"pid":4242/"pid":5151/' "${TEST_ROOT}/bus-show.json" >"${TEST_ROOT}/bus-show.json.tmp"
	mv "${TEST_ROOT}/bus-show.json.tmp" "${TEST_ROOT}/bus-show.json"
	bus_pid_mismatch=$(_stale_rc)
	reset_mock_state; write_idle_session_fixture idle 7 null null
	disabled=$(AIDEVOPS_IDLE_SESSION_HANDOVER_SECONDS=0 _stale_rc)
	if [[ "$busy$recent$on_issue$on_pr$unknown$pid_mismatch$no_owner$bus_pid_mismatch$disabled" == "111111111" ]]; then
		print_result "M2: busy, recent, on-this-issue/PR, unknown bus, missing/mismatched owner, disabled → not-stale" 0
	else
		print_result "M2: busy, recent, on-this-issue/PR, unknown bus, missing/mismatched owner, disabled → not-stale" 1 \
			"busy=${busy} recent=${recent} on_issue=${on_issue} on_pr=${on_pr} unknown=${unknown} pid_mismatch=${pid_mismatch} no_owner=${no_owner} bus_pid=${bus_pid_mismatch} disabled=${disabled}"
	fi
	return 0
}

test_M3_session_window_requires_pr_idle_too() {
	local six_h two_h ungated_six_h
	reset_mock_state; write_idle_session_fixture idle 7 null null
	_iso_hours_ago 6 >"${TEST_ROOT}/updated.txt"; _iso_hours_ago 6 >"${TEST_ROOT}/head-commit.txt"
	six_h=$(_stale_rc)
	reset_mock_state; write_idle_session_fixture idle 7 null null
	_iso_hours_ago 2 >"${TEST_ROOT}/updated.txt"; _iso_hours_ago 2 >"${TEST_ROOT}/head-commit.txt"
	two_h=$(_stale_rc)
	# Without a session gate the 12h PR-age threshold is unchanged.
	reset_mock_state
	_iso_hours_ago 6 >"${TEST_ROOT}/updated.txt"; _iso_hours_ago 6 >"${TEST_ROOT}/head-commit.txt"
	ungated_six_h=$(_stale_rc)
	if [[ "$six_h" == 0 && "$two_h" == 1 && "$ungated_six_h" == 1 ]]; then
		print_result "M3: idle-session window applies to PR age too; ungated PRs keep the 12h threshold" 0
	else
		print_result "M3: idle-session window applies to PR age too; ungated PRs keep the 12h threshold" 1 \
			"six_h=${six_h} two_h=${two_h} ungated_six_h=${ungated_six_h}"
	fi
	return 0
}

test_M4_handover_notifies_idle_owner_once() {
	reset_mock_state
	write_idle_session_fixture idle 7 null null
	: >"${TEST_ROOT}/idempotent-comments.log"
	AIDEVOPS_INTERACTIVE_PR_HANDOVER_MODE=enforce _interactive_pr_is_stale "100" "owner/repo" || true
	AIDEVOPS_INTERACTIVE_PR_HANDOVER_MODE=enforce _interactive_pr_trigger_handover "100" "owner/repo" "unresolved review threads"
	AIDEVOPS_INTERACTIVE_PR_HANDOVER_MODE=enforce _interactive_pr_trigger_handover "100" "owner/repo" "unresolved review threads"
	local sends=0
	[[ -f "${TEST_ROOT}/bus-send.log" ]] && sends=$(grep -c '' "${TEST_ROOT}/bus-send.log")
	if [[ "$sends" -eq 1 ]] \
		&& grep -q '^send ses_idleowner --sender pulse .*PR #100 (owner/repo).*unresolved review threads.*no-takeover' "${TEST_ROOT}/bus-send.log" \
		&& grep -q 'notified idle owner session ses_idleowner' "$LOGFILE"; then
		print_result "M4: confirmed handover sends exactly one non-waking owner notice" 0
	else
		print_result "M4: confirmed handover sends exactly one non-waking owner notice" 1 \
			"sends=${sends}, bus=$(tr '\n' ';' <"${TEST_ROOT}/bus-send.log" 2>/dev/null), log=$(tr '\n' ';' <"$LOGFILE")"
	fi
	return 0
}

test_M5_handover_without_session_evidence_sends_no_notice() {
	reset_mock_state
	: >"${TEST_ROOT}/idempotent-comments.log"
	# Ordinary 48h no-stamp handover: no idle-session evidence, so no notice.
	AIDEVOPS_INTERACTIVE_PR_HANDOVER_MODE=enforce _interactive_pr_is_stale "100" "owner/repo" || true
	AIDEVOPS_INTERACTIVE_PR_HANDOVER_MODE=enforce _interactive_pr_trigger_handover "100" "owner/repo"
	if [[ ! -s "${TEST_ROOT}/bus-send.log" ]] && grep -q 'handed over to worker pipeline' "$LOGFILE"; then
		print_result "M5: handover without idle-session evidence sends no bus notice" 0
	else
		print_result "M5: handover without idle-session evidence sends no bus notice" 1 \
			"bus=$(tr '\n' ';' <"${TEST_ROOT}/bus-send.log" 2>/dev/null), log=$(tr '\n' ';' <"$LOGFILE")"
	fi
	return 0
}

# GH#38724: an active status label with no assignee is an orphan (GH#33420)
# and must not hold an idle PR forever; it gets the full 12h threshold only.
test_N1_unassigned_status_label_is_orphan() {
	local orphan_48h orphan_6h assigned_48h orphan_with_stamp logged=1
	reset_mock_state
	printf '["status:claimed"]' >"${TEST_ROOT}/issue-labels-json.txt"
	printf '[]' >"${TEST_ROOT}/issue-assignees-json.txt"
	orphan_48h=$(_stale_rc)
	grep -q 'has no assignee and no local claim stamp; orphaned claim' "$LOGFILE" && logged=0
	reset_mock_state
	printf '["status:claimed"]' >"${TEST_ROOT}/issue-labels-json.txt"
	printf '[]' >"${TEST_ROOT}/issue-assignees-json.txt"
	_iso_hours_ago 6 >"${TEST_ROOT}/updated.txt"; _iso_hours_ago 6 >"${TEST_ROOT}/head-commit.txt"
	orphan_6h=$(_stale_rc)
	reset_mock_state
	printf '["status:claimed"]' >"${TEST_ROOT}/issue-labels-json.txt"
	printf '["claimant"]' >"${TEST_ROOT}/issue-assignees-json.txt"
	assigned_48h=$(_stale_rc)
	# A local stamp still requires idle-session evidence (none here).
	reset_mock_state
	printf '["status:claimed"]' >"${TEST_ROOT}/issue-labels-json.txt"
	printf '[]' >"${TEST_ROOT}/issue-assignees-json.txt"
	echo '{"pid":12345}' >"${TEST_ROOT}/interactive-claims/owner-repo-42.json"
	orphan_with_stamp=$(_stale_rc)
	if [[ "$orphan_48h$logged$orphan_6h$assigned_48h$orphan_with_stamp" == "00111" ]]; then
		print_result "N1: unassigned status label is an orphan at 12h; assigned label, local stamp and 6h PR still hold" 0
	else
		print_result "N1: unassigned status label is an orphan at 12h; assigned label, local stamp and 6h PR still hold" 1 \
			"orphan_48h=${orphan_48h} logged=${logged} orphan_6h=${orphan_6h} assigned_48h=${assigned_48h} orphan_with_stamp=${orphan_with_stamp}"
	fi
	return 0
}

test_N2_published_dead_claim() {
	local stamp="${TEST_ROOT}/claim.json" tree="${TEST_ROOT}/published" head="" observed="" meta=""
	local -a proof
	reset_mock_state
	if (
		unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE
		git init -q "${TEST_ROOT}/source" &&
			git -C "${TEST_ROOT}/source" -c user.name=Test -c user.email=test@example.invalid commit -qm initial --allow-empty &&
			git -C "${TEST_ROOT}/source" worktree add -q --detach "$tree" HEAD || exit 1
		head=$(git -C "$tree" rev-parse HEAD) || exit 1
		observed=$(_iso_hours_ago 24)
		meta=$(jq -cn --arg at "$observed" '{updated_at:$at,labels:["status:in-review"],assignees:["owner"]}')
		jq -n --arg tree "$tree" --arg host "$(hostname)" --arg at "$observed" --arg until_at "$(_iso_hours_ago 20)" \
			'{worktree_path:$tree,hostname:$host,slug:"owner/repo",issue:42,user:"owner",pid:99999999,
			  session_id:"session",claimed_at:$at,lease_until:$until_at}' >"$stamp"
		proof=("$stamp" owner/repo 42 "$meta")
		_interactive_pr_published_dead_claim "${proof[@]}" "$head" "$observed" || exit 1
		_interactive_pr_published_dead_claim "${proof[@]}" "$head" "$(_iso_hours_ago 1)" && exit 1
		_interactive_pr_published_dead_claim "${proof[@]}" 0000000000000000000000000000000000000000 "$observed" && exit 1
		touch "$tree/unpublished"
		_interactive_pr_published_dead_claim "${proof[@]}" "$head" "$observed" && exit 1
		rm "$tree/unpublished"
		jq --argjson pid "$$" '.pid=$pid' "$stamp" >"$stamp.live"
		_interactive_pr_published_dead_claim "$stamp.live" owner/repo 42 "$meta" "$head" "$observed" && exit 1
		exit 0
	); then
		print_result "N2: only clean published work with an expired dead owner qualifies" 0
	else
		print_result "N2: published dead claim evidence" 1
	fi
	return 0
}

# =============================================================================
# Main
# =============================================================================

main() {
	if [[ ! -f "$MERGE_SCRIPT" ]]; then
		printf 'ERROR: pulse-merge.sh not found at %s\n' "$MERGE_SCRIPT" >&2
		exit 1
	fi
	if [[ ! -f "$CONFLICT_SCRIPT" ]]; then
		printf 'ERROR: pulse-merge-conflict.sh not found at %s\n' "$CONFLICT_SCRIPT" >&2
		exit 1
	fi

	setup_test_env
	trap teardown_test_env EXIT

	define_helpers_under_test || {
		printf 'ERROR: could not define helpers under test\n' >&2
		exit 1
	}

	test_A_fresh_pr_returns_not_stale
	test_A2_automation_updated_pr_uses_idle_head_commit
	test_B_stamp_present_returns_not_stale
	test_C_active_status_label_returns_not_stale
	test_D_idle_no_stamp_no_status_returns_stale
	test_D2_updated_at_stale_skips_head_commit_lookup
	test_orphan_age_probe
	test_E_missing_origin_interactive_returns_not_stale
	test_F_mode_off_returns_not_stale_unconditionally
	test_G_mode_detect_logs_and_returns_stale
	test_G2_no_takeover_label_returns_not_stale
	test_H_mode_detect_is_noop
	test_I_mode_enforce_applies_label_and_posts_comment
	test_J_enforce_is_idempotent_when_label_already_present
	test_K_no_takeover_label_blocks_handover
	test_L_invalid_seconds_returns_not_stale
	test_L2_zero_seconds_returns_not_stale
	test_L3_empty_seconds_uses_default_12h
	test_L4_negative_seconds_returns_not_stale
	test_M1_idle_session_claim_returns_stale
	test_M2_fail_closed_session_evidence_cases
	test_M3_session_window_requires_pr_idle_too
	test_M4_handover_notifies_idle_owner_once
	test_M5_handover_without_session_evidence_sends_no_notice
	test_N1_unassigned_status_label_is_orphan
	test_N2_published_dead_claim

	printf '\n=== %d test(s), %d failure(s) ===\n' "$TESTS_RUN" "$TESTS_FAILED"
	if [[ "$TESTS_FAILED" -gt 0 ]]; then
		exit 1
	fi
	exit 0
}

main "$@"
