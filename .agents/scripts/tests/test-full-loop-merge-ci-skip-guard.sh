#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# GH#42957: squash merges must not silently inherit GitHub Actions skip directives.

set -u
SCRIPTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../shared-constants.sh
source "$SCRIPTS_DIR/shared-constants.sh"
# shellcheck source=../full-loop-helper-merge.sh
source "$SCRIPTS_DIR/full-loop-helper-merge.sh" >/dev/null 2>&1

PASS=0
FAIL=0
COMMITS_JSON=""
WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

_flm_gh_read() {
	[[ "$COMMITS_JSON" != "FAIL" ]] || return 1
	printf '%s\n' "$COMMITS_JSON"
	return 0
}

record() {
	local name="$1" ok="$2" detail="${3:-}"
	if [[ "$ok" -eq 1 ]]; then
		PASS=$((PASS + 1))
		printf 'PASS %s\n' "$name"
	else
		FAIL=$((FAIL + 1))
		printf 'FAIL %s %s\n' "$name" "$detail"
	fi
	return 0
}

check() {
	local name="$1" want="$2"
	shift 2
	local rc=0
	"$@" >/dev/null 2>&1 || rc=$?
	if [[ "$rc" -eq "$want" ]]; then record "$name" 1; else record "$name" 0 "(rc=${rc}, want ${want})"; fi
	return 0
}

# Like check, but also requires combined output to contain a literal pattern.
check_output() {
	local name="$1" want="$2" pattern="$3"
	shift 3
	local rc=0 out=""
	out=$("$@" 2>&1) || rc=$?
	if [[ "$rc" -eq "$want" && "$out" == *"$pattern"* ]]; then
		record "$name" 1
	else
		record "$name" 0 "(rc=${rc}, want ${want}; output: ${out})"
	fi
	return 0
}

INHERITED_SKIP='[[{"sha":"a","commit":{"message":"chore: bookkeeping [skip ci]"}},{"sha":"b","commit":{"message":"feat: app"}}]]'
COMMITS_JSON="$INHERITED_SKIP"
FULL_LOOP_MERGE_CI_SKIP_REASON=""
FULL_LOOP_MERGE_BODY_GENERATED=0
check "inherited skip in commit messages is refused without a body" 1 _merge_guard_ci_skip_directives 1 o/r --squash "feat: x (#1)" ""

printf 'Resolves #1\n\nClean reviewed body\n' >"$WORK_DIR/clean.md"
check "clean caller --body-file replaces inherited commit text" 0 _merge_guard_ci_skip_directives 1 o/r --squash "feat: x (#1)" "$WORK_DIR/clean.md"

printf 'Body\n\n[skip ci]\n' >"$WORK_DIR/skip.md"
check_output "skip directive in --body-file is refused" 1 "--body-file PATH" _merge_guard_ci_skip_directives 1 o/r --squash "feat: x (#1)" "$WORK_DIR/skip.md"

check_output "skip directive in subject is refused with retitle guidance" 1 "Retitle the PR" _merge_guard_ci_skip_directives 1 o/r --squash "docs: x [ci skip] (#1)" "$WORK_DIR/clean.md"

FULL_LOOP_MERGE_CI_SKIP_REASON="intentional docs-only bookkeeping merge"
check_output "explicit authorization allows skip visibly" 0 "explicitly allowed" _merge_guard_ci_skip_directives 1 o/r --squash "chore: x [skip ci] (#1)" ""
FULL_LOOP_MERGE_CI_SKIP_REASON=""

# Generated closing-intent body (cmd_merge default, GH#42536): inherited
# directives are dropped and reported, not refused.
printf 'Squash merge of PR #1.\n\nResolves #1\n' >"$WORK_DIR/generated.md"
FULL_LOOP_MERGE_BODY_GENERATED=1
check_output "generated body reports dropped inherited skip" 0 "not inherited" _merge_guard_ci_skip_directives 1 o/r --squash "feat: x (#1)" "$WORK_DIR/generated.md"
COMMITS_JSON="FAIL"
check_output "generated body tolerates unreadable commits visibly" 0 "Could not read" _merge_guard_ci_skip_directives 1 o/r --squash "feat: x (#1)" "$WORK_DIR/generated.md"
FULL_LOOP_MERGE_BODY_GENERATED=0

check "unreadable commits without a body fail closed" 1 _merge_guard_ci_skip_directives 1 o/r --squash "feat: x (#1)" ""
COMMITS_JSON='{"message":"Not Found"}'
check "malformed commit pages without a body fail closed" 1 _merge_guard_ci_skip_directives 1 o/r --squash "feat: x (#1)" ""
COMMITS_JSON='[[]]'
check "empty commit list without a body fails closed" 1 _merge_guard_ci_skip_directives 1 o/r --squash "feat: x (#1)" ""
COMMITS_JSON='[[{}]]'
check "commit without a message fails closed" 1 _merge_guard_ci_skip_directives 1 o/r --squash "feat: x (#1)" ""
FULL_LOOP_MERGE_BODY_GENERATED=1
check_output "generated body reports incomplete commit records" 0 "Could not read" _merge_guard_ci_skip_directives 1 o/r --squash "feat: x (#1)" "$WORK_DIR/generated.md"
FULL_LOOP_MERGE_BODY_GENERATED=0

COMMITS_JSON='[[{"sha":"a","commit":{"message":"feat: app\n\nResolves #1"}}]]'
check "normal clean input passes" 0 _merge_guard_ci_skip_directives 1 o/r --squash "feat: x (#1)" ""

COMMITS_JSON='[[{"sha":"a","commit":{"message":"skip-checks: true"}}]]'
check "skip-checks trailer is refused" 1 _merge_guard_ci_skip_directives 1 o/r --squash "feat: x (#1)" ""

check "non-squash methods are unaffected" 0 _merge_guard_ci_skip_directives 1 o/r --merge "feat: x [skip ci]" ""

_merge_parse_command_args 1 --allow-ci-skip=short >/dev/null 2>&1
check "short allow-ci-skip reason rejected" 1 _merge_parse_command_args --allow-ci-skip=short

# Transport level: an accidental skip never reaches the write; a clean merge
# keeps the reviewed body and the exact-head guard.
VERIFIED_HEAD=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
SQUASH_SUBJECT=""
WRITE_CALLS=0
WRITE_ARGS=""
_merge_check_admin_capability() { return 0; }
_merge_verify_rbg_override_approval() { return 0; }
_merge_resolve_subject_for_method() {
	printf '%s\n' "$SQUASH_SUBJECT"
	return 0
}
_merge_resolve_match_head() {
	printf '%s\n' "$VERIFIED_HEAD"
	return 0
}
_merge_revalidate_transport_authority() { return 0; }
_merge_run_bounded_write() {
	WRITE_CALLS=$((WRITE_CALLS + 1))
	shift 3
	WRITE_ARGS="$*"
	_MERGE_WRITE_OUTPUT='merged'
	return 0
}

COMMITS_JSON='[[{"sha":"a","commit":{"message":"feat: app"}}]]'
SQUASH_SUBJECT="chore: bookkeeping [skip ci] (#1)"
check "skip subject is refused before transport" 1 _merge_execute 1 o/r --squash 0 0 "$WORK_DIR/clean.md"
record "refused skip never reaches the write transport" "$([[ "$WRITE_CALLS" -eq 0 ]] && printf 1 || printf 0)" "(calls=${WRITE_CALLS})"

SQUASH_SUBJECT="feat: app (#1)"
check "clean squash reaches transport" 0 _merge_execute 1 o/r --squash 0 0 "$WORK_DIR/clean.md"
record "clean merge keeps exact-head guard and reviewed body" \
	"$([[ "$WRITE_CALLS" -eq 1 && "$WRITE_ARGS" == *"--match-head-commit ${VERIFIED_HEAD}"* && "$WRITE_ARGS" == *"$WORK_DIR/clean.md"* && "$WRITE_ARGS" == *"feat: app (#1)"* ]] && printf 1 || printf 0)" \
	"(calls=${WRITE_CALLS}; args=${WRITE_ARGS})"

printf '\nRan %d tests, %d failed.\n' "$((PASS + FAIL))" "$FAIL"
[[ "$FAIL" -eq 0 ]]
