#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Regression: _dlw_sealed_dirt_scan must not be fooled by porcelain path quoting.
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
# shellcheck source=../pulse-dispatch-sealed-worktree.sh
source "${SCRIPT_DIR}/../pulse-dispatch-sealed-worktree.sh" || exit 1

TMP=$(mktemp -d) || exit 1
trap 'rm -rf "$TMP"' EXIT
fail=0
git -C "$TMP" init -q . || exit 1
git -C "$TMP" config user.email t@example.invalid
git -C "$TMP" config user.name t
printf 'node_modules/\n' >"$TMP/.gitignore"
printf 'x\n' >"$TMP/a.txt"
git -C "$TMP" add . && git -C "$TMP" commit -q -m init || exit 1

mkdir -p "$TMP/node_modules/pkg/dir with spaces"
printf 'x' >"$TMP/node_modules/pkg/dir with spaces/file.png"
_dlw_sealed_dirt_scan "$TMP"
rc=$?
if [[ $rc -eq 0 ]]; then echo "PASS ignored dependency path with spaces is noise"; else echo "FAIL expected 0 got $rc"; fail=1; fi

printf 'x' >"$TMP/notes with spaces.txt"
_dlw_sealed_dirt_scan "$TMP"
rc=$?
if [[ $rc -eq 1 ]]; then echo "PASS untracked file with spaces is dirt"; else echo "FAIL expected 1 got $rc"; fail=1; fi
exit "$fail"
