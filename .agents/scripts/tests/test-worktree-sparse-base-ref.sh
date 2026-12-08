#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
#
# test-worktree-sparse-base-ref.sh — GH#41959 regression tests.
#
# Verifies that task-scoped sparse worktrees read .aidevops/worktree-sparse.conf
# from the exact git ref being checked out rather than a stale canonical working
# tree, handle subdirectory invocation safely, refuse non-regular (symlink)
# entries, avoid leaking default-branch exclusions onto existing branches that
# lack the config, fall back to the working tree only when ref resolution fails,
# and emit WORKTREE_SPARSE_PLAN=skipped reason=no-worktree-sparse.conf in scoped
# mode when no config exists.

set -uo pipefail

TEST_SCRIPTS_DIR="$(cd "$(dirname "$0")/.." && pwd)"
TESTS_RUN=0
TESTS_FAILED=0

TEST_ROOT=$(mktemp -d)
trap 'rm -rf "$TEST_ROOT"' EXIT
TEST_ROOT=$(cd "$TEST_ROOT" && pwd -P)

TEST_NATIVE_GIT=$(PATH=$(command -p getconf PATH) command -v git) || exit 1
mkdir -p "${TEST_ROOT}/bin"
ln -s "$TEST_NATIVE_GIT" "${TEST_ROOT}/bin/git"

# Fake gh returning a controlled issue body with a Files Scope section.
cat >"${TEST_ROOT}/bin/gh" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "issue" && "${2:-}" == "view" ]]; then
	printf '%s\n' "${TEST_FAKE_GH_BODY:-}"
	exit 0
fi
exit 1
EOF
chmod +x "${TEST_ROOT}/bin/gh"
export PATH="${TEST_ROOT}/bin:${PATH}"

export HOME="${TEST_ROOT}/home"
export AIDEVOPS_WORKTREE_BASE_DIR="${TEST_ROOT}/worktrees"
export AIDEVOPS_LIFECYCLE_STATE_DIR="${TEST_ROOT}/lifecycle-state"
export WORKTREE_REGISTRY_DB="${TEST_ROOT}/worktree-registry.db"
export AIDEVOPS_SKIP_AUTO_CLAIM=1
export WORKTREE_NODE_MODULES_RESTORE_ENABLED=0
mkdir -p "${HOME}/.config/aidevops" "${AIDEVOPS_WORKTREE_BASE_DIR}"
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL="${TEST_ROOT}/gitconfig"
export GIT_AUTHOR_NAME="Test" GIT_AUTHOR_EMAIL="test@example.com"
export GIT_COMMITTER_NAME="Test" GIT_COMMITTER_EMAIL="test@example.com"

print_result() {
	local name="$1" rc="$2" extra="${3:-}"
	TESTS_RUN=$((TESTS_RUN + 1))
	if [[ "$rc" -eq 0 ]]; then
		printf 'PASS %s\n' "$name"
	else
		printf 'FAIL %s %s\n' "$name" "$extra"
		TESTS_FAILED=$((TESTS_FAILED + 1))
	fi
	return 0
}

# shellcheck source=../worktree-sparse-lib.sh
source "${TEST_SCRIPTS_DIR}/worktree-sparse-lib.sh" || exit 1

# Build a bare origin + canonical clone + pusher clone so origin/main can advance
# ahead of the canonical working tree without updating canonical HEAD.
ORIGIN="${TEST_ROOT}/origin.git"
CANONICAL="${TEST_ROOT}/canonical"
PUSHER="${TEST_ROOT}/pusher"

git init --quiet --bare --initial-branch=main "$ORIGIN"
git clone --quiet "$ORIGIN" "$CANONICAL" 2>/dev/null
mkdir -p "${CANONICAL}/src/nested" "${CANONICAL}/bulk-data"
printf 'app v1\n' >"${CANONICAL}/src/app.txt"
printf 'nested v1\n' >"${CANONICAL}/src/nested/info.txt"
printf 'payload v1\n' >"${CANONICAL}/bulk-data/big.dat"
git -C "$CANONICAL" add -A
git -C "$CANONICAL" commit --quiet -m "initial commit without sparse config"
git -C "$CANONICAL" push --quiet origin main
git -C "$CANONICAL" remote set-head origin main >/dev/null

# 1. Scoped mode with no sparse config anywhere reports explicit skipped reason.
out_no_conf=""
rc_no_conf=0
TEST_FAKE_GH_BODY=$'## Summary\n\n### Files Scope\n- `src/app.txt`\n'
export TEST_FAKE_GH_BODY
out_no_conf=$(
	cd "$CANONICAL" &&
		AIDEVOPS_WORKTREE_PULSE_CREATE=1 \
			"${TEST_SCRIPTS_DIR}/worktree-helper.sh" add "feature/gh101-no-conf" --issue 101 2>&1
) || rc_no_conf=$?
wt_no_conf="${AIDEVOPS_WORKTREE_BASE_DIR}/canonical-feature-gh101-no-conf"
print_result "scoped-mode-reports-no-sparse-conf" \
	"$([[ "$rc_no_conf" -eq 0 && "$out_no_conf" == *"WORKTREE_SPARSE_PLAN=skipped reason=no-worktree-sparse.conf"* && -f "${wt_no_conf}/bulk-data/big.dat" ]] && echo 0 || echo 1)" \
	"(rc=${rc_no_conf} out=${out_no_conf})"

# Create an existing local branch BEFORE sparse config exists on origin/main.
git -C "$CANONICAL" branch legacy-no-sparse HEAD

# Advance origin/main from a separate clone so canonical working tree stays stale
# (lacking .aidevops/worktree-sparse.conf).
git clone --quiet "$ORIGIN" "$PUSHER" 2>/dev/null
mkdir -p "${PUSHER}/.aidevops"
printf '# bulk data directory\nbulk-data/\n' >"${PUSHER}/.aidevops/worktree-sparse.conf"
printf 'payload v2\n' >"${PUSHER}/bulk-data/big2.dat"
git -C "$PUSHER" add -A
git -C "$PUSHER" commit --quiet -m "add sparse config on main"
git -C "$PUSHER" push --quiet origin main

# Also push an unmerged remote branch with a distinct sparse config.
git -C "$PUSHER" checkout --quiet -b "feature/remote-distinct"
mkdir -p "${PUSHER}/remote-bulk"
printf 'remote-bulk/\n' >"${PUSHER}/.aidevops/worktree-sparse.conf"
printf 'remote payload\n' >"${PUSHER}/remote-bulk/r.dat"
git -C "$PUSHER" add -A
git -C "$PUSHER" commit --quiet -m "remote branch distinct sparse config"
git -C "$PUSHER" push --quiet origin "feature/remote-distinct"

# Push a branch where .aidevops/worktree-sparse.conf is a symlink (mode 120000).
git -C "$PUSHER" checkout --quiet -b "feature/symlink-conf" main
rm -f "${PUSHER}/.aidevops/worktree-sparse.conf"
ln -s "../src/app.txt" "${PUSHER}/.aidevops/worktree-sparse.conf"
git -C "$PUSHER" add -A
git -C "$PUSHER" commit --quiet -m "symlink sparse config"
git -C "$PUSHER" push --quiet origin "feature/symlink-conf"

# Fetch remote refs into canonical WITHOUT updating canonical's working tree.
git -C "$CANONICAL" fetch --quiet origin

print_result "fixture-canonical-lacks-working-tree-conf" \
	"$([[ ! -e "${CANONICAL}/.aidevops/worktree-sparse.conf" ]] && echo 0 || echo 1)"

# 2. Headless scoped worktree reads sparse config from origin/main despite stale canonical.
out_stale=""
rc_stale=0
out_stale=$(
	cd "$CANONICAL" &&
		AIDEVOPS_WORKTREE_PULSE_CREATE=1 \
			"${TEST_SCRIPTS_DIR}/worktree-helper.sh" add "feature/gh202-stale-canonical" --issue 202 2>&1
) || rc_stale=$?
wt_stale="${AIDEVOPS_WORKTREE_BASE_DIR}/canonical-feature-gh202-stale-canonical"
print_result "stale-canonical-applies-origin-main-sparse-config" \
	"$([[ "$rc_stale" -eq 0 && "$out_stale" == *"WORKTREE_SPARSE_PLAN=requested excluded=1 included=1"* && "$out_stale" == *"WORKTREE_SPARSE=applied"* && -f "${wt_stale}/src/app.txt" && ! -e "${wt_stale}/bulk-data/big.dat" && ! -e "${wt_stale}/bulk-data/big2.dat" ]] && echo 0 || echo 1)" \
	"(rc=${rc_stale} out=${out_stale})"

# 3. Subdirectory invocation resolves repo root and reads ref config accurately.
sub_exclusions=$(worktree_sparse_exclusions "${CANONICAL}/src/nested" "origin/main")
print_result "subdirectory-exclusions-from-ref" \
	"$([[ "$sub_exclusions" == "bulk-data" ]] && echo 0 || echo 1)" \
	"(got='${sub_exclusions}')"

out_subdir=""
rc_subdir=0
out_subdir=$(
	cd "${CANONICAL}/src/nested" &&
		"${TEST_SCRIPTS_DIR}/worktree-helper.sh" add "feature/gh203-from-subdir" --sparse --issue 203 2>&1
) || rc_subdir=$?
wt_subdir="${AIDEVOPS_WORKTREE_BASE_DIR}/canonical-feature-gh203-from-subdir"
print_result "worktree-add-sparse-from-subdirectory" \
	"$([[ "$rc_subdir" -eq 0 && "$out_subdir" == *"WORKTREE_SPARSE=applied"* && -f "${wt_subdir}/src/app.txt" && ! -e "${wt_subdir}/bulk-data/big.dat" ]] && echo 0 || echo 1)" \
	"(rc=${rc_subdir} out=${out_subdir})"

# 4. Symlink .aidevops/worktree-sparse.conf in ref tree is refused (no working-tree fallback).
mkdir -p "${CANONICAL}/.aidevops"
printf 'bulk-data/\n' >"${CANONICAL}/.aidevops/worktree-sparse.conf"
sym_err=""
sym_out=""
sym_err_file="${TEST_ROOT}/sym.err"
sym_out=$(worktree_sparse_exclusions "$CANONICAL" "origin/feature/symlink-conf" 2>"$sym_err_file")
sym_err=$(<"$sym_err_file")
print_result "symlink-conf-in-ref-refused-without-fallback" \
	"$([[ -z "$sym_out" && "$sym_err" == *"ignoring non-regular"* && "$sym_err" == *"mode=120000"* ]] && echo 0 || echo 1)" \
	"(out='${sym_out}' err='${sym_err}')"

# 5. Existing local branch lacking sparse config does NOT inherit origin/main or working tree.
out_legacy=""
rc_legacy=0
out_legacy=$(
	cd "$CANONICAL" &&
		"${TEST_SCRIPTS_DIR}/worktree-helper.sh" add "legacy-no-sparse" --sparse 2>&1
) || rc_legacy=$?
wt_legacy="${AIDEVOPS_WORKTREE_BASE_DIR}/canonical-legacy-no-sparse"
print_result "existing-branch-without-conf-not-sparsified" \
	"$([[ "$rc_legacy" -eq 0 && "$out_legacy" == *"WORKTREE_SPARSE_PLAN=skipped reason=no-worktree-sparse.conf"* && -f "${wt_legacy}/bulk-data/big.dat" ]] && echo 0 || echo 1)" \
	"(rc=${rc_legacy} out=${out_legacy})"

# 6. Unmerged remote branch uses its own ref's sparse config (remote-bulk, not bulk-data).
out_remote=""
rc_remote=0
out_remote=$(
	cd "$CANONICAL" &&
		"${TEST_SCRIPTS_DIR}/worktree-helper.sh" add "feature/remote-distinct" --sparse --issue 204 2>&1
) || rc_remote=$?
wt_remote="${AIDEVOPS_WORKTREE_BASE_DIR}/canonical-feature-remote-distinct"
print_result "unmerged-remote-branch-uses-remote-ref-conf" \
	"$([[ "$rc_remote" -eq 0 && "$out_remote" == *"WORKTREE_SPARSE=applied"* && -f "${wt_remote}/bulk-data/big.dat" && ! -e "${wt_remote}/remote-bulk/r.dat" ]] && echo 0 || echo 1)" \
	"(rc=${rc_remote} out=${out_remote})"

# 7. Ref resolution failure falls back to working-tree config; option-like ref rejected safely.
fb_missing=$(worktree_sparse_exclusions "$CANONICAL" "refs/heads/does-not-exist")
fb_opt=$(worktree_sparse_exclusions "$CANONICAL" "--help")
print_result "missing-or-option-ref-falls-back-safely" \
	"$([[ "$fb_missing" == "bulk-data" && "$fb_opt" == "bulk-data" ]] && echo 0 || echo 1)" \
	"(missing='${fb_missing}' opt='${fb_opt}')"

# Clean up untracked working-tree file added for tests 4-7.
rm -rf "${CANONICAL}/.aidevops"

printf '\nSummary: %d/%d passed\n' "$((TESTS_RUN - TESTS_FAILED))" "$TESTS_RUN"
[[ "$TESTS_FAILED" -eq 0 ]]
