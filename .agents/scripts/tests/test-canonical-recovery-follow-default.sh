#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# GH#41108: canonical recovery follows a remote default-branch rename. A stale
# origin/HEAD -> origin/dev (pruned) must not resolve as canonical, and
# follow-default must re-point it, then restore the checkout onto main.

set -uo pipefail

TEST_NATIVE_GIT=$(command -p -v git) || {
	printf '%s\n' 'Native Git is unavailable on the system PATH' >&2
	exit 1
}
export TEST_NATIVE_GIT
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || exit 1
HELPER="${SCRIPT_DIR}/canonical-recovery-helper.sh"
POLICY="${SCRIPT_DIR}/canonical-write-policy-helper.py"
ROOT=$(mktemp -d)
trap 'rm -rf "$ROOT"' EXIT
export HOME="${ROOT}/home"
REPO="${ROOT}/repo"
REMOTE="${ROOT}/remote.git"
UPDATER="${ROOT}/updater"
AUDIT_FILE="${HOME}/.aidevops/logs/canonical-recovery-audit.jsonl"
FAILURES=0

pass() {
	local message="$1"
	printf 'PASS %s\n' "$message"
	return 0
}

fail() {
	local message="$1"
	printf 'FAIL %s\n' "$message"
	FAILURES=$((FAILURES + 1))
	return 0
}

git_repo() {
	if "$TEST_NATIVE_GIT" -C "$REPO" "$@"; then
		return 0
	fi
	return 1
}

follow_default() {
	if AIDEVOPS_REAL_GIT_BIN="$TEST_NATIVE_GIT" bash "$HELPER" follow-default \
		--repo "$REPO" --issue 41108 --confirm FOLLOW_CANONICAL_DEFAULT; then
		return 0
	fi
	return 1
}

origin_head() {
	git_repo symbolic-ref --quiet refs/remotes/origin/HEAD 2>/dev/null || true
	return 0
}

mkdir -p "$HOME" "$REPO"
"$TEST_NATIVE_GIT" init -q --bare "$REMOTE"
git_repo init -q -b dev
git_repo config user.name Test
git_repo config user.email test@example.invalid
git_repo config commit.gpgsign false
printf 'seed\n' >"${REPO}/README.md"
git_repo add README.md
git_repo commit -q -m seed
REPO_URL="ssh://git@github.com:22/Example/Follow-Default.git"
git_repo config "url.${REMOTE}.insteadOf" "$REPO_URL"
git_repo remote add origin "$REPO_URL"
git_repo config remote.origin.followRemoteHEAD never
export AIDEVOPS_REPOS_CONFIG="${ROOT}/repos.json"
printf '{"initialized_repos":[{"slug":"example/follow-default","path":"%s"}]}\n' \
	"$REPO" >"$AIDEVOPS_REPOS_CONFIG"
git_repo push -q -u origin dev
"$TEST_NATIVE_GIT" -C "$REMOTE" symbolic-ref HEAD refs/heads/dev
git_repo remote set-head origin dev

# The remote renames dev -> main (main moves ahead) but keeps dev for now.
"$TEST_NATIVE_GIT" clone -q "$REMOTE" "$UPDATER"
"$TEST_NATIVE_GIT" -C "$UPDATER" config user.name Test
"$TEST_NATIVE_GIT" -C "$UPDATER" config user.email test@example.invalid
"$TEST_NATIVE_GIT" -C "$UPDATER" config commit.gpgsign false
"$TEST_NATIVE_GIT" -C "$UPDATER" switch -q -c main
printf 'main ahead\n' >>"${UPDATER}/README.md"
"$TEST_NATIVE_GIT" -C "$UPDATER" commit -q -am 'main ahead'
"$TEST_NATIVE_GIT" -C "$UPDATER" push -q origin main
"$TEST_NATIVE_GIT" -C "$REMOTE" symbolic-ref HEAD refs/heads/main
main_tip=$("$TEST_NATIVE_GIT" -C "$REMOTE" rev-parse refs/heads/main)
git_repo fetch -q origin

# 1. A default change whose old branch still exists is not a rename: refuse.
if follow_default >/dev/null 2>&1; then
	fail 'follow-default accepted a default change while origin/dev still exists'
elif [[ "$(origin_head)" == "refs/remotes/origin/dev" && ! -s "$AUDIT_FILE" ]]; then
	pass 'follow-default refuses a non-rename default change without writing'
else
	fail 'refused follow-default changed origin/HEAD or wrote an audit record'
fi

# The remote deletes dev; the prune leaves origin/HEAD dangling at origin/dev.
# Newer Git may follow remote HEAD on fetch, so pin the reported stale state.
"$TEST_NATIVE_GIT" -C "$UPDATER" push -q origin --delete dev
git_repo fetch -q --prune origin
git_repo symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/dev

# 2. resolve-branch reports the dangling pointer instead of returning dev.
resolve_rc=0
resolve_err=$(AIDEVOPS_CANONICAL_REMOTE=origin python3 "$POLICY" resolve-branch \
	--cwd "$REPO" --field branch 2>&1 >/dev/null) || resolve_rc=$?
if [[ "$resolve_rc" -ne 0 && "$resolve_err" == *"origin/HEAD is dangling: dev"* &&
	"$resolve_err" == *"follow-default"* ]]; then
	pass 'resolve-branch reports a dangling origin/HEAD with follow-default guidance'
else
	fail "resolve-branch did not report the dangling origin/HEAD (rc=${resolve_rc}): ${resolve_err}"
fi

# 3. A dirty canonical checkout blocks before any write and keeps local edits.
printf 'local edit\n' >>"${REPO}/README.md"
if follow_default >/dev/null 2>&1; then
	fail 'follow-default ran on a dirty canonical checkout'
elif [[ "$(origin_head)" == "refs/remotes/origin/dev" &&
	"$(tail -n 1 "${REPO}/README.md")" == "local edit" && ! -s "$AUDIT_FILE" ]]; then
	pass 'follow-default refuses a dirty checkout and leaves local edits untouched'
else
	fail 'refused follow-default changed a dirty canonical checkout'
fi
git_repo checkout -q -- README.md

# 4. Clean checkout: origin/HEAD follows main; checkout lands on main tracking origin/main.
follow_output=""
follow_rc=0
follow_output=$(follow_default 2>&1) || follow_rc=$?
if [[ "$follow_rc" -eq 0 ]] &&
	[[ "$(origin_head)" == "refs/remotes/origin/main" ]] &&
	[[ "$(git_repo branch --show-current)" == "main" ]] &&
	[[ "$(git_repo rev-parse --abbrev-ref --symbolic-full-name '@{u}')" == "origin/main" ]] &&
	[[ "$(git_repo rev-parse HEAD)" == "$main_tip" ]] &&
	[[ "$follow_output" == *"FOLLOWED_DEFAULT: origin/HEAD dev -> main"* ]] &&
	grep -q '"operation":"follow-default"' "$AUDIT_FILE" &&
	grep -q '"previous_default":"dev"' "$AUDIT_FILE"; then
	pass 'follow-default re-points origin/HEAD and restores main tracking origin/main, audited'
else
	fail "follow-default did not converge (rc=${follow_rc}): ${follow_output}"
fi

# 5. resolve-branch now resolves main, and a re-run is an idempotent no-op.
resolved=$(AIDEVOPS_CANONICAL_REMOTE=origin python3 "$POLICY" resolve-branch \
	--cwd "$REPO" --field branch 2>/dev/null || true)
if [[ "$resolved" == "main" ]] && follow_default >/dev/null 2>&1 &&
	[[ "$(git_repo branch --show-current)" == "main" && "$(git_repo rev-parse HEAD)" == "$main_tip" ]]; then
	pass 'resolve-branch returns main and a repeated follow-default is a no-op'
else
	fail "post-follow resolution or re-run failed (resolved=${resolved})"
fi

if [[ "$FAILURES" -ne 0 ]]; then
	printf '%s test(s) failed\n' "$FAILURES"
	exit 1
fi
printf 'All follow-default tests passed\n'
exit 0
