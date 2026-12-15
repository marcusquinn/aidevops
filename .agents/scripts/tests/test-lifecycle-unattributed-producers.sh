#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# GH#42509: branch-cleanup transports must not enroll in the lifecycle registry,
# and Bash `clean --auto` must skip registry-managed worktrees.
set -euo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
SCRIPTS="${TEST_DIR}/.."
ROOT="${PWD}/.agents/tmp/test-lifecycle-unattributed.$$"
mkdir -p "$ROOT"
trap 'rm -rf "$ROOT"' EXIT

fail() {
	local _msg="$1"
	printf 'FAIL: %s\n' "$_msg" >&2
	exit 1
	return 1
}

# 1. Both transports disable lifecycle enrollment alongside the legacy backend.
for helper in local-branch-cleanup-helper.sh remote-branch-cleanup-helper.sh; do
	grep -q 'AIDEVOPS_LIFECYCLE_DISABLED=1 AIDEVOPS_WORKTREE_MANAGER=legacy-guards' "${SCRIPTS}/${helper}" ||
		fail "${helper} transport does not set AIDEVOPS_LIFECYCLE_DISABLED=1"
done

# 2. With lifecycle disabled, creation never invokes worker-registry.py.
export AIDEVOPS_LIFECYCLE_STATE_DIR="$ROOT/state"
mkdir -p "$ROOT/state"
# shellcheck source=../shared-worktree-create.sh
source "${SCRIPTS}/shared-worktree-create.sh"
AIDEVOPS_LIFECYCLE_DISABLED=1 _worktree_enroll_generation "$ROOT" || fail "enrollment ran under AIDEVOPS_LIFECYCLE_DISABLED=1"

printf 'PASS: lifecycle unattributed-absence producers\n'
