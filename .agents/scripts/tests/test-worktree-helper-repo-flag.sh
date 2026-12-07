#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Regression tests for global --repo / -C targeting in worktree-helper.sh (GH#41848).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
HELPER="${SCRIPT_DIR}/../worktree-helper.sh"
GIT_BIN="$(command -p -v git)"

TEST_ROOT=""
PASSED=0
FAILED=0

cleanup() {
	if [[ -n "$TEST_ROOT" && -d "$TEST_ROOT" ]]; then
		rm -rf "$TEST_ROOT"
	fi
	return 0
}
trap cleanup EXIT

pass() {
	printf 'PASS %s\n' "$1"
	PASSED=$((PASSED + 1))
	return 0
}

fail() {
	printf 'FAIL %s: %s\n' "$1" "$2" >&2
	FAILED=$((FAILED + 1))
	return 0
}

init_fixture_repo() {
	local repo_dir="$1"
	local bare_dir="$2"
	mkdir -p "$repo_dir"
	"$GIT_BIN" init -q --bare "$bare_dir"
	if ! "$GIT_BIN" -C "$repo_dir" init -q -b main 2>/dev/null; then
		"$GIT_BIN" -C "$repo_dir" init -q
		"$GIT_BIN" -C "$repo_dir" checkout -q -b main
	fi
	"$GIT_BIN" -C "$repo_dir" config user.name "Aidevops Test"
	"$GIT_BIN" -C "$repo_dir" config user.email "test@example.invalid"
	"$GIT_BIN" -C "$repo_dir" config core.hooksPath /dev/null
	"$GIT_BIN" -C "$repo_dir" config commit.gpgsign false
	printf 'seed\n' >"${repo_dir}/README.md"
	"$GIT_BIN" -C "$repo_dir" add README.md
	"$GIT_BIN" -C "$repo_dir" commit -q -m "test: seed fixture"
	"$GIT_BIN" -C "$repo_dir" remote add origin "$bare_dir"
	"$GIT_BIN" -C "$repo_dir" push -q -u origin main
	"$GIT_BIN" -C "$repo_dir" remote set-head origin main
	return 0
}

run_helper_from() {
	local start_dir="$1"
	shift
	local rc=0
	(
		cd "$start_dir" || exit 1
		unset AIDEVOPS_WORKSPACE_DIR AIDEVOPS_LIFECYCLE_STATE_DIR
		unset AIDEVOPS_LIFECYCLE_RUNTIME_PID AIDEVOPS_LIFECYCLE_SESSION_ID
		HOME="$TEST_HOME" \
			AIDEVOPS_FULL_LOOP_CLEANUP_DIR="${TEST_ROOT}/cleanup-receipts" \
			AIDEVOPS_WORKTREE_BASE_DIR="$WT_BASE" \
			AIDEVOPS_WORKTREE_JS_BOOTSTRAP_ENABLED=0 \
			WORKTREE_NODE_MODULES_RESTORE_ENABLED=0 \
			WORKTREE_REGISTRY_DIR="$REG_DIR" \
			WORKTREE_REGISTRY_DB="$REG_DB" \
			"$HELPER" "$@" </dev/null
	) || rc=$?
	if [[ "$rc" -ne 0 ]]; then
		return "$rc"
	fi
	return 0
}

TEST_ROOT=$(mktemp -d)
TEST_ROOT=$(cd "$TEST_ROOT" && pwd -P)
TEST_HOME="${TEST_ROOT}/home"
REPO_A="${TEST_ROOT}/repo-a"
REPO_B="${TEST_ROOT}/repo-b"
WT_BASE="${TEST_ROOT}/worktrees"
REG_DIR="${TEST_HOME}/.aidevops/.agent-workspace"
REG_DB="${REG_DIR}/worktree-registry.db"
mkdir -p "$WT_BASE" "$REG_DIR" "${TEST_HOME}/.config/aidevops"

init_fixture_repo "$REPO_A" "${TEST_ROOT}/repo-a.git"
init_fixture_repo "$REPO_B" "${TEST_ROOT}/repo-b.git"

# 1. --repo <path> add creates worktree in repo-b while invoked from repo-a.
add_out=""
add_rc=0
add_out=$(run_helper_from "$REPO_A" --repo "$REPO_B" add feature/repo-flag-test 2>&1) || add_rc=$?
expected_wt="${WT_BASE}/repo-b-feature-repo-flag-test"
repo_b_list=$("$GIT_BIN" -C "$REPO_B" worktree list --porcelain)
repo_a_list=$("$GIT_BIN" -C "$REPO_A" worktree list --porcelain)
if [[ "$add_rc" -eq 0 && -d "$expected_wt" ]] &&
	grep -Fq "worktree ${expected_wt}" <<<"$repo_b_list" &&
	! grep -Fq "worktree ${expected_wt}" <<<"$repo_a_list"; then
	pass "--repo creates linked worktree in target repo from a different cwd"
else
	fail "--repo creates linked worktree in target repo from a different cwd" "rc=${add_rc} out=${add_out}"
fi

# 2. -C <path> list inspects repo-b worktrees while invoked from repo-a.
list_out=""
list_rc=0
list_out=$(run_helper_from "$REPO_A" -C "$REPO_B" list 2>&1) || list_rc=$?
if [[ "$list_rc" -eq 0 && "$list_out" == *"feature/repo-flag-test"* ]]; then
	pass "-C lists worktrees of the target repo"
else
	fail "-C lists worktrees of the target repo" "rc=${list_rc} out=${list_out}"
fi

# 3. --repo=<path> status inspects target worktree while invoked from repo-a.
status_out=""
status_rc=0
status_out=$(run_helper_from "$REPO_A" "--repo=${expected_wt}" status 2>&1) || status_rc=$?
if [[ "$status_rc" -eq 0 && "$status_out" == *"feature/repo-flag-test"* ]]; then
	pass "--repo=<path> status inspects target worktree"
else
	fail "--repo=<path> status inspects target worktree" "rc=${status_rc} out=${status_out}"
fi

# 4. -C=<path> switch resolves existing target-repo worktree from repo-a.
switch_out=""
switch_rc=0
switch_out=$(run_helper_from "$REPO_A" "-C=${REPO_B}" switch feature/repo-flag-test 2>&1) || switch_rc=$?
if [[ "$switch_rc" -eq 0 && "$switch_out" == *"${expected_wt}"* ]]; then
	pass "-C=<path> switch resolves worktree in target repo"
else
	fail "-C=<path> switch resolves worktree in target repo" "rc=${switch_rc} out=${switch_out}"
fi

# 5. Missing path argument fails closed.
missing_rc=0
missing_out=""
missing_out=$(run_helper_from "$REPO_A" --repo 2>&1) || missing_rc=$?
if [[ "$missing_rc" -ne 0 && "$missing_out" == *"requires a repository directory path"* ]]; then
	pass "missing --repo value fails closed"
else
	fail "missing --repo value fails closed" "rc=${missing_rc} out=${missing_out}"
fi

# 6. Empty --repo= fails closed.
empty_rc=0
empty_out=""
empty_out=$(run_helper_from "$REPO_A" --repo= list 2>&1) || empty_rc=$?
if [[ "$empty_rc" -ne 0 && "$empty_out" == *"requires a repository directory path"* ]]; then
	pass "empty --repo= value fails closed"
else
	fail "empty --repo= value fails closed" "rc=${empty_rc} out=${empty_out}"
fi

# 7. Non-existent directory fails closed.
bad_dir_rc=0
bad_dir_out=""
bad_dir_out=$(run_helper_from "$REPO_A" --repo "${TEST_ROOT}/does-not-exist" list 2>&1) || bad_dir_rc=$?
if [[ "$bad_dir_rc" -ne 0 && "$bad_dir_out" == *"repository directory not found"* ]]; then
	pass "non-existent --repo directory fails closed"
else
	fail "non-existent --repo directory fails closed" "rc=${bad_dir_rc} out=${bad_dir_out}"
fi

# 8. Regular file path fails closed.
file_path="${TEST_ROOT}/not-a-dir"
printf 'x\n' >"$file_path"
bad_file_rc=0
bad_file_out=""
bad_file_out=$(run_helper_from "$REPO_A" -C "$file_path" list 2>&1) || bad_file_rc=$?
if [[ "$bad_file_rc" -ne 0 && "$bad_file_out" == *"repository directory not found"* ]]; then
	pass "regular file passed to -C fails closed"
else
	fail "regular file passed to -C fails closed" "rc=${bad_file_rc} out=${bad_file_out}"
fi

printf '\nRan %s tests, %s failed\n' "$((PASSED + FAILED))" "$FAILED"
[[ "$FAILED" -eq 0 ]]
