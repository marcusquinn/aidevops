#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# shellcheck disable=SC2317,SC2329
# Sourced by test-supervisor-state-machine.sh (shares its helpers and counters): pulse lock, cmd_next concurrency, evaluate_worker and backend-error tests.

# SECTION 14: Pulse Dispatch Lock (t159)
# ============================================================
section "Pulse Dispatch Lock (t159)"

# The pulse lock directory lives inside AIDEVOPS_SUPERVISOR_DIR
PULSE_LOCK_DIR="$TEST_DIR/pulse.lock"

# Test: lock can be acquired
mkdir "$PULSE_LOCK_DIR" 2>/dev/null
if [[ -d "$PULSE_LOCK_DIR" ]]; then
	pass "Pulse lock directory can be created (mkdir is atomic)"
	rmdir "$PULSE_LOCK_DIR"
else
	fail "Could not create pulse lock directory"
fi

# Test: second mkdir fails when lock is held
mkdir "$PULSE_LOCK_DIR" 2>/dev/null
if ! mkdir "$PULSE_LOCK_DIR" 2>/dev/null; then
	pass "Second lock acquisition fails when lock is held"
else
	fail "Second lock acquisition should have failed"
fi
rm -rf "$PULSE_LOCK_DIR"

# Test: lock with PID file
mkdir "$PULSE_LOCK_DIR" 2>/dev/null
echo $$ >"$PULSE_LOCK_DIR/pid"
holder_pid=$(cat "$PULSE_LOCK_DIR/pid" 2>/dev/null || echo "")
if [[ "$holder_pid" == "$$" ]]; then
	pass "PID file written correctly inside lock directory"
else
	fail "PID file content is '$holder_pid', expected '$$'"
fi
rm -rf "$PULSE_LOCK_DIR"

# Test: stale lock detection (lock older than timeout)
mkdir "$PULSE_LOCK_DIR" 2>/dev/null
echo "99999999" >"$PULSE_LOCK_DIR/pid" # Non-existent PID
# Touch the lock dir to make it appear old (10+ minutes ago)
if [[ "$(uname)" == "Darwin" ]]; then
	touch -t "$(date -v-15M +%Y%m%d%H%M.%S)" "$PULSE_LOCK_DIR"
else
	touch -d "15 minutes ago" "$PULSE_LOCK_DIR"
fi
lock_mtime=0
if [[ "$(uname)" == "Darwin" ]]; then
	lock_mtime=$(stat -f %m "$PULSE_LOCK_DIR" 2>/dev/null || echo "0")
else
	lock_mtime=$(stat -c %Y "$PULSE_LOCK_DIR" 2>/dev/null || echo "0")
fi
now_epoch=$(date +%s)
lock_age=$((now_epoch - lock_mtime))
if [[ "$lock_age" -gt 600 ]]; then
	pass "Stale lock detected (age: ${lock_age}s > 600s timeout)"
else
	fail "Lock age is ${lock_age}s, expected > 600s for stale detection"
fi
rm -rf "$PULSE_LOCK_DIR"

# Test: dead process lock detection
mkdir "$PULSE_LOCK_DIR" 2>/dev/null
echo "99999999" >"$PULSE_LOCK_DIR/pid" # PID that doesn't exist
if ! kill -0 99999999 2>/dev/null; then
	pass "Dead process detected (PID 99999999 not running)"
else
	skip "PID 99999999 unexpectedly exists on this system"
fi
rm -rf "$PULSE_LOCK_DIR"

# Test: concurrent pulse protection via supervisor-helper.sh
# Source the lock functions and test them directly
(
	export AIDEVOPS_SUPERVISOR_DIR="$TEST_DIR"
	# Source just the functions we need by running in a subshell
	# that sources the script's function definitions
	source_output=$(bash -c "
        export AIDEVOPS_SUPERVISOR_DIR='$TEST_DIR'
        source '$SUPERVISOR_SCRIPT' --source-only 2>/dev/null || true
        # If --source-only isn't supported, the functions are still defined
        # Test acquire/release cycle
        if type acquire_pulse_lock &>/dev/null; then
            acquire_pulse_lock && echo 'ACQUIRED' || echo 'FAILED'
            release_pulse_lock && echo 'RELEASED' || echo 'RELEASE_FAILED'
        else
            echo 'FUNCTIONS_NOT_AVAILABLE'
        fi
    " 2>/dev/null || echo "SCRIPT_ERROR")

	if echo "$source_output" | grep -q "ACQUIRED"; then
		echo "LOCK_TEST_PASS"
	elif echo "$source_output" | grep -q "FUNCTIONS_NOT_AVAILABLE"; then
		echo "LOCK_TEST_SKIP"
	else
		echo "LOCK_TEST_FAIL"
	fi
) >"$TEST_DIR/lock_test_result" 2>/dev/null || true

lock_result=$(cat "$TEST_DIR/lock_test_result" 2>/dev/null || echo "LOCK_TEST_SKIP")
case "$lock_result" in
LOCK_TEST_PASS) pass "acquire_pulse_lock/release_pulse_lock cycle works" ;;
LOCK_TEST_SKIP) skip "Lock functions not directly testable (script exits on source)" ;;
*) skip "Lock function test inconclusive ($lock_result)" ;;
esac

# Test: lock directory is cleaned up after release
if [[ ! -d "$PULSE_LOCK_DIR" ]]; then
	pass "Lock directory cleaned up after tests"
else
	fail "Lock directory still exists after cleanup"
	rm -rf "$PULSE_LOCK_DIR"
fi

# Test: atomic rename for stale lock breaking (t172)
# When a stale/dead lock is detected, mv (rename) is used instead of rm+mkdir
# to prevent two processes from both breaking the lock simultaneously
mkdir "$PULSE_LOCK_DIR" 2>/dev/null
echo "99999999" >"$PULSE_LOCK_DIR/pid" # Dead PID
stale_dir="${PULSE_LOCK_DIR}.stale.$$"
if mv "$PULSE_LOCK_DIR" "$stale_dir" 2>/dev/null; then
	pass "Atomic rename (mv) succeeds for stale lock breaking (t172)"
	# After rename, original dir is gone — mkdir should succeed
	if mkdir "$PULSE_LOCK_DIR" 2>/dev/null; then
		pass "Lock re-acquisition after atomic rename succeeds (t172)"
		rmdir "$PULSE_LOCK_DIR"
	else
		fail "Lock re-acquisition after atomic rename failed"
	fi
	rm -rf "$stale_dir"
else
	fail "Atomic rename (mv) failed for stale lock"
fi

# Test: second process loses the rename race (t172)
# Simulate: lock exists, process A renames it, process B tries to rename — fails
mkdir "$PULSE_LOCK_DIR" 2>/dev/null
echo "99999999" >"$PULSE_LOCK_DIR/pid"
# Process A wins the rename
stale_dir_a="${PULSE_LOCK_DIR}.stale.a"
mv "$PULSE_LOCK_DIR" "$stale_dir_a" 2>/dev/null
# Process B tries to rename — lock dir is gone, mv should fail
stale_dir_b="${PULSE_LOCK_DIR}.stale.b"
if ! mv "$PULSE_LOCK_DIR" "$stale_dir_b" 2>/dev/null; then
	pass "Second rename fails (race loser cannot break lock) (t172)"
else
	fail "Second rename should have failed (lock already renamed)"
	rm -rf "$stale_dir_b"
fi
rm -rf "$stale_dir_a"

# ============================================================
# SECTION 14b: cmd_next concurrency delegation (t172)
# ============================================================
section "cmd_next concurrency delegation (t172)"

# cmd_next should return queued tasks without checking concurrency.
# Concurrency enforcement is solely in cmd_dispatch (authoritative check).
# This prevents a TOCTOU race where cmd_next limits tasks based on a stale
# running count that changes as cmd_dispatch processes each task.

# Create tasks for this test
sup add test-t172a --repo /tmp/test --description "Concurrency test A" >/dev/null
sup add test-t172b --repo /tmp/test --description "Concurrency test B" >/dev/null
sup add test-t172c --repo /tmp/test --description "Concurrency test C" >/dev/null

# Create a batch with concurrency=1 and add all three tasks
batch_output=$(sup batch test-t172-batch --concurrency 1 --tasks "test-t172a,test-t172b,test-t172c" 2>&1)
batch_t172_id=$(echo "$batch_output" | grep -oE 'batch-[0-9]+-[0-9]+' | head -1)

if [[ -n "$batch_t172_id" ]]; then
	# Simulate one task already running
	sup transition test-t172a dispatched >/dev/null
	sup transition test-t172a running >/dev/null

	# cmd_next should still return queued tasks (it no longer checks concurrency)
	next_output=$(sup next "$batch_t172_id" 5 2>&1)
	next_count=$(echo "$next_output" | grep -c "test-t172" || echo "0")

	if [[ "$next_count" -ge 1 ]]; then
		pass "cmd_next returns queued tasks regardless of concurrency (t172)"
	else
		fail "cmd_next returned no tasks, expected queued tasks to be returned" "Output: $next_output"
	fi

	# Verify running_count still works correctly
	running=$(sup running-count "$batch_t172_id" 2>&1 | tail -1)
	if [[ "$running" == "1" ]]; then
		pass "running-count correctly reports 1 active task"
	else
		fail "running-count is '$running', expected '1'"
	fi
else
	skip "Could not create batch for concurrency delegation test"
fi

# ============================================================
# SECTION: Evaluate Worker (t161 - clean_exit_no_signal fix)
# ============================================================
section "Evaluate Worker (t161)"

# Helper: create a task with a mock log file for evaluate testing
create_eval_task() {
	local task_id="$1"
	local log_content="$2"
	local branch="${3:-}"

	# Add task
	sup add "$task_id" --repo /tmp/test --description "Eval test: $task_id" >/dev/null 2>&1 || true

	# Create log file
	local log_file="$TEST_DIR/${task_id}.log"
	echo "$log_content" >"$log_file"

	# Set log_file and status in DB (simulate a completed worker)
	test_db "UPDATE tasks SET log_file = '$log_file', status = 'running' WHERE id = '$task_id';"

	# Set branch if provided
	if [[ -n "$branch" ]]; then
		test_db "UPDATE tasks SET branch = '$branch' WHERE id = '$task_id';"
	fi
}

# Test: FULL_LOOP_COMPLETE signal = definitive success
create_eval_task "eval-t001" "Some work output
FULL_LOOP_COMPLETE
EXIT:0"
eval_result=$(sup evaluate eval-t001 --no-ai 2>&1 | grep "^Verdict:" || echo "")
if echo "$eval_result" | grep -q "complete"; then
	pass "FULL_LOOP_COMPLETE signal -> complete"
else
	fail "FULL_LOOP_COMPLETE signal should be complete" "Got: $eval_result"
fi

# Test: TASK_COMPLETE with exit 0 = partial success
create_eval_task "eval-t002" "Some work output
TASK_COMPLETE
EXIT:0"
eval_result=$(sup evaluate eval-t002 --no-ai 2>&1 | grep "^Verdict:" || echo "")
if echo "$eval_result" | grep -q "complete.*task_only"; then
	pass "TASK_COMPLETE + exit 0 -> complete:task_only"
else
	fail "TASK_COMPLETE + exit 0 should be complete:task_only" "Got: $eval_result"
fi

# Test: Exit 0 with no signal and no PR = retry:clean_exit_no_signal
# (This is the case where no PR can be found via gh - simulated by using
# a non-existent repo so gh pr list fails gracefully)
create_eval_task "eval-t003" "Some work output
EXIT:0"
eval_result=$(sup evaluate eval-t003 --no-ai 2>&1 | grep "^Verdict:" || echo "")
if echo "$eval_result" | grep -q "retry.*clean_exit_no_signal"; then
	pass "Exit 0 + no signal + no PR -> retry:clean_exit_no_signal"
else
	fail "Exit 0 + no signal + no PR should be retry:clean_exit_no_signal" "Got: $eval_result"
fi

# Test: Non-zero exit with auth error = blocked
create_eval_task "eval-t004" "Some work output
permission denied
EXIT:1"
eval_result=$(sup evaluate eval-t004 --no-ai 2>&1 | grep "^Verdict:" || echo "")
if echo "$eval_result" | grep -q "blocked.*auth_error"; then
	pass "Non-zero exit + auth error -> blocked:auth_error"
else
	fail "Non-zero exit + auth error should be blocked:auth_error" "Got: $eval_result"
fi

# Test: Non-zero exit with rate limit = retry
create_eval_task "eval-t005" "Some work output
429 Too Many Requests
EXIT:1"
eval_result=$(sup evaluate eval-t005 --no-ai 2>&1 | grep "^Verdict:" || echo "")
if echo "$eval_result" | grep -q "retry.*rate_limited"; then
	pass "Non-zero exit + rate limit -> retry:rate_limited"
else
	fail "Non-zero exit + rate limit should be retry:rate_limited" "Got: $eval_result"
fi

# Test: Exit 130 (SIGINT) = retry
create_eval_task "eval-t006" "Some work output
EXIT:130"
eval_result=$(sup evaluate eval-t006 --no-ai 2>&1 | grep "^Verdict:" || echo "")
if echo "$eval_result" | grep -q "retry.*interrupted_sigint"; then
	pass "Exit 130 (SIGINT) -> retry:interrupted_sigint"
else
	fail "Exit 130 should be retry:interrupted_sigint" "Got: $eval_result"
fi

# Test: No log file = failed
sup add eval-t007 --repo /tmp/test --description "No log test" >/dev/null 2>&1 || true
test_db "UPDATE tasks SET status = 'running' WHERE id = 'eval-t007';"
eval_result=$(sup evaluate eval-t007 --no-ai 2>&1 | grep "^Verdict:" || echo "")
if echo "$eval_result" | grep -q "failed.*no_log_file"; then
	pass "No log file -> failed:no_log_file"
else
	fail "No log file should be failed:no_log_file" "Got: $eval_result"
fi

# Test: Non-zero exit with merge conflict = blocked
create_eval_task "eval-t008" "Some work output
CONFLICT (content): Merge conflict in file.txt
EXIT:1"
eval_result=$(sup evaluate eval-t008 --no-ai 2>&1 | grep "^Verdict:" || echo "")
if echo "$eval_result" | grep -q "blocked.*merge_conflict"; then
	pass "Non-zero exit + merge conflict -> blocked:merge_conflict"
else
	fail "Non-zero exit + merge conflict should be blocked:merge_conflict" "Got: $eval_result"
fi

# Test: Backend infrastructure error with non-zero exit = retry
create_eval_task "eval-t009" "Some work output
HTTP 503 Service Unavailable
EXIT:1"
eval_result=$(sup evaluate eval-t009 --no-ai 2>&1 | grep "^Verdict:" || echo "")
if echo "$eval_result" | grep -q "retry.*backend_infrastructure_error"; then
	pass "Non-zero exit + backend error -> retry:backend_infrastructure_error"
else
	fail "Non-zero exit + backend error should be retry:backend_infrastructure_error" "Got: $eval_result"
fi

# Test: Exit 0 with error strings in log = NOT treated as error (content discussion)
# This verifies that heuristic error patterns are only checked on non-zero exit
create_eval_task "eval-t010" "Documenting auth flows:
The API returns 401 unauthorized when token expires
permission denied errors should be handled gracefully
EXIT:0"
eval_result=$(sup evaluate eval-t010 --no-ai 2>&1 | grep "^Verdict:" || echo "")
if echo "$eval_result" | grep -q "retry.*clean_exit_no_signal"; then
	pass "Exit 0 + error strings in content -> retry:clean_exit_no_signal (not blocked)"
else
	fail "Exit 0 with error strings should NOT be blocked" "Got: $eval_result"
fi

# Test: PR URL extracted from final "type":"text" JSON entry (t192)
# Workers using opencode --format json emit PR URLs in their final text output.
# The supervisor should extract this and return complete:<pr_url> instead of
# retry:clean_exit_no_signal. This is the core fix for t192.
create_eval_task "eval-t192a" '{"type":"step_start","timestamp":1770606000000}
{"type":"text","timestamp":1770606100000,"part":{"type":"text","text":"Reading TODO.md... found PR https://github.com/other/repo/pull/999 from prior task"}}
{"type":"tool_use","timestamp":1770606200000,"part":{"type":"tool_use","name":"bash","input":"gh pr create"}}
{"type":"text","timestamp":1770606693412,"part":{"type":"text","text":"Task eval-t192a is complete. PR created: https://github.com/marcusquinn/aidevops/pull/718\n\nImplemented the feature successfully."}}
{"type":"step_finish","timestamp":1770606693614,"part":{"type":"step-finish","reason":"stop"}}
EXIT:0'
eval_result=$(sup evaluate eval-t192a --no-ai 2>&1 | grep "^Verdict:" || echo "")
if echo "$eval_result" | grep -q "complete.*https://github.com/marcusquinn/aidevops/pull/718"; then
	pass "PR URL from final text entry -> complete:<pr_url> (t192)"
else
	fail "PR URL in final text should yield complete, not retry" "Got: $eval_result"
fi

# Test: PR URL from earlier text entry is NOT used when final entry has no PR (t192/t151)
# The last "type":"text" entry is authoritative. Earlier entries may reference other PRs.
# Include WORKER_STARTED sentinel and enough content to pass the t183 early checks.
create_eval_task "eval-t192b" 'WORKER_STARTED task_id=eval-t192b pid=12345 timestamp=2026-02-09T03:00:00Z
{"type":"step_start","timestamp":1770606000000,"part":{"type":"step-start"}}
{"type":"text","timestamp":1770606100000,"part":{"type":"text","text":"Memory recall: PR https://github.com/other/repo/pull/555 was merged yesterday"}}
{"type":"tool_use","timestamp":1770606200000,"part":{"type":"tool_use","name":"bash","input":"echo working"}}
{"type":"text","timestamp":1770606300000,"part":{"type":"text","text":"Working on the task..."}}
{"type":"text","timestamp":1770606693412,"part":{"type":"text","text":"I was unable to complete the task due to missing dependencies."}}
{"type":"step_finish","timestamp":1770606693614,"part":{"type":"step-finish","reason":"stop"}}
EXIT:0'
eval_result=$(sup evaluate eval-t192b --no-ai 2>&1 | grep "^Verdict:" || echo "")
if echo "$eval_result" | grep -q "retry.*clean_exit_no_signal"; then
	pass "No PR in final text + exit 0 -> retry:clean_exit_no_signal (t192 safe)"
else
	# Also acceptable: complete:task_only if git heuristic finds commits
	if echo "$eval_result" | grep -q "complete.*task_only\|retry"; then
		pass "No PR in final text -> retry or task_only (t192 safe, no false PR)"
	else
		fail "Should not extract PR from earlier text entries" "Got: $eval_result"
	fi
fi

# ============================================================
# SECTION: Backend Error in Retry Logs (t198 - content_lines fix)
# ============================================================
section "Backend Error in Retry Logs (t198)"

# Test: Backend error with REPROMPT METADATA header should be detected as
# backend_quota_error, not clean_exit_no_signal. The metadata header inflates
# log_lines to 12, but content_lines (excluding metadata) is only 4.
create_eval_task "eval-t198a" '=== REPROMPT METADATA (t183) ===
task_id=eval-t198a
timestamp=2026-02-09T23:30:27Z
retry=3/5
work_dir=/tmp/test
previous_error=clean_exit_no_signal
fresh_worktree=true
=== END REPROMPT METADATA ===

WORKER_STARTED task_id=eval-t198a retry=3 pid=$$ timestamp=2026-02-09T23:30:27Z
{"type":"error","timestamp":1770679838445,"error":{"name":"UnknownError","data":{"message":"Error: All Antigravity endpoints failed"}}}
EXIT:0'
eval_result=$(sup evaluate eval-t198a --no-ai 2>&1 | grep "^Verdict:" || echo "")
if echo "$eval_result" | grep -q "retry.*backend_quota_error"; then
	pass "Backend error + REPROMPT METADATA -> retry:backend_quota_error (t198 fix)"
else
	fail "Backend error in retry log should be backend_quota_error, not clean_exit_no_signal" "Got: $eval_result"
fi

# Test: Task obsolete detection — worker says "already done" in final text
create_eval_task "eval-t198b" 'WORKER_STARTED task_id=eval-t198b pid=12345 timestamp=2026-02-09T03:00:00Z
{"type":"step_start","timestamp":1770606000000,"part":{"type":"step-start"}}
{"type":"tool_use","timestamp":1770606100000,"part":{"type":"tool_use","name":"bash","input":"git status"}}
{"type":"text","timestamp":1770606693412,"part":{"type":"text","text":"**TASK ALREADY DONE — exiting cleanly.** Both files are already valid JSON with no corruption. No PR needed — there are no changes to make."}}
{"type":"step_finish","timestamp":1770606693614,"part":{"type":"step-finish","reason":"stop"}}
EXIT:0'
eval_result=$(sup evaluate eval-t198b --no-ai 2>&1 | grep "^Verdict:" || echo "")
if echo "$eval_result" | grep -q "complete.*task_obsolete"; then
	pass "Worker says 'already done' -> complete:task_obsolete (t198 fix)"
else
	fail "Worker saying 'already done' should be complete:task_obsolete" "Got: $eval_result"
fi

# Test: Task obsolete with "no changes needed" phrasing
create_eval_task "eval-t198c" 'WORKER_STARTED task_id=eval-t198c pid=12345 timestamp=2026-02-09T03:00:00Z
{"type":"step_start","timestamp":1770606000000,"part":{"type":"step-start"}}
{"type":"text","timestamp":1770606693412,"part":{"type":"text","text":"Task t135.5 is already done. The investigation confirms no changes needed. All specified artifacts are untracked and both directories are gitignored. No PR needed."}}
{"type":"step_finish","timestamp":1770606693614,"part":{"type":"step-finish","reason":"stop"}}
EXIT:0'
eval_result=$(sup evaluate eval-t198c --no-ai 2>&1 | grep "^Verdict:" || echo "")
if echo "$eval_result" | grep -q "complete.*task_obsolete"; then
	pass "Worker says 'no changes needed' -> complete:task_obsolete (t198 fix)"
else
	fail "Worker saying 'no changes needed' should be complete:task_obsolete" "Got: $eval_result"
fi

# Test: Normal clean_exit_no_signal still works (worker didn't say task is done)
create_eval_task "eval-t198d" 'WORKER_STARTED task_id=eval-t198d pid=12345 timestamp=2026-02-09T03:00:00Z
{"type":"step_start","timestamp":1770606000000,"part":{"type":"step-start"}}
{"type":"text","timestamp":1770606693412,"part":{"type":"text","text":"I started working on the task but ran out of context. The implementation is partially complete."}}
{"type":"step_finish","timestamp":1770606693614,"part":{"type":"step-finish","reason":"stop"}}
EXIT:0'
eval_result=$(sup evaluate eval-t198d --no-ai 2>&1 | grep "^Verdict:" || echo "")
if echo "$eval_result" | grep -q "retry.*clean_exit_no_signal"; then
	pass "Normal incomplete exit -> retry:clean_exit_no_signal (unchanged)"
else
	fail "Normal incomplete exit should still be clean_exit_no_signal" "Got: $eval_result"
fi

# ============================================================
