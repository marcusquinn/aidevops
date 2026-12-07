#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# shellcheck disable=SC2317,SC2329
# SC2317: Commands inside subshell test functions appear unreachable to ShellCheck
# SC2329: Helper functions (sup, test_db, get_status, get_field, create_eval_task)
#         are invoked throughout the script; ShellCheck cannot trace all call sites
#
# test-supervisor-state-machine.sh
#
# Unit tests for supervisor-helper.sh state machine:
# - Valid/invalid state transitions
# - Task lifecycle (add -> dispatch -> run -> evaluate -> complete)
# - Retry logic
# - Batch completion detection
# - Post-PR lifecycle (complete -> pr_review -> review_triage -> merging -> merged -> deployed)
#
# Uses an isolated temp DB to avoid touching production data.
#
# Usage: bash tests/test-supervisor-state-machine.sh [--verbose]
#
# Exit codes: 0 = all pass, 1 = failures found

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPTS_DIR="$REPO_DIR/.agents/scripts"
SUPERVISOR_SCRIPT="$SCRIPTS_DIR/supervisor-archived/supervisor-helper.sh"

# --- Test Framework ---
PASS_COUNT=0
FAIL_COUNT=0
SKIP_COUNT=0
TOTAL_COUNT=0

pass() {
	PASS_COUNT=$((PASS_COUNT + 1))
	TOTAL_COUNT=$((TOTAL_COUNT + 1))
	printf "  \033[0;32mPASS\033[0m %s\n" "$1"
}

fail() {
	FAIL_COUNT=$((FAIL_COUNT + 1))
	TOTAL_COUNT=$((TOTAL_COUNT + 1))
	printf "  \033[0;31mFAIL\033[0m %s\n" "$1"
	if [[ -n "${2:-}" ]]; then
		printf "       %s\n" "$2"
	fi
}

skip() {
	SKIP_COUNT=$((SKIP_COUNT + 1))
	TOTAL_COUNT=$((TOTAL_COUNT + 1))
	printf "  \033[0;33mSKIP\033[0m %s\n" "$1"
}

section() {
	echo ""
	printf "\033[1m=== %s ===\033[0m\n" "$1"
}

# --- Test DB Setup ---
TEST_DIR=$(mktemp -d)
export AIDEVOPS_SUPERVISOR_DIR="$TEST_DIR"
trap 'rm -rf "$TEST_DIR"' EXIT

# Helper: run supervisor command with isolated DB
sup() {
	bash "$SUPERVISOR_SCRIPT" "$@" 2>&1
}

# Helper: query the test DB directly
test_db() {
	sqlite3 -cmd ".timeout 5000" "$TEST_DIR/supervisor.db" "$@"
}

# Helper: get task status
get_status() {
	test_db "SELECT status FROM tasks WHERE id = '$1';"
}

# Helper: get task field
get_field() {
	test_db "SELECT $2 FROM tasks WHERE id = '$1';"
}

# ============================================================
# SECTION 1: Database Initialization
# ============================================================
section "Database Initialization"

# Test: init creates database
sup init >/dev/null
if [[ -f "$TEST_DIR/supervisor.db" ]]; then
	pass "init creates supervisor.db"
else
	fail "init did not create supervisor.db"
fi

# Test: tables exist
tables=$(test_db "SELECT name FROM sqlite_master WHERE type='table' ORDER BY name;" | tr '\n' ',')
if [[ "$tables" == *"tasks"* && "$tables" == *"batches"* && "$tables" == *"state_log"* && "$tables" == *"batch_tasks"* ]]; then
	pass "Required tables exist (tasks, batches, state_log, batch_tasks)"
else
	fail "Missing required tables" "Found: $tables"
fi

# Test: WAL mode is set
journal_mode=$(test_db "PRAGMA journal_mode;")
if [[ "$journal_mode" == "wal" ]]; then
	pass "WAL journal mode is set"
else
	fail "Journal mode is '$journal_mode', expected 'wal'"
fi


# --- Test modules (sourced into this shell; share helpers and counters) ---
# shellcheck source=./test-supervisor-state-machine-core.sh
source "$REPO_DIR/tests/test-supervisor-state-machine-core.sh"
# shellcheck source=./test-supervisor-state-machine-pulse-eval.sh
source "$REPO_DIR/tests/test-supervisor-state-machine-pulse-eval.sh"
# shellcheck source=./test-supervisor-state-machine-lifecycle.sh
source "$REPO_DIR/tests/test-supervisor-state-machine-lifecycle.sh"
# shellcheck source=./test-supervisor-state-machine-recovery.sh
source "$REPO_DIR/tests/test-supervisor-state-machine-recovery.sh"

# ============================================================
# SUMMARY
# ============================================================
echo ""
echo "========================================"
printf "  \033[1mResults: %d total, \033[0;32m%d passed\033[0m, \033[0;31m%d failed\033[0m, \033[0;33m%d skipped\033[0m\n" \
	"$TOTAL_COUNT" "$PASS_COUNT" "$FAIL_COUNT" "$SKIP_COUNT"
echo "========================================"

if [[ "$FAIL_COUNT" -gt 0 ]]; then
	echo ""
	printf "\033[0;31mFAILURES DETECTED - review output above\033[0m\n"
	exit 1
else
	echo ""
	printf "\033[0;32mAll tests passed.\033[0m\n"
	exit 0
fi
