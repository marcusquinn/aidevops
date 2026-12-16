#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# GH#43097: managed worktree resume refreshes recorded-identity process
# evidence once before `ready`, so a hard-killed owner whose launch record
# still says running does not fail quiescence on every dispatch cycle.
# Launches still unknown after the refresh must stay refused.

set -euo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
TARGET_SCRIPT="${TEST_DIR}/../pulse-dispatch-worker-launch-worktree.sh"

TESTS_RUN=0
TESTS_FAILED=0

print_result() {
	local test_name="$1"
	local passed="$2"
	TESTS_RUN=$((TESTS_RUN + 1))
	if [[ "$passed" -eq 0 ]]; then
		printf 'PASS %s\n' "$test_name"
		return 0
	fi
	printf 'FAIL %s\n' "$test_name"
	TESTS_FAILED=$((TESTS_FAILED + 1))
	return 0
}

TEST_ROOT=$(mktemp -d)
trap 'rm -rf "$TEST_ROOT"' EXIT

# Stub lifetime helper: `ready` fails until reconcile-processes records a
# finished launch (STUB_MODE=finished); STUB_MODE=unknown never records it.
cat >"${TEST_ROOT}/worktree-managed-lifetime.py" <<'PY'
import os, sys
operation, marker = sys.argv[1], os.environ["STUB_MARKER"]
with open(marker + ".calls", "a", encoding="utf-8") as handle:
    handle.write(operation + "\n")
if operation == "reconcile-processes":
    if os.environ.get("STUB_MODE") in ("finished", "already"):
        open(marker, "w", encoding="utf-8").close()
    sys.exit(0)
if operation == "ready":
    if os.path.exists(marker):
        sys.exit(0)
    sys.stderr.write("ValueError: recorded process is not reconciled as finished\n")
    sys.exit(1)
sys.exit(2)
PY

# shellcheck source=../pulse-dispatch-worker-launch-worktree.sh
source "$TARGET_SCRIPT"
SCRIPT_DIR="$TEST_ROOT"

# Args: mode. Prints "<rc> <comma-separated helper calls>".
run_case() {
	local mode="$1"
	local rc=0
	export STUB_MODE="$mode" STUB_MARKER="${TEST_ROOT}/marker-${mode}"
	if [[ "$mode" == "already" ]]; then
		: >"$STUB_MARKER"
	fi
	_dlw_managed_worktree_ready "$TEST_ROOT" 2>/dev/null || rc=$?
	printf '%s %s\n' "$rc" "$(paste -sd, "${STUB_MARKER}.calls")"
	return 0
}

result=$(run_case finished)
rc=0
[[ "$result" == "0 ready,reconcile-processes,ready" ]] || rc=1
print_result "stale running owner is reconciled once, then ready passes (${result})" "$rc"

result=$(run_case unknown)
rc=0
[[ "$result" == "1 ready,reconcile-processes,ready" ]] || rc=1
print_result "launch still unknown after reconcile stays refused (${result})" "$rc"

result=$(run_case already)
rc=0
[[ "$result" == "0 ready" ]] || rc=1
print_result "ready generation does not reconcile (${result})" "$rc"

printf '\nRan %s tests, %s failed.\n' "$TESTS_RUN" "$TESTS_FAILED"
[[ "$TESTS_FAILED" -eq 0 ]] || exit 1
exit 0
