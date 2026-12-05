#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# GH#40892: failed test files that also fail on the PR base do not block.
set -u
TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VALIDATORS="${TESTS_DIR}/../full-loop-helper-commit-validators.sh"
TEST_ROOT=$(mktemp -d) || exit 1
trap 'rm -rf "$TEST_ROOT"' EXIT
fails=0

print_info() {
	return 0
}
print_warning() {
	printf '%s\n' "$*" >&2
	return 0
}
print_error() {
	printf '%s\n' "$*" >&2
	return 0
}
timeout_sec() {
	shift
	"$@" || return 1
	return 0
}
_resolve_pr_base_branch() {
	printf 'main\n'
	return 0
}
# shellcheck source=/dev/null
source "$VALIDATORS"

repo="${TEST_ROOT}/repo"
git init -q -b main "$repo" || exit 1
cd "$repo" || exit 1
git config user.email t@example.com
git config user.name t
mkdir tests
printf 'import test from "node:test";\ntest("x", () => { throw new Error("boom"); });\n' >tests/broken.mjs
printf 'export const v = 1;\n' >lib.mjs
printf 'import test from "node:test";\nimport assert from "node:assert";\nimport { v } from "../lib.mjs";\ntest("dep", () => { assert.equal(v, 1); });\n' >tests/dep.mjs
printf "{\"name\":\"t\",\"version\":\"1.0.0\",\"scripts\":{\"test\":\"node --test tests/*.mjs\"}}\n" >package.json
printf "{\"name\":\"t\",\"version\":\"1.0.0\",\"lockfileVersion\":3,\"requires\":true,\"packages\":{\"\":{\"name\":\"t\",\"version\":\"1.0.0\"}}}\n" >package-lock.json
git add -A && git commit -q -m base
git update-ref refs/remotes/origin/main HEAD

run_case() {
	local name="$1" file="$2" snap="${TEST_ROOT}/snap-$1" before="" after="" rc=0
	mkdir -p "$snap"
	before=$(git worktree list | wc -l)
	node --test --test-reporter=spec "$file" >"${snap}/command-1.log" 2>&1
	[[ -z "${3:-}" ]] || printf 'ℹ fail 2\n' >>"${snap}/command-1.log"
	_validator_baseline_reproduces . 60 "$snap" 1 "label" npm test 2>/dev/null || rc=$?
	after=$(git worktree list | wc -l)
	[[ "$before" == "$after" ]] || { printf 'FAIL %s: worktree leaked\n' "$name"; fails=$((fails + 1)); }
	return "$rc"
}

run_case preexisting tests/broken.mjs
rc=$?
if [[ "$rc" -eq 0 ]] && grep -q 'pre-existing on' "${TEST_ROOT}/snap-preexisting/preexisting"; then
	printf 'PASS pre-existing failure is not blocking\n'
else
	printf 'FAIL pre-existing failure is not blocking (rc=%s)\n' "$rc"
	fails=$((fails + 1))
fi

run_case unnamed tests/broken.mjs extra
rc=$?
if [[ "$rc" -ne 0 ]]; then
	printf 'PASS unattributed extra failure blocks\n'
else
	printf 'FAIL unattributed extra failure blocks\n'
	fails=$((fails + 1))
fi

# Regress a dependency at head only (uncommitted): dep.mjs passes on base, so it must block.
printf 'export const v = 2;\n' >lib.mjs
run_case passes-on-base tests/dep.mjs
rc=$?
git checkout -q lib.mjs
if [[ "$rc" -ne 0 ]]; then
	printf 'PASS failure that passes on base blocks\n'
else
	printf 'FAIL failure that passes on base blocks\n'
	fails=$((fails + 1))
fi

printf '// edit\n' >>tests/broken.mjs
run_case edited tests/broken.mjs
rc=$?
if [[ "$rc" -ne 0 ]]; then
	printf 'PASS edited failing test blocks\n'
else
	printf 'FAIL edited failing test blocks\n'
	fails=$((fails + 1))
fi

# GH#41568: a chained `node --test ... && other` script still checks the base.
git checkout -q tests/broken.mjs
printf '{"name":"t","version":"1.0.0","scripts":{"test":"node --test tests/*.mjs && node -e 0"}}\n' >package.json
run_case chained tests/broken.mjs
rc=$?
if [[ "$rc" -eq 0 ]]; then
	printf 'PASS chained script pre-existing failure is not blocking\n'
else
	printf 'FAIL chained script pre-existing failure is not blocking (rc=%s)\n' "$rc"
	fails=$((fails + 1))
fi
mkdir -p tests/bun
cp tests/broken.mjs tests/bun/other.mjs
run_case chained-later tests/bun/other.mjs
rc=$?
if [[ "$rc" -ne 0 ]]; then
	printf 'PASS failure in later chained command blocks\n'
else
	printf 'FAIL failure in later chained command blocks\n'
	fails=$((fails + 1))
fi

[[ "$fails" -eq 0 ]]
exit $?
