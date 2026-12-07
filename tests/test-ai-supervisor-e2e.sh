#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# shellcheck disable=SC2034,SC1090,SC2030,SC2031,SC2317,SC2329
# SC2034: Variables set for sourced scripts (BLUE, SUPERVISOR_DB, etc.)
# SC1090: Non-constant source paths (test harness pattern)
# SC2030: PATH modification inside subshells is intentional — each test
#         runs in a ( ... ) subshell for isolation, and export PATH is
#         needed so sourced scripts and child processes see mock binaries.
# SC2031: Companion to SC2030 — PATH changes in subshells are intentional;
#         each test subshell is isolated by design, so the change not
#         persisting to the parent is the expected and desired behaviour.
# SC2317: Commands inside subshell test functions appear unreachable to ShellCheck
# SC2329: _test_* functions defined and called inline; ShellCheck cannot trace subshell calls
#
# test-ai-supervisor-e2e.sh - End-to-end tests for AI Supervisor pipeline (t1085.7)
#
# Tests:
#   1. Dry-run mode with mock context
#   2. Token budget tracking
#   3. Cost reporting
#   4. Integration test against live repo
#   5. Mailbox/memory/pattern integration verification
#   6. Issue audit integration (t1085.6)
#   7. Pipeline error handling
#
# Usage: bash tests/test-ai-supervisor-e2e.sh [--live]
#   --live  Run integration tests against the actual repo (requires gh CLI)
# Exit codes: 0 = all pass, 1 = failures

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SUPERVISOR_DIR="$REPO_DIR/.agents/scripts/supervisor"
SCRIPTS_DIR="$REPO_DIR/.agents/scripts"

# Test state
PASS=0
FAIL=0
SKIP=0
TOTAL=0
LIVE_MODE=false

# Parse args
while [[ $# -gt 0 ]]; do
	case "$1" in
	--live)
		LIVE_MODE=true
		shift
		;;
	--help | -h)
		echo "Usage: bash tests/test-ai-supervisor-e2e.sh [--live]"
		echo ""
		echo "Options:"
		echo "  --live  Run integration tests against the actual repo (requires gh CLI)"
		echo "  --help  Show this help"
		exit 0
		;;
	*)
		echo "Unknown option: $1" >&2
		exit 1
		;;
	esac
done

# Test helpers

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

# Record a skipped test result and print status.
# Args: $1 - test description message
skip() {
	local msg="$1"
	SKIP=$((SKIP + 1))
	TOTAL=$((TOTAL + 1))
	echo "  SKIP: $msg"
	return 0
}

# Temp directory for test artifacts
TEST_TMP=""
setup_test_env() {
	TEST_TMP=$(mktemp -d)
	mkdir -p "$TEST_TMP/logs" "$TEST_TMP/db"
}

cleanup_test_env() {
	[[ -n "$TEST_TMP" && -d "$TEST_TMP" ]] && rm -rf "$TEST_TMP"
}
trap cleanup_test_env EXIT

setup_test_env

# Create a mock gh script that returns fast mock data
# Used by tests that need to avoid slow GitHub API calls
MOCK_GH="$TEST_TMP/mock-bin/gh"
mkdir -p "$TEST_TMP/mock-bin"
cat >"$MOCK_GH" <<'MOCKGH'
#!/usr/bin/env bash
# Mock gh CLI for testing — returns realistic but fast data
case "$1" in
issue)
	case "$2" in
	list) echo '[{"number":1,"title":"Test issue","labels":[{"name":"bug"}],"createdAt":"2026-02-01T00:00:00Z","comments":[],"assignees":[{"login":"user1"}]}]' ;;
	view) echo '{"number":1,"state":"OPEN"}' ;;
	*) echo '{}' ;;
	esac
	;;
pr)
	case "$2" in
	list) echo '[{"number":10,"title":"Test PR","state":"OPEN","createdAt":"2026-02-15T00:00:00Z","mergedAt":null,"closedAt":null,"reviews":[],"statusCheckRollup":[],"headRefName":"feature/test","author":{"login":"user1"}}]' ;;
	view) echo '{"number":10,"state":"OPEN"}' ;;
	*) echo '{}' ;;
	esac
	;;
auth) return 0 ;;
label) return 0 ;;
*) echo '{}' ;;
esac
exit 0
MOCKGH
chmod +x "$MOCK_GH"

# PATH with mock gh prepended (for tests that need fast gh)
MOCK_PATH="$TEST_TMP/mock-bin:$PATH"

echo "=== AI Supervisor End-to-End Tests (t1085.7) ==="
echo "Repo: $REPO_DIR"
echo "Live mode: $LIVE_MODE"
echo ""

# ─── Section 1: Syntax Checks ──────────────────────────────────────
echo "--- Section 1: Syntax Checks ---"

for script in ai-context.sh ai-reason.sh ai-actions.sh; do
	if bash -n "$SUPERVISOR_DIR/$script" 2>/dev/null; then
		pass "$script passes bash -n"
	else
		fail "$script has syntax errors"
		bash -n "$SUPERVISOR_DIR/$script" 2>&1 | head -3
	fi
done

# Check issue-audit.sh if it exists (t1085.6 dependency)
if [[ -f "$SUPERVISOR_DIR/issue-audit.sh" ]]; then
	if bash -n "$SUPERVISOR_DIR/issue-audit.sh" 2>/dev/null; then
		pass "issue-audit.sh passes bash -n"
	else
		fail "issue-audit.sh has syntax errors"
	fi
else
	skip "issue-audit.sh not present (t1085.6 not merged yet)"
fi

echo ""

# Test sections live in sibling modules, sourced in order (shared global state).
_E2E_TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=./test-ai-supervisor-e2e-dryrun.sh
source "$_E2E_TESTS_DIR/test-ai-supervisor-e2e-dryrun.sh"
# shellcheck source=./test-ai-supervisor-e2e-safety-integration.sh
source "$_E2E_TESTS_DIR/test-ai-supervisor-e2e-safety-integration.sh"
# shellcheck source=./test-ai-supervisor-e2e-live-errors.sh
source "$_E2E_TESTS_DIR/test-ai-supervisor-e2e-live-errors.sh"

# ─── Summary ────────────────────────────────────────────────────────
echo "=== Results: $PASS passed, $FAIL failed, $SKIP skipped (of $TOTAL total) ==="
echo ""

if [[ "$FAIL" -gt 0 ]]; then
	echo "FAILED — $FAIL test(s) need attention"
	exit 1
fi

echo "ALL TESTS PASSED"
exit 0
