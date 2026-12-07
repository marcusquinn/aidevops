#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# Regression test: the sparse config is read from the worktree base ref, not
# from a stale canonical working tree (GH#41959).

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || exit 1
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAILS=0

check() {
	local name="$1" want="$2" got="$3"
	if [[ "$got" == "$want" ]]; then
		printf 'PASS: %s\n' "$name"
	else
		printf 'FAIL: %s (want [%s], got [%s])\n' "$name" "$want" "$got"
		FAILS=$((FAILS + 1))
	fi
	return 0
}

git init -q --bare -b main "$TMP/origin.git"
git clone -q "$TMP/origin.git" "$TMP/canonical" 2>/dev/null
git -C "$TMP/canonical" config user.email t@example.com
git -C "$TMP/canonical" config user.name test
echo x >"$TMP/canonical/a"
git -C "$TMP/canonical" add a
git -C "$TMP/canonical" commit -qm base
git -C "$TMP/canonical" push -q origin main

# Another clone adds the sparse config to the default branch.
git clone -q "$TMP/origin.git" "$TMP/other"
git -C "$TMP/other" config user.email t@example.com
git -C "$TMP/other" config user.name test
mkdir -p "$TMP/other/.aidevops"
printf 'bulk/data\n' >"$TMP/other/.aidevops/worktree-sparse.conf"
git -C "$TMP/other" add -A
git -C "$TMP/other" commit -qm "add sparse config"
git -C "$TMP/other" push -q origin main

# The canonical working tree stays behind; only the remote-tracking ref moves.
git -C "$TMP/canonical" fetch -q origin

# shellcheck source=../worktree-sparse-lib.sh
source "$SCRIPT_DIR/worktree-sparse-lib.sh"
_worktree_sparse_issue_body() {
	printf '### Files Scope\n\n- `src/x.sh`\n'
	return 0
}

worktree_sparse_resolve "$TMP/canonical" 5 scoped "" "refs/remotes/origin/main"
check "config at base ref applies" "requested excluded=1 included=1" "$WORKTREE_SPARSE_STATUS"

worktree_sparse_resolve "$TMP/canonical" 5 scoped "" ""
check "no ref and stale working tree reports skip in scoped mode" "skipped reason=no-worktree-sparse.conf" "$WORKTREE_SPARSE_STATUS"

[[ "$FAILS" -eq 0 ]] || exit 1
exit 0
