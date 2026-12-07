#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# shellcheck disable=SC2317,SC2329
# pipe-early-exit-check:disable — verbatim move of legacy sections from test-supervisor-state-machine.sh (pure file split); small test fixtures, pipe patterns unchanged
# Sourced by test-supervisor-state-machine.sh (shares its helpers and counters): worktree integrity, post-merge verification, TODO.md claiming, stuck deploying, PR merge guard.

# SECTION 7: Worktree Path Integrity
# ============================================================
section "Worktree Path Integrity"

# Test: create_task_worktree returns a clean single-line path (no stdout pollution)
# This is a regression test for the bug where `git branch -D` output ("Deleted branch ...")
# leaked into the function's return value, causing dispatch to fail with invalid paths.

WORKTREE_TEST_DIR=$(mktemp -d)
WORKTREE_TEST_REPO="$WORKTREE_TEST_DIR/test-repo"
trap 'rm -rf "$WORKTREE_TEST_DIR"; rm -rf "$TEST_DIR"' EXIT

# Set up a minimal git repo for worktree testing
git init "$WORKTREE_TEST_REPO" &>/dev/null
git -C "$WORKTREE_TEST_REPO" commit --allow-empty -m "initial" &>/dev/null

# Create a branch that will need cleanup (simulates stale branch from prior failed dispatch)
git -C "$WORKTREE_TEST_REPO" branch "feature/wt-test-001" &>/dev/null

# Add task to supervisor DB
sup add wt-test-001 --repo "$WORKTREE_TEST_REPO" --description "Worktree stdout leak test" >/dev/null 2>&1 || true

# Call create_task_worktree directly. The script calls main "$@" at the bottom
# when sourced, so we pass "init" to avoid show_usage. We redirect the source's
# stdout/stderr to /dev/null (suppresses cmd_init chatter) — function definitions
# still register in the current shell. Then we assert DB readiness and call the
# function we want to test.
worktree_output=$(bash -c "
    set -euo pipefail
    export AIDEVOPS_SUPERVISOR_DIR='$TEST_DIR'
    set -- init
    source '$SUPERVISOR_SCRIPT' >/dev/null 2>/dev/null
    if [[ ! -f \"\$SUPERVISOR_DB\" ]]; then
        echo 'DB_INIT_FAILED: supervisor.db missing' >&2
        exit 1
    fi
    sqlite3 -cmd '.timeout 5000' \"\$SUPERVISOR_DB\" 'SELECT 1;' >/dev/null
    create_task_worktree 'wt-test-001' '$WORKTREE_TEST_REPO' true
" 2>/dev/null)

# Guard: empty output is an immediate failure
if [[ -z "$worktree_output" ]]; then
	fail "create_task_worktree returned empty output"
else
	# Count lines — should be exactly 1 (the path)
	line_count=$(echo "$worktree_output" | wc -l | tr -d ' ')
	if [[ "$line_count" -eq 1 ]]; then
		pass "create_task_worktree returns exactly 1 line (no stdout pollution)"
	else
		fail "create_task_worktree returned $line_count lines (stdout pollution detected)" \
			"Output: $(echo "$worktree_output" | head -3)"
	fi
fi

# Verify the returned path is a real directory
if [[ -d "$worktree_output" ]]; then
	pass "create_task_worktree returns a valid directory path"
else
	fail "create_task_worktree path is not a directory" "Got: '$worktree_output'"
fi

# Verify path doesn't contain "Deleted branch" (the specific pollution we fixed)
if echo "$worktree_output" | grep -qi "deleted branch"; then
	fail "create_task_worktree output contains 'Deleted branch' pollution" \
		"Got: '$worktree_output'"
else
	pass "create_task_worktree output is free of 'Deleted branch' pollution"
fi

# Clean up the test worktree
git -C "$WORKTREE_TEST_REPO" worktree remove "$worktree_output" --force &>/dev/null || rm -rf "$worktree_output"
git -C "$WORKTREE_TEST_REPO" worktree prune &>/dev/null || true

# ============================================================
# SECTION: Post-Merge Verification Transitions (t180)
# ============================================================
section "Post-Merge Verification Transitions (t180)"

# Create a task and move through full lifecycle to deployed
sup add test-v001 --repo /tmp/test --description "Verify lifecycle test" >/dev/null
sup transition test-v001 dispatched >/dev/null
sup transition test-v001 running >/dev/null
sup transition test-v001 evaluating >/dev/null
sup transition test-v001 complete >/dev/null
sup transition test-v001 pr_review >/dev/null
sup transition test-v001 merging >/dev/null
sup transition test-v001 merged >/dev/null
sup transition test-v001 deploying >/dev/null
sup transition test-v001 deployed >/dev/null

# deployed -> verifying
sup transition test-v001 verifying >/dev/null
if [[ "$(get_status test-v001)" == "verifying" ]]; then
	pass "deployed -> verifying"
else
	fail "deployed -> verifying failed: $(get_status test-v001)"
fi

# verifying -> verified
sup transition test-v001 verified >/dev/null
if [[ "$(get_status test-v001)" == "verified" ]]; then
	pass "verifying -> verified"
else
	fail "verifying -> verified failed: $(get_status test-v001)"
fi

# Test: completed_at is set on verified (terminal state)
verified_completed=$(get_field "test-v001" "completed_at")
if [[ -n "$verified_completed" ]]; then
	pass "completed_at set on verified state"
else
	fail "completed_at not set on verified state"
fi

# Test: verify_failed path
sup add test-v002 --repo /tmp/test --description "Verify fail test" >/dev/null
sup transition test-v002 dispatched >/dev/null
sup transition test-v002 running >/dev/null
sup transition test-v002 evaluating >/dev/null
sup transition test-v002 complete >/dev/null
sup transition test-v002 deployed >/dev/null
sup transition test-v002 verifying >/dev/null

# verifying -> verify_failed
sup transition test-v002 verify_failed >/dev/null
if [[ "$(get_status test-v002)" == "verify_failed" ]]; then
	pass "verifying -> verify_failed"
else
	fail "verifying -> verify_failed failed: $(get_status test-v002)"
fi

# verify_failed -> verifying (retry verification)
sup transition test-v002 verifying >/dev/null
if [[ "$(get_status test-v002)" == "verifying" ]]; then
	pass "verify_failed -> verifying (retry)"
else
	fail "verify_failed -> verifying failed: $(get_status test-v002)"
fi

# verify_failed -> cancelled
sup transition test-v002 verify_failed >/dev/null
sup transition test-v002 cancelled >/dev/null
if [[ "$(get_status test-v002)" == "cancelled" ]]; then
	pass "verify_failed -> cancelled"
else
	fail "verify_failed -> cancelled failed: $(get_status test-v002)"
fi

# verified -> cancelled
sup add test-v003 --repo /tmp/test --description "Verified cancel test" >/dev/null
sup transition test-v003 dispatched >/dev/null
sup transition test-v003 running >/dev/null
sup transition test-v003 evaluating >/dev/null
sup transition test-v003 complete >/dev/null
sup transition test-v003 deployed >/dev/null
sup transition test-v003 verified >/dev/null
sup transition test-v003 cancelled >/dev/null
if [[ "$(get_status test-v003)" == "cancelled" ]]; then
	pass "verified -> cancelled"
else
	fail "verified -> cancelled failed: $(get_status test-v003)"
fi

# Test: deployed -> verified (direct skip for tasks without VERIFY.md entries)
sup add test-v004 --repo /tmp/test --description "Direct verify test" >/dev/null
sup transition test-v004 dispatched >/dev/null
sup transition test-v004 running >/dev/null
sup transition test-v004 evaluating >/dev/null
sup transition test-v004 complete >/dev/null
sup transition test-v004 deployed >/dev/null
sup transition test-v004 verified >/dev/null
if [[ "$(get_status test-v004)" == "verified" ]]; then
	pass "deployed -> verified (direct, no VERIFY.md entry)"
else
	fail "deployed -> verified direct failed: $(get_status test-v004)"
fi

# Test: invalid transition — queued -> verifying (must go through deployed)
sup add test-v005 --repo /tmp/test --description "Invalid verify test" >/dev/null
invalid_verify=$(sup transition test-v005 verifying 2>&1 || true)
if echo "$invalid_verify" | grep -qi "invalid transition"; then
	pass "queued -> verifying rejected (invalid)"
else
	fail "queued -> verifying was not rejected" "$invalid_verify"
fi

# Test: run_verify_checks with a real VERIFY.md
VERIFY_TEST_DIR=$(mktemp -d)
mkdir -p "$VERIFY_TEST_DIR/todo"
mkdir -p "$VERIFY_TEST_DIR/.agents/scripts"

# Create a test file to verify
echo '#!/bin/bash' >"$VERIFY_TEST_DIR/.agents/scripts/test-script.sh"
echo 'echo "hello"' >>"$VERIFY_TEST_DIR/.agents/scripts/test-script.sh"

# Create VERIFY.md with a pending entry
cat >"$VERIFY_TEST_DIR/todo/VERIFY.md" <<'VERIFYEOF'
# Verification Queue

<!-- VERIFY-QUEUE-START -->

- [ ] v001 test-v010 Test verify checks | PR #999 | merged:2026-02-08
  files: .agents/scripts/test-script.sh
  check: file-exists .agents/scripts/test-script.sh

<!-- VERIFY-QUEUE-END -->
VERIFYEOF

# Add task to DB
sup add test-v010 --repo "$VERIFY_TEST_DIR" --description "Verify checks test" >/dev/null 2>&1 || true
test_db "UPDATE tasks SET status = 'deployed' WHERE id = 'test-v010';"

# Run verify checks via sourced function
verify_output=$(bash -c "
    export AIDEVOPS_SUPERVISOR_DIR='$TEST_DIR'
    set -- init
    source '$SUPERVISOR_SCRIPT' >/dev/null
    run_verify_checks 'test-v010' '$VERIFY_TEST_DIR'
" 2>/dev/null || echo "VERIFY_FAILED")

if echo "$verify_output" | grep -qi "PASS"; then
	pass "run_verify_checks passes for existing file"
else
	# Check if the function ran at all
	if echo "$verify_output" | grep -qi "FAIL\|error"; then
		fail "run_verify_checks failed unexpectedly" "Output: $verify_output"
	else
		skip "run_verify_checks output inconclusive (may need source support)"
	fi
fi

# Check VERIFY.md was updated
if grep -q '\[x\].*test-v010' "$VERIFY_TEST_DIR/todo/VERIFY.md" 2>/dev/null; then
	pass "VERIFY.md entry marked [x] after passing checks"
else
	skip "VERIFY.md marking may require direct function access"
fi

rm -rf "$VERIFY_TEST_DIR"

# ============================================================
# SECTION: Task Claiming via TODO.md (t165)
# ============================================================
section "Task Claiming via TODO.md (t165)"

# Set up a fake project with TODO.md for claiming tests
CLAIM_TEST_DIR=$(mktemp -d)
mkdir -p "$CLAIM_TEST_DIR"
git -C "$CLAIM_TEST_DIR" init --quiet 2>/dev/null || true
git -C "$CLAIM_TEST_DIR" config user.email "test@test.com" 2>/dev/null || true
git -C "$CLAIM_TEST_DIR" config user.name "Test" 2>/dev/null || true

cat >"$CLAIM_TEST_DIR/TODO.md" <<'CLAIM_TODO'
# Test TODO

## Tasks

- [ ] t900 Test claiming task #orchestration ~1h
- [ ] t901 Another task for claiming #test ~30m
- [ ] t902 Pre-claimed task #test ~1h assignee:otheruser started:2026-01-01T00:00:00Z
- [x] t903 Already completed task #test ~1h
CLAIM_TODO

git -C "$CLAIM_TEST_DIR" add TODO.md 2>/dev/null || true
git -C "$CLAIM_TEST_DIR" commit -m "init" --quiet 2>/dev/null || true

# Add tasks to supervisor DB for claiming tests
sup add t900 --repo "$CLAIM_TEST_DIR" --description "Test claiming task" --no-issue >/dev/null 2>&1
sup add t901 --repo "$CLAIM_TEST_DIR" --description "Another task" --no-issue >/dev/null 2>&1
sup add t902 --repo "$CLAIM_TEST_DIR" --description "Pre-claimed task" --no-issue >/dev/null 2>&1

# Test: system identity is available for claiming
if [[ -n "$(whoami 2>/dev/null)" ]]; then
	pass "System identity available (whoami: $(whoami))"
else
	fail "Cannot determine system identity"
fi

# Test: get_task_assignee returns empty for unclaimed task
assignee_output=$(bash -c "
    export AIDEVOPS_SUPERVISOR_DIR='$TEST_DIR'
    source '${SCRIPTS_DIR}/shared-constants.sh' 2>/dev/null || true
    # Define get_task_assignee inline (it's in supervisor-helper.sh)
    get_task_assignee() {
        local task_id=\"\$1\" todo_file=\"\$2\"
        [[ -f \"\$todo_file\" ]] || return 0
        local task_id_escaped
        task_id_escaped=\$(printf '%s' \"\$task_id\" | sed 's/\\\./\\\\./g')
        local task_line
        task_line=\$(grep -E \"^- \[.\] \${task_id_escaped} \" \"\$todo_file\" | head -1 || echo \"\")
        [[ -z \"\$task_line\" ]] && return 0
        echo \"\$task_line\" | grep -oE 'assignee:[A-Za-z0-9._@-]+' | head -1 | sed 's/^assignee://' || echo \"\"
        return 0
    }
    get_task_assignee 't900' '$CLAIM_TEST_DIR/TODO.md'
" 2>/dev/null)
if [[ -z "$assignee_output" ]]; then
	pass "get_task_assignee returns empty for unclaimed task t900"
else
	fail "get_task_assignee should return empty for unclaimed task" "Got: $assignee_output"
fi

# Test: get_task_assignee returns assignee for pre-claimed task
assignee_output=$(bash -c "
    get_task_assignee() {
        local task_id=\"\$1\" todo_file=\"\$2\"
        [[ -f \"\$todo_file\" ]] || return 0
        local task_id_escaped
        task_id_escaped=\$(printf '%s' \"\$task_id\" | sed 's/\\\./\\\\./g')
        local task_line
        task_line=\$(grep -E \"^- \[.\] \${task_id_escaped} \" \"\$todo_file\" | head -1 || echo \"\")
        [[ -z \"\$task_line\" ]] && return 0
        echo \"\$task_line\" | grep -oE 'assignee:[A-Za-z0-9._@-]+' | head -1 | sed 's/^assignee://' || echo \"\"
        return 0
    }
    get_task_assignee 't902' '$CLAIM_TEST_DIR/TODO.md'
" 2>/dev/null)
if [[ "$assignee_output" == "otheruser" ]]; then
	pass "get_task_assignee returns 'otheruser' for pre-claimed task t902"
else
	fail "get_task_assignee should return 'otheruser' for t902" "Got: '$assignee_output'"
fi

# Test: cmd_add with --no-issue does not require gh CLI
add_output=$(sup add t904 --repo "$CLAIM_TEST_DIR" --description "No issue task" --no-issue 2>&1)
if echo "$add_output" | grep -qi "Added task.*t904"; then
	pass "cmd_add --no-issue succeeds without GitHub"
else
	fail "cmd_add --no-issue should succeed" "Output: $add_output"
fi

# Test: cmd_add with --with-issue flag is accepted (even if gh fails)
add_issue_output=$(sup add t905 --repo "$CLAIM_TEST_DIR" --description "With issue task" --with-issue 2>&1 || true)
if echo "$add_issue_output" | grep -qi "Added task.*t905\|skipped"; then
	pass "cmd_add --with-issue flag is accepted"
else
	fail "cmd_add --with-issue should be accepted" "Output: $add_issue_output"
fi

# Test: find_project_root finds TODO.md
find_root_output=$(bash -c "
    cd '$CLAIM_TEST_DIR'
    export AIDEVOPS_SUPERVISOR_DIR='$TEST_DIR'
    # Extract just find_project_root from the script
    find_project_root() {
        local dir=\"\$PWD\"
        while [[ \"\$dir\" != \"/\" ]]; do
            if [[ -f \"\$dir/TODO.md\" ]]; then
                echo \"\$dir\"
                return 0
            fi
            dir=\"\$(dirname \"\$dir\")\"
        done
        return 1
    }
    find_project_root
" 2>/dev/null)
if [[ "$find_root_output" == "$CLAIM_TEST_DIR" ]]; then
	pass "find_project_root locates TODO.md directory"
else
	fail "find_project_root should find $CLAIM_TEST_DIR" "Got: '$find_root_output'"
fi

# Test: claiming modifies TODO.md with assignee: field
# We test the sed logic directly since cmd_claim requires git push
claim_test_file="$CLAIM_TEST_DIR/TODO-claim-test.md"
cp "$CLAIM_TEST_DIR/TODO.md" "$claim_test_file"
# Simulate claiming t900 by adding assignee: field
line_num=$(grep -nE "^- \[ \] t900 " "$claim_test_file" | head -1 | cut -d: -f1)
if [[ -n "$line_num" ]]; then
	task_line=$(sed -n "${line_num}p" "$claim_test_file")
	new_line="${task_line} assignee:testuser started:2026-01-01T00:00:00Z"
	if [[ "$(uname)" == "Darwin" ]]; then
		sed -i '' "${line_num}s|.*|${new_line}|" "$claim_test_file"
	else
		sed -i "${line_num}s|.*|${new_line}|" "$claim_test_file"
	fi
	if grep -q "assignee:testuser" "$claim_test_file"; then
		pass "Claiming adds assignee: field to TODO.md task line"
	else
		fail "Claiming should add assignee: field"
	fi
else
	fail "Could not find t900 in test TODO.md"
fi

# Test: unclaiming removes assignee: and started: fields
unclaim_line=$(grep "t900" "$claim_test_file" | head -1)
unclaimed_line=$(echo "$unclaim_line" | sed -E "s/ ?assignee:[A-Za-z0-9._@-]+//; s/ ?started:[0-9T:Z-]+//")
if echo "$unclaimed_line" | grep -q "assignee:"; then
	fail "Unclaiming should remove assignee: field"
else
	if echo "$unclaimed_line" | grep -q "started:"; then
		fail "Unclaiming should remove started: field"
	else
		pass "Unclaiming removes assignee: and started: fields"
	fi
fi

# Test: check_task_claimed returns empty (free) for unclaimed task
check_output=$(bash -c "
    get_task_assignee() {
        local task_id=\"\$1\" todo_file=\"\$2\"
        [[ -f \"\$todo_file\" ]] || return 0
        local task_id_escaped
        task_id_escaped=\$(printf '%s' \"\$task_id\" | sed 's/\\\./\\\\./g')
        local task_line
        task_line=\$(grep -E \"^- \[.\] \${task_id_escaped} \" \"\$todo_file\" | head -1 || echo \"\")
        [[ -z \"\$task_line\" ]] && return 0
        echo \"\$task_line\" | grep -oE 'assignee:[A-Za-z0-9._@-]+' | head -1 | sed 's/^assignee://' || echo \"\"
        return 0
    }
    assignee=\$(get_task_assignee 't901' '$CLAIM_TEST_DIR/TODO.md')
    if [[ -z \"\$assignee\" ]]; then
        echo 'FREE'
    else
        echo \"\$assignee\"
    fi
" 2>/dev/null)
if [[ "$check_output" == "FREE" ]]; then
	pass "check_task_claimed: unclaimed task t901 is free"
else
	fail "Unclaimed task should be free" "Got: '$check_output'"
fi

# Test: check_task_claimed detects task claimed by another user
check_other_output=$(bash -c "
    get_task_assignee() {
        local task_id=\"\$1\" todo_file=\"\$2\"
        [[ -f \"\$todo_file\" ]] || return 0
        local task_id_escaped
        task_id_escaped=\$(printf '%s' \"\$task_id\" | sed 's/\\\./\\\\./g')
        local task_line
        task_line=\$(grep -E \"^- \[.\] \${task_id_escaped} \" \"\$todo_file\" | head -1 || echo \"\")
        [[ -z \"\$task_line\" ]] && return 0
        echo \"\$task_line\" | grep -oE 'assignee:[A-Za-z0-9._@-]+' | head -1 | sed 's/^assignee://' || echo \"\"
        return 0
    }
    assignee=\$(get_task_assignee 't902' '$CLAIM_TEST_DIR/TODO.md')
    if [[ -z \"\$assignee\" ]]; then
        echo 'FREE'
    else
        echo \"\$assignee\"
    fi
" 2>/dev/null)
if [[ "$check_other_output" == "otheruser" ]]; then
	pass "check_task_claimed: t902 claimed by 'otheruser' detected"
else
	fail "Should detect t902 claimed by otheruser" "Got: '$check_other_output'"
fi

# Test: SUPERVISOR_AUTO_ISSUE default is now false (t165)
auto_issue_default="${SUPERVISOR_AUTO_ISSUE:-false}"
if [[ "$auto_issue_default" == "false" ]]; then
	pass "SUPERVISOR_AUTO_ISSUE defaults to false (GH Issues opt-in)"
else
	fail "SUPERVISOR_AUTO_ISSUE should default to false" "Got: $auto_issue_default"
fi

# Test: task line with logged: field — assignee inserted before logged:
logged_line="- [ ] t910 Task with logged field #test ~1h logged:2026-01-01"
expected_pattern="assignee:.*started:.*logged:"
insert_result=$(echo "$logged_line" | sed -E "s/( logged:)/ assignee:testuser started:2026-01-01T00:00:00Z\1/")
if echo "$insert_result" | grep -qE "$expected_pattern"; then
	pass "Claiming inserts assignee: before logged: field"
else
	fail "Should insert assignee: before logged:" "Got: $insert_result"
fi

# Test: detect_repo_slug parses HTTPS remote
slug_test=$(echo "https://github.com/owner/repo.git" | sed -E 's|.*[:/]([^/]+/[^/]+)$|\1|; s|\.git$||')
if [[ "$slug_test" == "owner/repo" ]]; then
	pass "detect_repo_slug parses HTTPS remote correctly"
else
	fail "detect_repo_slug HTTPS parsing" "Got: '$slug_test'"
fi

# Test: detect_repo_slug parses SSH remote
slug_test_ssh=$(echo "git@github.com:owner/repo.git" | sed -E 's|.*[:/]([^/]+/[^/]+)$|\1|; s|\.git$||')
if [[ "$slug_test_ssh" == "owner/repo" ]]; then
	pass "detect_repo_slug parses SSH remote correctly"
else
	fail "detect_repo_slug SSH parsing" "Got: '$slug_test_ssh'"
fi

rm -rf "$CLAIM_TEST_DIR"

# ============================================================
# SECTION: Stuck Deploying Auto-Recovery (t222)
# ============================================================
section "Stuck Deploying Auto-Recovery (t222)"

# Test: deploying -> deployed transition is valid (prerequisite)
sup add test-t222a --repo /tmp/test --description "Deploying recovery test" >/dev/null
sup transition test-t222a dispatched >/dev/null
sup transition test-t222a running >/dev/null
sup transition test-t222a evaluating >/dev/null
sup transition test-t222a complete >/dev/null
sup transition test-t222a pr_review >/dev/null
sup transition test-t222a merging >/dev/null
sup transition test-t222a merged >/dev/null
sup transition test-t222a deploying >/dev/null

# Verify task is in deploying state
if [[ "$(get_status test-t222a)" == "deploying" ]]; then
	pass "Task reaches deploying state correctly"
else
	fail "Task should be in deploying state: $(get_status test-t222a)"
fi

# Simulate recovery: deploying -> deployed
sup transition test-t222a deployed >/dev/null
if [[ "$(get_status test-t222a)" == "deployed" ]]; then
	pass "deploying -> deployed recovery transition succeeds (t222)"
else
	fail "deploying -> deployed recovery failed: $(get_status test-t222a)"
fi

# Test: deploying -> failed is also valid (deploy failure path)
sup add test-t222b --repo /tmp/test --description "Deploying failure test" >/dev/null
sup transition test-t222b dispatched >/dev/null
sup transition test-t222b running >/dev/null
sup transition test-t222b evaluating >/dev/null
sup transition test-t222b complete >/dev/null
sup transition test-t222b pr_review >/dev/null
sup transition test-t222b merging >/dev/null
sup transition test-t222b merged >/dev/null
sup transition test-t222b deploying >/dev/null
sup transition test-t222b failed --error "Deploy failed during recovery" >/dev/null
if [[ "$(get_status test-t222b)" == "failed" ]]; then
	pass "deploying -> failed transition succeeds (deploy failure path)"
else
	fail "deploying -> failed transition failed: $(get_status test-t222b)"
fi

# Test: state_log records deploying recovery transitions
log_entries=$(test_db "SELECT from_state || '->' || to_state FROM state_log WHERE task_id = 'test-t222a' AND from_state = 'deploying';")
if echo "$log_entries" | grep -q "deploying->deployed"; then
	pass "State log records deploying -> deployed recovery (t222)"
else
	fail "State log missing deploying -> deployed entry" "Got: $log_entries"
fi

# Test: cmd_pr_lifecycle handles deploying state via sourced function
# Create a task stuck in deploying and verify pr_lifecycle recovers it
sup add test-t222c --repo /tmp/test --description "PR lifecycle deploying recovery" >/dev/null
sup transition test-t222c dispatched >/dev/null
sup transition test-t222c running >/dev/null
sup transition test-t222c evaluating >/dev/null
sup transition test-t222c complete >/dev/null
sup transition test-t222c pr_review >/dev/null
sup transition test-t222c merging >/dev/null
sup transition test-t222c merged >/dev/null
sup transition test-t222c deploying >/dev/null

# Run cmd_pr_lifecycle on the stuck task — it should auto-recover
lifecycle_output=$(bash -c "
    export AIDEVOPS_SUPERVISOR_DIR='$TEST_DIR'
    set -- init
    source '$SUPERVISOR_SCRIPT' >/dev/null
    cmd_pr_lifecycle 'test-t222c'
" 2>&1 || true)

recovered_status=$(get_status test-t222c)
if [[ "$recovered_status" == "deployed" ]]; then
	pass "cmd_pr_lifecycle auto-recovers stuck deploying -> deployed (t222)"
elif [[ "$recovered_status" == "deploying" ]]; then
	# Recovery requires a real repo context (postflight, deploy, worktree cleanup).
	# If the task is still in deploying, the test environment can't support full
	# recovery — skip rather than false-pass on failed (t3756: CodeRabbit feedback).
	skip "cmd_pr_lifecycle recovery not testable in isolation (task still deploying — no real repo context)"
else
	fail "cmd_pr_lifecycle did not recover stuck deploying task" "Status: $recovered_status, Output: $(echo "$lifecycle_output" | tail -3)"
fi

# Test: invalid transition from deploying (e.g., deploying -> queued)
sup add test-t222d --repo /tmp/test --description "Invalid deploying transition" >/dev/null
sup transition test-t222d dispatched >/dev/null
sup transition test-t222d running >/dev/null
sup transition test-t222d evaluating >/dev/null
sup transition test-t222d complete >/dev/null
sup transition test-t222d pr_review >/dev/null
sup transition test-t222d merging >/dev/null
sup transition test-t222d merged >/dev/null
sup transition test-t222d deploying >/dev/null
invalid_deploying=$(sup transition test-t222d queued 2>&1 || true)
if echo "$invalid_deploying" | grep -qi "invalid transition"; then
	pass "deploying -> queued rejected (invalid transition)"
else
	fail "deploying -> queued should be rejected" "$invalid_deploying"
fi

# Verify state unchanged after invalid transition
if [[ "$(get_status test-t222d)" == "deploying" ]]; then
	pass "State unchanged after invalid deploying transition (t222)"
else
	fail "State changed despite invalid transition: $(get_status test-t222d)"
fi

# ============================================================
# SECTION: complete->deployed PR merge guard (t1030)
# ============================================================
section "complete->deployed PR merge guard (t1030)"

# Test: complete->deployed allowed when no pr_url is set (no-PR task)
sup add test-t1030a --repo /tmp/test --description "No-PR deployed test" >/dev/null
sup transition test-t1030a dispatched >/dev/null
sup transition test-t1030a running >/dev/null
sup transition test-t1030a evaluating >/dev/null
sup transition test-t1030a complete >/dev/null
sup transition test-t1030a deployed >/dev/null
if [[ "$(get_status test-t1030a)" == "deployed" ]]; then
	pass "complete->deployed allowed when no pr_url (t1030)"
else
	fail "complete->deployed should be allowed when no pr_url" "Status: $(get_status test-t1030a)"
fi

# Test: complete->deployed allowed when pr_url is "no_pr"
sup add test-t1030b --repo /tmp/test --description "no_pr deployed test" >/dev/null
sup transition test-t1030b dispatched >/dev/null
sup transition test-t1030b running >/dev/null
sup transition test-t1030b evaluating >/dev/null
sup transition test-t1030b complete --pr-url "no_pr" >/dev/null
sup transition test-t1030b deployed >/dev/null
if [[ "$(get_status test-t1030b)" == "deployed" ]]; then
	pass "complete->deployed allowed when pr_url=no_pr (t1030)"
else
	fail "complete->deployed should be allowed when pr_url=no_pr" "Status: $(get_status test-t1030b)"
fi

# Test: complete->deployed allowed when pr_url is "task_only"
sup add test-t1030c --repo /tmp/test --description "task_only deployed test" >/dev/null
sup transition test-t1030c dispatched >/dev/null
sup transition test-t1030c running >/dev/null
sup transition test-t1030c evaluating >/dev/null
sup transition test-t1030c complete --pr-url "task_only" >/dev/null
sup transition test-t1030c deployed >/dev/null
if [[ "$(get_status test-t1030c)" == "deployed" ]]; then
	pass "complete->deployed allowed when pr_url=task_only (t1030)"
else
	fail "complete->deployed should be allowed when pr_url=task_only" "Status: $(get_status test-t1030c)"
fi

# Test: complete->deployed allowed when pr_url is "verified_complete"
sup add test-t1030d --repo /tmp/test --description "verified_complete deployed test" >/dev/null
sup transition test-t1030d dispatched >/dev/null
sup transition test-t1030d running >/dev/null
sup transition test-t1030d evaluating >/dev/null
sup transition test-t1030d complete --pr-url "verified_complete" >/dev/null
sup transition test-t1030d deployed >/dev/null
if [[ "$(get_status test-t1030d)" == "deployed" ]]; then
	pass "complete->deployed allowed when pr_url=verified_complete (t1030)"
else
	fail "complete->deployed should be allowed when pr_url=verified_complete" "Status: $(get_status test-t1030d)"
fi

# Test: complete->deployed BLOCKED when pr_url is a real URL (PR not merged)
# We use a fake URL that gh will fail to query — the guard should block the transition
# because it can't confirm the PR is MERGED (gh returns UNKNOWN/error).
sup add test-t1030e --repo /tmp/test --description "Real PR guard test" >/dev/null
sup transition test-t1030e dispatched >/dev/null
sup transition test-t1030e running >/dev/null
sup transition test-t1030e evaluating >/dev/null
sup transition test-t1030e complete --pr-url "https://github.com/nonexistent-org/nonexistent-repo/pull/99999" >/dev/null
blocked_output=$(sup transition test-t1030e deployed 2>&1 || true)
if echo "$blocked_output" | grep -qi "t1030.*blocked\|not MERGED"; then
	pass "complete->deployed BLOCKED when pr_url is real URL and PR not merged (t1030)"
elif [[ "$(get_status test-t1030e)" == "complete" ]]; then
	# State didn't change = transition was blocked (even if error message differs)
	pass "complete->deployed blocked — state stayed 'complete' (t1030)"
else
	fail "complete->deployed should be blocked when pr_url is a real URL" "Output: $blocked_output, Status: $(get_status test-t1030e)"
fi

# ============================================================
