#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
set -euo pipefail

# Resolve native Git once from the system default PATH (portable to non-FHS
# hosts such as NixOS); fixtures must bypass the aidevops git wrapper.
TEST_NATIVE_GIT=$(command -p -v git) || {
	printf '%s\n' 'Native Git is unavailable on the system PATH' >&2
	exit 1
}
export TEST_NATIVE_GIT

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
HELPER="${TEST_DIR}/../local-branch-cleanup-helper.sh"
ROOT="${PWD}/.agents/tmp/test-local-branch-cleanup.$$"
export WORKTREE_REGISTRY_DIR="$ROOT/registry"
export WORKTREE_REGISTRY_DB="$WORKTREE_REGISTRY_DIR/owners.db"
REPO="$ROOT/repo"
BIN="$ROOT/bin"
# Hermetic HOME (GH#40101): audit/config/Git state stays inside the fixture.
export HOME="$ROOT/home"
mkdir -p "$HOME/.aidevops/logs"
ln -s "$(cd "${TEST_DIR}/../.." && pwd)" "$HOME/.aidevops/agents"
export GIT_CONFIG_GLOBAL="$HOME/.gitconfig"
export GIT_CONFIG_NOSYSTEM=1
# The fixture has no service manager and owns its own lifecycle state.
export AIDEVOPS_WORKTREE_MANAGER=legacy-guards
export AIDEVOPS_LIFECYCLE_STATE_DIR="$ROOT/lifecycle"
export AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT"
unset AIDEVOPS_MANAGED_WORKTREE_RUN_UNIT AIDEVOPS_LIFECYCLE_RUNTIME_PID AIDEVOPS_LIFECYCLE_SESSION_ID

fail() { printf 'FAIL: %s\n' "$1" >&2; exit 1; return 1; }
# This suite's own fixture calls bypass the aidevops Git shim, which may lead
# PATH and rightly refuses `git init` under the exported GIT_CONFIG_GLOBAL.
# Not exported: the helper under test keeps its PATH-resolved Git (GH#43438).
git() {
	"$TEST_NATIVE_GIT" "$@" || return 1
	return 0
}
assert_has() {
	local value="$1" expected="$2"
	[[ "$value" == *"$expected"* ]] || fail "missing $expected in $value"
	return 0
}
cleanup() {
	git -C "$REPO" worktree remove --force "$ROOT/active" >/dev/null 2>&1 || true
	rm -rf "$ROOT"
	return 0
}
trap cleanup EXIT

test_commit() {
	local name="$1"
	printf '%s\n' "$name" >"$REPO/$name"
	git -C "$REPO" add "$name"
	git -C "$REPO" -c commit.gpgsign=false commit -qm "$name"
	return 0
}

mkdir -p "$BIN"
git init -q "$REPO"
git -C "$REPO" config user.email test@example.invalid
git -C "$REPO" config user.name 'Local Cleanup Test'
test_commit base
git -C "$REPO" branch -M main
git -C "$REPO" remote add origin https://github.com/example/aidevops.git
git -C "$REPO" update-ref refs/remotes/origin/main HEAD
git -C "$REPO" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
git -C "$REPO" branch merged
git -C "$REPO" branch open-pr
git -C "$REPO" branch fork-pr
git -C "$REPO" branch active
git -C "$REPO" worktree add -q "$ROOT/active" active
git -C "$REPO" checkout -qb unmerged
test_commit unmerged
git -C "$REPO" checkout -q main
git -C "$REPO" checkout -qb squash
test_commit squash
SQUASH_SHA=$(git -C "$REPO" rev-parse HEAD)
git -C "$REPO" checkout -q main

cat >"$BIN/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_LOG"
case "$*" in
*'api repos/example/aidevops') printf '%s\n' '{"fork":false,"full_name":"example/aidevops"}' ;;
*'pulls?state=open&'*) printf '%s\n' '[{"state":"open","head":{"ref":"fork-pr","sha":"x"},"merged_at":null},{"state":"open","head":{"ref":"open-pr","sha":"x"},"merged_at":null}]' ;;
*'example%3Asquash&'*) printf '[{"state":"closed","head":{"ref":"squash","sha":"%s"},"merged_at":"2026-09-29T00:00:00Z"}]\n' "$SQUASH_SHA" ;;
*) printf '%s\n' '[]' ;;
esac
STUB
chmod +x "$BIN/gh"
export SQUASH_SHA
export GH_LOG="$ROOT/gh.log"
export AIDEVOPS_WORKTREE_BASE_DIR="$ROOT/transport"
export AUDIT_LOG_DIR="$ROOT/audit"
dry=$(PATH="$BIN:$PATH" bash "$HELPER" --repo "$REPO")
assert_has "$dry" 'would-delete merged'
assert_has "$dry" 'would-delete squash'
assert_has "$dry" 'keep main protected'
assert_has "$dry" 'keep active checked out'
assert_has "$dry" 'keep open-pr open PR'
assert_has "$dry" 'keep fork-pr open PR'
assert_has "$dry" 'keep unmerged unmerged local commits'
git -C "$REPO" show-ref --verify --quiet refs/heads/merged || fail 'dry-run deleted a ref'
assert_has "$dry" 'summary scanned='
[[ "$(grep -c 'pulls?state=open&' "$GH_LOG")" -eq 1 ]] || fail 'open PRs listed more than once per scan'
budget=$(PATH="$BIN:$PATH" bash "$HELPER" --repo "$REPO" --max-lookups 0)
assert_has "$budget" 'would-delete merged'
assert_has "$budget" 'keep squash lookup budget exhausted'
assert_has "$budget" 'budget_exhausted=2'

result=$(PATH="$BIN:$PATH" bash "$HELPER" --repo "$REPO" --branch merged --apply 2>&1)
assert_has "$result" 'deleted merged'
git -C "$REPO" show-ref --verify --quiet refs/heads/merged && fail 'merged branch survived apply'
# The creator retires its own transport on every platform (GH#35490).
[[ "$(git -C "$REPO" worktree list --porcelain)" != *"$ROOT/transport"* ]] || fail 'transport left registered after delete'
[[ "$result" != *'Transport retained'* ]] || fail 'transport retained after delete'
result=$(PATH="$BIN:$PATH" bash "$HELPER" --repo "$REPO" --branch squash --apply)
assert_has "$result" "deleted squash $SQUASH_SHA"
git -C "$REPO" show-ref --verify --quiet refs/heads/squash && fail 'squash branch survived apply'
[[ "$(jq -s '[.[] | select(.type == "local-branch-delete")] | length' "$ROOT/audit/audit.jsonl")" -eq 2 ]] || fail 'deleted refs not audited'
bash "$TEST_DIR/../audit-log-helper.sh" verify --quiet || fail 'audit chain invalid'
result=$(PATH="$BIN:$PATH" bash "$HELPER" --repo "$REPO" --branch squash --apply)
assert_has "$result" 'keep squash absent'
result=$(PATH="$BIN:$PATH" AIDEVOPS_LOCAL_BRANCH_CLEANUP_SKIP_GH=1 bash "$HELPER" --repo "$REPO" --branch open-pr --apply)
assert_has "$result" 'keep open-pr github evidence unavailable'

# A lease failure preserves a branch moved after the scan, even when its old SHA was merged.
git -C "$REPO" branch race
cat >"$BIN/git" <<'STUB'
#!/usr/bin/env bash
if [[ "$*" == *'update-ref -d refs/heads/race'* ]]; then
  "${AIDEVOPS_TEST_GIT_BIN:-${TEST_NATIVE_GIT}}" -C "$TEST_REPO" update-ref refs/heads/race "$TEST_NEW_SHA"
fi
exec "${AIDEVOPS_TEST_GIT_BIN:-${TEST_NATIVE_GIT}}" "$@"
STUB
chmod +x "$BIN/git"
test_commit advance
TEST_NEW_SHA=$(git -C "$REPO" rev-parse HEAD)
export TEST_REPO="$REPO" TEST_NEW_SHA
if result=$(PATH="$BIN:$PATH" bash "$HELPER" --repo "$REPO" --branch race --apply); then
	fail 'moved ref deletion returned success'
fi
assert_has "$result" 'failed race ref changed after scan'
[[ "$(git -C "$REPO" rev-parse refs/heads/race)" == "$TEST_NEW_SHA" ]] || fail 'moved ref lost'
[[ "$(git -C "$REPO" worktree list --porcelain)" != *"$ROOT/transport"* ]] || fail 'transport left registered after refusal'

# GH#42509: an unenrolled transport leaked by a dead creator is still reclaimed
# (the forward producer no longer enrolls), but an enrolled transport is left to
# the lifecycle registry so Bash removal cannot create an unattributed absence.
# Live or content-bearing transports are kept either way.
SCRIPTS="${TEST_DIR}/.."
export AIDEVOPS_CLEANUP_LOG="$ROOT/cleanup.log"
leaked=$(bash -c 'source "$1/shared-constants.sh"; source "$1/worktree-paths.sh"
	source "$1/shared-worktree-create.sh"
	path=$(aidevops_generate_worktree_path "$2" "local-branch-cleanup-$$") || exit 1
	AIDEVOPS_LIFECYCLE_DISABLED=1 AIDEVOPS_WORKTREE_CREATE_OWNER_PID=$$ worktree_create_registered "$2" "$path" HEAD --detach --no-checkout >/dev/null 2>&1 || exit 1
	printf "%s\n" "$path"' _ "$SCRIPTS" "$REPO") || fail 'could not create leaked transport fixture'
live="$ROOT/transport/repo-local-branch-cleanup-$$"
git -C "$REPO" worktree add -q --detach --no-checkout "$live" HEAD
dead_pid=$(bash -c 'printf "%s" "$$"')
content="$ROOT/transport/repo-remote-branch-cleanup-${dead_pid}"
git -C "$REPO" worktree add -q --detach "$content" HEAD
printf 'work\n' >"$content/untracked"
enrolled="$ROOT/transport/repo-local-branch-cleanup-${dead_pid}"
git -C "$REPO" worktree add -q --detach --no-checkout "$enrolled" HEAD
enrolled_gitdir=$(git -C "$enrolled" rev-parse --absolute-git-dir)
printf '{}\n' >"${enrolled_gitdir}/aidevops-generation.json"
reclaimed=$(bash -c 'source "$1/shared-constants.sh"; source "$1/audit-worktree-removal-helper.sh"
	# Fixture creators and content are checked below; unrelated login daemons
	# must not turn this deterministic census into degraded host visibility.
	reclaim_branch_cleanup_transports "$2" test' _ "$SCRIPTS" "$REPO") || fail 'reclaim pass failed'
[[ "$reclaimed" == 1 ]] || fail "expected one reclaimed transport, got $reclaimed"
[[ ! -e "$leaked" && "$(git -C "$REPO" worktree list --porcelain)" != *"$leaked"* ]] || fail 'leaked transport not reclaimed'
[[ -d "$live" ]] || fail 'transport with a live creator was reclaimed'
[[ -f "$content/untracked" ]] || fail 'content-bearing transport was reclaimed'
[[ -d "$enrolled" ]] || fail 'enrolled transport was reclaimed behind the registry'
assert_has "$(cat "$AIDEVOPS_CLEANUP_LOG")" 'branch-cleanup-transport-reclaim'
git -C "$REPO" worktree remove --force "$live"
git -C "$REPO" worktree remove --force "$content"
git -C "$REPO" worktree remove --force "$enrolled"

# local_only (no origin): local default-branch ancestry is merge evidence.
rm -f "$BIN/git"
LOCAL="$ROOT/local-only"
git init -q "$LOCAL"
git -C "$LOCAL" config user.email test@example.invalid
git -C "$LOCAL" config user.name 'Local Cleanup Test'
printf 'x\n' >"$LOCAL/base"
git -C "$LOCAL" add base
git -C "$LOCAL" -c commit.gpgsign=false commit -qm base
git -C "$LOCAL" branch -M main
git -C "$LOCAL" branch lo-merged
git -C "$LOCAL" checkout -qb lo-unmerged
printf 'y\n' >"$LOCAL/y"
git -C "$LOCAL" add y
git -C "$LOCAL" -c commit.gpgsign=false commit -qm y
git -C "$LOCAL" checkout -q main
# Register after setup: the canonical guard blocks branch mutation on registered repos.
printf '{"initialized_repos":[{"path":"%s","local_only":true}]}\n' "$LOCAL" >"$ROOT/repos.json"
export AIDEVOPS_REPOS_JSON="$ROOT/repos.json"
result=$(PATH="$BIN:$PATH" bash "$HELPER" --repo "$LOCAL" --branch lo-merged --apply)
assert_has "$result" 'deleted lo-merged'
git -C "$LOCAL" show-ref --verify --quiet refs/heads/lo-merged && fail 'local_only merged branch survived'
result=$(PATH="$BIN:$PATH" bash "$HELPER" --repo "$LOCAL" --branch lo-unmerged --apply)
assert_has "$result" 'keep lo-unmerged unmerged local commits'
git -C "$LOCAL" show-ref --verify --quiet refs/heads/lo-unmerged || fail 'local_only unmerged branch deleted'
printf 'PASS: local cleanup dry-run, ancestry, merged PR, refusal, lease, transport and local_only\n'
