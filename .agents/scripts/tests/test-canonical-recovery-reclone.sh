#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Regression tests for GH#43285: canonical-recovery-helper.sh reclone.

set -euo pipefail

TEST_NATIVE_GIT=$(command -p -v git) || {
	printf 'Native Git is unavailable\n' >&2
	exit 1
}
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || exit 1
HELPER="${SCRIPT_DIR}/canonical-recovery-helper.sh"
AUDIT_HELPER="${SCRIPT_DIR}/audit-log-helper.sh"

ROOT=$(mktemp -d)
trap 'rm -rf "$ROOT"' EXIT
export HOME="${ROOT}/home"
export AIDEVOPS_WORKTREE_BASE_DIR="${ROOT}/_worktrees"
export AIDEVOPS_REPOS_CONFIG="${HOME}/.config/aidevops/repos.json"
mkdir -p "$HOME/.config/aidevops" "$AIDEVOPS_WORKTREE_BASE_DIR"

# Seed a bare upstream remote and map https://github.com/example/reclone-fixture.git to it.
REMOTE="${ROOT}/remote.git"
SEED="${ROOT}/seed"
"$TEST_NATIVE_GIT" init -q --bare "$REMOTE"
"$TEST_NATIVE_GIT" init -q -b main "$SEED"
"$TEST_NATIVE_GIT" -C "$SEED" config user.name Test
"$TEST_NATIVE_GIT" -C "$SEED" config user.email test@example.invalid
"$TEST_NATIVE_GIT" -C "$SEED" config commit.gpgsign false
printf 'node_modules/\n.env\n' >"${SEED}/.gitignore"
printf 'hello canonical\n' >"${SEED}/README.md"
"$TEST_NATIVE_GIT" -C "$SEED" add .gitignore README.md
"$TEST_NATIVE_GIT" -C "$SEED" commit -q -m 'initial commit'
"$TEST_NATIVE_GIT" -C "$SEED" remote add origin "$REMOTE"
"$TEST_NATIVE_GIT" -C "$SEED" push -q -u origin main
"$TEST_NATIVE_GIT" -C "$REMOTE" symbolic-ref HEAD refs/heads/main
REMOTE_TIP=$("$TEST_NATIVE_GIT" -C "$REMOTE" rev-parse refs/heads/main)

# Ensure offline test transport uses https URL mapped via $HOME/.gitconfig.
"$TEST_NATIVE_GIT" config --global --add "url.${REMOTE}.insteadOf" "https://github.com/example/reclone-fixture.git"
"$TEST_NATIVE_GIT" config --global --add "url.${REMOTE}.insteadOf" "git@github.com:example/reclone-fixture.git"

# Stub gh so git_protocol resolves deterministically to https offline.
mkdir -p "${ROOT}/bin"
cat >"${ROOT}/bin/gh" <<'GH_STUB'
#!/usr/bin/env bash
if [[ "${1:-}" == "config" && "${2:-}" == "get" && "${3:-}" == "git_protocol" ]]; then
	printf 'https\n'
	exit 0
fi
exit 1
GH_STUB
chmod +x "${ROOT}/bin/gh"
export PATH="${ROOT}/bin:${PATH}"

PASS=0
FAIL=0
pass() { PASS=$((PASS + 1)); printf 'PASS %s\n' "$1"; return 0; }
fail() { FAIL=$((FAIL + 1)); printf 'FAIL %s: %s\n' "$1" "$2" >&2; return 0; }

# Prepare test repositories.
REPO="${ROOT}/reclone-fixture"
EXISTING_GIT_REPO="${ROOT}/has-git"
LOCAL_ONLY_REPO="${ROOT}/local-only"
UNREG_REPO="${ROOT}/unregistered"
mkdir -p "$REPO/node_modules/pkg" "$EXISTING_GIT_REPO/.git" "$LOCAL_ONLY_REPO" "$UNREG_REPO"
printf 'module.exports = 42;\n' >"$REPO/node_modules/pkg/index.js"
printf 'LOCAL_FLAG=1\n' >"$REPO/.env"
printf 'preserve me\n' >"$REPO/leftover-notes.txt"

printf '{"initialized_repos":[{"slug":"example/reclone-fixture","path":"%s"},{"slug":"example/has-git","path":"%s"},{"slug":"example/local-only","path":"%s","local_only":true}]}\n' \
	"$REPO" "$EXISTING_GIT_REPO" "$LOCAL_ONLY_REPO" >"$AIDEVOPS_REPOS_CONFIG"

# Create an orphaned linked worktree referencing the lost .git/worktrees/old.
ORPHAN_WT="${AIDEVOPS_WORKTREE_BASE_DIR}/reclone-fixture-old"
mkdir -p "$ORPHAN_WT"
printf 'gitdir: %s/.git/worktrees/old\n' "$(cd "$REPO" && pwd -P)" >"${ORPHAN_WT}/.git"
printf 'wip\n' >"${ORPHAN_WT}/scratch.txt"

# 1. Refuses when .git already exists.
if AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT" bash "$HELPER" reclone \
	--repo "$EXISTING_GIT_REPO" --slug example/has-git --issue 43285 --confirm RECLONE_CANONICAL >/dev/null 2>&1; then
	fail "refuses directory with existing .git" "unexpectedly succeeded"
else
	pass "refuses directory with existing .git"
fi

# 2. Refuses unregistered directory.
if AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT" bash "$HELPER" reclone \
	--repo "$UNREG_REPO" --slug example/reclone-fixture --issue 43285 --confirm RECLONE_CANONICAL >/dev/null 2>&1; then
	fail "refuses unregistered directory" "unexpectedly succeeded"
else
	pass "refuses unregistered directory"
fi

# 3. Refuses slug mismatch.
if AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT" bash "$HELPER" reclone \
	--repo "$REPO" --slug example/wrong-slug --issue 43285 --confirm RECLONE_CANONICAL >/dev/null 2>&1; then
	fail "refuses slug mismatch" "unexpectedly succeeded"
else
	pass "refuses slug mismatch"
fi

# 4. Refuses local-only repo.
if AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT" bash "$HELPER" reclone \
	--repo "$LOCAL_ONLY_REPO" --slug example/local-only --issue 43285 --confirm RECLONE_CANONICAL >/dev/null 2>&1; then
	fail "refuses local-only repo" "unexpectedly succeeded"
else
	pass "refuses local-only repo"
fi

# 5. Succeeds on registered missing-git checkout, preserves leftovers + ignored entries, lists orphaned worktrees.
reclone_out=""
reclone_rc=0
reclone_out=$(AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT" bash "$HELPER" reclone \
	--repo "$REPO" --slug Example/Reclone-Fixture --issue 43285 --confirm RECLONE_CANONICAL 2>&1) || reclone_rc=$?
backup_dir=$(awk '/^RECLONE_BACKUP_DIR=/ && !found { sub(/^RECLONE_BACKUP_DIR=/, ""); print; found=1 }' <<<"$reclone_out")
if [[ "$reclone_rc" -eq 0 ]] &&
	[[ "$("$TEST_NATIVE_GIT" -C "$REPO" symbolic-ref --short HEAD)" == "main" ]] &&
	[[ "$("$TEST_NATIVE_GIT" -C "$REPO" rev-parse HEAD)" == "$REMOTE_TIP" ]] &&
	[[ -z "$("$TEST_NATIVE_GIT" -C "$REPO" status --porcelain=v1)" ]]; then
	pass "reclone restores clean canonical checkout at remote default tip"
else
	fail "reclone restores clean canonical checkout at remote default tip" "rc=${reclone_rc} out=${reclone_out}"
fi

if [[ -f "$REPO/node_modules/pkg/index.js" && "$(cat "$REPO/node_modules/pkg/index.js")" == "module.exports = 42;" ]] &&
	[[ -f "$REPO/.env" && "$(cat "$REPO/.env")" == "LOCAL_FLAG=1" ]]; then
	pass "reclone preserves gitignored node_modules and .env in place"
else
	fail "reclone preserves gitignored node_modules and .env in place" "out=${reclone_out}"
fi

if [[ -n "$backup_dir" && -f "${backup_dir}/leftovers/leftover-notes.txt" ]] &&
	[[ "$(cat "${backup_dir}/leftovers/leftover-notes.txt")" == "preserve me" ]] &&
	[[ ! -e "$REPO/leftover-notes.txt" ]]; then
	pass "reclone preserves non-ignored leftover files in recovery backup"
else
	fail "reclone preserves non-ignored leftover files in recovery backup" "backup_dir=${backup_dir}"
fi

if grep -Fq "ORPHANED_LINKED_WORKTREE=${ORPHAN_WT}" <<<"$reclone_out" &&
	[[ -f "${ORPHAN_WT}/scratch.txt" ]]; then
	pass "reclone reports orphaned linked worktrees read-only without mutating them"
else
	fail "reclone reports orphaned linked worktrees read-only without mutating them" "out=${reclone_out}"
fi

audit_file="${HOME}/.aidevops/logs/canonical-recovery-audit.jsonl"
if AUDIT_LOG_FILE="$audit_file" bash "$AUDIT_HELPER" verify --quiet &&
	grep -Fq 'Canonical checkout reclone authorized' "$audit_file" &&
	grep -Fq 'Canonical checkout recloned' "$audit_file"; then
	pass "reclone records verified tamper-evident audit entries"
else
	fail "reclone records verified tamper-evident audit entries" "audit_file=${audit_file}"
fi

printf '\nRan %d tests, %d failed.\n' "$((PASS + FAIL))" "$FAIL"
[[ "$FAIL" -eq 0 ]] || exit 1
exit 0
