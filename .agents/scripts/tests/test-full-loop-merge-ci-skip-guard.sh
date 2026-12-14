#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# GH#42957: squash merges must not silently inherit GitHub Actions skip directives.

set -u
SCRIPTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../full-loop-helper-merge.sh
source "$SCRIPTS_DIR/full-loop-helper-merge.sh" >/dev/null 2>&1

PASS=0
FAIL=0
COMMITS_JSON=""
WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

_flm_gh_read() {
	printf '%s\n' "$COMMITS_JSON"
	return 0
}

check() {
	local name="$1" want="$2"
	shift 2
	local rc=0
	"$@" >/dev/null 2>&1 || rc=$?
	if [[ "$rc" -eq "$want" ]]; then
		PASS=$((PASS + 1))
		printf 'PASS %s\n' "$name"
	else
		FAIL=$((FAIL + 1))
		printf 'FAIL %s (rc=%s, want %s)\n' "$name" "$rc" "$want"
	fi
	return 0
}

COMMITS_JSON='[[{"sha":"a","commit":{"message":"chore: bookkeeping [skip ci]"}},{"sha":"b","commit":{"message":"feat: app"}}]]'
FULL_LOOP_MERGE_CI_SKIP_REASON=""
check "inherited skip in commit messages is refused" 1 _merge_guard_ci_skip_directives 1 o/r --squash "feat: x (#1)" ""

printf 'Resolves #1\n\nClean reviewed body\n' >"$WORK_DIR/clean.md"
check "clean --body-file bypasses inherited commit text" 0 _merge_guard_ci_skip_directives 1 o/r --squash "feat: x (#1)" "$WORK_DIR/clean.md"

printf 'Body\n\n[skip ci]\n' >"$WORK_DIR/skip.md"
check "skip directive in --body-file is refused" 1 _merge_guard_ci_skip_directives 1 o/r --squash "feat: x (#1)" "$WORK_DIR/skip.md"

check "skip directive in subject is refused" 1 _merge_guard_ci_skip_directives 1 o/r --squash "docs: x [ci skip] (#1)" "$WORK_DIR/clean.md"

FULL_LOOP_MERGE_CI_SKIP_REASON="intentional docs-only bookkeeping merge"
check "explicit authorization allows skip" 0 _merge_guard_ci_skip_directives 1 o/r --squash "feat: x (#1)" ""
FULL_LOOP_MERGE_CI_SKIP_REASON=""

COMMITS_JSON='[[{"sha":"a","commit":{"message":"feat: app\n\nResolves #1"}}]]'
check "normal clean input passes" 0 _merge_guard_ci_skip_directives 1 o/r --squash "feat: x (#1)" ""

COMMITS_JSON='[[{"sha":"a","commit":{"message":"skip-checks: true"}}]]'
check "skip-checks trailer is refused" 1 _merge_guard_ci_skip_directives 1 o/r --squash "feat: x (#1)" ""

check "non-squash methods are unaffected" 0 _merge_guard_ci_skip_directives 1 o/r --merge "feat: x [skip ci]" ""

_merge_parse_command_args 1 --allow-ci-skip=short >/dev/null 2>&1
check "short allow-ci-skip reason rejected" 1 _merge_parse_command_args --allow-ci-skip=short

printf '\nRan %d tests, %d failed.\n' "$((PASS + FAIL))" "$FAIL"
[[ "$FAIL" -eq 0 ]]
