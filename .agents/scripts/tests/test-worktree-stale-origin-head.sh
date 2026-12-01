#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# test-worktree-stale-origin-head.sh — GH#40916 regression guard.
#
# When upstream deletes the branch origin/HEAD names, a pruned fetch leaves the
# symbolic ref dangling. Worktree creation must use the live default branch
# instead of refusing every worktree for the repository, must keep refusing on
# network/auth uncertainty, and dispatch must name the repo-wide cause.

set -uo pipefail

TEST_SCRIPTS_DIR="$(cd "$(dirname "$0")/.." && pwd)"
TESTS_RUN=0
TESTS_FAILED=0

TEST_ROOT=$(mktemp -d)
trap 'rm -rf "$TEST_ROOT"' EXIT

# Disposable fixtures, not operator checkouts: bypass the canonical Git shim.
# A PATH entry (not a wrapper function) keeps git's exact exit codes, which
# origin_branch_confirmed_absent depends on (ls-remote exit 2).
TEST_NATIVE_GIT=$(PATH=$(command -p getconf PATH) command -v git) || exit 1
mkdir -p "${TEST_ROOT}/bin"
ln -s "$TEST_NATIVE_GIT" "${TEST_ROOT}/bin/git"
export PATH="${TEST_ROOT}/bin:${PATH}"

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

export HOME="${TEST_ROOT}/home"
mkdir -p "${HOME}/.config/aidevops"
export REPOS_JSON="${HOME}/.config/aidevops/repos.json"
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL="${TEST_ROOT}/gitconfig"
export GIT_AUTHOR_NAME="Test" GIT_AUTHOR_EMAIL="test@example.com"
export GIT_COMMITTER_NAME="Test" GIT_COMMITTER_EMAIL="test@example.com"
export LOGFILE="${TEST_ROOT}/pulse.log"
: >"$LOGFILE"

# shellcheck source=../shared-constants.sh
source "${TEST_SCRIPTS_DIR}/shared-constants.sh" >/dev/null 2>&1 || true
# shellcheck source=../worktree-helper-git.sh
source "${TEST_SCRIPTS_DIR}/worktree-helper-git.sh" || exit 1
# shellcheck source=../worktree-helper-add.sh
source "${TEST_SCRIPTS_DIR}/worktree-helper-add.sh" || exit 1
set +e

# The real refresh fetches through a linked/scratch worktree; the fixture only
# needs its contract: succeed iff origin/<branch> can be fetched.
_worktree_refresh_origin_branch() {
	local branch="$1"
	git fetch --quiet origin "+refs/heads/${branch}:refs/remotes/origin/${branch}" >/dev/null 2>&1 || return 1
	return 0
}

# Bare origin (HEAD=main) with main + develop; the clone caches origin/HEAD at
# develop, then upstream deletes develop and the clone prunes it.
ORIGIN="${TEST_ROOT}/origin.git"
CLONE="${TEST_ROOT}/clone"
git init --quiet --bare --initial-branch=main "$ORIGIN"
git clone --quiet "$ORIGIN" "$CLONE" 2>/dev/null
git -C "$CLONE" commit --quiet --allow-empty -m init
git -C "$CLONE" push --quiet origin HEAD:main HEAD:develop
git -C "$CLONE" fetch --quiet origin
git -C "$CLONE" remote set-head origin develop >/dev/null
git -C "$CLONE" push --quiet origin --delete develop
git -C "$CLONE" fetch --quiet --prune origin
cd "$CLONE" || exit 1

dangling=0
git symbolic-ref --quiet refs/remotes/origin/HEAD >/dev/null 2>&1 &&
	! git show-ref --verify --quiet refs/remotes/origin/develop && dangling=1
print_result "fixture-origin-head-dangling" "$([[ "$dangling" -eq 1 ]] && echo 0 || echo 1)"

# 1. get_default_branch skips the dangling origin/HEAD and reaches live metadata.
detected=$(get_default_branch 2>/dev/null)
print_result "get-default-branch-skips-dangling-origin-head" \
	"$([[ "$detected" == "main" ]] && echo 0 || echo 1)" "(got '${detected}')"

# 2. A stale cached default (e.g. repos.json) confirmed absent upstream switches
#    to the live default instead of refusing the worktree.
_resolve_live_default_after_refresh_failure develop >/dev/null 2>"${TEST_ROOT}/err.txt"
rc=$?
err=$(<"${TEST_ROOT}/err.txt")
print_result "stale-cached-default-uses-live-default" \
	"$([[ "$rc" -eq 0 && "${_WORKTREE_LIVE_DEFAULT_BRANCH:-}" == "main" && "$err" == *"no longer exists upstream"* ]] && echo 0 || echo 1)" \
	"(rc=${rc} live='${_WORKTREE_LIVE_DEFAULT_BRANCH:-}' err='${err}')"

# 3. A refresh failure for a branch that still exists keeps the original refusal.
err=$(_resolve_live_default_after_refresh_failure main 2>&1 >/dev/null)
rc=$?
print_result "existing-branch-refresh-failure-still-refuses" \
	"$([[ "$rc" -ne 0 && "$err" == *"refusing stale worktree base"* && "$err" != *"base_branch_missing_on_remote"* ]] && echo 0 || echo 1)" \
	"(rc=${rc} err='${err}')"

# 4. Confirmed absent but no live default resolvable: distinct reason.
saved_live=$(declare -f get_live_default_branch)
get_live_default_branch() { return 1; }
err=$(_resolve_live_default_after_refresh_failure develop 2>&1 >/dev/null)
rc=$?
eval "$saved_live"
print_result "unresolvable-live-default-names-missing-base" \
	"$([[ "$rc" -ne 0 && "$err" == *"base_branch_missing_on_remote"* ]] && echo 0 || echo 1)" \
	"(rc=${rc} err='${err}')"

# 5. An unreachable origin is not confirmation of absence (offline runner).
git remote set-url origin "${TEST_ROOT}/missing.git"
err=$(_resolve_live_default_after_refresh_failure develop 2>&1 >/dev/null)
rc=$?
git remote set-url origin "$ORIGIN"
print_result "unreachable-origin-keeps-refusal" \
	"$([[ "$rc" -ne 0 && "$err" != *"base_branch_missing_on_remote"* && "$err" != *"no longer exists"* ]] && echo 0 || echo 1)" \
	"(rc=${rc} err='${err}')"

# 6. End-to-end base resolution with a dangling origin/HEAD resolves origin/main.
base=$(_resolve_worktree_base_ref "" 2>/dev/null)
rc=$?
print_result "resolve-worktree-base-ref-dangling-head" \
	"$([[ "$rc" -eq 0 && "$base" == "origin/main" ]] && echo 0 || echo 1)" "(rc=${rc} base='${base}')"

# 6b. End-to-end with a stale cached default (repos.json/API cache naming the
#     deleted branch): the refresh fails, absence is confirmed, origin/main wins.
saved_default=$(declare -f get_default_branch)
get_default_branch() { printf 'develop\n'; return 0; }
base=$(_resolve_worktree_base_ref "" 2>/dev/null)
rc=$?
eval "$saved_default"
print_result "resolve-worktree-base-ref-stale-cached-default" \
	"$([[ "$rc" -eq 0 && "$base" == "origin/main" ]] && echo 0 || echo 1)" "(rc=${rc} base='${base}')"

# 7. Dispatch names the repo-wide cause rather than a generic precreate failure.
pulse_stats_increment() { return 0; }
_dlw_pre_runtime_failure() {
	_DLW_LAST_PRE_RUNTIME_FAILURE="$3"
	STUB_REQUESTED_RC="${4:-}"
	return 0
}
launch_script="${TEST_SCRIPTS_DIR}/pulse-dispatch-worker-launch.sh"
eval "$(grep -E '^DLW_(LIVE_OWNER_REFUSED|BASE_BRANCH_MISSING)_REASON=' "$launch_script")"
eval "$(awk '/^_dlw_(report_precreate_failure|tag_base_branch_missing)\(\) \{/,/^}$/ { print }' "$launch_script")"
_DLW_PRECREATE_FAILURE_REASON=""
_dlw_tag_base_branch_missing "Error: could not refresh origin/develop; refusing stale worktree base"
tag_generic="${_DLW_PRECREATE_FAILURE_REASON}"
saved_live=$(declare -f get_live_default_branch)
get_live_default_branch() { return 1; }
helper_err=$(_resolve_live_default_after_refresh_failure develop 2>&1 >/dev/null)
eval "$saved_live"
_dlw_tag_base_branch_missing "$helper_err"
print_result "dispatch-tags-helper-base-branch-token" \
	"$([[ -z "$tag_generic" && "$_DLW_PRECREATE_FAILURE_REASON" == "base_branch_missing_on_remote" ]] && echo 0 || echo 1)" \
	"(generic='${tag_generic}' tagged='${_DLW_PRECREATE_FAILURE_REASON}')"
_DLW_LAST_PRE_RUNTIME_FAILURE=""
STUB_REQUESTED_RC=""
_dlw_report_precreate_failure 40916 "o/r"
print_result "dispatch-reports-base-branch-missing" \
	"$([[ "$STUB_REQUESTED_RC" == "2" && "$_DLW_LAST_PRE_RUNTIME_FAILURE" == "base_branch_missing_on_remote" ]] &&
		grep -q 'BASE_BRANCH_MISSING_ON_REMOTE issue=#40916' "$LOGFILE" && echo 0 || echo 1)" \
	"(requested_rc=${STUB_REQUESTED_RC} reason='${_DLW_LAST_PRE_RUNTIME_FAILURE}')"

printf '\nTests run: %s, failed: %s\n' "$TESTS_RUN" "$TESTS_FAILED"
[[ "$TESTS_FAILED" -eq 0 ]] || exit 1
exit 0
