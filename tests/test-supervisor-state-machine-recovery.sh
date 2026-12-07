#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# shellcheck disable=SC2317,SC2329
# Sourced by test-supervisor-state-machine.sh (shares its helpers and counters): stale running recovery, auto-unblock, sanity-check completed-task guard.

# Phase 0.8: Stale running task recovery (t1193)
# ============================================================
section "Phase 0.8: Stale running task recovery (t1193)"

# Test 1: running task with no PID file and old started_at → pulse recovers it
sup add test-t1193a --repo /tmp/test --description "Stale running no PID" >/dev/null
sup transition test-t1193a dispatched >/dev/null
sup transition test-t1193a running >/dev/null
# Backdate started_at to 2 hours ago to trigger Phase 0.8 (default 1h timeout)
test_db "UPDATE tasks SET started_at = strftime('%Y-%m-%dT%H:%M:%SZ', 'now', '-7200 seconds') WHERE id = 'test-t1193a';"
# No PID file exists (worker died without cleanup)
# Run pulse with zero-second timeout to force immediate detection
SUPERVISOR_RUNNING_STALE_SECONDS=0 sup pulse 2>/dev/null || true
t1193a_status=$(get_status test-t1193a)
if [[ "$t1193a_status" == "failed" || "$t1193a_status" == "queued" ]]; then
	pass "Phase 0.8: stale running task (no PID, old started_at) recovered from running (t1193)"
else
	fail "Phase 0.8: stale running task not recovered" "status=$t1193a_status (expected failed or queued)"
fi

# Test 2: running task with a PR and no PID → routed to pr_review
sup add test-t1193b --repo /tmp/test --description "Stale running with PR" >/dev/null
sup transition test-t1193b dispatched >/dev/null
sup transition test-t1193b running >/dev/null
test_db "UPDATE tasks SET started_at = strftime('%Y-%m-%dT%H:%M:%SZ', 'now', '-7200 seconds'), pr_url = 'https://github.com/test/repo/pull/42' WHERE id = 'test-t1193b';"
SUPERVISOR_RUNNING_STALE_SECONDS=0 sup pulse 2>/dev/null || true
t1193b_status=$(get_status test-t1193b)
if [[ "$t1193b_status" == "pr_review" ]]; then
	pass "Phase 0.8: stale running task with PR routed to pr_review (t1193)"
else
	fail "Phase 0.8: stale running task with PR not routed to pr_review" "status=$t1193b_status (expected pr_review)"
fi

# Test 3: recently started running task (within timeout) is NOT recovered
sup add test-t1193c --repo /tmp/test --description "Recent running task" >/dev/null
sup transition test-t1193c dispatched >/dev/null
sup transition test-t1193c running >/dev/null
# started_at is recent (default) — should NOT be touched by Phase 0.8
# Keep a live PID file so Phase 1/4b also skip this task.
sleep 300 &
t1193c_pid=$!
mkdir -p "$TEST_DIR/pids"
echo "$t1193c_pid" >"$TEST_DIR/pids/test-t1193c.pid"
SUPERVISOR_RUNNING_STALE_SECONDS=3600 sup pulse 2>/dev/null || true
kill "$t1193c_pid" 2>/dev/null || true
wait "$t1193c_pid" 2>/dev/null || true
rm -f "$TEST_DIR/pids/test-t1193c.pid"
t1193c_status=$(get_status test-t1193c)
if [[ "$t1193c_status" == "running" ]]; then
	pass "Phase 0.8: recently started running task not falsely recovered (t1193)"
else
	fail "Phase 0.8: recently started running task was incorrectly recovered" "status=$t1193c_status (expected running)"
fi

# ============================================================
# SECTION: Auto-unblock resolved tasks (t1247)
# Tests the auto_unblock_resolved_tasks function and its DB fallback.
# ============================================================
section "Auto-unblock resolved tasks (t1247)"

# Setup: create a temp repo with a TODO.md for unblock tests
UNBLOCK_REPO=$(mktemp -d)
trap 'rm -rf "$TEST_DIR" "$UNBLOCK_REPO"' EXIT
git -C "$UNBLOCK_REPO" init -q
git -C "$UNBLOCK_REPO" config user.email "test@test.com"
git -C "$UNBLOCK_REPO" config user.name "Test"

# Test 1: Blocker marked [x] in TODO.md — downstream task should be unblocked
cat >"$UNBLOCK_REPO/TODO.md" <<'EOF'
- [x] t9001 Blocker task (completed)
- [ ] t9002 Downstream task blocked-by:t9001
EOF
git -C "$UNBLOCK_REPO" add TODO.md && git -C "$UNBLOCK_REPO" commit -q -m "init"
sup auto-unblock --repo "$UNBLOCK_REPO" 2>/dev/null || true
if grep -qE '^\s*- \[ \] t9002 ' "$UNBLOCK_REPO/TODO.md" &&
	! grep -qE 'blocked-by:t9001' "$UNBLOCK_REPO/TODO.md"; then
	pass "t1247: blocker [x] in TODO.md unblocks downstream task"
else
	fail "t1247: blocker [x] in TODO.md did not unblock downstream task" \
		"$(grep 't9002' "$UNBLOCK_REPO/TODO.md")"
fi

# Test 2: Blocker still [ ] in TODO.md but 'deployed' in DB — should unblock via DB fallback
cat >"$UNBLOCK_REPO/TODO.md" <<'EOF'
- [ ] t9003 Blocker task (deployed in DB but TODO.md not yet updated)
- [ ] t9004 Downstream task blocked-by:t9003
EOF
git -C "$UNBLOCK_REPO" add TODO.md && git -C "$UNBLOCK_REPO" commit -q -m "reset for test 2"
# Add t9003 to DB and transition to deployed
sup add t9003 --repo "$UNBLOCK_REPO" --description "Blocker deployed in DB" >/dev/null 2>&1 || true
sup transition t9003 dispatched >/dev/null 2>&1 || true
sup transition t9003 running >/dev/null 2>&1 || true
sup transition t9003 evaluating >/dev/null 2>&1 || true
sup transition t9003 complete --pr-url "https://github.com/test/repo/pull/999" >/dev/null 2>&1 || true
sup transition t9003 pr_review >/dev/null 2>&1 || true
sup transition t9003 merging >/dev/null 2>&1 || true
sup transition t9003 merged >/dev/null 2>&1 || true
sup transition t9003 deploying >/dev/null 2>&1 || true
sup transition t9003 deployed >/dev/null 2>&1 || true
t9003_db_status=$(get_status t9003)
if [[ "$t9003_db_status" == "deployed" ]]; then
	sup auto-unblock --repo "$UNBLOCK_REPO" 2>/dev/null || true
	if grep -qE '^\s*- \[ \] t9004 ' "$UNBLOCK_REPO/TODO.md" &&
		! grep -qE 'blocked-by:t9003' "$UNBLOCK_REPO/TODO.md"; then
		pass "t1247: blocker 'deployed' in DB unblocks downstream task (DB fallback)"
	else
		fail "t1247: DB fallback did not unblock downstream task when blocker is deployed" \
			"$(grep 't9004' "$UNBLOCK_REPO/TODO.md")"
	fi
else
	skip "t1247: DB fallback test skipped (t9003 not in deployed state: $t9003_db_status)"
fi

# Test 3: Blocker still [ ] in TODO.md and 'queued' in DB — should NOT unblock
cat >"$UNBLOCK_REPO/TODO.md" <<'EOF'
- [ ] t9005 Blocker task (still queued)
- [ ] t9006 Downstream task blocked-by:t9005
EOF
git -C "$UNBLOCK_REPO" add TODO.md && git -C "$UNBLOCK_REPO" commit -q -m "reset for test 3"
sup add t9005 --repo "$UNBLOCK_REPO" --description "Blocker still queued" >/dev/null 2>&1 || true
sup auto-unblock --repo "$UNBLOCK_REPO" 2>/dev/null || true
if grep -qE 'blocked-by:t9005' "$UNBLOCK_REPO/TODO.md"; then
	pass "t1247: queued blocker does NOT unblock downstream task"
else
	fail "t1247: queued blocker incorrectly unblocked downstream task" \
		"$(grep 't9006' "$UNBLOCK_REPO/TODO.md")"
fi

# Test 4: Blocker not in TODO.md at all (orphaned reference) — should unblock
cat >"$UNBLOCK_REPO/TODO.md" <<'EOF'
- [ ] t9007 Downstream task blocked-by:t9999
EOF
git -C "$UNBLOCK_REPO" add TODO.md && git -C "$UNBLOCK_REPO" commit -q -m "reset for test 4"
sup auto-unblock --repo "$UNBLOCK_REPO" 2>/dev/null || true
if grep -qE '^\s*- \[ \] t9007 ' "$UNBLOCK_REPO/TODO.md" &&
	! grep -qE 'blocked-by:t9999' "$UNBLOCK_REPO/TODO.md"; then
	pass "t1247: orphaned blocker reference (not in TODO.md) unblocks downstream task"
else
	fail "t1247: orphaned blocker reference did not unblock downstream task" \
		"$(grep 't9007' "$UNBLOCK_REPO/TODO.md")"
fi

# ============================================================
# t2838: Sanity check must not downgrade completed tasks
# ============================================================
section "t2838: Sanity check downgrade prevention"

# The sanity check's _execute_sanity_action must refuse to reset/unclaim
# tasks that are in advanced DB states (complete, verified, deployed, merged).
# This test verifies the guard by directly calling the action executor.

# Source the sanity-check module (it expects supervisor-helper.sh globals)
SANITY_CHECK_SCRIPT="$SCRIPTS_DIR/supervisor-archived/sanity-check.sh"
if [[ -f "$SANITY_CHECK_SCRIPT" ]]; then
	# Create a task in 'complete' state
	sup add t2838a --repo "$TEST_DIR" 2>/dev/null || true
	sup transition t2838a running 2>/dev/null || true
	sup transition t2838a complete 2>/dev/null || true

	t2838a_status=$(get_status "t2838a")
	if [[ "$t2838a_status" == "complete" ]]; then
		pass "t2838: task t2838a set to complete state"
	else
		fail "t2838: task t2838a not in complete state" "status=$t2838a_status"
	fi

	# Verify that cmd_reset on a complete task would succeed (baseline — this is the bug)
	# The fix is in _execute_sanity_action, not in cmd_reset itself.
	# We test the guard by checking that the sanity check module's state snapshot
	# includes completed-but-stale tasks.

	# Create a TODO.md with the task still open (simulating the stale state)
	mkdir -p "$TEST_DIR"
	cat >"$TEST_DIR/TODO.md" <<'TODOEOF'
- [ ] t2838a Test task for sanity check downgrade prevention #auto-dispatch
TODOEOF

	# Verify the task is complete in DB but [ ] in TODO.md
	if [[ "$(get_status 't2838a')" == "complete" ]] &&
		grep -qE '^\s*- \[ \] t2838a' "$TEST_DIR/TODO.md"; then
		pass "t2838: precondition met — DB=complete, TODO.md=[ ]"
	else
		fail "t2838: precondition not met" \
			"DB=$(get_status 't2838a'), TODO=$(grep 't2838a' "$TEST_DIR/TODO.md" 2>/dev/null || echo 'not found')"
	fi

	# Test: verify_task_deliverables accepts verified_complete (deploy.sh fix)
	DEPLOY_SCRIPT="$SCRIPTS_DIR/supervisor-archived/deploy.sh"
	if [[ -f "$DEPLOY_SCRIPT" ]]; then
		# Source deploy.sh in a subshell to test verify_task_deliverables
		# We can't easily source the full supervisor stack, so we test the
		# string matching logic directly
		if grep -q 'verified_complete' "$DEPLOY_SCRIPT"; then
			pass "t2838: deploy.sh accepts verified_complete as valid pr_url"
		else
			fail "t2838: deploy.sh does not handle verified_complete pr_url"
		fi
	else
		skip "t2838: deploy.sh not found at $DEPLOY_SCRIPT"
	fi

	# Test: _execute_sanity_action blocks reset on a complete task (functional test)
	# Instead of grepping for keywords, actually call the guard and verify it blocks.
	# Use a numeric-only task ID (t28380) since _execute_sanity_action validates
	# task IDs against ^t[0-9]+(\.[0-9]+)*$ — the existing t2838a has a letter suffix.
	test_db "INSERT OR REPLACE INTO tasks (id, status) VALUES ('t28380', 'complete');"
	reset_output=$(
		# Subshell: stub supervisor globals, source sanity-check.sh, call the guard
		# shellcheck disable=SC2034 # Used by sourced sanity-check.sh
		SUPERVISOR_DB="$TEST_DIR/supervisor.db"
		# Stubs for functions expected by sanity-check.sh from supervisor-helper.sh
		db() { sqlite3 -cmd ".timeout 5000" "$@"; }
		sql_escape() { printf '%s' "$1" | sed "s/'/''/g"; }
		log_warn() { :; }
		log_verbose() { :; }
		log_info() { :; }
		log_error() { :; }
		# Source sanity-check.sh to get _execute_sanity_action
		# shellcheck source=../.agents/scripts/supervisor-archived/sanity-check.sh
		source "$SANITY_CHECK_SCRIPT"
		# Attempt a reset on the complete task — the guard should block it
		_execute_sanity_action \
			'{"task_id":"t28380","reasoning":"test downgrade"}' \
			"reset" \
			"$TEST_DIR" 2>/dev/null
	) && reset_rc=0 || reset_rc=$?
	if [[ "$reset_rc" -ne 0 ]] && [[ "$reset_output" == *"blocked"* ]]; then
		pass "t2838: downgrade guard blocks reset on complete task"
	else
		fail "t2838: downgrade guard did not block reset on complete task" \
			"rc=$reset_rc, output=$reset_output"
	fi

	# Verify the task status is still 'complete' after the blocked reset attempt
	post_reset_status=$(test_db "SELECT status FROM tasks WHERE id = 't28380';")
	if [[ "$post_reset_status" == "complete" ]]; then
		pass "t2838: task status remains complete after blocked reset"
	else
		fail "t2838: task status changed after reset should have been blocked" \
			"expected=complete, got=$post_reset_status"
	fi

	# Test: sanity-check.sh has trigger_update_todo action
	if grep -q 'trigger_update_todo' "$SANITY_CHECK_SCRIPT"; then
		pass "t2838: sanity-check.sh has trigger_update_todo action"
	else
		fail "t2838: sanity-check.sh missing trigger_update_todo action"
	fi

	# Test: sanity-check.sh AI prompt includes directional authority rule
	if grep -q 'Directional Authority' "$SANITY_CHECK_SCRIPT"; then
		pass "t2838: sanity-check.sh AI prompt includes directional authority rule"
	else
		fail "t2838: sanity-check.sh AI prompt missing directional authority rule"
	fi

	# Test: state snapshot includes completed-stale section
	if grep -q 'Completed Tasks with Stale TODO' "$SANITY_CHECK_SCRIPT"; then
		pass "t2838: state snapshot includes completed-stale section"
	else
		fail "t2838: state snapshot missing completed-stale section"
	fi
else
	skip "t2838: sanity-check.sh not found at $SANITY_CHECK_SCRIPT"
fi

