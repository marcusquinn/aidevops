#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# Regression tests for GH#42216:
#   1. aidevops_terminate_process_tree terminates nested grandchildren even if
#      an intermediate parent exits first and the grandchild ignores SIGTERM.
#   2. worktree-helper.sh registry release removes only the caller's own
#      PID+session row without deleting the worktree, and refuses foreign rows.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || exit 1
TEST_ROOT="$(mktemp -d)"
FAILURES=0

cleanup() {
	rm -rf "$TEST_ROOT"
	return 0
}
trap cleanup EXIT

check() {
	local label="$1"
	local ok="$2"
	if [[ "$ok" == "true" ]]; then
		printf 'PASS %s\n' "$label"
	else
		printf 'FAIL %s\n' "$label" >&2
		FAILURES=$((FAILURES + 1))
	fi
	return 0
}

# 1. Nested descendant kill (including reparented grandchild that traps TERM).
# shellcheck source=../process-safety-lib.sh
source "${SCRIPT_DIR}/process-safety-lib.sh"

CHILD_PID_FILE="${TEST_ROOT}/child.pid"
GRANDCHILD_PID_FILE="${TEST_ROOT}/grandchild.pid"

bash -c '
	printf "%s\n" "$$" >"$1"
	bash -c '\''
		trap "" TERM
		printf "%s\n" "$$" >"$1"
		sleep 30
	'\'' _ "$2" &
	sleep 30
' _ "$CHILD_PID_FILE" "$GRANDCHILD_PID_FILE" &
ROOT_PID=$!

waited=0
while [[ (! -s "$CHILD_PID_FILE" || ! -s "$GRANDCHILD_PID_FILE") && "$waited" -lt 40 ]]; do
	sleep 0.1
	waited=$((waited + 1))
done
GRANDCHILD_PID=$(tr -d '[:space:]' <"$GRANDCHILD_PID_FILE" 2>/dev/null || true)
check "nested grandchild spawned" "$([[ "$GRANDCHILD_PID" =~ ^[1-9][0-9]*$ ]] && kill -0 "$GRANDCHILD_PID" 2>/dev/null && echo true || echo false)"

term_rc=0
aidevops_terminate_process_tree "$ROOT_PID" 1 || term_rc=$?
wait "$ROOT_PID" 2>/dev/null || true
gc_alive="false"
if [[ -n "$GRANDCHILD_PID" ]] && _aidevops_pid_alive_non_zombie "$GRANDCHILD_PID"; then
	gc_alive="true"
	kill -KILL "$GRANDCHILD_PID" 2>/dev/null || true
fi
check "aidevops_terminate_process_tree killed nested TERM-ignoring grandchild" "$([[ "$term_rc" -eq 0 && "$gc_alive" == "false" && -z "${_AIDEVOPS_TREE_SURVIVORS:-}" ]] && echo true || echo false)"

# 2. worktree-helper.sh registry release (own-row succeeds, foreign-row refused).
export HOME="${TEST_ROOT}/home"
mkdir -p "$HOME/.aidevops/.agent-workspace/work"
WT_DIR="${TEST_ROOT}/fake-worktree"
mkdir -p "$WT_DIR"

# shellcheck source=../shared-worktree-registry.sh
source "${SCRIPT_DIR}/shared-worktree-registry.sh"

register_worktree "$WT_DIR" "feature/auto-20261208-gh42216" --owner-pid "$$" --session "ses_own" >/dev/null

# Foreign session must be refused and row preserved.
foreign_session_rc=0
OPENCODE_PID="$$" OPENCODE_SESSION_ID="ses_other" \
	bash "${SCRIPT_DIR}/worktree-helper.sh" registry release "$WT_DIR" >/dev/null 2>&1 || foreign_session_rc=$?
check "registry release refuses mismatched session" "$([[ "$foreign_session_rc" -ne 0 ]] && echo true || echo false)"

# Foreign live PID must be refused and row preserved.
sleep 30 &
OTHER_PID=$!
foreign_pid_rc=0
OPENCODE_PID="$OTHER_PID" OPENCODE_SESSION_ID="ses_own" \
	bash "${SCRIPT_DIR}/worktree-helper.sh" registry release "$WT_DIR" >/dev/null 2>&1 || foreign_pid_rc=$?
kill -KILL "$OTHER_PID" 2>/dev/null || true
wait "$OTHER_PID" 2>/dev/null || true
check "registry release refuses mismatched PID" "$([[ "$foreign_pid_rc" -ne 0 ]] && echo true || echo false)"
check "row still present after refused releases" "$([[ -n "$(check_worktree_owner "$WT_DIR" 2>/dev/null || true)" ]] && echo true || echo false)"

# Matching PID + session succeeds and keeps the worktree directory intact.
own_rc=0
OPENCODE_PID="$$" OPENCODE_SESSION_ID="ses_own" \
	bash "${SCRIPT_DIR}/worktree-helper.sh" registry release "$WT_DIR" >/dev/null 2>&1 || own_rc=$?
check "registry release removes matching own row" "$([[ "$own_rc" -eq 0 && -z "$(check_worktree_owner "$WT_DIR" 2>/dev/null || true)" ]] && echo true || echo false)"
check "registry release keeps worktree directory intact" "$([[ -d "$WT_DIR" ]] && echo true || echo false)"

if [[ "$FAILURES" -ne 0 ]]; then
	printf '%s failure(s)\n' "$FAILURES" >&2
	exit 1
fi
printf 'All GH#42216 tests passed\n'
exit 0
