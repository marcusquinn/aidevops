#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
#
# Unit tests for gh_sweep_orphan_temps() in gh-api-instrument.sh (GH#42019).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PARENT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

PASS=0
FAIL=0

assert_eq() {
	local desc="$1"
	local expected="$2"
	local actual="$3"
	if [[ "$expected" == "$actual" ]]; then
		echo "  PASS: $desc"
		PASS=$((PASS + 1))
	else
		echo "  FAIL: $desc (expected '$expected', got '$actual')"
		FAIL=$((FAIL + 1))
	fi
	return 0
}

assert_absent() {
	local desc="$1"
	local path="$2"
	if [[ ! -e "$path" && ! -L "$path" ]]; then
		echo "  PASS: $desc"
		PASS=$((PASS + 1))
	else
		echo "  FAIL: $desc (expected absent: $path)"
		FAIL=$((FAIL + 1))
	fi
	return 0
}

assert_present() {
	local desc="$1"
	local path="$2"
	if [[ -e "$path" || -L "$path" ]]; then
		echo "  PASS: $desc"
		PASS=$((PASS + 1))
	else
		echo "  FAIL: $desc (expected present: $path)"
		FAIL=$((FAIL + 1))
	fi
	return 0
}

TEST_ROOT="$(mktemp -d)"
trap 'rm -rf "$TEST_ROOT"' EXIT

export AIDEVOPS_TEMP_DIR="${TEST_ROOT}/tmp"
export AIDEVOPS_GH_API_LOG="${TEST_ROOT}/logs/gh-api-calls.log"
export AIDEVOPS_GH_API_REPORT="${TEST_ROOT}/logs/gh-api-report.json"
export AIDEVOPS_GH_TEMP_SWEEP_MIN_AGE_MINUTES=10
export AIDEVOPS_GH_TEMP_SWEEP_INTERVAL_SECONDS=3600
export TMPDIR="${TEST_ROOT}/sys-tmp"
mkdir -p "$AIDEVOPS_TEMP_DIR" "${TEST_ROOT}/logs" "$TMPDIR"

# shellcheck source=../gh-api-instrument.sh
source "${PARENT_DIR}/gh-api-instrument.sh"

# Create aged framework-owned files and directories that should be reaped.
old_files=(
	"${AIDEVOPS_TEMP_DIR}/gh-request-attempts.ABC123"
	"${AIDEVOPS_TEMP_DIR}/gh-transport-error.DEF456"
	"${AIDEVOPS_TEMP_DIR}/gh-transport-meta.GHI789"
	"${AIDEVOPS_TEMP_DIR}/aidevops-gh-response.JKL012"
	"${AIDEVOPS_TEMP_DIR}/aidevops-gh-secondary.MNO345"
	"${AIDEVOPS_TEMP_DIR}/gh-collab-err.PQR678"
)
old_dirs=(
	"${AIDEVOPS_TEMP_DIR}/gh-identity.STU901"
	"${AIDEVOPS_TEMP_DIR}/aidevops-pulse-pr-list-cache-999991"
	"${AIDEVOPS_TEMP_DIR}/aidevops-pulse-pr-list-provider-999992"
	"${AIDEVOPS_TEMP_DIR}/aidevops-pulse-pr-list-provider-cache-999993"
	"${AIDEVOPS_TEMP_DIR}/aidevops-pulse-allow-auto-merge-999994"
)

# Create entries that MUST survive: current PID dir, fresh files, unrelated files, symlinks, nested matches.
keep_self_dir="${AIDEVOPS_TEMP_DIR}/aidevops-pulse-allow-auto-merge-$$"
keep_fresh_file="${AIDEVOPS_TEMP_DIR}/aidevops-gh-response.NEW123"
keep_fresh_dir="${AIDEVOPS_TEMP_DIR}/aidevops-pulse-pr-list-cache-888888"
keep_unrelated="${AIDEVOPS_TEMP_DIR}/user-notes.txt"
keep_near_match="${AIDEVOPS_TEMP_DIR}/aidevops-gh-response.TOOLONG"
keep_nested_dir="${AIDEVOPS_TEMP_DIR}/nested"
keep_nested_file="${keep_nested_dir}/aidevops-gh-response.NES123"
symlink_target="${TEST_ROOT}/outside-target"
keep_symlink="${AIDEVOPS_TEMP_DIR}/aidevops-gh-response.SYM123"

for f in "${old_files[@]}"; do
	printf 'stale\n' >"$f"
done
for d in "${old_dirs[@]}"; do
	mkdir -p "$d"
	printf 'stale\n' >"${d}/entry"
done

mkdir -p "$keep_self_dir" "$keep_fresh_dir" "$keep_nested_dir"
printf 'self\n' >"${keep_self_dir}/entry"
printf 'fresh\n' >"$keep_fresh_file"
printf 'unrelated\n' >"$keep_unrelated"
printf 'near\n' >"$keep_near_match"
printf 'nested\n' >"$keep_nested_file"
printf 'outside\n' >"$symlink_target"
ln -s "$symlink_target" "$keep_symlink"

# Backdate aged entries (including self-PID dir, unrelated, near-match, nested, symlink target) to 120 minutes ago.
python3 - \
	"${old_files[@]}" "${old_dirs[@]}" \
	"$keep_self_dir" "$keep_unrelated" "$keep_near_match" "$keep_nested_file" <<'PY_AGE'
import os
import sys
import time

old = time.time() - 7200
for path in sys.argv[1:]:
    os.utime(path, (old, old))
PY_AGE

gh_sweep_orphan_temps --force

assert_eq "removed count equals all 6 old files plus 5 old dirs" "11" "$_GH_TEMP_SWEEP_REMOVED"

for f in "${old_files[@]}"; do
	assert_absent "old file removed: $(basename "$f")" "$f"
done
for d in "${old_dirs[@]}"; do
	assert_absent "old dir removed: $(basename "$d")" "$d"
done

assert_present "current PID allow-auto-merge dir preserved even when aged" "$keep_self_dir"
assert_present "fresh gh-response file preserved" "$keep_fresh_file"
assert_present "fresh pr-list-cache dir preserved" "$keep_fresh_dir"
assert_present "unrelated file preserved" "$keep_unrelated"
assert_present "near-match 7-char suffix file preserved" "$keep_near_match"
assert_present "nested file inside subdir preserved" "$keep_nested_file"
assert_present "symlink entry preserved" "$keep_symlink"
assert_present "symlink target untouched" "$symlink_target"

# Interval throttle skips an immediate non-forced repeat sweep.
repeat_file="${AIDEVOPS_TEMP_DIR}/aidevops-gh-secondary.REP123"
printf 'repeat\n' >"$repeat_file"
python3 - "$repeat_file" <<'PY_AGE2'
import os
import sys
import time

old = time.time() - 7200
os.utime(sys.argv[1], (old, old))
PY_AGE2

gh_sweep_orphan_temps
assert_eq "interval throttle skips repeat sweep" "0" "$_GH_TEMP_SWEEP_REMOVED"
assert_present "throttled repeat leaves new old file until next interval" "$repeat_file"

echo ""
echo "Result: $PASS passed, $FAIL failed"
if [[ "$FAIL" -gt 0 ]]; then
	exit 1
fi
exit 0
