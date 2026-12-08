#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# GH#41530: warm worktree pool — config opt-in, preservation proof, reset/clean
# semantics and acquire/slot-creation decisions (registry leaves stubbed; the
# rotation record contract is covered by test_worktree_lifetime_pool.py).

set -uo pipefail

SCRIPTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/test-worktree-pool.XXXXXX")"
trap 'rm -rf "$TEST_ROOT"' EXIT
export HOME="${TEST_ROOT}/home"
mkdir -p "$HOME"
export GIT_CONFIG_GLOBAL="${TEST_ROOT}/gitconfig"
git config --global user.email t@example.invalid
git config --global user.name t
git config --global init.defaultBranch main
git config --global protocol.file.allow always

PASS=0
FAIL=0
check() {
	local name="$1" rc="$2"
	if [[ "$rc" -eq 0 ]]; then
		PASS=$((PASS + 1))
		printf '  PASS %s\n' "$name"
	else
		FAIL=$((FAIL + 1))
		printf '  FAIL %s\n' "$name"
	fi
	return 0
}

LOGFILE="${TEST_ROOT}/pulse.log"
: >"$LOGFILE"
export LOGFILE
# shellcheck source=../pulse-dispatch-worker-launch-pool.sh
source "${SCRIPTS_DIR}/pulse-dispatch-worker-launch-pool.sh"
eval "$(awk '/^_dispatch_class_worktree_pool_size\(\) \{/,/^}$/ { print }' "${SCRIPTS_DIR}/pulse-capacity-alloc.sh")"

# --- 1. Config opt-in -------------------------------------------------------
REPOS_JSON="${TEST_ROOT}/repos.json"
export REPOS_JSON
cat >"$REPOS_JSON" <<'JSON'
{"initialized_repos":[{"slug":"o/r","dispatch_classes":{
 "a":{"worktree_pool":4},"b":{"max_share_pct":50},"c":{"worktree_pool":0},
 "d":{"worktree_pool":"3"},"e":{"worktree_pool":2.5},"f":{"worktree_pool":65},"g":{"worktree_pool":64}}}]}
JSON
sizes=""
for class in a b c d e f g missing; do
	sizes+="$(_dispatch_class_worktree_pool_size o/r "$class" "") "
done
rc=0
[[ "$sizes" == "4 0 0 0 0 0 64 0 " ]] || rc=1
check "worktree_pool is opt-in: only integers 1-64 enable it" "$rc"
rc=0
[[ "$(_dispatch_class_worktree_pool_size other/repo a "")" == "0" ]] || rc=1
check "an unconfigured repo never pools" "$rc"

# --- fixture repo: origin + canonical clone + pool-named worktrees ----------
ORIGIN="${TEST_ROOT}/origin.git"
REPO="${TEST_ROOT}/repo"
git init -q --bare "$ORIGIN"
git clone -q "$ORIGIN" "$REPO" 2>/dev/null
printf '{}\n' >"${REPO}/package-lock.json"
printf 'base\n' >"${REPO}/file.txt"
git -C "$REPO" add -A
git -C "$REPO" commit -q -m base
git -C "$REPO" push -q origin main
git -C "$REPO" remote set-head origin main >/dev/null 2>&1
BASE_OID=$(git -C "$REPO" rev-parse HEAD)
make_slot() {
	local slot="$1" branch="$2"
	git -C "$REPO" worktree add -q -b "$branch" "${TEST_ROOT}/repo-pool-cls-${slot}" "$BASE_OID"
	return 0
}
make_slot 1 feature/auto-old-gh1
make_slot 2 feature/auto-old-gh2
git -C "$REPO" worktree add -q -b feature/other-gh3 "${TEST_ROOT}/repo-other-gh3" "$BASE_OID"
SLOT1="${TEST_ROOT}/repo-pool-cls-1"
SLOT2="${TEST_ROOT}/repo-pool-cls-2"

rows=$(_dlwp_list_slots "$REPO" cls)
rc=0
[[ "$(wc -l <<<"$rows" | tr -d ' ')" == "2" && "$rows" == *$'\tfeature/auto-old-gh1\t1'* && "$rows" != *other* ]] || rc=1
check "slot listing matches only <repo>-pool-<class>-<n> trees" "$rc"
rc=0
[[ -z "$(_dlwp_list_slots "$REPO" nomatch)" ]] || rc=1
check "another class's slots are never listed" "$rc"

# --- 2. Preservation proof ---------------------------------------------------
GH_PULLS="${TEST_ROOT}/pulls.json"
gh() {
	[[ "${GH_FAIL:-0}" != 1 ]] || return 1
	cat "$GH_PULLS"
	return 0
}
echo '[]' >"$GH_PULLS"
rc=0
_dlwp_preserved "$SLOT1" o/r "$BASE_OID" || rc=$?
check "a clean tree contained in the default branch is preserved" "$rc"

printf 'dirty\n' >"${SLOT1}/untracked.txt"
rc=1
_dlwp_preserved "$SLOT1" o/r "$BASE_OID" || rc=0
check "untracked work is never treated as preserved" "$rc"
rm -f "${SLOT1}/untracked.txt"

printf 'work\n' >"${SLOT2}/file.txt"
git -C "$SLOT2" commit -q -am work
HEAD2=$(git -C "$SLOT2" rev-parse HEAD)
rc=1
_dlwp_preserved "$SLOT2" o/r "$BASE_OID" || rc=0
check "commits without a closed PR on that exact head are not preserved" "$rc"

printf '[[{"state":"open","head":{"sha":"%s","repo":{"full_name":"o/r"}},"base":{"repo":{"full_name":"o/r"}}}]]\n' "$HEAD2" >"$GH_PULLS"
rc=1
_dlwp_preserved "$SLOT2" o/r "$BASE_OID" || rc=0
check "a tree whose PR is still open is never reacquired" "$rc"

printf '[[{"state":"closed","head":{"sha":"%s","repo":{"full_name":"o/r"}},"base":{"repo":{"full_name":"o/r"}}},{"state":"open","head":{"sha":"%s","repo":{"full_name":"o/r"}},"base":{"repo":{"full_name":"o/r"}}}]]\n' "$HEAD2" "$HEAD2" >"$GH_PULLS"
rc=1
_dlwp_preserved "$SLOT2" o/r "$BASE_OID" || rc=0
check "any open PR on the head vetoes a closed one" "$rc"

printf '[[{"state":"closed","head":{"sha":"%s","repo":{"full_name":"o/r"}},"base":{"repo":{"full_name":"o/r"}}}]]\n' "$HEAD2" >"$GH_PULLS"
rc=0
_dlwp_preserved "$SLOT2" o/r "$BASE_OID" || rc=$?
check "a merged or closed PR on the exact pushed head proves preservation" "$rc"

printf '[[{"state":"closed","head":{"sha":"%s","repo":{"full_name":"fork/r"}},"base":{"repo":{"full_name":"o/r"}}}]]\n' "$HEAD2" >"$GH_PULLS"
rc=1
_dlwp_preserved "$SLOT2" o/r "$BASE_OID" || rc=0
check "a fork PR head is not proof for this repository" "$rc"

printf '[[{"state":"closed","head":{"sha":"%s","repo":{"full_name":"o/r"}},"base":{"repo":{"full_name":"o/r"}}}]]\n' "$HEAD2" >"$GH_PULLS"
rc=1
GH_FAIL=1 _dlwp_preserved "$SLOT2" o/r "$BASE_OID" || rc=0
check "an unavailable PR lookup fails closed" "$rc"

# --- 3. Reset semantics ------------------------------------------------------
mkdir -p "${SLOT2}/node_modules/pkg" "${SLOT2}/dist"
printf 'dep\n' >"${SLOT2}/node_modules/pkg/index.js"
printf 'build\n' >"${SLOT2}/dist/out.js"
printf 'dist/\nnode_modules/\n' >"${REPO}/.gitignore"
git -C "$REPO" add .gitignore
git -C "$REPO" commit -q -m ignore
git -C "$REPO" push -q origin main
git -C "$REPO" fetch -q origin
NEW_OID=$(git -C "$REPO" rev-parse origin/main)
act_rc=0
_dlwp_reset_tree "$SLOT2" feature/auto-new-gh9 "$NEW_OID" "$HEAD2" || act_rc=$?
rc=0
[[ "$act_rc" -eq 0 && "$(git -C "$SLOT2" rev-parse HEAD)" == "$NEW_OID" && "$(git -C "$SLOT2" branch --show-current)" == "feature/auto-new-gh9" && -z "$(git -C "$SLOT2" status --porcelain --untracked-files=all)" ]] || rc=1
check "reset puts the tree on a new branch at the fresh base with a clean status" "$rc"
rc=0
[[ -f "${SLOT2}/node_modules/pkg/index.js" && ! -e "${SLOT2}/dist" ]] || rc=1
check "dependency dirs survive; build output and other ignored files are cleaned" "$rc"

printf '{"changed":1}\n' >"${REPO}/package-lock.json"
git -C "$REPO" commit -q -am lock
git -C "$REPO" push -q origin main
git -C "$REPO" fetch -q origin
LOCK_OID=$(git -C "$REPO" rev-parse origin/main)
act_rc=0
_dlwp_reset_tree "$SLOT2" feature/auto-new-gh10 "$LOCK_OID" "$NEW_OID" || act_rc=$?
rc=0
[[ "$act_rc" -eq 0 && ! -e "${SLOT2}/node_modules" ]] || rc=1
check "a changed lockfile drops dependency dirs so the bounded restore rebuilds them" "$rc"
git -C "$SLOT2" reset -q --hard "$BASE_OID"

# --- 4. Acquire decisions (registry leaves stubbed) ---------------------------
FAKE_LIFETIME="${TEST_ROOT}/fake-lifetime.py"
CALLS="${TEST_ROOT}/calls.log"
: >"$CALLS"
cat >"$FAKE_LIFETIME" <<PY
import sys
with open("${CALLS}", "a") as handle:
    handle.write(" ".join(sys.argv[1:]) + "\n")
PY
_dlw_lifetime_helper() {
	printf '%s\n' "$FAKE_LIFETIME"
	return 0
}
_dlw_managed_creation_env() {
	_DLW_MANAGED_CREATE_ENV=("AIDEVOPS_LAUNCH_TASK=${ISSUE:-0}")
	return 0
}
_dlw_require_managed_generation() { return 0; }
_dlw_register_precreated_owner() { return 0; }
_dlw_restore_worktree_deps() { return 0; }
_dlw_precreate_streak_reset() { return 0; }
_dlwp_registry_eligible() { return 0; }
MEMBERS="${TEST_ROOT}/members"
_dlwp_member_summary() {
	local slot="$3"
	[[ -f "${MEMBERS}.${slot}" ]] || return 1
	cat "${MEMBERS}.${slot}"
	return 0
}
printf '{"class":"cls","slot":"1","state":"running"}\n' >"${MEMBERS}.1"
printf '{"class":"cls","slot":"2","state":"running"}\n' >"${MEMBERS}.2"
# Both trees are clean and contained in the default branch (previous work merged).
git -C "$SLOT2" checkout -q -B feature/auto-old-gh2 "$BASE_OID"
git -C "$REPO" fetch -q origin
_DLW_POOL_CLASS=cls
_DLW_POOL_SIZE=2
repo_slug=o/r
ISSUE=11
_DLW_LAUNCH_TASK=11
act_rc=0
_dlwp_acquire 11 "$REPO" "" || act_rc=$?
rc=0
[[ "$act_rc" -eq 0 && "$_DLW_WORKTREE_PATH" == "$SLOT1" && "$_DLW_WORKTREE_BRANCH" == feature/auto-*-gh11 && "${_DLW_WORKTREE_REUSED}" == 0 ]] || rc=1
check "a free pool tree is acquired with a new issue branch (not marked as same-issue reuse)" "$rc"
rc=0
grep -q "^seal ${SLOT1}\$" "$CALLS" && grep -q "^pool-rotate ${SLOT1} cls 1\$" "$CALLS" || rc=1
check "acquire seals the previous generation, then rotates it" "$rc"
rc=0
[[ "$(git -C "$SLOT1" rev-parse HEAD)" == "$(git -C "$REPO" rev-parse origin/main)" && -z "$(git -C "$SLOT1" status --porcelain)" ]] || rc=1
check "the acquired tree is clean at the fresh default-branch head" "$rc"

# Slot 1 now hosts issue 11 (state created, fresh): it is busy; slot 2 is taken next.
printf '{"class":"cls","slot":"1","state":"created","created_at":%s}\n' "$(date +%s)" >"${MEMBERS}.1"
rc=0
_dlwp_acquire 12 "$REPO" "" || rc=$?
[[ "$rc" -eq 0 && "$_DLW_WORKTREE_PATH" == "$SLOT2" ]] || rc=1
check "a tree awaiting its own worker launch is never released" "$rc"

# Both busy: pool is at its size, so no new slot and per-issue creation is used.
printf '{"class":"cls","slot":"2","state":"created","created_at":%s}\n' "$(date +%s)" >"${MEMBERS}.2"
_DLW_WORKTREE_PATH=""
act_rc=0
_dlwp_acquire 13 "$REPO" "" || act_rc=$?
rc=0
[[ "$act_rc" -eq 1 && -z "$_DLW_POOL_NEW_SLOT" && -z "$_DLW_WORKTREE_PATH" ]] || rc=1
check "a full pool of busy trees never grows beyond its size" "$rc"

# Free capacity: only slot 1 exists as a member, so slot 2 may be built.
rm -f "${MEMBERS}.2"
printf '{"class":"cls","slot":"1","state":"created","created_at":%s}\n' "$(date +%s)" >"${MEMBERS}.1"
git -C "$REPO" worktree remove --force "$SLOT2"
act_rc=0
_dlwp_acquire 14 "$REPO" "" || act_rc=$?
rc=0
[[ "$act_rc" -eq 1 && "$_DLW_POOL_NEW_SLOT" == "2" ]] || rc=1
check "below the pool size, the lowest unused slot number is offered for creation" "$rc"

# A stale never-launched generation is releasable; an open PR still blocks it.
printf '{"class":"cls","slot":"1","state":"created","created_at":1}\n' >"${MEMBERS}.1"
rc=0
_dlwp_state_releasable "$(cat "${MEMBERS}.1")" || rc=$?
check "a stale never-launched generation counts as releasable" "$rc"
rc=1
_dlwp_state_releasable '{"state":"reserved"}' || rc=0
check "a reserved (admitted, unbound) generation is never releasable" "$rc"

# Registry refusal to seal (worker still alive) must skip the tree untouched.
printf '{"class":"cls","slot":"1","state":"running"}\n' >"${MEMBERS}.1"
git -C "$SLOT1" checkout -q -B feature/auto-live-gh14 "$BASE_OID"
: >"$CALLS"
cat >"$FAKE_LIFETIME" <<PY
import sys
with open("${CALLS}", "a") as handle:
    handle.write(" ".join(sys.argv[1:]) + "\n")
sys.exit(1 if sys.argv[1] == "seal" else 0)
PY
_DLW_WORKTREE_PATH=""
act_rc=0
_dlwp_acquire 15 "$REPO" "" || act_rc=$?
rc=0
[[ "$act_rc" -eq 1 && -z "$_DLW_WORKTREE_PATH" ]] && ! grep -q pool-rotate "$CALLS" || rc=1
check "a refused seal (live worker) skips the tree without rotating or resetting it" "$rc"

printf '\n--- Results: %d passed, %d failed ---\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
