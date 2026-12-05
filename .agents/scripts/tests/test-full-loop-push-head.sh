#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# test-full-loop-push-head.sh — GH#33381 regression guard.
#
# Uses a real local bare origin to verify that _push_branch:
#   1. pushes new and fast-forward branches without a force transport;
#   2. refuses even reflog-proven rewrites without changing the published head;
#   3. preserves a diverged foreign remote branch untouched and publishes the
#      work under "<branch>-r2", recording it in FULL_LOOP_PUSHED_BRANCH;
#   4. refuses (pushes nothing) when the foreign branch backs an open PR that
#      was not explicitly authorized with --replace-pr;
#   5. canonical sync treats a bare common Git directory as not applicable.

set -uo pipefail

SCRIPT_DIR_TEST="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
SCRIPTS_DIR="$(cd "${SCRIPT_DIR_TEST}/.." && pwd)" || exit 1

TESTS_RUN=0
TESTS_FAILED=0
pass() {
	TESTS_RUN=$((TESTS_RUN + 1))
	printf '  PASS %s\n' "$1"
	return 0
}
fail() {
	TESTS_RUN=$((TESTS_RUN + 1))
	TESTS_FAILED=$((TESTS_FAILED + 1))
	printf '  FAIL %s\n' "$1"
	[[ -n "${2:-}" ]] && printf '       %s\n' "$2"
	return 0
}

TMP=$(mktemp -d -t gh33381.XXXXXX)
trap 'rm -rf "$TMP"' EXIT
LOG="${TMP}/log"
: >"$LOG"

print_info() { printf '[INFO] %s\n' "$*" >>"$LOG"; return 0; }
print_error() { printf '[ERROR] %s\n' "$*" >>"$LOG"; return 0; }
print_warning() { printf '[WARN] %s\n' "$*" >>"$LOG"; return 0; }

OPEN_PR_NUMBER=""
gh() {
	printf 'gh %s\n' "$*" >>"$LOG"
	if [[ "$*" == 'api repos/owner/repo/pulls/77 --jq .draft' ]]; then
		printf 'true\n'
		return 0
	fi
	[[ -n "$OPEN_PR_NUMBER" ]] && printf '%s\n' "$OPEN_PR_NUMBER"
	return 0
}

# shellcheck source=../full-loop-helper-commit.sh
source "${SCRIPTS_DIR}/full-loop-helper-commit.sh"
NATIVE_GIT=$(command -p -v git) || exit 1
git() {
	printf 'git %s\n' "$*" >>"$LOG"
	"$NATIVE_GIT" "$@" || return 1
	return 0
}
# Keep the production timeout call observable through the git function stub.
timeout() {
	shift
	"$@" || return 1
	return 0
}

export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
git init -q --bare "${TMP}/origin.git"
git init -q -b main "${TMP}/work"
cd "${TMP}/work" || exit 1
git config user.email t@example.invalid
git config user.name t
git config core.hooksPath /dev/null
git remote add origin "${TMP}/origin.git"
git commit -q --allow-empty -m base
git push -q origin main
BR="feature/gh33381"
remote_sha() { git ls-remote --heads origin "refs/heads/$1" | awk '{print $1}'; return 0; }

# 1. New branch → ordinary push.
git checkout -q -b "$BR"
git commit -q --allow-empty -m one
: >"$LOG"
if _push_branch "$BR" 0 "owner/repo" && [[ "$(remote_sha "$BR")" == "$(git rev-parse HEAD)" ]] &&
	[[ "$FULL_LOOP_PUSHED_BRANCH" == "$BR" ]] && ! grep -q -- '--force' "$LOG"; then
	pass "absent remote: branch published under its own name"
else
	fail "absent remote: branch published under its own name" "$(cat "$LOG")"
fi

# 2. Own rewrite (amend) → no implicit authority from reflog ownership.
published_sha=$(remote_sha "$BR")
git commit -q --amend --allow-empty -m one-amended
: >"$LOG"
if ! _push_branch "$BR" 0 "owner/repo" && [[ "$(remote_sha "$BR")" == "$published_sha" ]] &&
	! grep -q '^git push ' "$LOG"; then
	pass "own rewrite: reflog ownership never authorizes replacing published history"
else
	fail "own rewrite: reflog ownership never authorizes replacing published history" "$(cat "$LOG")"
fi

# Restore the published checkpoint, then advance the base independently.
git reset -q --hard "$published_sha"
git checkout -q main
printf 'upstream\n' >upstream.txt
git add upstream.txt
git commit -qm 'fix: advance base'
git push -q origin main
git symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
git checkout -q "$BR"
printf 'feature\n' >feature.txt
git add feature.txt
git commit -qm 'wip: published checkpoint'
git push -q origin "$BR"
checkpoint=$(git rev-parse HEAD)
: >"$LOG"
if _finalize_wip_history 'fix: finish published checkpoint' && _rebase_for_push "$BR" 0 &&
	_push_branch "$BR" 0 "owner/repo" &&
	git merge-base --is-ancestor "$published_sha" HEAD &&
	git merge-base --is-ancestor "$checkpoint" HEAD &&
	git merge-base --is-ancestor origin/main HEAD &&
	[[ "$(remote_sha "$BR")" == "$(git rev-parse HEAD)" && -f upstream.txt && -f feature.txt ]] &&
	! grep -Eq '^git (rebase|reset|push .*--force)' "$LOG"; then
	pass "published WIP with advanced base preserves all commits and pushes the exact merged head without force"
else
	fail "published WIP with advanced base preserves all commits and pushes the exact merged head without force" "$(cat "$LOG")"
fi

# Exercise the existing continuation boundary with the real pushed-head proof;
# only unrelated metadata APIs and the GitHub transport are stubbed.
: >"$LOG"
continued_pr=$(
	_reconcile_pr_origin_label() { return 0; }
	_reconcile_recovered_pr_metadata() { return 0; }
	_retarget_continuation_pr_base() { return 0; }
	_gh_with_timeout() { shift; "$@" || return 1; return 0; }
	_create_or_continue_pr 77 owner/repo 'fix: complete published work' 'Resolves #42' origin:worker
)
if [[ "$continued_pr" == 77 ]] && grep -q '^gh pr ready 77 --repo owner/repo$' "$LOG" &&
	[[ "$(remote_sha "$BR")" == "$(git rev-parse HEAD)" ]]; then
	pass "continued worker draft becomes ready at the exact preserved pushed head"
else
	fail "continued worker draft becomes ready at the exact preserved pushed head" "$(cat "$LOG")"
fi

# A successful message hook must not turn a published finalization back into WIP.
(
	git checkout -q -b subject-hook-test || exit 1
	git commit -q --allow-empty -m 'wip: published subject checkpoint' || exit 1
	git push -q origin subject-hook-test || exit 1
	checkpoint=$(git rev-parse HEAD)
	mkdir "${TMP}/subject-hooks" || exit 1
	printf '%s\n' '#!/bin/sh' "printf \"wip: checkpoint\n\" >\"\$1\"" >"${TMP}/subject-hooks/commit-msg"
	chmod +x "${TMP}/subject-hooks/commit-msg"
	git config core.hooksPath "${TMP}/subject-hooks"
	: >"$LOG"
	rc=0
	_finalize_wip_history 'fix: finish subject checkpoint' || rc=$?
	if [[ "$rc" -ne 0 && "$(git log -1 --format=%s)" == 'wip: checkpoint' &&
		"$(git rev-parse HEAD^)" == "$checkpoint" && "$(remote_sha subject-hook-test)" == "$checkpoint" ]] &&
		! grep -Eq '^git (reset|rebase|push )' "$LOG"; then
		exit 0
	fi
	exit 1
)
rc=$?
git config core.hooksPath /dev/null
git checkout -q "$BR"
if [[ "$rc" -eq 0 ]]; then
	pass "published finalization rejects a hook-produced WIP subject without resetting history"
else
	fail "published finalization rejects a hook-produced WIP subject without resetting history" "$(cat "$LOG")"
fi

# Shared checkpoint P with local P-L, remote P-R and an advanced base must not
# be rebased merely because R was never a tip in this clone's branch reflog.
git checkout -q -b foreign-history-test
git push -q origin foreign-history-test
shared_checkpoint=$(git rev-parse HEAD)
git clone -q -b foreign-history-test "${TMP}/origin.git" "${TMP}/diverged"
git -C "${TMP}/diverged" config user.email o@example.invalid
git -C "${TMP}/diverged" config user.name o
git -C "${TMP}/diverged" commit -q --allow-empty -m 'fix: remote continuation'
git -C "${TMP}/diverged" push -q origin foreign-history-test
diverged_remote=$(remote_sha foreign-history-test)
git commit -q --allow-empty -m 'fix: local continuation'
local_continuation=$(git rev-parse HEAD)
git checkout -q main
git commit -q --allow-empty -m 'fix: advance base for foreign history'
git push -q origin main
git checkout -q foreign-history-test
: >"$LOG"
if [[ "$(_classify_remote_branch foreign-history-test)" == "foreign ${diverged_remote}" ]] &&
	_rebase_for_push foreign-history-test 0 &&
	[[ "$(git rev-parse HEAD)" == "$local_continuation" && "$(remote_sha foreign-history-test)" == "$diverged_remote" ]] &&
	git merge-base --is-ancestor "$shared_checkpoint" HEAD &&
	! grep -Eq '^git (rebase|reset|push )' "$LOG"; then
	pass "foreign continuation with advanced base preserves local and published ancestry"
else
	fail "foreign continuation with advanced base preserves local and published ancestry" "$(cat "$LOG")"
fi
git checkout -q "$BR"

# 3. Foreign divergence (another clone pushed unrelated history) → preserved.
git clone -q "${TMP}/origin.git" "${TMP}/other"
(cd "${TMP}/other" && git config user.email o@example.invalid && git config user.name o &&
	git checkout -q -B "$BR" origin/main && git commit -q --allow-empty -m foreign &&
	git push -q -f origin "$BR") || exit 1
foreign_sha=$(remote_sha "$BR")
git commit -q --allow-empty -m two
: >"$LOG"
if _push_branch "$BR" 0 "owner/repo" &&
	[[ "$(remote_sha "$BR")" == "$foreign_sha" ]] &&
	[[ "$FULL_LOOP_PUSHED_BRANCH" == "${BR}-r2" ]] &&
	[[ "$(remote_sha "${BR}-r2")" == "$(git rev-parse HEAD)" ]] &&
	[[ "$(git branch --show-current)" == "${BR}-r2" ]]; then
	pass "foreign divergence: remote preserved, work published as ${BR}-r2"
else
	fail "foreign divergence: remote preserved, work published as ${BR}-r2" "$(cat "$LOG")"
fi

# 4. Foreign divergence backing an open PR → refuse, nothing pushed.
git checkout -q -b "${BR}-x" main
git commit -q --allow-empty -m three
git branch -q -m "${BR}-x" "$BR"
OPEN_PR_NUMBER="77"
: >"$LOG"
rc=0
_push_branch "$BR" 0 "owner/repo" || rc=$?
if [[ "$rc" -ne 0 && "$(remote_sha "$BR")" == "$foreign_sha" && -z "$(remote_sha "${BR}-r3")" ]] &&
	grep -q -- '--replace-pr' "$LOG"; then
	pass "open foreign PR: refuses without --replace-pr and pushes nothing"
else
	fail "open foreign PR: refuses without --replace-pr and pushes nothing" "rc=${rc}; $(cat "$LOG")"
fi

# 5. Bare common Git directory → explicit not-applicable state, no mirror-sync
#    instruction and no working-tree commands against the bare repository.
# shellcheck disable=SC2312
eval "$(sed -n '/^_merge_report_canonical_sync_state() {/,/^}/p' "${SCRIPTS_DIR}/full-loop-helper-merge-cleanup.sh")"
print_success() { printf '[OK] %s\n' "$*" >>"$LOG"; return 0; }
: >"$LOG"
bare_out=""
bare_rc=0
bare_out=$(_merge_report_canonical_sync_state "${TMP}/origin.git" 123 "") || bare_rc=$?
if [[ "$bare_rc" -ne 0 && "$bare_out" != *"CANONICAL_SYNC_NEXT"* ]] &&
	grep -q 'CANONICAL_SYNC_NOT_APPLICABLE reason=bare_common_dir' "$LOG"; then
	pass "bare common dir: reported as not applicable, no false sync failure"
else
	fail "bare common dir: reported as not applicable, no false sync failure" "rc=${bare_rc}; out=${bare_out}; $(cat "$LOG")"
fi

# A rejecting merge hook may edit tracked files. Retain its output and merge
# state instead of aborting and silently discarding that work.
git checkout -q -b hook-test main
printf 'original\n' >hook-output.txt
git add hook-output.txt
git commit -qm 'fix: hook branch'
git push -q origin hook-test
hook_head=$(git rev-parse HEAD)
git checkout -q main
printf 'new base\n' >hook-base.txt
git add hook-base.txt
git commit -qm 'fix: advance base for hook test'
git push -q origin main
git checkout -q hook-test
mkdir "${TMP}/hooks"
printf '%s\n' '#!/bin/sh' 'printf "hook edit\n" >hook-output.txt' 'exit 1' >"${TMP}/hooks/pre-merge-commit"
chmod +x "${TMP}/hooks/pre-merge-commit"
git config core.hooksPath "${TMP}/hooks"
: >"$LOG"
rc=0
_rebase_for_push hook-test 0 || rc=$?
if [[ "$rc" -ne 0 && "$(git rev-parse HEAD)" == "$hook_head" && "$(remote_sha hook-test)" == "$hook_head" &&
	"$(cat hook-output.txt)" == 'hook edit' && -e "$(git rev-parse --git-path MERGE_HEAD)" ]] &&
	! grep -Eq '^git (merge --abort|push |rebase|reset)' "$LOG"; then
	pass "failed merge hook preserves published ancestry, hook edits and recoverable merge state"
else
	fail "failed merge hook preserves published ancestry, hook edits and recoverable merge state" "$(cat "$LOG")"
fi

# GH#41405: a tracked, rewritten runtime marker must not block published-branch
# integration, is never committed by it, and is named once; a modified product
# file still blocks.
git config core.hooksPath /dev/null
git merge --abort 2>/dev/null || true
git checkout -q -f main
git checkout -q -b marker-test
mkdir -p .agents
printf 'old\n' >.agents/.full-loop-cleanup-deferred
git add .agents/.full-loop-cleanup-deferred
git commit -qm 'chore: legacy tracked marker'
printf 'feature\n' >marker-feature.txt
git add marker-feature.txt
git commit -qm 'fix: marker branch work'
git push -q origin marker-test
git checkout -q main
printf 'base\n' >marker-base.txt
git add marker-base.txt
git commit -qm 'fix: advance base for marker test'
git push -q origin main
git checkout -q marker-test
printf 'rewritten by cleanup\n' >.agents/.full-loop-cleanup-deferred
: >"$LOG"
if _rebase_for_push marker-test 0 && git merge-base --is-ancestor origin/main HEAD &&
	[[ "$(git show HEAD:.agents/.full-loop-cleanup-deferred)" == 'old' && -n "$(git status --porcelain -- .agents/.full-loop-cleanup-deferred)" ]] &&
	[[ "$(grep -c 'Runtime marker .agents/.full-loop-cleanup-deferred is tracked' "$LOG")" == 1 ]]; then
	pass "tracked runtime marker: published branch merges base, marker stays uncommitted and is named once"
else
	fail "tracked runtime marker: published branch merges base, marker stays uncommitted and is named once" "$(cat "$LOG")"
fi
printf 'dirty product\n' >>marker-feature.txt
marker_head=$(git rev-parse HEAD)
: >"$LOG"
rc=0
_rebase_for_push marker-test 0 || rc=$?
if [[ "$rc" -ne 0 && "$(git rev-parse HEAD)" == "$marker_head" ]] && grep -q 'Refusing published-branch integration with uncommitted changes' "$LOG"; then
	pass "modified product file still blocks published-branch integration"
else
	fail "modified product file still blocks published-branch integration" "rc=${rc}; $(cat "$LOG")"
fi

printf '\n%d/%d passed\n' "$((TESTS_RUN - TESTS_FAILED))" "$TESTS_RUN"
[[ "$TESTS_FAILED" -eq 0 ]] || exit 1
exit 0
