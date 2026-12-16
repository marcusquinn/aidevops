#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# Unit tests for pulse-runner-health-helper.sh (t2897).
#
# Coverage:
#   1. Fresh state: status reports uninitialised.
#   2. Counter increments on each zero-attempt signal.
#   3. Counter resets on a real-attempt outcome (any non-zero-attempt signal).
#   4. is-paused returns 1 (closed) below threshold.
#   5. is-paused returns 0 (tripped) when threshold reached.
#   6. Window expiry: counter resets after RUNNER_HEALTH_WINDOW_HOURS pass.
#   7. Pause/resume idempotency: calling twice doesn't break state.
#   8. Advisory dedup: trip→trip without state change emits ONE advisory.
#   9. Advisory regenerates on resume→trip cycle (state change).
#  10. Status --json emits valid JSON.
#  11. RUNNER_HEALTH_DISABLED=1 short-circuits all subcommands.
#  12. Recognised zero-attempt signals (6 listed in the helper).
#  13. Unrecognised signal acts as real-attempt (resets counter).
#  14. Deterministic signing failure trips immediately without changing the
#      ordinary zero-attempt threshold.
#  15. Missing runtime binary trips at its dedicated threshold of 3 (GH#38481).
#  16. Parallel record-outcome loses no updates; the fixed runtime-missing
#      threshold trips under concurrency and stays closed below it.
#  17. Stale per-runner locks (dead PID or ownerless) are reclaimed.
#
# All tests run inside an isolated sandbox HOME; no system state is touched.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit
AGENT_SCRIPT_DIR="${SCRIPT_DIR}/.."
HELPER="${AGENT_SCRIPT_DIR}/pulse-runner-health-helper.sh"

# Test runtime constants.
TEST_RED='\033[0;31m'
TEST_GREEN='\033[0;32m'
TEST_RESET='\033[0m'

TESTS_RUN=0
TESTS_FAILED=0
SANDBOX=""

cleanup() {
	[[ -n "$SANDBOX" && -d "$SANDBOX" ]] && rm -rf "$SANDBOX" 2>/dev/null || true
	return 0
}
trap cleanup EXIT

print_result() {
	local test_name="$1"
	local outcome="$2"
	local detail="${3:-}"
	TESTS_RUN=$((TESTS_RUN + 1))
	if [[ "$outcome" == "PASS" ]]; then
		printf '  %b%s%b: %s\n' "$TEST_GREEN" "$outcome" "$TEST_RESET" "$test_name"
	else
		TESTS_FAILED=$((TESTS_FAILED + 1))
		printf '  %b%s%b: %s%s\n' "$TEST_RED" "$outcome" "$TEST_RESET" "$test_name" \
			"${detail:+ — $detail}"
	fi
	return 0
}

# Build a fresh sandbox + env, clearing any prior state.
_setup_sandbox() {
	SANDBOX=$(mktemp -d -t rh-test-XXXXXX)
	export RUNNER_HEALTH_CACHE_DIR="$SANDBOX/cache"
	export RUNNER_HEALTH_ADVISORY_DIR="$SANDBOX/advisories"
	export RUNNER_HEALTH_STATE_FILE="$RUNNER_HEALTH_CACHE_DIR/runner-health.json"
	export RUNNER_HEALTH_ADVISORY_FILE="$RUNNER_HEALTH_ADVISORY_DIR/runner-health-degraded.advisory"
	export RUNNER_HEALTH_ADVISORY_STAMP="$RUNNER_HEALTH_CACHE_DIR/runner-health-advisory.stamp"
	export RUNNER_HEALTH_FAILURE_THRESHOLD=3
	export RUNNER_HEALTH_WINDOW_HOURS=1
	# Disable the side-effecting `aidevops update` call by ensuring no helper
	# is reachable; cmd_record_outcome treats this as `helper_missing`.
	export PATH_BACKUP="$PATH"
	# Also redirect HOME so the helper's logs/log dir are sandboxed.
	export HOME_BACKUP="${HOME:-/tmp}"
	export HOME="$SANDBOX/home"
	mkdir -p "$HOME"
	return 0
}

_teardown_sandbox() {
	rm -rf "$SANDBOX" 2>/dev/null || true
	SANDBOX=""
	[[ -n "${HOME_BACKUP:-}" ]] && export HOME="$HOME_BACKUP"
	return 0
}

# Helper: invoke the script with current sandbox env.
_h() {
	bash "$HELPER" "$@"
}

echo "Tests for pulse-runner-health-helper.sh:"

# Sanity check.
if [[ ! -x "$HELPER" ]]; then
	print_result "helper exists and executable" "FAIL" "missing at $HELPER"
	exit 1
fi
print_result "helper exists and executable" "PASS"

# --- Test 1: fresh status reports uninitialised ---
_setup_sandbox
out=$(_h status 2>&1 || true)
if grep -q "uninitialized" <<<"$out"; then
	print_result "fresh status reports uninitialized" "PASS"
else
	print_result "fresh status reports uninitialized" "FAIL" "got: $out"
fi
_teardown_sandbox

# --- Test 2: counter increments on zero-attempt signals ---
_setup_sandbox
_h record-outcome no_worker_process owner/repo#1 >/dev/null 2>&1
_h record-outcome no_worker_process owner/repo#2 >/dev/null 2>&1
counter=$(jq -r '.consecutive_zero_attempts' "$RUNNER_HEALTH_STATE_FILE" 2>/dev/null || echo "0")
if [[ "$counter" == "2" ]]; then
	print_result "counter increments to 2 after 2 zero-attempts" "PASS"
else
	print_result "counter increments to 2 after 2 zero-attempts" "FAIL" "got: $counter"
fi
_teardown_sandbox

# --- Test 3: counter resets on real-attempt outcome ---
_setup_sandbox
_h record-outcome no_worker_process owner/repo#1 >/dev/null 2>&1
_h record-outcome no_worker_process owner/repo#2 >/dev/null 2>&1
_h record-outcome real_attempt_with_commit owner/repo#3 >/dev/null 2>&1
counter=$(jq -r '.consecutive_zero_attempts' "$RUNNER_HEALTH_STATE_FILE" 2>/dev/null || echo "x")
if [[ "$counter" == "0" ]]; then
	print_result "counter resets on real-attempt outcome" "PASS"
else
	print_result "counter resets on real-attempt outcome" "FAIL" "got: $counter"
fi
_teardown_sandbox

# --- Test 4: is-paused returns 1 (closed) below threshold ---
_setup_sandbox
_h record-outcome no_worker_process owner/repo#1 >/dev/null 2>&1
_h record-outcome no_worker_process owner/repo#2 >/dev/null 2>&1
rc=0
_h is-paused || rc=$?
if [[ "$rc" -eq 1 ]]; then
	print_result "is-paused exits 1 (closed) below threshold" "PASS"
else
	print_result "is-paused exits 1 (closed) below threshold" "FAIL" "got rc=$rc"
fi
_teardown_sandbox

# --- Test 5: is-paused returns 0 (tripped) when threshold reached ---
_setup_sandbox
for i in 1 2 3; do
	_h record-outcome no_worker_process "owner/repo#$i" >/dev/null 2>&1
done
rc=0
_h is-paused || rc=$?
if [[ "$rc" -eq 0 ]]; then
	print_result "is-paused exits 0 (tripped) at threshold" "PASS"
else
	print_result "is-paused exits 0 (tripped) at threshold" "FAIL" "got rc=$rc"
fi
_teardown_sandbox

# --- Test 6: window expiry resets counter ---
# Record 2 outcomes with window_started_at way in the past, then record one
# more — expectation: counter resets to 1 (window expired clears, then new
# outcome increments by 1).
_setup_sandbox
_h record-outcome no_worker_process owner/repo#1 >/dev/null 2>&1
_h record-outcome no_worker_process owner/repo#2 >/dev/null 2>&1
# Manually backdate the window_started_at by 2 hours (>1h threshold).
# Use jq to rewrite atomically.
old_ts=$(date -u -v-2H '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null \
	|| date -u -d '-2 hours' '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null \
	|| echo '2020-01-01T00:00:00Z')
jq --arg ts "$old_ts" '.window_started_at = $ts' "$RUNNER_HEALTH_STATE_FILE" \
	>"$RUNNER_HEALTH_STATE_FILE.tmp" && mv "$RUNNER_HEALTH_STATE_FILE.tmp" "$RUNNER_HEALTH_STATE_FILE"
_h record-outcome no_worker_process owner/repo#3 >/dev/null 2>&1
counter=$(jq -r '.consecutive_zero_attempts' "$RUNNER_HEALTH_STATE_FILE" 2>/dev/null || echo "x")
if [[ "$counter" == "1" ]]; then
	print_result "window expiry resets counter to 1 (then increments by new outcome)" "PASS"
else
	print_result "window expiry resets counter to 1 (then increments by new outcome)" "FAIL" "got: $counter"
fi
_teardown_sandbox

# --- Test 7: pause/resume idempotency ---
_setup_sandbox
_h pause --reason "test1" >/dev/null 2>&1
_h pause --reason "test2" >/dev/null 2>&1
state=$(jq -r '.circuit_breaker.state' "$RUNNER_HEALTH_STATE_FILE" 2>/dev/null || echo "x")
reason=$(jq -r '.circuit_breaker.reason' "$RUNNER_HEALTH_STATE_FILE" 2>/dev/null || echo "x")
if [[ "$state" == "tripped" && "$reason" == "test2" ]]; then
	print_result "pause is idempotent (latest reason wins)" "PASS"
else
	print_result "pause is idempotent (latest reason wins)" "FAIL" \
		"state=$state reason=$reason"
fi
_h resume --reason "fixed" >/dev/null 2>&1
_h resume --reason "fixed-again" >/dev/null 2>&1
state=$(jq -r '.circuit_breaker.state' "$RUNNER_HEALTH_STATE_FILE" 2>/dev/null || echo "x")
counter=$(jq -r '.consecutive_zero_attempts' "$RUNNER_HEALTH_STATE_FILE" 2>/dev/null || echo "x")
if [[ "$state" == "closed" && "$counter" == "0" ]]; then
	print_result "resume is idempotent (clears state + counter)" "PASS"
else
	print_result "resume is idempotent (clears state + counter)" "FAIL" \
		"state=$state counter=$counter"
fi
_teardown_sandbox

# --- Test 8: advisory dedup — trip → trip emits ONE advisory ---
_setup_sandbox
# Trip via threshold breach.
for i in 1 2 3; do
	_h record-outcome no_worker_process "owner/repo#$i" >/dev/null 2>&1
done
[[ -f "$RUNNER_HEALTH_ADVISORY_FILE" ]] && advisory_count=1 || advisory_count=0
# GNU first: on Linux `stat -f` succeeds with filesystem stats (free blocks
# drift between calls), so the BSD form must only be the fallback.
mtime1=$(stat -c '%Y' "$RUNNER_HEALTH_ADVISORY_FILE" 2>/dev/null \
	|| stat -f '%m' "$RUNNER_HEALTH_ADVISORY_FILE" 2>/dev/null \
	|| echo "0")
sleep 1
# Trigger another outcome — but breaker already tripped so trip path
# shouldn't fire again. Record outcome won't re-trip a tripped breaker.
_h record-outcome no_worker_process owner/repo#4 >/dev/null 2>&1
mtime2=$(stat -c '%Y' "$RUNNER_HEALTH_ADVISORY_FILE" 2>/dev/null \
	|| stat -f '%m' "$RUNNER_HEALTH_ADVISORY_FILE" 2>/dev/null \
	|| echo "0")
if [[ "$advisory_count" -eq 1 && "$mtime1" == "$mtime2" ]]; then
	print_result "advisory file written once on trip, not regenerated on subsequent records" "PASS"
else
	print_result "advisory file written once on trip, not regenerated on subsequent records" "FAIL" \
		"count=$advisory_count m1=$mtime1 m2=$mtime2"
fi
_teardown_sandbox

# --- Test 9: status --json emits valid JSON ---
_setup_sandbox
_h record-outcome no_worker_process owner/repo#1 >/dev/null 2>&1
out=$(_h status --json 2>&1 || true)
if echo "$out" | jq -e '.consecutive_zero_attempts >= 0' >/dev/null 2>&1; then
	print_result "status --json emits valid JSON" "PASS"
else
	print_result "status --json emits valid JSON" "FAIL" "got: $out"
fi
_teardown_sandbox

# --- Test 10: RUNNER_HEALTH_DISABLED=1 short-circuits ---
_setup_sandbox
RUNNER_HEALTH_DISABLED=1 _h record-outcome no_worker_process owner/repo#1 >/dev/null 2>&1
# State file should NOT have been created.
if [[ ! -f "$RUNNER_HEALTH_STATE_FILE" ]]; then
	print_result "RUNNER_HEALTH_DISABLED=1 short-circuits record-outcome" "PASS"
else
	print_result "RUNNER_HEALTH_DISABLED=1 short-circuits record-outcome" "FAIL" \
		"state file was created"
fi
rc=0
RUNNER_HEALTH_DISABLED=1 _h is-paused || rc=$?
if [[ "$rc" -eq 1 ]]; then
	print_result "RUNNER_HEALTH_DISABLED=1 makes is-paused exit 1 (closed)" "PASS"
else
	print_result "RUNNER_HEALTH_DISABLED=1 makes is-paused exit 1 (closed)" "FAIL" "got rc=$rc"
fi
_teardown_sandbox

# --- Test 11: all 8 documented zero-attempt signals are recognised ---
_setup_sandbox
local_total=0
for sig in no_worker_process no_branch_created low_token_usage watchdog_killed_no_commit worker_signing_unavailable worker_runtime_missing worker_prelaunch_guard worker_runtime_cli_error; do
	_h record-outcome "$sig" "owner/repo#$local_total" >/dev/null 2>&1
	local_total=$((local_total + 1))
done
counter=$(jq -r '.consecutive_zero_attempts' "$RUNNER_HEALTH_STATE_FILE" 2>/dev/null || echo "x")
if [[ "$counter" == "8" ]]; then
	print_result "all 8 zero-attempt signals increment counter" "PASS"
else
	print_result "all 8 zero-attempt signals increment counter" "FAIL" "got: $counter"
fi
_teardown_sandbox

# --- Test 12: unrecognised signal resets counter ---
_setup_sandbox
_h record-outcome no_worker_process owner/repo#1 >/dev/null 2>&1
_h record-outcome no_worker_process owner/repo#2 >/dev/null 2>&1
_h record-outcome some_random_outcome owner/repo#3 >/dev/null 2>&1
counter=$(jq -r '.consecutive_zero_attempts' "$RUNNER_HEALTH_STATE_FILE" 2>/dev/null || echo "x")
if [[ "$counter" == "0" ]]; then
	print_result "unrecognised signal resets counter (real-attempt path)" "PASS"
else
	print_result "unrecognised signal resets counter (real-attempt path)" "FAIL" "got: $counter"
fi
_teardown_sandbox

# --- Test 13: signing failure trips immediately; ordinary signals do not ---
_setup_sandbox
_h record-outcome no_worker_process owner/repo#1 >/dev/null 2>&1
ordinary_rc=0
_h is-paused || ordinary_rc=$?
_teardown_sandbox

_setup_sandbox
_h record-outcome worker_signing_unavailable owner/repo#2 >/dev/null 2>&1
signing_rc=0
_h is-paused || signing_rc=$?
reason=$(jq -r '.circuit_breaker.reason' "$RUNNER_HEALTH_STATE_FILE" 2>/dev/null || echo "x")
if [[ "$ordinary_rc" -eq 1 && "$signing_rc" -eq 0 && "$reason" == *"signal=worker_signing_unavailable"* ]]; then
	print_result "signing failure trips immediately while ordinary signal retains threshold" "PASS"
else
	print_result "signing failure trips immediately while ordinary signal retains threshold" "FAIL" \
		"ordinary_rc=$ordinary_rc signing_rc=$signing_rc reason=$reason"
fi
_teardown_sandbox

# --- Test 14: routine signing failure is audit-only, not issue-runner health ---
_setup_sandbox
_h record-outcome no_worker_process owner/repo#1 >/dev/null 2>&1
for routine in routine-pulse routine-maintenance routine-pulse amd-review-smoke-1; do
	_h record-outcome worker_signing_unavailable "$routine" >/dev/null 2>&1
done
routine_rc=0
_h is-paused || routine_rc=$?
counter=$(jq -r '.consecutive_zero_attempts' "$RUNNER_HEALTH_STATE_FILE")
routine_entries=$(jq '[.last_outcomes[] | select(.signal == "worker_signing_unavailable" and (.issue | contains("#") | not))] | length' "$RUNNER_HEALTH_STATE_FILE")
if [[ "$routine_rc" -eq 1 && "$counter" -eq 1 && "$routine_entries" -eq 4 ]]; then
	print_result "routine signing failures are audited without changing issue health" "PASS"
else
	print_result "routine signing failures are audited without changing issue health" "FAIL" \
		"paused_rc=$routine_rc counter=$counter ledger_entries=$routine_entries"
fi
# GH#29920 remains intact even after the excluded routine failures.
_h record-outcome worker_signing_unavailable routine-tools/app#2 >/dev/null 2>&1
issue_rc=0
_h is-paused || issue_rc=$?
if [[ "$issue_rc" -eq 0 ]]; then
	print_result "issue signing failure still trips immediately after routine outcomes" "PASS"
else
	print_result "issue signing failure still trips immediately after routine outcomes" "FAIL" "paused_rc=$issue_rc"
fi
_teardown_sandbox

# --- Test 14b: post-activity continuation signing failure is audit-only (GH#37597) ---
_setup_sandbox
_h record-outcome no_worker_process owner/repo#1 >/dev/null 2>&1
_h record-outcome worker_signing_unavailable_after_activity owner/repo#1 >/dev/null 2>&1
continuation_rc=0
_h is-paused || continuation_rc=$?
counter=$(jq -r '.consecutive_zero_attempts' "$RUNNER_HEALTH_STATE_FILE")
entries=$(jq '[.last_outcomes[] | select(.signal == "worker_signing_unavailable_after_activity")] | length' "$RUNNER_HEALTH_STATE_FILE")
if [[ "$continuation_rc" -eq 1 && "$counter" -eq 1 && "$entries" -eq 1 ]]; then
	print_result "post-activity continuation signing failure is audited without tripping" "PASS"
else
	print_result "post-activity continuation signing failure is audited without tripping" "FAIL" \
		"paused_rc=$continuation_rc counter=$counter ledger_entries=$entries"
fi
_teardown_sandbox

# --- Test 14c: missing runtime binary trips at its dedicated threshold of 3 (GH#38481) ---
# The default threshold is raised to 10 so only the per-signal threshold can trip.
_setup_sandbox
export RUNNER_HEALTH_FAILURE_THRESHOLD=10
_h record-outcome worker_runtime_missing owner/repo#1 >/dev/null 2>&1
_h record-outcome worker_runtime_missing owner/repo#2 >/dev/null 2>&1
second_rc=0
_h is-paused || second_rc=$?
_h record-outcome worker_runtime_missing owner/repo#3 >/dev/null 2>&1
third_rc=0
_h is-paused || third_rc=$?
reason=$(jq -r '.circuit_breaker.reason' "$RUNNER_HEALTH_STATE_FILE" 2>/dev/null || echo "x")
entries=$(jq '[.last_outcomes[] | select(.signal == "worker_runtime_missing" and .zero_attempt)] | length' "$RUNNER_HEALTH_STATE_FILE")
if [[ "$second_rc" -eq 1 && "$third_rc" -eq 0 && "$entries" -eq 3 &&
	"$reason" == *"signal=worker_runtime_missing consecutive_zero_attempts=3"* ]]; then
	print_result "two runtime-missing outcomes stay closed; the third trips the breaker" "PASS"
else
	print_result "two runtime-missing outcomes stay closed; the third trips the breaker" "FAIL" \
		"second_rc=$second_rc third_rc=$third_rc entries=$entries reason=$reason"
fi
_teardown_sandbox

_setup_sandbox
export RUNNER_HEALTH_FAILURE_THRESHOLD=10
_h record-outcome worker_runtime_missing owner/repo#1 >/dev/null 2>&1
_h record-outcome worker_runtime_missing owner/repo#2 >/dev/null 2>&1
_h record-outcome real_attempt_with_commit owner/repo#3 >/dev/null 2>&1
_h record-outcome worker_runtime_missing owner/repo#4 >/dev/null 2>&1
reset_rc=0
_h is-paused || reset_rc=$?
counter=$(jq -r '.consecutive_zero_attempts' "$RUNNER_HEALTH_STATE_FILE")
if [[ "$reset_rc" -eq 1 && "$counter" -eq 1 ]]; then
	print_result "a real attempt between runtime-missing outcomes resets the streak" "PASS"
else
	print_result "a real attempt between runtime-missing outcomes resets the streak" "FAIL" \
		"paused_rc=$reset_rc counter=$counter"
fi
_teardown_sandbox

# --- Test 14d: deterministic exit-86 prelaunch guard trips at dedicated threshold of 3 (GH#42428) ---
_setup_sandbox
export RUNNER_HEALTH_FAILURE_THRESHOLD=10
_h record-outcome worker_prelaunch_guard owner/repo#1 >/dev/null 2>&1
_h record-outcome worker_prelaunch_guard owner/repo#2 >/dev/null 2>&1
second_rc=0
_h is-paused || second_rc=$?
_h record-outcome worker_prelaunch_guard owner/repo#3 >/dev/null 2>&1
third_rc=0
_h is-paused || third_rc=$?
reason=$(jq -r '.circuit_breaker.reason' "$RUNNER_HEALTH_STATE_FILE" 2>/dev/null || echo "x")
entries=$(jq '[.last_outcomes[] | select(.signal == "worker_prelaunch_guard" and .zero_attempt)] | length' "$RUNNER_HEALTH_STATE_FILE")
if [[ "$second_rc" -eq 1 && "$third_rc" -eq 0 && "$entries" -eq 3 &&
	"$reason" == *"signal=worker_prelaunch_guard consecutive_zero_attempts=3"* ]]; then
	print_result "two prelaunch-guard outcomes stay closed; the third trips the breaker" "PASS"
else
	print_result "two prelaunch-guard outcomes stay closed; the third trips the breaker" "FAIL" \
		"second_rc=$second_rc third_rc=$third_rc entries=$entries reason=$reason"
fi
_teardown_sandbox

# --- Test 14e: runtime CLI flag rejection trips at dedicated threshold of 3 (GH#42495) ---
_setup_sandbox
export RUNNER_HEALTH_FAILURE_THRESHOLD=10
_h record-outcome worker_runtime_cli_error owner/repo#1 >/dev/null 2>&1
_h record-outcome worker_runtime_cli_error owner/repo#2 >/dev/null 2>&1
second_rc=0
_h is-paused || second_rc=$?
_h record-outcome worker_runtime_cli_error owner/repo#3 >/dev/null 2>&1
third_rc=0
_h is-paused || third_rc=$?
reason=$(jq -r '.circuit_breaker.reason' "$RUNNER_HEALTH_STATE_FILE" 2>/dev/null || echo "x")
entries=$(jq '[.last_outcomes[] | select(.signal == "worker_runtime_cli_error" and .zero_attempt)] | length' "$RUNNER_HEALTH_STATE_FILE")
if [[ "$second_rc" -eq 1 && "$third_rc" -eq 0 && "$entries" -eq 3 &&
	"$reason" == *"signal=worker_runtime_cli_error consecutive_zero_attempts=3"* ]]; then
	print_result "two runtime CLI error outcomes stay closed; the third trips the breaker" "PASS"
else
	print_result "two runtime CLI error outcomes stay closed; the third trips the breaker" "FAIL" \
		"second_rc=$second_rc third_rc=$third_rc entries=$entries reason=$reason"
fi
_teardown_sandbox

# Routine signing failures must leave even an expired issue window untouched.
_setup_sandbox
_h record-outcome no_worker_process owner/repo#1 >/dev/null 2>&1
expired_state=$(jq '.window_started_at = "2000-01-01T00:00:00Z"' "$RUNNER_HEALTH_STATE_FILE")
printf '%s\n' "$expired_state" >"$RUNNER_HEALTH_STATE_FILE"
_h record-outcome worker_signing_unavailable routine-pulse >/dev/null 2>&1
counter=$(jq -r '.consecutive_zero_attempts' "$RUNNER_HEALTH_STATE_FILE")
window=$(jq -r '.window_started_at' "$RUNNER_HEALTH_STATE_FILE")
if [[ "$counter" -eq 1 && "$window" == "2000-01-01T00:00:00Z" ]]; then
	print_result "routine signing leaves expired issue counter and window untouched" "PASS"
else
	print_result "routine signing leaves expired issue counter and window untouched" "FAIL" \
		"counter=$counter window=$window"
fi
_h record-outcome no_worker_process owner/repo#2 >/dev/null 2>&1
counter=$(jq -r '.consecutive_zero_attempts' "$RUNNER_HEALTH_STATE_FILE")
window=$(jq -r '.window_started_at' "$RUNNER_HEALTH_STATE_FILE")
if [[ "$counter" -eq 1 && "$window" != "2000-01-01T00:00:00Z" ]]; then
	print_result "next issue outcome still expires and re-anchors stale window" "PASS"
else
	print_result "next issue outcome still expires and re-anchors stale window" "FAIL" \
		"counter=$counter window=$window"
fi
_teardown_sandbox

# A successful update check with unchanged deployment must not resume dispatch.
_setup_sandbox
mkdir -p "$HOME/.aidevops/agents/scripts"
printf '%s\n' '#!/usr/bin/env bash' 'exit 0' >"$HOME/.aidevops/agents/scripts/auto-update-helper.sh"
chmod +x "$HOME/.aidevops/agents/scripts/auto-update-helper.sh"
printf '%s\n' 'unchanged' >"$HOME/.aidevops/agents/VERSION"
for i in 1 2 3; do
	_h record-outcome no_worker_process "owner/repo#$i" >/dev/null 2>&1
done
rc=0
_h is-paused || rc=$?
outcome=$(jq -r '.circuit_breaker.last_update_outcome' "$RUNNER_HEALTH_STATE_FILE")
if [[ "$rc" -eq 0 && "$outcome" == "no_change" ]]; then
	print_result "no-op update keeps breaker paused" "PASS"
else
	print_result "no-op update keeps breaker paused" "FAIL" "rc=$rc outcome=$outcome"
fi
_teardown_sandbox

# --- Streak tests (t18927): window measures idleness, not streak age ---
_rh_epoch_ts() {
	local epoch="$1"
	date -u -d "@${epoch}" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null \
		|| date -u -r "$epoch" '+%Y-%m-%dT%H:%M:%SZ'
	return 0
}

# Record zero-attempt outcomes at a fixed gap (minutes); optionally one
# overridden gap at index N and one real-attempt outcome at index M.
_rh_run_streak() {
	local gap_min="$1"
	local count="$2"
	local gap_override_idx="${3:-0}"
	local gap_override_min="${4:-0}"
	local real_idx="${5:-0}"
	local t=1800000000 i signal ts
	for ((i = 1; i <= count; i++)); do
		if [[ "$i" -gt 1 ]]; then
			if [[ "$i" -eq "$gap_override_idx" ]]; then
				t=$((t + gap_override_min * 60))
			else
				t=$((t + gap_min * 60))
			fi
		fi
		signal="no_worker_process"
		[[ "$i" -eq "$real_idx" ]] && signal="real_attempt_with_commit"
		ts=$(_rh_epoch_ts "$t") || return 1
		[[ -n "$ts" ]] || return 1
		RUNNER_HEALTH_TEST_NOW="$ts" _h record-outcome "$signal" "owner/repo#$i" >/dev/null 2>&1
	done
	return 0
}

_setup_sandbox
export RUNNER_HEALTH_FAILURE_THRESHOLD=10 RUNNER_HEALTH_WINDOW_HOURS=6
_rh_run_streak 50 10
if _h is-paused; then
	print_result "10 zero-attempts 50min apart trip the breaker" "PASS"
else
	print_result "10 zero-attempts 50min apart trip the breaker" "FAIL"
fi
_teardown_sandbox

_setup_sandbox
export RUNNER_HEALTH_FAILURE_THRESHOLD=10 RUNNER_HEALTH_WINDOW_HOURS=6
_rh_run_streak 50 10 5 420
if _h is-paused; then
	print_result "idle gap beyond window decays streak (no trip)" "FAIL"
else
	print_result "idle gap beyond window decays streak (no trip)" "PASS"
fi
_teardown_sandbox

_setup_sandbox
export RUNNER_HEALTH_FAILURE_THRESHOLD=10 RUNNER_HEALTH_WINDOW_HOURS=6
_rh_run_streak 50 10 0 0 5
if _h is-paused; then
	print_result "real attempt mid-streak resets it (no trip)" "FAIL"
else
	print_result "real attempt mid-streak resets it (no trip)" "PASS"
fi
_teardown_sandbox

# --- GH#38977: capability burst + self-probe ---
# Fixed clock: 2026-11-18T08:30:00Z == 1794990600. Blockers carry a sentinel
# detail field and one malformed line; only metadata may be consumed.
_rh_burst_setup() {
	local issues="$1"
	_setup_sandbox
	export RUNNER_HEALTH_TEST_NOW="2026-11-18T08:30:00Z"
	export AIDEVOPS_WORKER_BLOCKER_LOG_FILE="$SANDBOX/blockers.jsonl"
	printf '#!/usr/bin/env bash\nexit 1\n' >"$SANDBOX/probe-fail"
	printf '#!/usr/bin/env bash\nprintf "4999\\n"\n' >"$SANDBOX/probe-pass"
	chmod +x "$SANDBOX/probe-fail" "$SANDBOX/probe-pass"
	local n="" ts=1794990000
	printf '{not json\n' >"$AIDEVOPS_WORKER_BLOCKER_LOG_FILE"
	for n in $issues; do
		printf '{"event":"terminal_blocker_captured","reason":"runner_capability_unmet","ts":%s,"repo_slug":"owner/repo","issue_number":%s,"detail":"PRIVATE-SENTINEL"}\n' \
			"$ts" "$n" >>"$AIDEVOPS_WORKER_BLOCKER_LOG_FILE"
		ts=$((ts + 60))
	done
	return 0
}

_rh_burst_teardown() {
	unset RUNNER_HEALTH_TEST_NOW AIDEVOPS_WORKER_BLOCKER_LOG_FILE RUNNER_HEALTH_PROBE_CMD AIDEVOPS_RUNNER_CAPABILITY_BURST_MAX RUNNER_HEALTH_DEPLOYED_SHA_FILE
	_teardown_sandbox
	return 0
}

_rh_burst_setup "11 12 13"
rc=0
RUNNER_HEALTH_PROBE_CMD="$SANDBOX/probe-fail" _h is-paused || rc=$?
reason=$(jq -r '.circuit_breaker.reason // empty' "$RUNNER_HEALTH_STATE_FILE" 2>/dev/null || true)
if [[ "$rc" -eq 0 && "$reason" == "capability_burst probe=probe_cmd distinct_issues=3 "* ]] &&
	! grep -q 'PRIVATE-SENTINEL' "$RUNNER_HEALTH_STATE_FILE"; then
	print_result "capability burst on 3 issues + failing probe trips the breaker" "PASS"
else
	print_result "capability burst on 3 issues + failing probe trips the breaker" "FAIL" "rc=$rc reason=$reason"
fi
# Self-heal: before the probe interval the trip holds; after it a passing
# re-probe resumes, and the already-probed burst does not re-trip.
rc_hold=0
RUNNER_HEALTH_TEST_NOW="2026-11-18T08:35:00Z" RUNNER_HEALTH_PROBE_CMD="$SANDBOX/probe-pass" _h is-paused || rc_hold=$?
rc_heal=0
RUNNER_HEALTH_TEST_NOW="2026-11-18T08:41:00Z" RUNNER_HEALTH_PROBE_CMD="$SANDBOX/probe-pass" _h is-paused || rc_heal=$?
rc_again=0
# Probe due and burst still in a widened window: only the probed-evidence
# marker prevents a re-trip on the same blockers.
AIDEVOPS_RUNNER_CAPABILITY_BURST_WINDOW_SECS=7200 RUNNER_HEALTH_TEST_NOW="2026-11-18T08:52:00Z" \
	RUNNER_HEALTH_PROBE_CMD="$SANDBOX/probe-fail" _h is-paused || rc_again=$?
if [[ "$rc_hold" -eq 0 && "$rc_heal" -eq 1 && "$rc_again" -eq 1 ]]; then
	print_result "capability trip self-heals once a re-probe passes after the interval" "PASS"
else
	print_result "capability trip self-heals once a re-probe passes after the interval" "FAIL" \
		"hold=$rc_hold heal=$rc_heal again=$rc_again"
fi
_rh_burst_teardown

# --- GH#42333: no_worker_process trip self-probe ---
# Trip at 08:30 with 10 zero-attempt outcomes. Before one interval the trip
# holds; a low-quota probe fails without extending the trip; a second probe
# inside the interval does not run; a passing probe after it resumes.
_rh_burst_setup ""
export AIDEVOPS_RUNNER_CAPABILITY_BURST_MAX=0
printf '#!/usr/bin/env bash\nprintf "40\\n"\n' >"$SANDBOX/probe-low"
chmod +x "$SANDBOX/probe-low"
for i in 1 2 3 4 5 6 7 8 9 10; do
	_h record-outcome no_worker_process "owner/repo#$i" >/dev/null 2>&1
done
tripped_before=$(jq -r '.circuit_breaker.tripped_at // empty' "$RUNNER_HEALTH_STATE_FILE")
rc_hold=0
RUNNER_HEALTH_TEST_NOW="2026-11-18T08:35:00Z" RUNNER_HEALTH_PROBE_CMD="$SANDBOX/probe-pass" _h is-paused || rc_hold=$?
rc_low=0
RUNNER_HEALTH_TEST_NOW="2026-11-18T08:41:00Z" RUNNER_HEALTH_PROBE_CMD="$SANDBOX/probe-low" _h is-paused || rc_low=$?
low_result=$(jq -r '.no_worker_probe.last_probe_result // empty' "$RUNNER_HEALTH_STATE_FILE")
tripped_after=$(jq -r '.circuit_breaker.tripped_at // empty' "$RUNNER_HEALTH_STATE_FILE")
rc_rate=0
RUNNER_HEALTH_TEST_NOW="2026-11-18T08:45:00Z" RUNNER_HEALTH_PROBE_CMD="$SANDBOX/probe-pass" _h is-paused || rc_rate=$?
rc_heal=0
RUNNER_HEALTH_TEST_NOW="2026-11-18T08:52:00Z" RUNNER_HEALTH_PROBE_CMD="$SANDBOX/probe-pass" _h is-paused || rc_heal=$?
heal_state=$(jq -r '[.circuit_breaker.state, .circuit_breaker.reason, .consecutive_zero_attempts] | @tsv' "$RUNNER_HEALTH_STATE_FILE")
if [[ "$rc_hold" -eq 0 && "$rc_low" -eq 0 && "$low_result" == "failed:rest_quota_low" &&
	-n "$tripped_before" && "$tripped_after" == "$tripped_before" && "$rc_rate" -eq 0 && "$rc_heal" -eq 1 &&
	"$heal_state" == $'closed\tauto resume after no_worker_process probe passed\t0' ]]; then
	print_result "no_worker_process trip self-heals once per interval after a passing probe" "PASS"
else
	print_result "no_worker_process trip self-heals once per interval after a passing probe" "FAIL" \
		"hold=$rc_hold low=$rc_low/$low_result trip=$tripped_before/$tripped_after rate=$rc_rate heal=$rc_heal state=$heal_state"
fi
_rh_burst_teardown

# A manual pause is not a no_worker_process trip: the probe must not clear it.
_rh_burst_setup ""
export AIDEVOPS_RUNNER_CAPABILITY_BURST_MAX=0
_h pause --reason "operator hold" >/dev/null 2>&1
rc=0
RUNNER_HEALTH_TEST_NOW="2026-11-18T10:30:00Z" RUNNER_HEALTH_PROBE_CMD="$SANDBOX/probe-pass" _h is-paused || rc=$?
probe_epoch=$(jq -r '.no_worker_probe.last_probe_epoch // empty' "$RUNNER_HEALTH_STATE_FILE")
if [[ "$rc" -eq 0 && -z "$probe_epoch" ]]; then
	print_result "no_worker_process probe ignores trips with other reasons" "PASS"
else
	print_result "no_worker_process probe ignores trips with other reasons" "FAIL" "rc=$rc probe=$probe_epoch"
fi
_rh_burst_teardown

_rh_burst_setup "11 12 13"
rc=0
RUNNER_HEALTH_PROBE_CMD="$SANDBOX/probe-pass" _h is-paused || rc=$?
audit=$(jq -r '[.last_outcomes[] | select(.signal == "capability_burst_probe_passed")] | length' "$RUNNER_HEALTH_STATE_FILE" 2>/dev/null || echo 0)
if [[ "$rc" -eq 1 && "$audit" == "1" ]]; then
	print_result "capability burst + passing probe stays closed and records an audit entry" "PASS"
else
	print_result "capability burst + passing probe stays closed and records an audit entry" "FAIL" "rc=$rc audit=$audit"
fi
# GH#41945: capability-evidence reports burst=0 on a passing probe, and burst=1
# only for the deployed SHA whose capability self-probe actually failed.
export RUNNER_HEALTH_DEPLOYED_SHA_FILE="$SANDBOX/deployed-sha"
printf 'deploy-ev-a\n' >"$RUNNER_HEALTH_DEPLOYED_SHA_FILE"
now_ev=$(date +%s)
: >"$AIDEVOPS_WORKER_BLOCKER_LOG_FILE"
for n in 11 12 13; do
	printf '{"event":"terminal_blocker_captured","reason":"runner_capability_unmet","ts":%s,"repo_slug":"owner/repo","issue_number":%s,"blocker_fingerprint":"shared-fp"}\n' \
		"$now_ev" "$n" >>"$AIDEVOPS_WORKER_BLOCKER_LOG_FILE"
done
ev_pass=$(_h capability-evidence owner/repo 11)
ev_fail=""
ev_other=""
if [[ "$ev_pass" == $'deploy-ev-a\t0' ]]; then
	rm -f "$RUNNER_HEALTH_STATE_FILE"
	RUNNER_HEALTH_TEST_NOW="$(date -u '+%Y-%m-%dT%H:%M:%SZ')" RUNNER_HEALTH_PROBE_CMD="$SANDBOX/probe-fail" _h is-paused || true
	ev_fail=$(_h capability-evidence owner/repo 11)
	printf 'deploy-ev-b\n' >"$RUNNER_HEALTH_DEPLOYED_SHA_FILE"
	ev_other=$(_h capability-evidence owner/repo 11)
fi
if [[ "$ev_pass" == $'deploy-ev-a\t0' && "$ev_fail" == $'deploy-ev-a\t1' && "$ev_other" == $'deploy-ev-b\t0' ]]; then
	print_result "capability-evidence reports burst=1 only for a deployment with a failed self-probe (GH#41945)" "PASS"
else
	print_result "capability-evidence reports burst=1 only for a deployment with a failed self-probe (GH#41945)" "FAIL" \
		"pass=${ev_pass} fail=${ev_fail} other=${ev_other}"
fi
_rh_burst_teardown

_rh_burst_setup "11 11 12"
rc=0
RUNNER_HEALTH_PROBE_CMD="$SANDBOX/probe-fail" _h is-paused || rc=$?
if [[ "$rc" -eq 1 && ! -f "$RUNNER_HEALTH_STATE_FILE" ]]; then
	print_result "repeat blocks on the same issue are not a capability burst" "PASS"
else
	print_result "repeat blocks on the same issue are not a capability burst" "FAIL" "rc=$rc"
fi
_rh_burst_teardown

_rh_burst_setup "11 12 13"
rc=0
AIDEVOPS_RUNNER_CAPABILITY_BURST_MAX=0 RUNNER_HEALTH_PROBE_CMD="$SANDBOX/probe-fail" _h is-paused || rc=$?
if [[ "$rc" -eq 1 && ! -f "$RUNNER_HEALTH_STATE_FILE" ]]; then
	print_result "AIDEVOPS_RUNNER_CAPABILITY_BURST_MAX=0 disables the capability rule" "PASS"
else
	print_result "AIDEVOPS_RUNNER_CAPABILITY_BURST_MAX=0 disables the capability rule" "FAIL" "rc=$rc"
fi
_rh_burst_teardown

# GH#41061: simulate the dispatch boundary independently of host Seatbelt.
# The normal probe succeeds; only the identity read inside dispatch fails.
_rh_sandbox_probe_setup() {
	_rh_burst_setup "11 12 13"
	export RUNNER_HEALTH_HELPER_DIR="$SANDBOX/helpers"
	mkdir -p "$RUNNER_HEALTH_HELPER_DIR"
	cp "$AGENT_SCRIPT_DIR/runner-health-probe-identity.sh" "$RUNNER_HEALTH_HELPER_DIR/"
	cat >"$RUNNER_HEALTH_HELPER_DIR/sandbox-exec-helper.sh" <<'FIXTURE'
#!/usr/bin/env bash
set -eu
root="${BASH_SOURCE[0]%/*}"
if [[ "$1" == dispatch-sandbox-needed ]]; then
	[[ ! -f "$root/decision-fail" ]] || exit 127
	[[ ! -f "$root/skip" ]]
	exit $?
fi
[[ "$1" == run && "$2" == --timeout && "$3" == 20 ]] || exit 99
shift 3
env_args=()
if [[ "$1" == --passthrough ]]; then
	IFS=, read -r -a names <<<"$2"
	for name in ${names[@]+"${names[@]}"}; do
		case "$name" in
		GH_* | GITHUB_* | XDG_*) env_args+=("$name=${!name}") ;;
		*) exit 98 ;;
		esac
	done
	shift 2
fi
[[ "$1" == -- ]] || exit 97
shift
printf '%s\n' "$*" >>"$root/calls"
if [[ "$1" == sh ]]; then
	[[ ! -f "$root/identity-fail" ]] || exit 126
	exec "$@"
fi
[[ ! -f "$root/gh-fail" ]] || exit 126
exec env -i "PATH=$PATH" "HOME=$HOME" ${env_args[@]+"${env_args[@]}"} "$@"
FIXTURE
	return 0
}

_rh_sandbox_probe_setup
touch "$RUNNER_HEALTH_HELPER_DIR/identity-fail"
rc=0
RUNNER_HEALTH_PROBE_CMD="$SANDBOX/probe-pass" _h is-paused || rc=$?
reason=$(jq -r '.circuit_breaker.reason' "$RUNNER_HEALTH_STATE_FILE")
result=$(jq -r '.capability_burst.last_probe_result' "$RUNNER_HEALTH_STATE_FILE")
if [[ "$rc" -eq 0 && "$reason" == "capability_burst probe=sandbox_ps_identity "* && "$result" == failed:sandbox_ps_identity ]] &&
	grep -q sandbox_ps_identity "$RUNNER_HEALTH_ADVISORY_FILE"; then
	print_result "plain probe passes but sandbox identity failure trips burst and names advisory check" "PASS"
else
	print_result "plain probe passes but sandbox identity failure trips burst and names advisory check" "FAIL" "rc=$rc reason=$reason result=$result"
fi
rc=0
RUNNER_HEALTH_TEST_NOW="2026-11-18T08:41:00Z" RUNNER_HEALTH_PROBE_CMD="$SANDBOX/probe-pass" _h is-paused || rc=$?
result=$(jq -r '.capability_burst.last_probe_result' "$RUNNER_HEALTH_STATE_FILE")
if [[ "$rc" -eq 0 && "$result" == failed:sandbox_ps_identity ]]; then
	print_result "recovery cannot clear a sandbox-only fault and retains the failed check" "PASS"
else
	print_result "recovery cannot clear a sandbox-only fault and retains the failed check" "FAIL" "rc=$rc result=$result"
fi
rm "$RUNNER_HEALTH_HELPER_DIR/identity-fail"
rc=0
RUNNER_HEALTH_TEST_NOW="2026-11-18T08:52:00Z" RUNNER_HEALTH_PROBE_CMD="$SANDBOX/probe-pass" _h is-paused || rc=$?
if [[ "$rc" -eq 1 ]]; then
	print_result "restored sandbox identity read lets the burst breaker recover" "PASS"
else
	print_result "restored sandbox identity read lets the burst breaker recover" "FAIL" "rc=$rc"
fi
unset RUNNER_HEALTH_HELPER_DIR
_rh_burst_teardown

_rh_sandbox_probe_setup
touch "$RUNNER_HEALTH_HELPER_DIR/gh-fail"
rc=0
RUNNER_HEALTH_PROBE_CMD="$SANDBOX/probe-pass" _h is-paused || rc=$?
result=$(jq -r '.capability_burst.last_probe_result' "$RUNNER_HEALTH_STATE_FILE")
if [[ "$rc" -eq 0 && "$result" == failed:sandbox_probe_cmd ]]; then
	print_result "sandboxed gh test seam failure is distinct from the plain probe" "PASS"
else
	print_result "sandboxed gh test seam failure is distinct from the plain probe" "FAIL" "rc=$rc result=$result"
fi
unset RUNNER_HEALTH_HELPER_DIR
_rh_burst_teardown

_rh_sandbox_probe_setup
touch "$RUNNER_HEALTH_HELPER_DIR/skip" "$RUNNER_HEALTH_HELPER_DIR/identity-fail"
rc=0
RUNNER_HEALTH_PROBE_CMD="$SANDBOX/probe-pass" _h is-paused || rc=$?
if [[ "$rc" -eq 1 && ! -f "$RUNNER_HEALTH_HELPER_DIR/calls" ]]; then
	print_result "non-Seatbelt or nested dispatch skips sandboxed probes" "PASS"
else
	print_result "non-Seatbelt or nested dispatch skips sandboxed probes" "FAIL" "rc=$rc"
fi
unset RUNNER_HEALTH_HELPER_DIR
_rh_burst_teardown

_rh_sandbox_probe_setup
touch "$RUNNER_HEALTH_HELPER_DIR/decision-fail"
rc=0
RUNNER_HEALTH_PROBE_CMD="$SANDBOX/probe-pass" _h is-paused || rc=$?
result=$(jq -r '.capability_burst.last_probe_result' "$RUNNER_HEALTH_STATE_FILE")
if [[ "$rc" -eq 0 && "$result" == failed:sandbox_dispatch ]]; then
	print_result "dispatch decision launch errors are not mistaken for a healthy skip" "PASS"
else
	print_result "dispatch decision launch errors are not mistaken for a healthy skip" "FAIL" "rc=$rc result=$result"
fi
unset RUNNER_HEALTH_HELPER_DIR
_rh_burst_teardown

# Environment-only gh authentication and a non-default config directory must
# survive the sandbox's clean environment, as on a non-private worker.
_rh_sandbox_probe_setup
cat >"$SANDBOX/probe-auth" <<'FIXTURE'
#!/usr/bin/env bash
[[ "${GH_RUNNER_HEALTH_TEST:-}" == gh-probe-sentinel &&
   "${GITHUB_RUNNER_HEALTH_TEST:-}" == github-probe-sentinel &&
   "${XDG_CONFIG_HOME:-}" == */gh-config ]] || exit 1
printf '4999\n'
FIXTURE
chmod +x "$SANDBOX/probe-auth"
rc=0
GH_RUNNER_HEALTH_TEST=gh-probe-sentinel GITHUB_RUNNER_HEALTH_TEST=github-probe-sentinel \
	XDG_CONFIG_HOME="$SANDBOX/gh-config" RUNNER_HEALTH_PROBE_UNRELATED=not-forwarded \
	RUNNER_HEALTH_PROBE_CMD="$SANDBOX/probe-auth" _h is-paused || rc=$?
result=$(jq -r '.capability_burst.last_probe_result' "$RUNNER_HEALTH_STATE_FILE")
if [[ "$rc" -eq 1 && "$result" == passed ]]; then
	print_result "sandbox gh probe preserves worker authentication/config names without unrelated env" "PASS"
else
	print_result "sandbox gh probe preserves worker authentication/config names without unrelated env" "FAIL" "rc=$rc result=$result"
fi
unset RUNNER_HEALTH_HELPER_DIR
_rh_burst_teardown

# Exercise the real shared decision without requiring macOS. A shell function
# emulates the availability/nesting response of the platform binary only.
rc=0
(
	source "$AGENT_SCRIPT_DIR/sandbox-exec-helper.sh"
	sandbox-exec() { return 0; }
	_sandbox_dispatch_uses_seatbelt
) || rc=$?
if [[ "$rc" -eq 0 ]]; then
	print_result "real dispatch decision requests Seatbelt when a profile can apply" "PASS"
else
	print_result "real dispatch decision requests Seatbelt when a profile can apply" "FAIL" "rc=$rc"
fi
rc=0
(
	source "$AGENT_SCRIPT_DIR/sandbox-exec-helper.sh"
	sandbox-exec() { return 1; }
	_sandbox_dispatch_uses_seatbelt
) || rc=$?
if [[ "$rc" -eq 1 ]]; then
	print_result "real dispatch decision skips nested Seatbelt" "PASS"
else
	print_result "real dispatch decision skips nested Seatbelt" "FAIL" "rc=$rc"
fi

# --- Concurrency: parallel record-outcome loses no updates ---
_setup_sandbox
# worker_runtime_missing trips at a fixed threshold of 3 regardless of the
# configured RUNNER_HEALTH_FAILURE_THRESHOLD, so 12 concurrent calls must both
# lose no updates and leave the breaker tripped. Do not rely on the configured
# value to suppress trips (GH#42520 review).
_conc_pids=()
for i in 1 2 3 4 5 6 7 8 9 10 11 12; do
	_h record-outcome worker_runtime_missing "owner/repo#$i" >/dev/null 2>&1 &
	_conc_pids+=("$!")
done
for _p in "${_conc_pids[@]}"; do wait "$_p" || true; done
counter=$(jq -r '.consecutive_zero_attempts' "$RUNNER_HEALTH_STATE_FILE" 2>/dev/null || echo "0")
ledger=$(jq -r '.last_outcomes | length' "$RUNNER_HEALTH_STATE_FILE" 2>/dev/null || echo "0")
state=$(jq -r '.circuit_breaker.state' "$RUNNER_HEALTH_STATE_FILE" 2>/dev/null || echo "x")
if [[ "$counter" == "12" && "$ledger" == "12" && ! -d "${RUNNER_HEALTH_STATE_FILE}.lock.d" ]]; then
	print_result "parallel record-outcome loses no updates and releases lock" "PASS"
else
	print_result "parallel record-outcome loses no updates and releases lock" "FAIL" "counter=$counter ledger=$ledger"
fi
if [[ "$state" == "tripped" ]]; then
	print_result "parallel worker_runtime_missing trips at its fixed threshold of 3" "PASS"
else
	print_result "parallel worker_runtime_missing trips at its fixed threshold of 3" "FAIL" "state=$state"
fi
_teardown_sandbox

# --- Concurrency: breaker stays closed below the fixed threshold ---
_setup_sandbox
_conc_pids=()
for i in 1 2; do
	_h record-outcome worker_runtime_missing "owner/repo#$i" >/dev/null 2>&1 &
	_conc_pids+=("$!")
done
for _p in "${_conc_pids[@]}"; do wait "$_p" || true; done
counter=$(jq -r '.consecutive_zero_attempts' "$RUNNER_HEALTH_STATE_FILE" 2>/dev/null || echo "0")
state=$(jq -r '.circuit_breaker.state' "$RUNNER_HEALTH_STATE_FILE" 2>/dev/null || echo "x")
if [[ "$counter" == "2" && "$state" == "closed" && ! -d "${RUNNER_HEALTH_STATE_FILE}.lock.d" ]]; then
	print_result "parallel worker_runtime_missing stays closed below its fixed threshold of 3" "PASS"
else
	print_result "parallel worker_runtime_missing stays closed below its fixed threshold of 3" "FAIL" "counter=$counter state=$state"
fi
_teardown_sandbox

# --- Lock recovery: dead-PID holder is reclaimed ---
_setup_sandbox
export RUNNER_HEALTH_LOCK_MAX_TRIES=40
_h record-outcome no_worker_process owner/repo#0 >/dev/null 2>&1
mkdir -p "${RUNNER_HEALTH_STATE_FILE}.lock.d"
( exit 0 ) &
_dead_pid=$!
wait "$_dead_pid" 2>/dev/null || true
printf '%s\n' "$_dead_pid" >"${RUNNER_HEALTH_STATE_FILE}.lock.d/pid"
_h record-outcome no_worker_process owner/repo#1 >/dev/null 2>&1
counter=$(jq -r '.consecutive_zero_attempts' "$RUNNER_HEALTH_STATE_FILE" 2>/dev/null || echo "0")
if [[ "$counter" == "2" && ! -d "${RUNNER_HEALTH_STATE_FILE}.lock.d" ]]; then
	print_result "dead-PID lock is reclaimed and the outcome is recorded" "PASS"
else
	print_result "dead-PID lock is reclaimed and the outcome is recorded" "FAIL" "counter=$counter"
fi
unset RUNNER_HEALTH_LOCK_MAX_TRIES
_teardown_sandbox

# --- Lock recovery: ownerless (missing PID) lock is reclaimed after age ceiling ---
_setup_sandbox
export RUNNER_HEALTH_LOCK_MAX_TRIES=40
_h record-outcome no_worker_process owner/repo#0 >/dev/null 2>&1
mkdir -p "${RUNNER_HEALTH_STATE_FILE}.lock.d"
# Backdate well beyond RUNNER_HEALTH_LOCK_ORPHAN_AGE_SECONDS (default 5).
touch -t 202001010000 "${RUNNER_HEALTH_STATE_FILE}.lock.d"
_h record-outcome no_worker_process owner/repo#1 >/dev/null 2>&1
counter=$(jq -r '.consecutive_zero_attempts' "$RUNNER_HEALTH_STATE_FILE" 2>/dev/null || echo "0")
if [[ "$counter" == "2" && ! -d "${RUNNER_HEALTH_STATE_FILE}.lock.d" ]]; then
	print_result "ownerless lock is reclaimed after the age ceiling and the outcome is recorded" "PASS"
else
	print_result "ownerless lock is reclaimed after the age ceiling and the outcome is recorded" "FAIL" "counter=$counter"
fi
unset RUNNER_HEALTH_LOCK_MAX_TRIES
_teardown_sandbox

# --- Reap gate: unreadable mtime must not steal the gate (GH#43078) ---
_reap_gate_case() {
	local label="$1" mtime_mode="$2" expect="$3"
	local rc=0 gate
	_setup_sandbox
	gate="${RUNNER_HEALTH_STATE_FILE}.lock.d.reap"
	mkdir -p "$gate"
	(
		export RUNNER_HEALTH_LOCK_MAX_TRIES=3
		export RUNNER_HEALTH_LOCK_REAP_STALE_SECONDS=30
		source "$AGENT_SCRIPT_DIR/pulse-runner-health-helper.sh"
		case "$mtime_mode" in
		unreadable) _rh_file_mtime_epoch() { printf '0\n'; } ;;
		stale) _rh_file_mtime_epoch() { printf '1\n'; } ;;
		fresh) _rh_file_mtime_epoch() { date +%s; } ;;
		esac
		_rh_lock_acquire
	) >/dev/null 2>&1 || rc=$?
	if [[ "$expect" == "preserved" && "$rc" -ne 0 && -d "$gate" ]]; then
		print_result "$label" "PASS"
	elif [[ "$expect" == "reclaimed" && "$rc" -eq 0 ]]; then
		print_result "$label" "PASS"
	else
		print_result "$label" "FAIL" "rc=$rc gate_exists=$([[ -d "$gate" ]] && echo yes || echo no)"
	fi
	_teardown_sandbox
	return 0
}
_reap_gate_case "unreadable reap-gate mtime fails acquisition and preserves the gate" unreadable preserved
_reap_gate_case "fresh readable reap gate is preserved" fresh preserved
_reap_gate_case "stale readable reap gate is reclaimed" stale reclaimed

echo ""
echo "Tests run: $TESTS_RUN, failed: $TESTS_FAILED"
[[ "$TESTS_FAILED" -eq 0 ]] && exit 0 || exit 1
