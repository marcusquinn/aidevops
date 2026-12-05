#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../worktree-exclusions-helper.sh disable=SC1091
source "$SCRIPT_DIR/../worktree-exclusions-helper.sh"

_we_is_macos() { return 0; }
_we_has_backblaze() { return 0; }
# BSD grep does not support -P; reject it even on GNU hosts.
grep() {
	local arg=""
	for arg in "$@"; do
		if [[ "$arg" == -*P* ]]; then return 2; fi
	done
	command grep "$@" || return 1
	return 0
}

test_dir=$(mktemp -d)
trap 'rm -rf "$test_dir"' EXIT
export AIDEVOPS_BACKBLAZE_BZINFO="$test_dir/bzinfo.xml"

printf '<config use_time_machine_excludes="true" />\n' > "$AIDEVOPS_BACKBLAZE_BZINFO"
output=$(cmd_setup_backblaze)
[[ "$output" == *"already covered"* && "$output" != *"not currently set"* ]]

printf '<config use_time_machine_excludes="false" />\n' > "$AIDEVOPS_BACKBLAZE_BZINFO"
output=$(cmd_setup_backblaze)
[[ "$output" == *"not currently set"* && "$output" == *"Use Time Machine excludes"* ]]
[[ "$output" == *'contains_1="/.git/worktrees/"'* ]]

# Fixture repo with one linked worktree: dry-run lists <common>/worktrees only.
repo="$test_dir/repo"
git init -q "$repo"
git -C "$repo" -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m init
git -C "$repo" worktree add -q "$test_dir/wt" -b wt-branch
printf '{"initialized_repos":[{"path":"%s"}]}\n' "$repo" > "$test_dir/repos.json"
REPOS_JSON="$test_dir/repos.json"
AIDEVOPS_WORKTREE_ARCHIVE_ROOT="$test_dir/archive"
export AIDEVOPS_WORKTREE_ARCHIVE_ROOT
output=$(cmd_backfill --dry-run)
[[ "$output" == *"[dry-run] $repo/.git/worktrees"* ]]
[[ "$output" != *"/.git/objects"* && "$output" != *"/.git/refs"* ]]
[[ "$output" != *"[dry-run] $repo"$'\n'* ]]

# Repo without linked worktrees contributes no metadata entry.
git init -q "$test_dir/solo"
printf '{"initialized_repos":[{"path":"%s"}]}\n' "$test_dir/solo" > "$test_dir/repos.json"
output=$(cmd_backfill --dry-run)
[[ "$output" != *"/.git/worktrees"* ]]
printf 'Backblaze inheritance checks passed\n'
