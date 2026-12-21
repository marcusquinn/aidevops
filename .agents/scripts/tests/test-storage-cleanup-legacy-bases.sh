#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# Fixture test for GH#40476: after worktree_base_dir moves, storage hygiene
# still reports the legacy base (counts, sizes, survival classes), and the
# gitlocks preview sizes pack temporaries the age gate keeps.

set -uo pipefail

TEST_NATIVE_GIT=$(command -p -v git) || {
	printf '%s\n' 'Native Git is unavailable on the system PATH' >&2
	exit 1
}
export TEST_NATIVE_GIT
GIT="$TEST_NATIVE_GIT"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || exit 1
HELPER="${SCRIPT_DIR}/storage-cleanup-helper.sh"
ROOT=$(mktemp -d)
ROOT=$(cd "$ROOT" && pwd -P) || exit 1
FAILURES=0

cleanup() {
	rm -rf "$ROOT"
	return 0
}
trap cleanup EXIT

unset GIT_DIR GIT_COMMON_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY \
	GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_NAMESPACE GIT_CEILING_DIRECTORIES \
	AIDEVOPS_WORKTREE_BASE_DIR AIDEVOPS_WORKTREES_DIR AIDEVOPS_LEGACY_WORKTREE_BASES
export HOME="${ROOT}/home"
export XDG_DATA_HOME="${HOME}/.local/share"
export AIDEVOPS_REPOS_JSON="${HOME}/.config/aidevops/repos.json"
export AIDEVOPS_LOG_DIR="${HOME}/.aidevops/logs"
export AIDEVOPS_REAL_GIT_BIN="$GIT"
# Docker sizing is out of scope; a failing stub keeps the report offline.
mkdir -p "${ROOT}/bin"
printf '#!/bin/sh\nexit 1\n' >"${ROOT}/bin/docker"
chmod +x "${ROOT}/bin/docker"
export PATH="${ROOT}/bin:${PATH}"

pass() {
	printf 'PASS %s\n' "$1"
	return 0
}
fail() {
	printf 'FAIL %s\n' "$1"
	FAILURES=$((FAILURES + 1))
	return 0
}

init_repo() {
	local repo="$1"
	mkdir -p "$repo"
	"$GIT" -C "$repo" init -q -b main
	"$GIT" -C "$repo" config user.name Test
	"$GIT" -C "$repo" config user.email test@example.invalid
	"$GIT" -C "$repo" config commit.gpgsign false
	"$GIT" -C "$repo" config gc.auto 0
	printf 'seed\n' >"${repo}/README.md"
	"$GIT" -C "$repo" add README.md
	"$GIT" -C "$repo" commit -q -m seed
	return 0
}

REPO="${HOME}/Git/repo"
OTHER="${ROOT}/other"
NEW_BASE="${ROOT}/new-base"
LEGACY="${HOME}/Git/_worktrees"
EXTRA="${ROOT}/extra-base"
init_repo "$REPO"
init_repo "$OTHER"
mkdir -p "$NEW_BASE" "$LEGACY" "$EXTRA/scratch" "${HOME}/.config/aidevops"
ln -s "$EXTRA" "${ROOT}/extra-link"
cat >"$AIDEVOPS_REPOS_JSON" <<JSON
{"worktree_base_dir":"${NEW_BASE}","initialized_repos":[{"path":"${REPO}","slug":"example/repo","local_only":false}]}
JSON

"$GIT" -C "$REPO" worktree add -q "${NEW_BASE}/repo-feature-new" -b feature/new
# Legacy base: one managed worktree inside the repo parent (relocate scope),
# one for an unmanaged repo, one stale pointer and one plain directory.
"$GIT" -C "$REPO" worktree add -q "${LEGACY}/repo-feature-old" -b feature/old
"$GIT" -C "$OTHER" worktree add -q "${LEGACY}/other-feature-x" -b feature/x
mkdir -p "${LEGACY}/repo-gone"
printf 'gitdir: %s/missing/.git/worktrees/gone\n' "$ROOT" >"${LEGACY}/repo-gone/.git"
mkdir -p "${LEGACY}/notes"
dd if=/dev/zero of="${LEGACY}/notes/blob" bs=1024 count=256 2>/dev/null

export AIDEVOPS_LEGACY_WORKTREE_BASES="${EXTRA}:${ROOT}/extra-link:${NEW_BASE}"

report=$(bash "$HELPER" report 2>&1) || fail "report exited non-zero: $report"
if [[ "$report" == *"(6 worktrees)"* &&
	"$report" == *"configured ${NEW_BASE}: 1 worktrees ("* &&
	"$report" == *"legacy ${LEGACY}: 4 worktrees ("* &&
	"$report" == *"legacy ${EXTRA}: 1 worktrees ("* ]]; then
	pass "report lists the configured and every legacy base with counts and sizes"
else
	fail "report base lines incomplete: $report"
fi
if [[ "$report" != *"extra-link"* && "$(grep -c "^ .*${NEW_BASE}:" <<<"$report")" == 1 ]]; then
	pass "report skips symlinked and duplicate legacy bases"
else
	fail "report listed a symlinked or duplicate base: $report"
fi

preview=$(bash "$HELPER" worktrees 2>&1) || fail "worktrees preview exited non-zero: $preview"
if [[ "$preview" == *"Linked worktrees: 1 under ${NEW_BASE}"* &&
	"$preview" == *"Legacy base ${LEGACY}: 4 entries; managed 1 (relocate scope 1), unmanaged 1, stale 1, other 1"* &&
	"$preview" == *"Legacy base ${EXTRA}: 1 entries; managed 0 (relocate scope 0), unmanaged 0, stale 0, other 1"* ]]; then
	pass "worktrees preview classifies why each legacy entry survives"
else
	fail "worktrees preview classification incomplete: $preview"
fi

# GH#41958: stale private retirement containers are counted with their age.
mkdir -p "${NEW_BASE}/.lifecycle-retire-old" "${NEW_BASE}/.legacy-retire-young"
python3 -c 'import os,sys,time; t=time.time()-3*86400-3600; os.utime(sys.argv[1],(t,t))' \
	"${NEW_BASE}/.lifecycle-retire-old"
report=$(bash "$HELPER" report 2>&1) || fail "report exited non-zero: $report"
preview=$(bash "$HELPER" worktrees 2>&1) || fail "worktrees preview exited non-zero: $preview"
if [[ "$report" == *"stale-retire-containers: 1 of 2 (>24h), oldest 3d 1h"* &&
	"$preview" == *"stale-retire-containers: 1 of 2 (>24h), oldest 3d 1h"* &&
	-d "${NEW_BASE}/.lifecycle-retire-old" ]]; then
	pass "report and preview show stale retirement container count and oldest age"
else
	fail "stale retirement container line missing: $report"
fi

unset AIDEVOPS_LEGACY_WORKTREE_BASES
dd if=/dev/zero of="${REPO}/.git/objects/pack/tmp_pack_young" bs=1024 count=2048 2>/dev/null
locks=$(bash "$HELPER" gitlocks 2>&1) || fail "gitlocks preview exited non-zero: $locks"
if [[ "$locks" == *"repo: stale_locks=0 tmp_packs=0 tmp_pack_bytes=2.0M (young 2.0M kept until 2+ days old)"* &&
	"$locks" == *"Pack temporaries: 2.0M found, 2.0M still inside the 2-day age gate (kept)."* &&
	-f "${REPO}/.git/objects/pack/tmp_pack_young" ]]; then
	pass "gitlocks preview sizes a young pack temporary and keeps it"
else
	fail "gitlocks preview hid the young pack temporary: $locks"
fi

# GH#43102: opt-in efficiency report is read-only, bounded and off by default.
mkdir -p "${ROOT}/stub"
printf '#!/usr/bin/env bash\ntouch "%s/probe-ran"\nsleep 5\n' "$ROOT" >"${ROOT}/stub/hot.sh"
export STORAGE_CLEANUP_HOTSPOTS_HELPER="${ROOT}/stub/hot.sh"
export STORAGE_CLEANUP_EFFICIENCY_TIMEOUT=1
default_out=$(bash "$HELPER" report 2>&1) || fail "default report failed"
if [[ ! -e "${ROOT}/probe-ran" && "$default_out" != *"efficiency findings"* && "$default_out" == *"report --efficiency"* ]]; then
	pass "default report runs no efficiency probe and shows the hint"
else
	fail "default report ran a probe or lacks hint"
fi
eff_out=$(bash "$HELPER" report --efficiency 2>&1) || fail "efficiency report failed: $eff_out"
if [[ "$eff_out" == *"efficiency findings (opt-in, read-only"* && "$eff_out" == *"CPU: unknown (sample failed or timed out"* &&
	"$eff_out" == *"Unknown:"* && "${eff_out%%aidevops efficiency findings*}" == "$default_out"* ]]; then
	pass "efficiency report keeps storage rows and reports a timed-out probe as unknown"
else
	fail "efficiency output unexpected: $eff_out"
fi
export STORAGE_CLEANUP_HOTSPOTS_HELPER="${ROOT}/stub/missing.sh"
missing_out=$(bash "$HELPER" status --efficiency 2>&1) || true
if [[ "$missing_out" == *"CPU: unknown (hotspot helper"* ]]; then
	pass "missing hotspot helper yields visible unknown"
else
	fail "missing helper not reported"
fi
for bad in "report --efficiency --apply" "all --efficiency" "tmp --efficiency" "diagnose --efficiency"; do
	# shellcheck disable=SC2086
	if bash "$HELPER" $bad >/dev/null 2>&1; then fail "accepted: $bad"; else pass "rejected: $bad"; fi
done
unset STORAGE_CLEANUP_HOTSPOTS_HELPER STORAGE_CLEANUP_EFFICIENCY_TIMEOUT

# GH#43104: growth diagnostics - warning only on sustained decline; report is read-only.
GROWTH="${SCRIPT_DIR}/storage-growth-diagnostics.py"
growth_out=$(python3 -B - "$GROWTH" <<'PY'
import importlib.util, sys, time
spec = importlib.util.spec_from_file_location("g", sys.argv[1])
g = importlib.util.module_from_spec(spec)
spec.loader.exec_module(g)
n, G = int(time.time()), g.GIB
cases = {
    "sustained": [[n - 7200, 50 * G], [n - 3600, 48 * G], [n, 45 * G]],
    "dip": [[n - 7200, 50 * G], [n - 3600, 45 * G], [n, 50 * G]],
    "stale": [[n - 32400, 50 * G], [n - 28800, 48 * G], [n - 25200, 45 * G]],
    "single": [[n, 45 * G]],
}
print(" ".join("%s=%s" % (k, g.analyse(v, n)[0]) for k, v in cases.items()))
PY
) || growth_out="error"
if [[ "$growth_out" == "sustained=warn dip=unknown stale=unknown single=unknown" ]]; then
	pass "growth trend warns only on sustained decline"
else
	fail "growth analysis unexpected: $growth_out"
fi
growth_hist="${ROOT}/growth-hist"
mkdir -p "$growth_hist"
python3 -B "$GROWTH" report --path "$ROOT" --history-dir "$growth_hist" --bases "$ROOT" >/dev/null || fail "growth report failed"
if [[ -z "$(ls -A "$growth_hist")" ]]; then
	pass "growth report does not write history"
else
	fail "growth report wrote history"
fi

# GH#43415: per-distinct-volume free space + >90% warning, trash reaper base
# resolution from repos.json, and artefact reclaim honoring repos.json base.
multi_vol_out=$(python3 -B - "$GROWTH" "$NEW_BASE" "$LEGACY" "$growth_hist" <<'PY'
import importlib.util, sys, types
from unittest.mock import patch
spec = importlib.util.spec_from_file_location("g", sys.argv[1])
g = importlib.util.module_from_spec(spec)
spec.loader.exec_module(g)
primary, secondary, hist = sys.argv[2], sys.argv[3], sys.argv[4]
def fake_volume(p):
    if p == primary:
        return ("volprimary01", 5 * g.GIB, 100 * g.GIB)  # 95% full
    return ("volsecond02", 50 * g.GIB, 100 * g.GIB)  # 50% full
args = types.SimpleNamespace(path=primary, history_dir=hist, bases=primary + ":" + secondary)
with patch.object(g, "volume", side_effect=fake_volume):
    _, lines = g.free_lines(args, 1_700_000_000)
print("\n".join(lines))
PY
) || multi_vol_out="error"
if [[ "$multi_vol_out" == *"volume volprimary01 usable free: 5.0 GiB of 100.0 GiB"* &&
	"$multi_vol_out" == *"WARNING: volume volprimary01 is 95% full (>90% threshold"* &&
	"$multi_vol_out" == *"volume volsecond02 usable free: 50.0 GiB of 100.0 GiB"* &&
	"$multi_vol_out" != *"WARNING: volume volsecond02"* ]]; then
	pass "growth report shows distinct worktree volumes and warns above 90% used"
else
	fail "multi-volume free/warning output unexpected: $multi_vol_out"
fi

reaper_bases=$(bash -c '
	source "$1/worktree-paths.sh"
	source "$1/pulse-cleanup-worktree-removal.sh"
	_cleanup_trash_reaper_bases
' _ "$SCRIPT_DIR" 2>&1) || reaper_bases="error"
if [[ "$reaper_bases" == *"${NEW_BASE}"* && "$reaper_bases" == *"${LEGACY}"* ]]; then
	pass "trash reaper resolves configured repos.json base and legacy base"
else
	fail "trash reaper bases missing repos.json or legacy base: $reaper_bases"
fi

artefact_base=$(bash -c '
	python3 - "$1/worktree-artefact-reclaim.sh" <<'\''PY'\''
import sys
from pathlib import Path
sys.path.insert(0, str(Path(sys.argv[1]).resolve().parent))
from canonical_write_worktree_base import worktree_base_dir_from_environment
print(Path(worktree_base_dir_from_environment()).expanduser())
PY
' _ "$SCRIPT_DIR" 2>&1) || artefact_base="error"
if [[ "$artefact_base" == "$NEW_BASE" ]]; then
	pass "artefact reclaim Python base resolver honors repos.json worktree_base_dir"
else
	fail "artefact reclaim base unexpected: $artefact_base (expected $NEW_BASE)"
fi

if [[ "$FAILURES" -eq 0 ]]; then
	printf 'All storage legacy-base checks passed\n'
	exit 0
fi
printf '%s storage legacy-base check(s) failed\n' "$FAILURES"
exit 1
