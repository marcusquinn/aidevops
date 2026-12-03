#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Deterministic regression for the #30147 stale-recovery/duplicate-worker order.

set -uo pipefail

SCRIPTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || exit 1
TEST_ROOT=$(mktemp -d -t gh30274.XXXXXX)
trap 'rm -rf "$TEST_ROOT"' EXIT
export HOME="${TEST_ROOT}/home"
export CLAIM_STAMP_DIR="${TEST_ROOT}/claims"
mkdir -p "$CLAIM_STAMP_DIR" "${HOME}/.aidevops/.agent-workspace"

TESTS_RUN=0
TESTS_FAILED=0
pass() { TESTS_RUN=$((TESTS_RUN + 1)); printf 'PASS %s\n' "$1"; return 0; }
fail() { TESTS_RUN=$((TESTS_RUN + 1)); TESTS_FAILED=$((TESTS_FAILED + 1)); printf 'FAIL %s\n' "$1"; return 0; }

# Source the production helper, then replace external probes with deterministic
# fixtures while retaining its stamp/worktree/head decision flow.
# shellcheck source=../interactive-claim-fence.sh
source "${SCRIPTS_DIR}/interactive-claim-fence.sh"
_is_process_alive_and_matches() { [[ "$1" == "4242" ]]; }
check_worktree_owner() { printf '4242|session-30147||30147|2026-08-14T19:54:06Z\n'; return 0; }

WORKTREE="${TEST_ROOT}/worktree"
REMOTE="${TEST_ROOT}/remote.git"
git init --bare "$REMOTE" >/dev/null 2>&1 || exit 1
git init "$WORKTREE" >/dev/null 2>&1 || exit 1
git -C "$WORKTREE" config user.email test@example.invalid
git -C "$WORKTREE" config user.name Test
git -C "$WORKTREE" remote add origin "https://github.com/owner/repo.git"
printf 'base\n' >"${WORKTREE}/fixture.txt"
git -C "$WORKTREE" add fixture.txt
git -C "$WORKTREE" commit -m base >/dev/null 2>&1
git -C "$WORKTREE" branch -M main
git -C "$WORKTREE" remote set-url --push origin "$REMOTE"
git -C "$WORKTREE" push -u origin main >/dev/null 2>&1
git -C "$WORKTREE" remote set-head origin main >/dev/null 2>&1

STAMP="${CLAIM_STAMP_DIR}/owner-repo-30147.json"
jq -n --arg worktree "$WORKTREE" --arg host "$(hostname 2>/dev/null || printf unknown)" \
	'{issue:30147,slug:"owner/repo",worktree_path:$worktree,pid:4242,hostname:$host,owner_argv_hash:"fixture"}' >"$STAMP"

if _interactive_claim_fence_blocks_dispatch 30147 owner/repo; then
	pass "live interactive owner blocks dispatch beyond GitHub age thresholds"
else
	fail "live interactive owner blocks dispatch beyond GitHub age thresholds"
fi

printf 'interactive work\n' >>"${WORKTREE}/fixture.txt"
git -C "$WORKTREE" add fixture.txt
git -C "$WORKTREE" commit -m "interactive work" >/dev/null 2>&1
WORKTREE_HEAD=$(git -C "$WORKTREE" rev-parse HEAD)
if _interactive_claim_fence_blocks_merge 30147 owner/repo deadbeef; then
	pass "different worker head cannot merge over unmerged interactive commits"
else
	fail "different worker head cannot merge over unmerged interactive commits"
fi
if _interactive_claim_fence_blocks_merge 30147 owner/repo "$WORKTREE_HEAD"; then
	fail "interactive owner's exact head remains merge eligible"
else
	pass "interactive owner's exact head remains merge eligible"
fi

# GH#40756: a takeover push leaves the clean owner worktree behind the PR head.
# The worktree then holds nothing the candidate lacks.
printf 'takeover fix\n' >>"${WORKTREE}/fixture.txt"
git -C "$WORKTREE" commit -am "takeover fix" >/dev/null 2>&1
TAKEOVER_HEAD=$(git -C "$WORKTREE" rev-parse HEAD)
git -C "$WORKTREE" reset --hard "$WORKTREE_HEAD" >/dev/null 2>&1
if _interactive_claim_fence_blocks_merge 30147 owner/repo "$TAKEOVER_HEAD"; then
	fail "clean worktree contained in the candidate head remains merge eligible"
else
	pass "clean worktree contained in the candidate head remains merge eligible"
fi
printf 'uncommitted\n' >>"${WORKTREE}/fixture.txt"
if _interactive_claim_fence_blocks_merge 30147 owner/repo "$TAKEOVER_HEAD"; then
	pass "dirty worktree still blocks a candidate that contains its HEAD"
else
	fail "dirty worktree still blocks a candidate that contains its HEAD"
fi
git -C "$WORKTREE" checkout -- fixture.txt
printf 'divergent\n' >"${WORKTREE}/other.txt"
git -C "$WORKTREE" add other.txt
git -C "$WORKTREE" commit -m "divergent interactive work" >/dev/null 2>&1
if _interactive_claim_fence_blocks_merge 30147 owner/repo "$TAKEOVER_HEAD"; then
	pass "worktree commit absent from the candidate still blocks"
else
	fail "worktree commit absent from the candidate still blocks"
fi
# The owner committed after the caller read HEAD: that stale HEAD is contained
# in the candidate, but containment must decide on the owner's current state.
if _icf_worktree_contained_in_candidate "$WORKTREE" "$WORKTREE_HEAD" "$TAKEOVER_HEAD"; then
	fail "owner commit after the HEAD read is not treated as contained"
else
	pass "owner commit after the HEAD read is not treated as contained"
fi

# A takeover pushed from another runner is absent locally: one bounded fetch
# by SHA proves containment without writing a ref or FETCH_HEAD.
FETCH_CLONE="${TEST_ROOT}/fetch-clone"
git clone --quiet --branch main "$REMOTE" "$FETCH_CLONE" >/dev/null 2>&1
git -C "$WORKTREE" push --quiet origin HEAD:refs/heads/takeover >/dev/null 2>&1
REMOTE_ONLY_HEAD=$(git -C "$WORKTREE" rev-parse HEAD)
REFS_BEFORE=$(git -C "$FETCH_CLONE" for-each-ref)
if [[ -n "$REFS_BEFORE" ]] && ! git -C "$FETCH_CLONE" cat-file -e "${REMOTE_ONLY_HEAD}^{commit}" 2>/dev/null &&
	_icf_worktree_contained_in_candidate "$FETCH_CLONE" "$(git -C "$FETCH_CLONE" rev-parse HEAD)" "$REMOTE_ONLY_HEAD" &&
	[[ "$(git -C "$FETCH_CLONE" for-each-ref)" == "$REFS_BEFORE" ]] &&
	[[ ! -e "${FETCH_CLONE}/.git/FETCH_HEAD" ]]; then
	pass "remote-only candidate is fetched by SHA without writing refs"
else
	fail "remote-only candidate is fetched by SHA without writing refs"
fi

# Lock the event ordering: stale recovery must consult the local ownership fence
# before comments, two-hour age, missing worker PID, or recovery mutation.
STALE_FETCH_CALLED=0
STALE_RECOVER_CALLED=0
_stale_assignment_fetch_comments_json() { STALE_FETCH_CALLED=1; printf '[]'; return 0; }
_recover_stale_assignment() { STALE_RECOVER_CALLED=1; return 0; }
# shellcheck source=../dispatch-dedup-stale.sh
source "${SCRIPTS_DIR}/dispatch-dedup-stale.sh"
if _is_stale_assignment 30147 owner/repo marcusquinn; then
	fail "#30147 ordering preserves live ownership before stale recovery"
elif [[ "$STALE_FETCH_CALLED" -eq 0 && "$STALE_RECOVER_CALLED" -eq 0 ]]; then
	pass "#30147 ordering preserves live ownership before stale recovery"
else
	fail "#30147 ordering preserves live ownership before stale recovery"
fi

_is_process_alive_and_matches() { return 1; }
if _interactive_claim_fence_blocks_dispatch 30147 owner/repo; then
	fail "proven-dead local interactive owner remains dispatch-blocking"
else
	pass "proven-dead local interactive owner remains recoverable"
fi

# GH#41242: the registry deletes a dead owner's row after its cooldown, so a
# missing row must defer to stamp liveness instead of failing closed forever.
# Fixture knobs: registry lookup rc (0 row, 1 absent, 2 error), live stamp PID,
# and whether the different registry PID is conclusively absent.
MOCK_REGISTRY_RC=1
MOCK_LIVE_PID=""
MOCK_REGISTRY_ABSENT=0
check_worktree_owner() {
	[[ "$MOCK_REGISTRY_RC" -eq 0 ]] || return "$MOCK_REGISTRY_RC"
	printf '5151|other-session||30147|2026-12-03T10:00:00Z\n'
	return 0
}
_is_process_alive_and_matches() {
	[[ -n "$MOCK_LIVE_PID" && "$1" == "$MOCK_LIVE_PID" ]] || return 1
	return 0
}
_wt_pid_is_definitely_absent() {
	[[ "$MOCK_REGISTRY_ABSENT" -eq 1 ]] || return 1
	return 0
}
if _interactive_claim_fence_blocks_dispatch 30147 owner/repo; then
	fail "dead owner without a registry row remains dispatch-blocking"
else
	pass "dead owner without a registry row is recoverable"
fi
MOCK_LIVE_PID=4242
if _interactive_claim_fence_blocks_dispatch 30147 owner/repo; then
	pass "live owner without a registry row still blocks dispatch"
else
	fail "live owner without a registry row still blocks dispatch"
fi
MOCK_LIVE_PID=""
MOCK_REGISTRY_RC=2
if _interactive_claim_fence_blocks_dispatch 30147 owner/repo; then
	pass "unreadable registry fails closed"
else
	fail "unreadable registry fails closed"
fi
MOCK_REGISTRY_RC=0
if _interactive_claim_fence_blocks_dispatch 30147 owner/repo; then
	pass "different possibly-live registry owner fails closed"
else
	fail "different possibly-live registry owner fails closed"
fi
MOCK_REGISTRY_ABSENT=1
if _interactive_claim_fence_blocks_dispatch 30147 owner/repo; then
	fail "different absent registry owner remains dispatch-blocking"
else
	pass "different absent registry owner defers to the dead stamp"
fi

printf '\n%s tests, %s failures\n' "$TESTS_RUN" "$TESTS_FAILED"
[[ "$TESTS_FAILED" -eq 0 ]]
