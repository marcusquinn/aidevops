#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# GH#41088: worktree-helper.sh recover-initializing guards and recovery.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
HELPER="${SCRIPT_DIR}/../worktree-helper.sh"
# Resolve fixture Git before activating the guard for recovery subprocesses.
# shellcheck source=../runtime-env.sh
AIDEVOPS_RUNTIME_ENV_LIBRARY_ONLY=1 source "${SCRIPT_DIR}/../runtime-env.sh"
NATIVE_GIT=$(aidevops_resolve_native_git) || exit 1
git() {
	"$NATIVE_GIT" "$@"
	return $?
}
ROOT=$(mktemp -d)
trap 'rm -rf "$ROOT"' EXIT
CANONICAL="${ROOT}/canonical"
HOME="${ROOT}/home"
export HOME AIDEVOPS_WORKTREE_BASE_DIR="${ROOT}/worktrees"
unset AIDEVOPS_LIFECYCLE_RUNTIME_PID AIDEVOPS_LIFECYCLE_SESSION_ID
export AIDEVOPS_LIFECYCLE_STATE_DIR="${ROOT}/lifecycle"
export AIDEVOPS_CLEANUP_LOG="${ROOT}/cleanup.log"
FAILURES=0

check() {
	local message="$1"
	shift
	if "$@"; then
		printf 'PASS %s\n' "$message"
	else
		printf 'FAIL %s\n' "$message"
		FAILURES=$((FAILURES + 1))
	fi
	return 0
}

mkdir -p "$HOME" "$CANONICAL"
git -C "$CANONICAL" init -q -b main
git -C "$CANONICAL" config user.name Test
git -C "$CANONICAL" config user.email test@example.invalid
printf 'seed\n' >"${CANONICAL}/file.txt"
git -C "$CANONICAL" add file.txt
git -C "$CANONICAL" commit -q -m seed
LINKED="${ROOT}/linked"
git -C "$CANONICAL" worktree add -q -b caller "$LINKED"
export AIDEVOPS_REPOS_FILE="${ROOT}/repos.json"
printf '{"initialized_repos":[{"path":"%s"}]}\n' "$CANONICAL" >"$AIDEVOPS_REPOS_FILE"

make_locked() {
	local name="$1" reason="$2" age="$3"
	local path="${ROOT}/wt-${name}"
	git -C "$CANONICAL" worktree add -q -b "br-${name}" "$path"
	git -C "$CANONICAL" worktree lock --reason "$reason" "$path"
	printf 'partial\n' >"${path}/untracked.txt"
	local epoch=$(($(date +%s) - age))
	local lockfile="${CANONICAL}/.git/worktrees/wt-${name}/locked"
	touch -d "@${epoch}" "$lockfile" || touch -t "$(date -r "$epoch" +%Y%m%d%H%M.%S)" "$lockfile"
	printf '%s' "$path"
	return 0
}

run_recover() {
	local target="$1"
	(cd "$LINKED" && PATH="${SCRIPT_DIR}/..:${PATH}" bash "$HELPER" recover-initializing "$target") || return 1
	return 0
}

other=$(make_locked other "manual hold" 3600)
if run_recover "$other" >/dev/null 2>&1; then
	check "refuses a lock reason other than initializing" false
else
	check "refuses a lock reason other than initializing" true
fi
check "other-reason worktree preserved" test -d "$other"

fresh=$(make_locked fresh initializing 5)
if run_recover "$fresh" >/dev/null 2>&1; then
	check "refuses a fresh registration" false
else
	check "refuses a fresh registration" true
fi
check "fresh worktree preserved" test -d "$fresh"

stale=$(make_locked stale initializing 3600)
guard_output=""
if guard_output=$("${SCRIPT_DIR}/../git" -C "$LINKED" worktree unlock "$stale" 2>&1); then
	check "direct unlock remains guard-blocked" false
else
	check "direct unlock remains guard-blocked" test "$?" -eq 42
fi
check "guard names sanctioned initializing recovery" test "${guard_output#*recover-initializing PATH}" != "$guard_output"
if "${SCRIPT_DIR}/../git" -C "$LINKED" worktree remove --force "$stale" >/dev/null 2>&1; then
	check "plain forced remove cannot remove locked registration" false
else
	check "plain forced remove cannot remove locked registration" test -d "$stale"
fi
out=$(run_recover "$stale" 2>&1) || {
	printf '%s\n' "$out"
	check "recovers a stale initializing worktree" false
}
check "directory removed" test ! -e "$stale"
check "registration removed" test -z "$(git -C "$CANONICAL" worktree list --porcelain | grep -F "$stale" || true)"
archive=$(printf '%s\n' "$out" | sed -n 's/^Recovery archive: //p')
check "archive exists" test -n "$archive" -a -e "$archive"

check "stale admin dir gone" test ! -e "${CANONICAL}/.git/worktrees/wt-stale"
if "${SCRIPT_DIR}/../git" -C "$LINKED" worktree prune >/dev/null 2>&1; then
	check "direct prune remains guard-blocked after recovery" false
else
	check "direct prune remains guard-blocked after recovery" test "$?" -eq 42
fi

if [[ "$FAILURES" -gt 0 ]]; then
	printf '%s failure(s)\n' "$FAILURES"
	exit 1
fi
exit 0
