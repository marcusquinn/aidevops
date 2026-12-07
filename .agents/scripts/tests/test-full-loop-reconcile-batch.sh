#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
#
# Regression tests for GH#42054: single-pass full_loop_reconcile_cleanup_receipts
# with log extraction, registry batch retirement verification, and same-pass archival.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPTS_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

TMP_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/aidevops-wave11-reconcile.XXXXXX")
trap 'rm -rf "$TMP_ROOT"' EXIT
TMP_ROOT=$(cd "$TMP_ROOT" && pwd -P)

export AIDEVOPS_FULL_LOOP_CLEANUP_DIR="${TMP_ROOT}/receipts"
export AIDEVOPS_CLEANUP_LOG="${TMP_ROOT}/cleanup_worktrees.log"
export AIDEVOPS_LIFECYCLE_STATE_DIR="${TMP_ROOT}/lifecycle-state"
export AIDEVOPS_CLEANUP_RECEIPT_ARCHIVE_DAYS=1

mkdir -p "$AIDEVOPS_FULL_LOOP_CLEANUP_DIR"

# shellcheck source=../full-loop-cleanup-receipt.sh
source "${SCRIPTS_ROOT}/full-loop-cleanup-receipt.sh"

WT_LOG="${TMP_ROOT}/wt-from-log"
WT_REG="${TMP_ROOT}/wt-from-registry"
WT_UNPROVEN="${TMP_ROOT}/wt-unproven"
WT_LIVE="${TMP_ROOT}/wt-live"
mkdir -p "$WT_LIVE"

printf '[2026-12-01T00:00:00Z] [test] worktree-removed: %s — branch-merged — mode=permanent\n' \
	"$WT_LOG" >"$AIDEVOPS_CLEANUP_LOG"

python3 -E -s -B - "${SCRIPTS_ROOT}/../worker-lifecycle" "$AIDEVOPS_LIFECYCLE_STATE_DIR" "$WT_REG" <<'PY'
import sys
from pathlib import Path
from uuid import uuid4

sys.path.insert(0, sys.argv[1])
from worker_lifecycle.storage import LifecycleRegistry

store = LifecycleRegistry.initialize(Path(sys.argv[2]))
with store.connection(write=True) as conn:
    ev_id = str(uuid4())
    store._event(conn, ev_id, {
        "type": "reconstructible-worktree-retired",
        "source": sys.argv[3],
        "repo": "example/repo",
        "branch": "refs/heads/feature/reg",
    })
    conn.execute("UPDATE events SET recorded_at=? WHERE event_id=?", ("2026-12-01T02:00:00Z", ev_id))
PY

write_receipt() {
	local file="$1" pr="$2" wt="$3" branch="$4"
	jq -cn --arg wt "$wt" --arg branch "$branch" --argjson pr "$pr" '{
		schema_version: 1,
		repository: "example/repo",
		pr_number: $pr,
		worktree: $wt,
		branch: $branch,
		executor_completion_state: "FINALIZATION_PENDING",
		resource_cleanup_state: "CLEANUP_DEFERRED",
		release_status: "pending",
		owner: {pid: 999999, process_identity: "old", session: "s1"},
		cleanup_lease: {state: "pending", pid: null, acquired_at: null},
		created_at: "2026-12-01T01:00:00Z",
		updated_at: "2026-12-01T01:00:00Z",
		cleaned_at: null
	}' >"$file"
	return 0
}

R_LOG="${AIDEVOPS_FULL_LOOP_CLEANUP_DIR}/example_repo-101.json"
R_REG="${AIDEVOPS_FULL_LOOP_CLEANUP_DIR}/example_repo-102.json"
R_UNPROVEN="${AIDEVOPS_FULL_LOOP_CLEANUP_DIR}/example_repo-103.json"
R_LIVE="${AIDEVOPS_FULL_LOOP_CLEANUP_DIR}/example_repo-104.json"

write_receipt "$R_LOG" 101 "$WT_LOG" "feature/log"
write_receipt "$R_REG" 102 "$WT_REG" "feature/reg"
write_receipt "$R_UNPROVEN" 103 "$WT_UNPROVEN" "feature/unproven"
write_receipt "$R_LIVE" 104 "$WT_LIVE" "feature/live"

full_loop_reconcile_cleanup_receipts

jq -e '.resource_cleanup_state == "CLEANED"' "$R_LOG" >/dev/null
printf 'PASS: log-evidenced missing worktree transitioned to CLEANED in single pass\n'
jq -e '.resource_cleanup_state == "CLEANED"' "$R_REG" >/dev/null
printf 'PASS: registry-evidenced reconstructible retirement transitioned to CLEANED\n'
jq -e '.resource_cleanup_state == "CLEANUP_DEFERRED"' "$R_UNPROVEN" >/dev/null
printf 'PASS: missing worktree without proof stays CLEANUP_DEFERRED\n'
jq -e '.resource_cleanup_state == "CLEANUP_DEFERRED"' "$R_LIVE" >/dev/null
printf 'PASS: live worktree stays CLEANUP_DEFERRED\n'

# Also verify reconciliation works when cleanup_worktrees.log does not exist at all
rm -f "$AIDEVOPS_CLEANUP_LOG"
R_REG2="${AIDEVOPS_FULL_LOOP_CLEANUP_DIR}/example_repo-105.json"
write_receipt "$R_REG2" 105 "$WT_REG" "feature/reg"
full_loop_reconcile_cleanup_receipts
jq -e '.resource_cleanup_state == "CLEANED"' "$R_REG2" >/dev/null
printf 'PASS: registry-evidenced reconciliation runs even when cleanup_worktrees.log is absent\n'
