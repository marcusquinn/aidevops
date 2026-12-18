#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# Launch-boundary and bounded prelaunch handoff tests (split from test-precreation-failure-skip.sh).
# Sourced by test-precreation-failure-skip.sh; shares its sandbox, stubs and counters.

# =============================================================================
export ORCHESTRATOR_CALLS_FILE="${TMP}/orchestrator-calls.txt"
ORCHESTRATOR_WORKTREE="${TMP}/orchestrator-worktree"
mkdir -p "$ORCHESTRATOR_WORKTREE"
STUB_HOLD_RC=1
STUB_PRECREATE_RC=0
STUB_FINAL_GATES_RC=0
STUB_ASSIGN_RC=0
export STUB_FINAL_OWNERSHIP_RC=0

cat >"${TMP}/dispatch-claim-helper.sh" <<'STUB_CLAIM_EOF'
#!/usr/bin/env bash
printf 'ownership-guard\n' >>"${ORCHESTRATOR_CALLS_FILE:?}"
exit "${STUB_FINAL_OWNERSHIP_RC:-0}"
STUB_CLAIM_EOF
chmod +x "${TMP}/dispatch-claim-helper.sh"

_dlw_comment_bloat_metrics() { printf '0\t0\t0\t0\n'; return 0; }
_dlw_hold_repeated_zero_output() {
	printf 'hold\n' >>"$ORCHESTRATOR_CALLS_FILE"
	return "$STUB_HOLD_RC"
}
_dlw_precreate_worktree() {
	printf 'precreate\n' >>"$ORCHESTRATOR_CALLS_FILE"
	_DLW_WORKTREE_PATH=""
	_DLW_WORKTREE_BRANCH=""
	_DLW_WORKTREE_REUSED=0
	_DLW_PRECREATE_FAILURE_REASON=""
	if [[ "$STUB_PRECREATE_RC" -ne 0 ]]; then
		if [[ -n "${STUB_PRECREATE_LIVE_OWNER:-}" ]]; then
			_DLW_WORKTREE_PATH="$ORCHESTRATOR_WORKTREE"
			_DLW_PRECREATE_FAILURE_REASON="worktree_live_owner_refused"
			_DLW_REFUSING_OWNER_PID=4242
			_DLW_REFUSING_OWNER_START="Wed_Sep_30_10:00:00_2026"
		fi
		return "$STUB_PRECREATE_RC"
	fi
	_DLW_WORKTREE_PATH="$ORCHESTRATOR_WORKTREE"
	_DLW_WORKTREE_BRANCH="feature/auto-test"
	return 0
}
_dlw_final_worker_spawn_gates() {
	local issue_number="$1"
	local repo_slug="$2"
	printf 'final-gates\n' >>"$ORCHESTRATOR_CALLS_FILE"
	if [[ "$STUB_FINAL_GATES_RC" -ne 0 ]]; then
		_dlw_pre_runtime_failure "$issue_number" "$repo_slug" "final_dependency_recheck" "$STUB_FINAL_GATES_RC" || return $?
	fi
	return 0
}
_dlw_prepare_prompt_for_launch() {
	printf 'prompt\n' >>"$ORCHESTRATOR_CALLS_FILE"
	printf 'test prompt'
	return 0
}
_dlw_assign_and_label() {
	printf 'assign\n' >>"$ORCHESTRATOR_CALLS_FILE"
	return "$STUB_ASSIGN_RC"
}
lock_issue_for_worker() {
	printf 'lock\n' >>"$ORCHESTRATOR_CALLS_FILE"
	if [[ "${STUB_LOCK_RC:-0}" -ne 0 ]]; then
		# Exercise the real summary allowlist with one known and one
		# secret-like attribution value (GH#34057).
		_PULSE_CONVERSATION_LOCK_FAILURE_REASON="verify_not_propagated"
		_PULSE_CONVERSATION_LOCK_FAILURE_DETAIL="synthetic-lock-secret-fixture"
		_PULSE_CONVERSATION_LOCK_MUTATION="accepted"
	fi
	return "${STUB_LOCK_RC:-0}"
}
_dlw_post_launch_hooks() { return 0; }

# Assignment failure occurs after deterministic gates, prompt preparation, and
# verified issue locking, but still before runtime spawn.
: >"$ORCHESTRATOR_CALLS_FILE"
: >"${TMP}/setsid-calls.txt"
STUB_ASSIGN_RC=1

assignment_failure_rc=0
_dispatch_launch_worker "77779" "owner/repo" "test-dispatch" "Test Issue" \
	"testuser" "$FAKE_REPO" "test prompt" "session-key-assignment-failure" "" "{}" || assignment_failure_rc=$?
if [[ "$assignment_failure_rc" -eq 2 ]]; then
	pass "assignment failure returns explicit no-op rc=2"
else
	fail "assignment failure returns explicit no-op rc=2" "got rc=$assignment_failure_rc"
fi
actual_calls=$(tr '\n' ' ' <"$ORCHESTRATOR_CALLS_FILE")
if [[ "$actual_calls" == "hold precreate final-gates prompt lock ownership-guard assign " && ! -s "${TMP}/setsid-calls.txt" ]]; then
	pass "assignment failure occurs after lock verification and before spawn"
else
	fail "assignment failure occurs after lock verification and before spawn" "calls='$actual_calls'"
fi
STUB_ASSIGN_RC=0

# A conversation-lock failure must stop before runtime spawn.
: >"$ORCHESTRATOR_CALLS_FILE"
: >"${TMP}/setsid-calls.txt"
STUB_LOCK_RC=1
# Load only the real attribution summary; the lock itself stays stubbed.
eval "$(awk '/^_PULSE_CONVERSATION_LOCK_UNCLASSIFIED=/ { print } /^(_conversation_lock_allowlisted|conversation_lock_failure_summary)\(\) \{/,/^}$/ { print }' "${SCRIPTS_DIR}/pulse-dispatch-locks.sh")"
shared_logfile="$LOGFILE"
LOGFILE="${TMP}/conversation-lock-failure.log"
lock_failure_rc=0
_dispatch_launch_worker "77781" "owner/repo" "test-dispatch" "Test Issue" \
	"testuser" "$FAKE_REPO" "test prompt" "session-key-lock-failure" "" "{}" || lock_failure_rc=$?
lock_failure_log="$LOGFILE"
LOGFILE="$shared_logfile"
actual_calls=$(tr '\n' ' ' <"$ORCHESTRATOR_CALLS_FILE")
if [[ "$lock_failure_rc" -eq 2 && "$actual_calls" == "hold precreate final-gates prompt lock " && ! -s "${TMP}/setsid-calls.txt" ]]; then
	pass "conversation-lock failure blocks ownership mutation and worker spawn"
else
	fail "conversation-lock failure blocks ownership mutation and worker spawn" "rc=$lock_failure_rc calls='$actual_calls'"
fi
if grep -q 'WARN conversation lock failed issue=77781 repo=owner/repo cause=verify_not_propagated detail=unclassified mutation=accepted$' "$lock_failure_log" &&
	grep -q 'PRE_RUNTIME_FAILURE issue=77781 repo=owner/repo reason=conversation_lock_failed$' "$lock_failure_log" &&
	! grep -q 'synthetic-lock-secret-fixture' "$lock_failure_log"; then
	pass "conversation-lock failure logs an allowlisted cause without raw values"
else
	fail "conversation-lock failure logs an allowlisted cause without raw values" "log=$(cat "$lock_failure_log")"
fi
STUB_LOCK_RC=0

# GH#36214: the windowed zero-attempt backoff runs before the cross-runner
# claim, so a held issue posts no DISPATCH_CLAIM/prelaunch lease (each of which
# used to become fresh orphan evidence) and returns the benign rc 3.
: >"$ORCHESTRATOR_CALLS_FILE"
: >"${TMP}/setsid-calls.txt"
: >"$CLAIM_LOCK_CALLS_FILE"
STUB_HOLD_RC=0
hold_rc=0
_dispatch_launch_worker "77780" "owner/repo" "test-dispatch" "Test Issue" \
	"testuser" "$FAKE_REPO" "test prompt" "session-key-hold" "" "{}" || hold_rc=$?
actual_calls=$(tr '\n' ' ' <"$ORCHESTRATOR_CALLS_FILE")
if [[ "$hold_rc" -eq 3 && "$actual_calls" == "hold " && ! -s "${TMP}/setsid-calls.txt" ]]; then
	pass "zero-attempt backoff stops before queued ownership with benign rc=3"
else
	fail "zero-attempt backoff stops before queued ownership with benign rc=3" "rc=$hold_rc calls='$actual_calls'"
fi
if [[ ! -s "$CLAIM_LOCK_CALLS_FILE" ]]; then
	pass "zero-attempt backoff posts no dispatch claim or prelaunch lease"
else
	fail "zero-attempt backoff posts no dispatch claim or prelaunch lease" "claim lock calls: $(cat "$CLAIM_LOCK_CALLS_FILE")"
fi
STUB_HOLD_RC=1

# Worktree-precreation failure must retain only the cross-runner claim.
: >"$LOGFILE"
: >"${TMP}/setsid-calls.txt"
: >"$CLAIM_LOCK_CALLS_FILE"
: >"$ORCHESTRATOR_CALLS_FILE"
STUB_PRECREATE_RC=1
# Reset stats file
printf '{"counters":{}}\n' >"$PULSE_STATS_FILE"

launch_rc=0
_dispatch_launch_worker "77777" "owner/repo" "test-dispatch" "Test Issue" \
	"testuser" "$FAKE_REPO" "test prompt" "session-key-1" "" "{}" || launch_rc=$?

if [[ ! -s "${TMP}/setsid-calls.txt" ]]; then
	pass "dispatch skipped (no setsid) when pre-creation fails"
else
	fail "dispatch skipped (no setsid) when pre-creation fails" "setsid was called"
fi

if [[ "$launch_rc" -eq 2 ]]; then
	pass "dispatch skip returns explicit no-op rc=2"
else
	fail "dispatch skip returns explicit no-op rc=2" "got rc=$launch_rc"
fi

actual_calls=$(tr '\n' ' ' <"$ORCHESTRATOR_CALLS_FILE")
if [[ "$actual_calls" == "hold precreate " ]]; then
	pass "pre-creation failure stops before final gates and queued ownership"
else
	fail "pre-creation failure stops before final gates and queued ownership" "calls='$actual_calls'"
fi

if [[ "${_DLW_LAST_PRE_RUNTIME_FAILURE:-}" == "worktree_precreation_failed" ]] && \
	grep -q "PRE_RUNTIME_FAILURE issue=77777 repo=owner/repo reason=worktree_precreation_failed" "$LOGFILE" 2>/dev/null; then
	pass "pre-runtime failure records issue-correlated worktree reason"
else
	fail "pre-runtime failure records issue-correlated worktree reason" "reason=${_DLW_LAST_PRE_RUNTIME_FAILURE:-unset}; log=$(cat "$LOGFILE")"
fi

if grep -q '^77777$' "$CLAIM_LOCK_CALLS_FILE" 2>/dev/null; then
	pass "pre-creation failure happens after claim lock"
else
	fail "pre-creation failure happens after claim lock" "claim lock not called"
fi

# GH#33026: a live-owner refusal emits one structured hold record and a
# distinct launch-preflight reason instead of the generic infrastructure one.
: >"$ORCHESTRATOR_CALLS_FILE"
: >"${TMP}/setsid-calls.txt"
STUB_PRECREATE_LIVE_OWNER=1
live_owner_rc=0
_dispatch_launch_worker "77784" "owner/repo" "test-dispatch" "Test Issue" \
	"testuser" "$FAKE_REPO" "test prompt" "session-key-live-owner" "" "{}" || live_owner_rc=$?
if [[ "$live_owner_rc" -eq 2 && ! -s "${TMP}/setsid-calls.txt" &&
	"${_DLW_LAST_PRE_RUNTIME_FAILURE:-}" == "worktree_live_owner_refused" ]] &&
	[[ "$(grep -c "WORKTREE_LIVE_OWNER_REFUSED issue=#77784 repo=owner/repo owner_pid=4242 owner_start=Wed_Sep_30_10:00:00_2026 action=hold_until_owner_exits_or_changes worktree=${ORCHESTRATOR_WORKTREE}$" "$LOGFILE")" == 1 ]] &&
	grep -q "PRE_RUNTIME_FAILURE issue=77784 repo=owner/repo reason=worktree_live_owner_refused" "$LOGFILE" &&
	! grep -q "Skipping #77784" "$LOGFILE"; then
	pass "live owner refusal records one classified hold instead of a generic failure"
else
	fail "live owner refusal records one classified hold instead of a generic failure" \
		"rc=$live_owner_rc reason=${_DLW_LAST_PRE_RUNTIME_FAILURE:-unset}"
fi
# Runners must not be penalised: the reason stays out of per-issue fast-fail.
if (
	# shellcheck source=../worker-lifecycle-common.sh
	source "${SCRIPTS_DIR}/worker-lifecycle-common.sh" >/dev/null 2>&1
	_worker_failure_reason_is_launch_preflight "worktree_live_owner_refused" &&
		_worker_failure_reason_is_launch_preflight "worker_launch_rc_2:worktree_live_owner_refused"
); then
	pass "live owner refusal is classified as launch-preflight"
else
	fail "live owner refusal is classified as launch-preflight"
fi
unset STUB_PRECREATE_LIVE_OWNER
STUB_PRECREATE_RC=0

# Final dependency/orphan gate failures likewise stop before queued ownership.
: >"$ORCHESTRATOR_CALLS_FILE"
: >"${TMP}/setsid-calls.txt"
STUB_FINAL_GATES_RC=2
final_gate_rc=0
_dispatch_launch_worker "77781" "owner/repo" "test-dispatch" "Test Issue" \
	"testuser" "$FAKE_REPO" "test prompt" "session-key-final-gate" "" "{}" || final_gate_rc=$?
actual_calls=$(tr '\n' ' ' <"$ORCHESTRATOR_CALLS_FILE")
if [[ "$final_gate_rc" -eq 2 && "$actual_calls" == "hold precreate final-gates " && ! -s "${TMP}/setsid-calls.txt" ]]; then
	pass "final spawn gate failure stops before queued ownership"
else
	fail "final spawn gate failure stops before queued ownership" "rc=$final_gate_rc calls='$actual_calls'"
fi
STUB_FINAL_GATES_RC=0

# An interactive takeover after worktree precreation must stop before queued
# assignment or runtime spawn, without removing the worktree. The issue is
# already frozen before the final ownership guard reads it.
: >"$ORCHESTRATOR_CALLS_FILE"
: >"${TMP}/setsid-calls.txt"
STUB_FINAL_OWNERSHIP_RC=1
ownership_fence_rc=0
_dispatch_launch_worker "77783" "owner/repo" "test-dispatch" "Test Issue" \
	"testuser" "$FAKE_REPO" "test prompt" "session-key-ownership-fence" "" "{}" || ownership_fence_rc=$?
actual_calls=$(tr '\n' ' ' <"$ORCHESTRATOR_CALLS_FILE")
if [[ "$ownership_fence_rc" -eq 2 && "$actual_calls" == "hold precreate final-gates prompt lock ownership-guard " && \
	! -s "${TMP}/setsid-calls.txt" && -d "$ORCHESTRATOR_WORKTREE" ]]; then
	pass "final ownership fence preserves worktree and blocks assignment and spawn"
else
	fail "final ownership fence preserves worktree and blocks assignment and spawn" \
		"rc=$ownership_fence_rc calls='$actual_calls' worktree=$([[ -d "$ORCHESTRATOR_WORKTREE" ]] && printf present || printf missing)"
fi
if [[ "${_DLW_LAST_PRE_RUNTIME_FAILURE:-}" == "final_ownership_fence" ]]; then
	pass "final ownership fence records issue-correlated pre-runtime failure"
else
	fail "final ownership fence records issue-correlated pre-runtime failure" "reason=${_DLW_LAST_PRE_RUNTIME_FAILURE:-unset}"
fi
STUB_FINAL_OWNERSHIP_RC=0

# The successful path publishes ownership and locks only immediately before spawn.
: >"$ORCHESTRATOR_CALLS_FILE"
: >"${TMP}/setsid-calls.txt"
success_rc=0
_dispatch_launch_worker "77782" "owner/repo" "test-dispatch" "Test Issue" \
	"testuser" "$FAKE_REPO" "test prompt" "session-key-success" "" "{}" || success_rc=$?
actual_calls=$(tr '\n' ' ' <"$ORCHESTRATOR_CALLS_FILE")
if [[ "$success_rc" -eq 0 && "$actual_calls" == "hold precreate final-gates prompt lock ownership-guard assign spawn " && -s "${TMP}/setsid-calls.txt" ]]; then
	pass "successful launch acquires queued ownership at final boundary"
else
	fail "successful launch acquires queued ownership at final boundary" "rc=$success_rc calls='$actual_calls'"
fi

test_bounded_prelaunch_handoff() (
	# Keep the real orchestrator, early/late renewal and spawn boundary; only
	# replace GitHub and worktree I/O and advance Bash elapsed time, not sleep.
	_claim_lease_token="fixture-lease"
	local preparation_delay=125 lease_rc=0
	export STUB_RENEW_RC=0
	eval "$(awk '/^_dlw_prepare_opencode_db\(\) \{/,/^}$/ { print }' "${SCRIPTS_DIR}/pulse-dispatch-worker-launch.sh")"
	# Sourcing the launcher replaced the early test stub. Keep the actual
	# renewal path, but do not start a real OpenCode database during this test.
	_dlw_prewarm_opencode_db() { _DLW_PREWARM_DIR=""; return 0; }
	cat >"${TMP}/dispatch-claim-helper.sh" <<'LEASE_STUB'
#!/usr/bin/env bash
if [[ "$1" == transition ]]; then
	[[ -n "${AIDEVOPS_ATTEMPT_ID:-}" && "$AIDEVOPS_ATTEMPT_ID" != unknown ]] || exit 1
	printf 'renew %s\n' "$7" >>"$ORCHESTRATOR_CALLS_FILE"
	if [[ "${STUB_RENEW_RC:-0}" -ne 0 ]]; then
		# Raw helper output must never reach diagnostics (GH#34057).
		printf 'stdout lease=%s\n' "$5"
		printf 'gh: synthetic-lease-secret-fixture lease=%s (HTTP 401)\n' "$5" >&2
		printf 'DISPATCH_LEASE_TRANSITION_DENIED reason=device_mismatch\n' >&2
	fi
	exit "${STUB_RENEW_RC:-0}"
fi
printf 'ownership-guard\n' >>"$ORCHESTRATOR_CALLS_FILE"
exit 0
LEASE_STUB
	_dlw_precreate_worktree() {
		printf 'precreate\n' >>"$ORCHESTRATOR_CALLS_FILE"
		SECONDS=$((SECONDS + preparation_delay))
		_DLW_WORKTREE_PATH="$ORCHESTRATOR_WORKTREE"
		_DLW_WORKTREE_BRANCH="feature/auto-test"
		_DLW_WORKTREE_REUSED=0
		return 0
	}
	local scenario="" first_line="" hold_line=""
	for scenario in slow expired renewal-failed; do
		SECONDS=0 preparation_delay=125 STUB_RENEW_RC=0 lease_rc=0
		[[ "$scenario" != expired ]] || preparation_delay=301
		[[ "$scenario" != renewal-failed ]] || STUB_RENEW_RC=1
		: >"$ORCHESTRATOR_CALLS_FILE"
		: >"${TMP}/setsid-calls.txt"
		LOGFILE="${TMP}/prelaunch-lease-${scenario}.log"
		_dispatch_launch_worker 77782 owner/repo dispatch issue testuser "$FAKE_REPO" prompt issue-77782 "" '{}' || lease_rc=$?
		# GH#36214: the zero-attempt backoff precedes the prelaunch lease; the
		# lease renewal is the first prelaunch-stage action after it.
		{ IFS= read -r hold_line && IFS= read -r first_line; } <"$ORCHESTRATOR_CALLS_FILE"
		[[ "$hold_line" == hold && "$first_line" == renew\ * ]] || return 1
		if [[ "$scenario" == slow ]]; then
			[[ "$lease_rc" == 0 && -s "${TMP}/setsid-calls.txt" ]] || return 1
			[[ "$(grep -c '^renew ' "$ORCHESTRATOR_CALLS_FILE")" == 2 ]] || return 1
			# The later renewal only covers the remaining preparation budget.
			local last_ttl=""
			last_ttl=$(awk '/^renew / { ttl=$2 } END { print ttl }' "$ORCHESTRATOR_CALLS_FILE")
			[[ "$last_ttl" -lt "${first_line#renew }" ]] || return 1
		else
			[[ "$lease_rc" == 2 && ! -s "${TMP}/setsid-calls.txt" ]] || return 1
			! grep -q '^assign$' "$ORCHESTRATOR_CALLS_FILE" || return 1
		fi
		if [[ "$scenario" == renewal-failed ]]; then
			grep -q 'prelaunch lease renewal failed issue=77782 repo=owner/repo session=issue-77782 helper_rc=1 reason=device_mismatch$' \
				"$LOGFILE" || return 1
			grep -q 'PRE_RUNTIME_FAILURE issue=77782 repo=owner/repo reason=prelaunch_lease_failed$' "$LOGFILE" || return 1
			! grep -qF -e "$_claim_lease_token" -e 'synthetic-lease-secret-fixture' -e 'HTTP 401' "$LOGFILE" || return 1
		fi
	done
	return 0
)
if test_bounded_prelaunch_handoff; then
	pass "slow prelaunch is protected early; expired budgets and failed renewals cannot assign/spawn"
else
	fail "bounded prelaunch lease handoff" "inspect renewal and preparation stage ordering"
fi

# =============================================================================
# Worktree-precreation failure observability remains intact
# =============================================================================
local_count=""
if command -v jq &>/dev/null; then
	local_count=$(jq -r '.counters.worktree_precreation_failed_count | length' "$PULSE_STATS_FILE" 2>/dev/null) || local_count="0"
fi
if [[ "$local_count" == "1" ]]; then
	pass "worktree_precreation_failed_count incremented to 1"
else
	fail "worktree_precreation_failed_count incremented to 1" "got count=$local_count (jq available: $(command -v jq &>/dev/null && echo yes || echo no))"
fi

# Verify skip message in log
if grep -q "Skipping #77777.*pre-creation failed" "$LOGFILE" 2>/dev/null; then
	pass "skip-dispatch log message present"
else
	fail "skip-dispatch log message present" "LOGFILE: $(cat "$LOGFILE")"
fi

# =============================================================================
# Test 10: --dir argument no longer contains repo_path fallback
# =============================================================================
# Grep the source file for the old pattern (single quotes intentional — literal search)
# shellcheck disable=SC2016
if grep -q ':-\$repo_path' "${SCRIPTS_DIR}/pulse-dispatch-worker-launch.sh" "${SCRIPTS_DIR}/pulse-dispatch-worker-launch-worktree.sh" 2>/dev/null; then
	fail "--dir fallback removed" "still found ':-\$repo_path' in source"
else
	pass "--dir fallback removed"
fi

# =============================================================================
# Test 11: a worktree deleted after precreation is rejected at launch boundary
# =============================================================================
: >"${TMP}/setsid-calls.txt"
missing_worktree="${TMP}/deleted-after-precreation"
_dlw_nohup_launch "88888" "owner/repo" "Dispatch" "Issue" "issue-88888" \
	"${TMP}/worker.log" "/full-loop test" "$FAKE_REPO" "standard" "" \
	"$missing_worktree" "feature/auto-88888"
launch_rc=$?
if [[ "$launch_rc" -eq 1 && ! -s "${TMP}/setsid-calls.txt" ]] && \
	grep -q "worktree unavailable for #88888" "$LOGFILE"; then
	pass "launch boundary rejects a missing worker worktree before setsid"
else
	fail "launch boundary rejects a missing worker worktree before setsid" "rc=$launch_rc"
fi

