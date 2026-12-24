#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# GH#36626: pressure cleanup is asynchronous; admission stays fail-closed.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CORE_SCRIPT="${SCRIPT_DIR}/../pulse-dispatch-admission.sh"
TEST_ROOT=$(mktemp -d)
trap 'rm -rf "$TEST_ROOT"' EXIT
LOGFILE="${TEST_ROOT}/pulse.log"
AIDEVOPS_WORKTREE_CAPACITY_HELPER="${SCRIPT_DIR}/../cleanup-worktrees-async-helper.sh"
_PULSE_DISPATCH_UNSIGNED_INTEGER_PATTERN='^[0-9]+$'
LAUNCHES=0
COUNT=149
# shellcheck source=../disk-capacity-lib.sh
source "${SCRIPT_DIR}/../disk-capacity-lib.sh"

extract_helper() {
	local name="$1"
	awk -v name="$name" '$0 ~ "^" name "\\(\\) \\{" {capture=1} capture {print} capture && /^}$/ {exit}' "$CORE_SCRIPT"
	return 0
}
PRODUCTION_COUNT_HELPER=$(extract_helper _dispatch_registered_worktree_count)
eval "${PRODUCTION_COUNT_HELPER/_dispatch_registered_worktree_count/_production_dispatch_registered_worktree_count}"
eval "$(extract_helper _dispatch_launch_pressure_cleanup)"
eval "$(extract_helper _dispatch_worktree_capacity_gate)"
eval "$(extract_helper _dispatch_cleanup_disk_pressure)"

git() {
	local ignored="${1:-}"
	[[ "$ignored" != "" ]] || return 1
	printf 'worktree /repo/main\nHEAD abc\n\nworktree /repo/live\nHEAD def\n\nworktree /repo/gone\nprunable absent\n\n'
	return 0
}
[[ "$(_production_dispatch_registered_worktree_count "$TEST_ROOT")" == 2 ]]

_dispatch_registered_worktree_count() {
	[[ "$COUNT" != unknown ]] || return 1
	printf '%s\n' "$COUNT"
	return 0
}
_preflight_launch_async_cleanup() {
	local helper="$1"
	local log="$2"
	local name="$3"
	[[ "$helper" == "$AIDEVOPS_WORKTREE_CAPACITY_HELPER" && "$name" == worktrees && -n "$log" ]] || return 1
	[[ "$CLEANUP_WORKTREES_ASYNC_CADENCE_MIN" == 0 ]] || return 1
	LAUNCHES=$((LAUNCHES + 1))
	return 0
}
# Calling either inline cleanup or its timeout wrapper is a test failure.
INLINE_RUNS=0
cleanup_worktrees() { INLINE_RUNS=$((INLINE_RUNS + 1)); return 99; }
run_stage_with_timeout() { INLINE_RUNS=$((INLINE_RUNS + 1)); return 99; }

_dispatch_worktree_capacity_gate "$TEST_ROOT" 36626 owner/repo 200
[[ "$LAUNCHES" == 0 ]]
# Absolute cleanup threshold (150) applies before 80% of the cap (160).
COUNT=150
_dispatch_worktree_capacity_gate "$TEST_ROOT" 36626 owner/repo 200
[[ "$LAUNCHES" == 1 ]]
COUNT=199
_dispatch_worktree_capacity_gate "$TEST_ROOT" 36626 owner/repo 200
[[ "$LAUNCHES" == 1 ]]
COUNT=200
if _dispatch_worktree_capacity_gate "$TEST_ROOT" 36626 owner/repo 200; then exit 1; fi
[[ "$LAUNCHES" == 1 ]]
COUNT=unknown
if _dispatch_worktree_capacity_gate "$TEST_ROOT" 36626 owner/repo 200; then exit 1; fi
[[ "$LAUNCHES" == 1 ]]

AIDEVOPS_DISPATCH_PRESSURE_CLEANUP_STARTED=0
if _dispatch_cleanup_disk_pressure 36626 owner/repo "$TEST_ROOT" below-minimum 100 1; then exit 1; fi
[[ "$LAUNCHES" == 2 ]]
if _dispatch_cleanup_disk_pressure 36626 owner/repo "$TEST_ROOT" below-minimum 100 1; then exit 1; fi
[[ "$LAUNCHES" == 2 ]]
[[ "$INLINE_RUNS" == 0 ]]
printf 'PASS: prunable exclusion, cleanup-threshold trigger, launch deduplication, cap/unknown/disk fail-closed, no inline cleanup\n'

# GH#41726: pulse disk admission defaults to the blocking soft-quota policy,
# reserves each admitted footprint in the shared ledger, refuses the
# candidate that would overrun quota headroom, and releases unlaunched ones.
eval "$(extract_helper _dispatch_disk_admission)"
eval "$(extract_helper _dispatch_disk_reservation_release)"
export AIDEVOPS_DISK_STATE_DIR="${TEST_ROOT}/disk-state"
SEEN_SOFT_POLICY=""
SEEN_REPO=""
SEEN_RESERVED=""
aidevops_worktree_capacity_check() {
	SEEN_SOFT_POLICY="${AIDEVOPS_DISK_QUOTA_SOFT_POLICY:-}"
	SEEN_REPO="${2:-}"
	SEEN_RESERVED="${3:-}"
	AIDEVOPS_DISK_QUOTA_STATE=limited
	AIDEVOPS_DISK_QUOTA_ADMISSION_HEADROOM_KB=31457280
	AIDEVOPS_DISK_FILESYSTEM_AVAILABLE_KB=104857600
	AIDEVOPS_DISK_FOOTPRINT_KB=6920601
	AIDEVOPS_DISK_FOOTPRINT_FLOOR_KB=6920601
	AIDEVOPS_DISK_CAPACITY_REASON=available
	return 0
}
# The locked quota re-probe is covered by test-disk-capacity-lib.sh; here the
# stubbed snapshot above stays authoritative.
SEEN_ADMIT_POLICY=""
_aidevops_disk_reservation_refresh_quota() {
	SEEN_ADMIT_POLICY="${AIDEVOPS_DISK_QUOTA_SOFT_POLICY:-}"
	return 0
}
unset AIDEVOPS_DISK_QUOTA_SOFT_POLICY
_dispatch_disk_reservation_epoch=""
_dispatch_disk_reservation_kb=0
for candidate in 1 2 3 4; do
	_dispatch_disk_reservation_epoch=""
	_dispatch_disk_admission "$candidate" owner/repo "$TEST_ROOT" /repo/main
	[[ -n "$_dispatch_disk_reservation_epoch" && "$_dispatch_disk_reservation_kb" == 6920601 ]]
done
[[ "$SEEN_SOFT_POLICY" == block && "$SEEN_ADMIT_POLICY" == block && "$SEEN_REPO" == /repo/main && "$SEEN_RESERVED" == $((6920601 * 3)) ]]
[[ "$(aidevops_disk_reservation_total_kb)" == $((6920601 * 4)) ]]
LAUNCHES_BEFORE_REFUSAL="$LAUNCHES"
AIDEVOPS_DISPATCH_PRESSURE_CLEANUP_STARTED=0
if _dispatch_disk_admission 5 owner/repo "$TEST_ROOT" /repo/main; then exit 1; fi
grep -q 'Dispatch blocked for #5 in owner/repo: disk space critical (reason=quota-below-footprint' "$LOGFILE"
[[ "$LAUNCHES" == $((LAUNCHES_BEFORE_REFUSAL + 1)) ]]
# Candidate 4 did not launch: releasing it frees room for candidate 5.
_dispatch_disk_reservation_release 4 owner/repo
[[ -z "$_dispatch_disk_reservation_epoch" && "$(aidevops_disk_reservation_total_kb)" == $((6920601 * 3)) ]]
_dispatch_disk_admission 5 owner/repo "$TEST_ROOT" /repo/main
SEEN_ADMIT_POLICY=""
AIDEVOPS_DISK_QUOTA_SOFT_POLICY=warn _dispatch_disk_admission 6 owner/repo "$TEST_ROOT" /repo/main || true
[[ "$SEEN_SOFT_POLICY" == warn && "$SEEN_ADMIT_POLICY" == warn ]]
unset AIDEVOPS_DISK_STATE_DIR
printf 'PASS: disk admission blocks soft overrun by default, reserves footprints, refuses the overrun candidate and releases unlaunched ones\n'

# Exercise the production systemd command builder without starting a service.
# shellcheck source=../pulse-dispatch-preflight-lib.sh
source "${SCRIPT_DIR}/../pulse-dispatch-preflight-lib.sh"
systemd-run() {
	local arguments="$*"
	[[ "$arguments" == *"AIDEVOPS_WORKTREE_PRESERVE_PATTERNS=custom-keep"* ]] || return 1
	[[ "$arguments" == *"AIDEVOPS_MAX_WORKTREES=17"* ]] || return 1
	[[ "$arguments" == *"CLEANUP_WORKTREES_ASYNC_CADENCE_MIN=0"* ]] || return 1
	return 0
}
AIDEVOPS_WORKTREE_PRESERVE_PATTERNS=custom-keep
AIDEVOPS_MAX_WORKTREES=17
CLEANUP_WORKTREES_ASYNC_CADENCE_MIN=0
_preflight_launch_systemd_cleanup "$AIDEVOPS_WORKTREE_CAPACITY_HELPER" "$LOGFILE" worktrees
printf 'PASS: systemd retains custom preservation and pressure settings\n'

CORE_SCRIPT="${SCRIPT_DIR}/../cleanup-worktrees-async-helper.sh"
eval "$(extract_helper _worktree_cap_and_threshold)"
eval "$(extract_helper _worktree_pressure_present)"
_missing_metadata_repo_paths() { printf '/repo\n'; return 0; }
DISK_OK=1
aidevops_worktree_capacity_check() { return "$DISK_OK"; }
DISK_OK=0
AIDEVOPS_MAX_WORKTREES=2
_worktree_pressure_present
AIDEVOPS_MAX_WORKTREES=3
if _worktree_pressure_present; then exit 1; fi
DISK_OK=1
_worktree_pressure_present
printf 'PASS: async cadence bypass detects worktree and disk pressure\n'
