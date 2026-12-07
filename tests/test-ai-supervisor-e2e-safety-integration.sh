#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# shellcheck disable=SC2034,SC1090,SC2030,SC2031,SC2317,SC2329
#
# AI Supervisor e2e: Sections 6-7 (concurrency/safety, mailbox/memory/pattern)
# Sourced by tests/test-ai-supervisor-e2e.sh; shares its PASS/FAIL state and helpers.

# ─── Section 6: Concurrency and Safety ──────────────────────────────
echo "--- Section 6: Concurrency and Safety ---"

# Test 6.1: Lock file prevents concurrent reasoning
echo "Test 6.1: Lock file prevents concurrent reasoning sessions"
_test_lock_file() {
	(
		BLUE='' GREEN='' YELLOW='' RED='' NC=''
		SUPERVISOR_DB="$TEST_TMP/db/test-lock.db"
		SUPERVISOR_LOG="/dev/null"
		SCRIPT_DIR="$SCRIPTS_DIR"
		REPO_PATH="$REPO_DIR"
		AI_REASON_LOG_DIR="$TEST_TMP/logs/lock-test"

		sqlite3 "$SUPERVISOR_DB" "
			CREATE TABLE IF NOT EXISTS tasks (
				id TEXT PRIMARY KEY, status TEXT, description TEXT,
				batch_id TEXT, repo TEXT, pr_url TEXT, error TEXT,
				retries INTEGER DEFAULT 0, updated_at TEXT DEFAULT (datetime('now'))
			);
			CREATE TABLE IF NOT EXISTS state_log (
				id INTEGER PRIMARY KEY AUTOINCREMENT,
				task_id TEXT, from_state TEXT, to_state TEXT,
				reason TEXT, timestamp TEXT DEFAULT (datetime('now'))
			);
		"

		source "$SUPERVISOR_DIR/_common.sh"
		source "$SUPERVISOR_DIR/ai-context.sh"
		source "$SUPERVISOR_DIR/ai-reason.sh"

		resolve_ai_cli() {
			echo "test-cli"
			return 0
		}
		resolve_model() {
			echo "test/model"
			return 0
		}

		mkdir -p "$AI_REASON_LOG_DIR"

		# Create a lock file with current PID (simulating active session)
		echo "$$" >"$AI_REASON_LOG_DIR/.ai-reason.lock"

		# Try to run reasoning — should skip due to lock
		local result
		result=$(run_ai_reasoning "$REPO_DIR" "dry-run" 2>/dev/null)
		local rc=$?

		# Should return 0 (skip, not error) when lock is held by current process
		if [[ $rc -ne 0 ]]; then
			echo "FAIL: expected rc=0 when lock held, got $rc"
			exit 1
		fi

		# Clean up lock
		rm -f "$AI_REASON_LOG_DIR/.ai-reason.lock"

		exit 0
	)
}

if _test_lock_file 2>/dev/null; then
	pass "lock file prevents concurrent reasoning sessions"
else
	fail "lock file concurrency guard broken"
fi

# Test 6.2: Stale lock is cleaned up
echo "Test 6.2: Stale lock file is cleaned up"
_test_stale_lock() {
	(
		BLUE='' GREEN='' YELLOW='' RED='' NC=''
		SUPERVISOR_DB="$TEST_TMP/db/test-stale-lock.db"
		SUPERVISOR_LOG="/dev/null"
		SCRIPT_DIR="$SCRIPTS_DIR"
		REPO_PATH="$REPO_DIR"
		AI_REASON_LOG_DIR="$TEST_TMP/logs/stale-lock-test"

		sqlite3 "$SUPERVISOR_DB" "
			CREATE TABLE IF NOT EXISTS tasks (
				id TEXT PRIMARY KEY, status TEXT, description TEXT,
				batch_id TEXT, repo TEXT, pr_url TEXT, error TEXT,
				retries INTEGER DEFAULT 0, updated_at TEXT DEFAULT (datetime('now'))
			);
			CREATE TABLE IF NOT EXISTS state_log (
				id INTEGER PRIMARY KEY AUTOINCREMENT,
				task_id TEXT, from_state TEXT, to_state TEXT,
				reason TEXT, timestamp TEXT DEFAULT (datetime('now'))
			);
		"

		source "$SUPERVISOR_DIR/_common.sh"
		source "$SUPERVISOR_DIR/ai-context.sh"
		source "$SUPERVISOR_DIR/ai-reason.sh"

		resolve_ai_cli() {
			echo "test-cli"
			return 0
		}
		resolve_model() {
			echo "test/model"
			return 0
		}
		# Mock context builder to avoid slow gh API calls
		build_ai_context() {
			echo "# Mock context for stale lock test"
			return 0
		}

		mkdir -p "$AI_REASON_LOG_DIR"

		# Create a lock file with a dead PID
		echo "99999" >"$AI_REASON_LOG_DIR/.ai-reason.lock"
		# Touch it to make it old (> 5 min) — use a past timestamp
		touch -t 202001010000 "$AI_REASON_LOG_DIR/.ai-reason.lock" 2>/dev/null || true

		# Run reasoning — should clean up stale lock and proceed
		local result
		result=$(run_ai_reasoning "$REPO_DIR" "dry-run" 2>/dev/null)
		local rc=$?

		if [[ $rc -ne 0 ]]; then
			echo "FAIL: expected rc=0 after stale lock cleanup, got $rc"
			exit 1
		fi

		# Verify lock was cleaned up (new lock created and then released)
		# After dry-run completes, lock should be released
		if [[ -f "$AI_REASON_LOG_DIR/.ai-reason.lock" ]]; then
			echo "FAIL: lock file should be released after dry-run"
			exit 1
		fi

		exit 0
	)
}

if _test_stale_lock 2>/dev/null; then
	pass "stale lock file is cleaned up and reasoning proceeds"
else
	fail "stale lock cleanup broken"
fi

echo ""

# ─── Section 7: Mailbox/Memory/Pattern Integration ─────────────────
echo "--- Section 7: Mailbox/Memory/Pattern Integration ---"

# Test 7.1: Context builder includes pattern tracker section (uses mock helpers)
echo "Test 7.1: Full context includes pattern tracker section"
_test_pattern_integration() {
	(
		export PATH="$MOCK_PATH"
		BLUE='' GREEN='' YELLOW='' RED='' NC=''
		SUPERVISOR_DB="$TEST_TMP/db/test-pattern.db"
		SUPERVISOR_LOG="/dev/null"
		SCRIPT_DIR="$TEST_TMP/mock-scripts"
		REPO_PATH="$REPO_DIR"

		sqlite3 "$SUPERVISOR_DB" "
			CREATE TABLE IF NOT EXISTS tasks (
				id TEXT PRIMARY KEY, status TEXT, description TEXT,
				batch_id TEXT, repo TEXT, pr_url TEXT, error TEXT,
				retries INTEGER DEFAULT 0, updated_at TEXT DEFAULT (datetime('now'))
			);
			CREATE TABLE IF NOT EXISTS state_log (
				id INTEGER PRIMARY KEY AUTOINCREMENT,
				task_id TEXT, from_state TEXT, to_state TEXT,
				reason TEXT, timestamp TEXT DEFAULT (datetime('now'))
			);
		"

		# Create mock helper scripts that return instantly
		mkdir -p "$TEST_TMP/mock-scripts"
		printf '#!/usr/bin/env bash\necho "Mock memory: test memory entry"\n' >"$TEST_TMP/mock-scripts/memory-helper.sh"
		chmod +x "$TEST_TMP/mock-scripts/memory-helper.sh"

		source "$SUPERVISOR_DIR/_common.sh"
		source "$SUPERVISOR_DIR/ai-context.sh"

		local context
		context=$(build_ai_context "$REPO_DIR" "full" 2>/dev/null)

		# Retired pattern tooling must not be advertised in full context.
		if printf '%s' "$context" | grep -q "Pattern Tracker" 2>/dev/null; then
			echo "FAIL: full context still advertises retired Pattern Tracker"
			exit 1
		fi

		exit 0
	)
}

if _test_pattern_integration 2>/dev/null; then
	pass "full context excludes retired Pattern Tracker section"
else
	fail "retired pattern tracker still advertised in context"
fi

# Test 7.2: Context builder includes memory section (uses mock helpers)
echo "Test 7.2: Full context includes memory section"
_test_memory_integration() {
	(
		export PATH="$MOCK_PATH"
		BLUE='' GREEN='' YELLOW='' RED='' NC=''
		SUPERVISOR_DB="$TEST_TMP/db/test-memory.db"
		SUPERVISOR_LOG="/dev/null"
		SCRIPT_DIR="$TEST_TMP/mock-scripts2"
		REPO_PATH="$REPO_DIR"

		sqlite3 "$SUPERVISOR_DB" "
			CREATE TABLE IF NOT EXISTS tasks (
				id TEXT PRIMARY KEY, status TEXT, description TEXT,
				batch_id TEXT, repo TEXT, pr_url TEXT, error TEXT,
				retries INTEGER DEFAULT 0, updated_at TEXT DEFAULT (datetime('now'))
			);
			CREATE TABLE IF NOT EXISTS state_log (
				id INTEGER PRIMARY KEY AUTOINCREMENT,
				task_id TEXT, from_state TEXT, to_state TEXT,
				reason TEXT, timestamp TEXT DEFAULT (datetime('now'))
			);
		"

		# Create mock helper scripts
		mkdir -p "$TEST_TMP/mock-scripts2"
		printf '#!/usr/bin/env bash\necho "Mock memory: recent entry"\n' >"$TEST_TMP/mock-scripts2/memory-helper.sh"
		chmod +x "$TEST_TMP/mock-scripts2/memory-helper.sh"

		source "$SUPERVISOR_DIR/_common.sh"
		source "$SUPERVISOR_DIR/ai-context.sh"

		local context
		context=$(build_ai_context "$REPO_DIR" "full" 2>/dev/null)

		# Full scope should include memory section
		if ! printf '%s' "$context" | grep -q "Recent Memories" 2>/dev/null; then
			echo "FAIL: full context missing Recent Memories section"
			exit 1
		fi

		exit 0
	)
}

if _test_memory_integration 2>/dev/null; then
	pass "full context includes Recent Memories section"
else
	fail "memory integration missing from context"
fi

# Test 7.3: Quick scope skips pattern and memory sections
echo "Test 7.3: Quick scope skips pattern and memory sections"
_test_quick_scope_skips() {
	(
		export PATH="$MOCK_PATH"
		BLUE='' GREEN='' YELLOW='' RED='' NC=''
		SUPERVISOR_DB="$TEST_TMP/db/test-quick-skip.db"
		SUPERVISOR_LOG="/dev/null"
		SCRIPT_DIR="$TEST_TMP/mock-scripts3"
		REPO_PATH="$REPO_DIR"

		sqlite3 "$SUPERVISOR_DB" "
			CREATE TABLE IF NOT EXISTS tasks (
				id TEXT PRIMARY KEY, status TEXT, description TEXT,
				batch_id TEXT, repo TEXT, pr_url TEXT, error TEXT,
				retries INTEGER DEFAULT 0, updated_at TEXT DEFAULT (datetime('now'))
			);
			CREATE TABLE IF NOT EXISTS state_log (
				id INTEGER PRIMARY KEY AUTOINCREMENT,
				task_id TEXT, from_state TEXT, to_state TEXT,
				reason TEXT, timestamp TEXT DEFAULT (datetime('now'))
			);
		"

		# Create mock helpers (should NOT be called in quick scope)
		mkdir -p "$TEST_TMP/mock-scripts3"
		printf '#!/usr/bin/env bash\necho "SHOULD NOT BE CALLED"\nexit 1\n' >"$TEST_TMP/mock-scripts3/memory-helper.sh"
		chmod +x "$TEST_TMP/mock-scripts3/memory-helper.sh"

		source "$SUPERVISOR_DIR/_common.sh"
		source "$SUPERVISOR_DIR/ai-context.sh"

		local context
		context=$(build_ai_context "$REPO_DIR" "quick" 2>/dev/null)

		# Quick scope should NOT include pattern tracker or memory
		if printf '%s' "$context" | grep -q "Pattern Tracker" 2>/dev/null; then
			echo "FAIL: quick context should NOT include Pattern Tracker"
			exit 1
		fi

		if printf '%s' "$context" | grep -q "Recent Memories" 2>/dev/null; then
			echo "FAIL: quick context should NOT include Recent Memories"
			exit 1
		fi

		exit 0
	)
}

if _test_quick_scope_skips 2>/dev/null; then
	pass "quick scope correctly skips pattern and memory sections"
else
	fail "quick scope not skipping expensive sections"
fi

# Test 7.4: Reasoning prompt includes self-improvement instructions
echo "Test 7.4: Reasoning prompt includes self-improvement analysis"
_test_self_improvement_prompt() {
	(
		BLUE='' GREEN='' YELLOW='' RED='' NC=''
		SUPERVISOR_DB="/dev/null"
		SUPERVISOR_LOG="/dev/null"
		SCRIPT_DIR="$SCRIPTS_DIR"
		AI_REASON_LOG_DIR="$TEST_TMP/logs"

		source "$SUPERVISOR_DIR/_common.sh"
		source "$SUPERVISOR_DIR/ai-reason.sh"

		local prompt
		prompt=$(build_reasoning_prompt)

		# Check for self-improvement analysis dimension
		if ! printf '%s' "$prompt" | grep -q "Self-improvement" 2>/dev/null; then
			echo "FAIL: prompt missing Self-improvement analysis dimension"
			exit 1
		fi

		# Check for efficiency analysis
		if ! printf '%s' "$prompt" | grep -q "Efficiency" 2>/dev/null; then
			echo "FAIL: prompt missing Efficiency analysis dimension"
			exit 1
		fi

		# Check for create_improvement action type
		if ! printf '%s' "$prompt" | grep -q "create_improvement" 2>/dev/null; then
			echo "FAIL: prompt missing create_improvement action type"
			exit 1
		fi

		# Check for escalate_model action type
		if ! printf '%s' "$prompt" | grep -q "escalate_model" 2>/dev/null; then
			echo "FAIL: prompt missing escalate_model action type"
			exit 1
		fi

		exit 0
	)
}

if _test_self_improvement_prompt 2>/dev/null; then
	pass "reasoning prompt includes self-improvement and efficiency analysis"
else
	fail "reasoning prompt missing self-improvement instructions"
fi

echo ""

