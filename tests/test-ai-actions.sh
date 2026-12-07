#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# shellcheck disable=SC2034,SC1090,SC2317,SC2329
# SC2034: Variables set for sourced scripts (BLUE, SUPERVISOR_DB, etc.)
# SC1090: Non-constant source paths (test harness pattern)
# SC2317: Commands inside subshell test functions appear unreachable to ShellCheck
# SC2329: _test_* functions defined and called inline; ShellCheck cannot trace subshell calls
#
# test-ai-actions.sh - Unit tests for AI supervisor action executor (t1085.3)
#
# Tests validation logic, field checking, and action type handling
# without requiring GitHub API access or a real supervisor DB.
#
# Usage: bash tests/test-ai-actions.sh
# Exit codes: 0 = all pass, 1 = failures

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ACTIONS_SCRIPT="$REPO_DIR/.agents/scripts/supervisor/ai-actions.sh"

PASS=0
FAIL=0
TOTAL=0

# Record a passing test result and print status.
# Args: $1 - test description message
pass() {
	local msg="$1"
	PASS=$((PASS + 1))
	TOTAL=$((TOTAL + 1))
	echo "  PASS: $msg"
	return 0
}

# Record a failing test result and print status.
# Args: $1 - test description message
fail() {
	local msg="$1"
	FAIL=$((FAIL + 1))
	TOTAL=$((TOTAL + 1))
	echo "  FAIL: $msg"
	return 0
}

# ─── Shared test environment setup ──────────────────────────────────
# Sets common env vars, stubs, and sources the actions script.
# Must be called inside a subshell. Callers can override vars after calling.
# Args: $1 - (optional) SUPERVISOR_DB path override
#        $2 - (optional) if "mkdir" also creates AI_ACTIONS_LOG_DIR
_setup_test_env() {
	local db_path="${1:-"/tmp/test-$$.db"}"
	local create_log_dir="${2:-""}"

	BLUE='' GREEN='' YELLOW='' RED='' NC=''
	SUPERVISOR_DB="$db_path"
	SUPERVISOR_LOG="/dev/null"
	SCRIPT_DIR="$REPO_DIR/.agents/scripts"
	REPO_PATH="$REPO_DIR"
	AI_ACTIONS_LOG_DIR="/tmp/test-ai-actions-logs-$$"
	if [[ "$create_log_dir" == "mkdir" ]]; then
		mkdir -p "$AI_ACTIONS_LOG_DIR"
	fi
	db() { sqlite3 -cmd ".timeout 5000" "$@" 2>/dev/null || true; }
	log_info() { :; }
	log_success() { :; }
	log_warn() { :; }
	log_error() { :; }
	log_verbose() { :; }
	sql_escape() { printf '%s' "$1" | sed "s/'/''/g"; }
	detect_repo_slug() { echo "test/repo"; }
	commit_and_push_todo() { :; }
	find_task_issue_number() { echo ""; }
	build_ai_context() { echo "# test"; }
	run_ai_reasoning() { echo '[]'; }

	source "$ACTIONS_SCRIPT"
}

# Clean up temp files created by _setup_test_env.
# Args: $1... - additional paths to remove
_cleanup_test_env() {
	rm -rf "${AI_ACTIONS_LOG_DIR:-"/tmp/test-ai-actions-logs-$$"}" "$@" 2>/dev/null || true
	return 0
}

echo "=== AI Actions Executor Tests (t1085.3) ==="
echo ""

_AI_ACTIONS_TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

source "$_AI_ACTIONS_TEST_DIR/test-ai-actions-core.sh"
source "$_AI_ACTIONS_TEST_DIR/test-ai-actions-dedup.sh"
source "$_AI_ACTIONS_TEST_DIR/test-ai-actions-subtasks.sh"

# ─── Summary ────────────────────────────────────────────────────────
echo ""
echo "=== Results: $PASS/$TOTAL passed, $FAIL failed ==="

if [[ "$FAIL" -gt 0 ]]; then
	exit 1
fi
exit 0
