#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
#
# Fixture test for GH#43754: read-only agent workspace pack and OpenCode V2
# data visibility in storage-cleanup-helper.sh and storage_diagnose_stores.py.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || exit 1
HELPER="${SCRIPT_DIR}/storage-cleanup-helper.sh"
WORK_REPORT="${SCRIPT_DIR}/storage_work_report.py"
ROOT=$(mktemp -d)
ROOT=$(cd "$ROOT" && pwd -P) || exit 1
FAILURES=0

cleanup() {
	rm -rf "$ROOT"
	return 0
}
trap cleanup EXIT

pass() {
	printf 'PASS %s\n' "$1"
	return 0
}

fail() {
	printf 'FAIL %s\n' "$1"
	FAILURES=$((FAILURES + 1))
	return 0
}

export HOME="${ROOT}/home"
export XDG_DATA_HOME="${HOME}/.local/share"
export AIDEVOPS_WORK_DIR="${HOME}/.aidevops/.agent-workspace/work"
export AIDEVOPS_OPENCODE_V2_ROOT="${HOME}/.aidevops/runtimes/opencode-v2"
export AIDEVOPS_LOG_DIR="${HOME}/.aidevops/logs"
export AIDEVOPS_REPOS_JSON="${HOME}/.config/aidevops/repos.json"
mkdir -p "${ROOT}/bin" "${AIDEVOPS_WORK_DIR}/pack-alpha/sub/_Archive" "${AIDEVOPS_WORK_DIR}/pack-beta" \
	"${AIDEVOPS_OPENCODE_V2_ROOT}/data" "${HOME}/.config/aidevops" "${ROOT}/outside"
printf '#!/bin/sh\nexit 1\n' >"${ROOT}/bin/docker"
chmod +x "${ROOT}/bin/docker"
export PATH="${ROOT}/bin:${PATH}"

dd if=/dev/zero of="${AIDEVOPS_WORK_DIR}/pack-alpha/asset.bin" bs=1024 count=512 2>/dev/null
dd if=/dev/zero of="${AIDEVOPS_WORK_DIR}/pack-beta/small.bin" bs=1024 count=64 2>/dev/null
dd if=/dev/zero of="${ROOT}/outside/huge.bin" bs=1024 count=2048 2>/dev/null
ln -s "${ROOT}/outside" "${AIDEVOPS_WORK_DIR}/pack-beta/linked-out"

# 1. storage_work_report.py JSON output: top packs, same-volume _Archive, symlink ignored, no full path leak.
json_out=$(python3 -B "$WORK_REPORT" "$AIDEVOPS_WORK_DIR" 15 1 --json) || fail "work report json failed"
if [[ "$json_out" == *'"pack-alpha"'* && "$json_out" == *'same-volume _Archive in pack-alpha'* && "$json_out" != *"$HOME"* ]]; then
	pass "storage_work_report reports top pack, detects same-volume _Archive, and omits full home path"
else
	fail "storage_work_report unexpected output: $json_out"
fi

total_kib=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["total_kib"])' "$json_out")
if [[ "$total_kib" -ge 512 && "$total_kib" -lt 1500 ]]; then
	pass "storage_work_report ignores external symlink targets (total_kib=${total_kib})"
else
	fail "storage_work_report followed symlink or miscounted (total_kib=${total_kib})"
fi

# 2. storage-cleanup-helper.sh report surfaces read-only work row.
report=$(bash "$HELPER" report 2>&1) || fail "cleanup report failed: $report"
if [[ "$report" == *"work "* && "$report" == *"agent work packs (read-only; never auto-cleaned)"* && "$report" == *"same-volume _Archive in pack-alpha"* ]]; then
	pass "cleanup report shows read-only work row with pack summary and same-volume _Archive warning"
else
	fail "cleanup report missing work row details: $report"
fi

# 3. work is never a mutable cleanup target.
if bash "$HELPER" work >/dev/null 2>&1; then
	fail "cleanup accepted read-only work row as a mutable store"
else
	pass "cleanup rejects work as a mutable cleanup target"
fi

# 4. storage_diagnose_stores.py registers aidevops-work and opencode-v2-data as protected stores.
diag_check=$(PYTHONPATH="$SCRIPT_DIR" python3 -B -c '
import storage_diagnose_stores as s
cat = {item["label"]: item for item in s.store_catalogue("macos", [])}
for key in ("aidevops-work", "opencode-v2-data"):
    assert key in cat, f"missing {key}"
    assert cat[key]["protected"], f"{key} must be protected"
    assert cat[key]["roots"], f"{key} has no roots"
    assert not cat[key].get("overlaps"), f"{key} overlaps earlier store"
print("OK")
') || fail "storage_diagnose_stores validation failed"
if [[ "$diag_check" == "OK" ]]; then
	pass "storage_diagnose_stores registers aidevops-work and opencode-v2-data as protected non-overlapping stores"
else
	fail "storage_diagnose_stores check output: $diag_check"
fi

if [[ "$FAILURES" -gt 0 ]]; then
	printf '%s test(s) failed\n' "$FAILURES" >&2
	exit 1
fi
printf 'All storage workspace hygiene tests passed.\n'
exit 0
