#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Regression tests for global -C / --worktree targeting in full-loop-helper.sh,
# review-evidence-helper.sh, and affected-tests-helper.sh (GH#41989).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
FULL_LOOP_HELPER="${SCRIPT_DIR}/../full-loop-helper.sh"
REVIEW_HELPER="${SCRIPT_DIR}/../review-evidence-helper.sh"
AFFECTED_HELPER="${SCRIPT_DIR}/../affected-tests-helper.sh"
GIT_BIN="$(command -p -v git)"

TEST_ROOT=""
PASSED=0
FAILED=0

cleanup() {
	if [[ -n "$TEST_ROOT" && -d "$TEST_ROOT" ]]; then
		rm -rf "$TEST_ROOT"
	fi
	return 0
}
trap cleanup EXIT

pass() {
	printf 'PASS %s\n' "$1"
	PASSED=$((PASSED + 1))
	return 0
}

fail() {
	printf 'FAIL %s: %s\n' "$1" "$2" >&2
	FAILED=$((FAILED + 1))
	return 0
}

init_fixture_repo() {
	local repo_dir="$1"
	mkdir -p "${repo_dir}/.agents/scripts/tests"
	if ! "$GIT_BIN" -C "$repo_dir" init -q -b main 2>/dev/null; then
		"$GIT_BIN" -C "$repo_dir" init -q
		"$GIT_BIN" -C "$repo_dir" checkout -q -b main
	fi
	"$GIT_BIN" -C "$repo_dir" config user.name "Aidevops Test"
	"$GIT_BIN" -C "$repo_dir" config user.email "test@example.invalid"
	"$GIT_BIN" -C "$repo_dir" config core.hooksPath /dev/null
	"$GIT_BIN" -C "$repo_dir" config commit.gpgsign false
	printf '#!/usr/bin/env bash\nreturn 0\n' >"${repo_dir}/.agents/scripts/demo-helper.sh"
	printf '#!/usr/bin/env bash\n# exercises demo-helper.sh\nexit 0\n' >"${repo_dir}/.agents/scripts/tests/test-demo-helper.sh"
	"$GIT_BIN" -C "$repo_dir" add .agents/scripts/demo-helper.sh .agents/scripts/tests/test-demo-helper.sh
	"$GIT_BIN" -C "$repo_dir" commit -q -m "test: seed fixture"
	return 0
}

run_from_dir() {
	local start_dir="$1"
	shift
	local rc=0
	(
		cd "$start_dir" || exit 1
		HOME="$TEST_HOME" AIDEVOPS_TEMP_DIR="${TEST_ROOT}/tmp" "$@" </dev/null
	) || rc=$?
	return "$rc"
}

assert_fails_closed() {
	local label="$1"
	local start_dir="$2"
	shift 2
	local out="" rc=0
	out=$(run_from_dir "$start_dir" "$@" 2>&1) || rc=$?
	if [[ "$rc" -ne 0 ]]; then
		pass "$label"
	else
		fail "$label" "expected non-zero exit, got rc=0 output=${out}"
	fi
	return 0
}

TEST_ROOT=$(mktemp -d)
TEST_ROOT=$(cd "$TEST_ROOT" && pwd -P)
TEST_HOME="${TEST_ROOT}/home"
OTHER_DIR="${TEST_ROOT}/elsewhere"
REPO_DIR="${TEST_ROOT}/repo"
WT_DIR="${TEST_ROOT}/wt-feature"
NOT_A_DIR="${TEST_ROOT}/plain-file"
mkdir -p "$TEST_HOME" "$OTHER_DIR" "${TEST_ROOT}/tmp"
printf 'file\n' >"$NOT_A_DIR"

init_fixture_repo "$REPO_DIR"
"$GIT_BIN" -C "$REPO_DIR" worktree add -q -b feature/cwd-flag "$WT_DIR" main

# Dirty the linked worktree while OTHER_DIR is not a git repo.
printf '# changed in worktree\n' >>"${WT_DIR}/.agents/scripts/demo-helper.sh"

# 1. full-loop-helper.sh supports -C / --worktree / --worktree= and fails closed.
fl_help=$(run_from_dir "$OTHER_DIR" bash "$FULL_LOOP_HELPER" help 2>&1)
if [[ "$fl_help" == *"--worktree"* ]]; then
	pass "full-loop-helper help documents --worktree"
else
	fail "full-loop-helper help documents --worktree" "output=${fl_help}"
fi

fl_start_rc=0
run_from_dir "$OTHER_DIR" bash "$FULL_LOOP_HELPER" -C "$WT_DIR" start "GH#41989 worktree test" >/dev/null 2>&1 || fl_start_rc=$?
if [[ "$fl_start_rc" -eq 0 && -f "${WT_DIR}/.agents/loop-state/full-loop.local.state" && ! -e "${OTHER_DIR}/.agents/loop-state/full-loop.local.state" ]]; then
	pass "full-loop-helper -C start writes loop state inside target worktree"
else
	fail "full-loop-helper -C start writes loop state inside target worktree" "rc=${fl_start_rc}"
fi

fl_out=$(run_from_dir "$OTHER_DIR" bash "$FULL_LOOP_HELPER" -C "$WT_DIR" status --json 2>&1)
if [[ "$fl_out" == *'"phase":"task"'* ]]; then
	pass "full-loop-helper -C status reads target worktree state from separate CWD"
else
	fail "full-loop-helper -C status reads target worktree state from separate CWD" "output=${fl_out}"
fi

fl_eq_out=$(run_from_dir "$OTHER_DIR" bash "$FULL_LOOP_HELPER" "--worktree=${WT_DIR}" status --json 2>&1)
if [[ "$fl_eq_out" == *'"phase":"task"'* ]]; then
	pass "full-loop-helper --worktree=<dir> status reads target worktree state"
else
	fail "full-loop-helper --worktree=<dir> status reads target worktree state" "output=${fl_eq_out}"
fi

assert_fails_closed "full-loop-helper fails closed on missing -C directory" "$OTHER_DIR" bash "$FULL_LOOP_HELPER" -C "${TEST_ROOT}/missing" status
assert_fails_closed "full-loop-helper fails closed on non-directory --worktree" "$OTHER_DIR" bash "$FULL_LOOP_HELPER" --worktree "$NOT_A_DIR" status
assert_fails_closed "full-loop-helper fails closed on empty --worktree=" "$OTHER_DIR" bash "$FULL_LOOP_HELPER" --worktree= status

# 2. review-evidence-helper.sh supports -C / --worktree / --worktree= and fails closed.
rv_help=$(run_from_dir "$OTHER_DIR" bash "$REVIEW_HELPER" help 2>&1)
if [[ "$rv_help" == *"--worktree"* ]]; then
	pass "review-evidence-helper help documents --worktree"
else
	fail "review-evidence-helper help documents --worktree" "output=${rv_help}"
fi

rv_out_1="${TEST_ROOT}/bundle-c.md"
run_from_dir "$OTHER_DIR" bash "$REVIEW_HELPER" -C "$WT_DIR" bundle local --output "$rv_out_1" >/dev/null 2>&1
if [[ -f "$rv_out_1" ]] && grep -q 'changed in worktree' "$rv_out_1"; then
	pass "review-evidence-helper -C bundles local worktree diff from separate CWD"
else
	fail "review-evidence-helper -C bundles local worktree diff from separate CWD" "missing diff in ${rv_out_1}"
fi

rv_out_2="${TEST_ROOT}/bundle-eq.md"
run_from_dir "$OTHER_DIR" bash "$REVIEW_HELPER" "--worktree=${WT_DIR}" bundle local --output "$rv_out_2" >/dev/null 2>&1
if [[ -f "$rv_out_2" ]] && grep -q 'changed in worktree' "$rv_out_2"; then
	pass "review-evidence-helper --worktree=<dir> bundles local worktree diff"
else
	fail "review-evidence-helper --worktree=<dir> bundles local worktree diff" "missing diff in ${rv_out_2}"
fi

assert_fails_closed "review-evidence-helper fails closed on missing -C directory" "$OTHER_DIR" bash "$REVIEW_HELPER" -C "${TEST_ROOT}/missing" bundle local
assert_fails_closed "review-evidence-helper fails closed on non-directory --worktree" "$OTHER_DIR" bash "$REVIEW_HELPER" --worktree "$NOT_A_DIR" bundle local
assert_fails_closed "review-evidence-helper fails closed on empty --worktree=" "$OTHER_DIR" bash "$REVIEW_HELPER" --worktree= bundle local

# 3. affected-tests-helper.sh supports -C / --worktree / --worktree= and fails closed.
at_out_1=$(run_from_dir "$OTHER_DIR" bash "$AFFECTED_HELPER" -C "$WT_DIR" list --base main 2>&1)
if [[ "$at_out_1" == *".agents/scripts/tests/test-demo-helper.sh"* ]]; then
	pass "affected-tests-helper -C lists affected suite in linked worktree from separate CWD"
else
	fail "affected-tests-helper -C lists affected suite in linked worktree from separate CWD" "output=${at_out_1}"
fi

at_out_2=$(run_from_dir "$OTHER_DIR" bash "$AFFECTED_HELPER" "--worktree=${WT_DIR}" list --base main 2>&1)
if [[ "$at_out_2" == *".agents/scripts/tests/test-demo-helper.sh"* ]]; then
	pass "affected-tests-helper --worktree=<dir> lists affected suite"
else
	fail "affected-tests-helper --worktree=<dir> lists affected suite" "output=${at_out_2}"
fi

assert_fails_closed "affected-tests-helper fails closed on missing -C directory" "$OTHER_DIR" bash "$AFFECTED_HELPER" -C "${TEST_ROOT}/missing" list --base main
assert_fails_closed "affected-tests-helper fails closed on non-directory --worktree" "$OTHER_DIR" bash "$AFFECTED_HELPER" --worktree "$NOT_A_DIR" list --base main
assert_fails_closed "affected-tests-helper fails closed on empty --worktree=" "$OTHER_DIR" bash "$AFFECTED_HELPER" --worktree= list --base main

printf '\nResults: %d passed, %d failed\n' "$PASSED" "$FAILED"
[[ "$FAILED" -eq 0 ]]
