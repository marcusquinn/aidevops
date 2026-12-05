#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# GH#41568: chained `node --test ... && other` scripts remain reproducible at
# the PR base only for files run by the node --test segment. Needs no node.
set -u
TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TEST_ROOT=$(mktemp -d) || exit 1
trap 'rm -rf "$TEST_ROOT"' EXIT
fails=0

print_info() {
	return 0
}
# shellcheck source=/dev/null
source "${TESTS_DIR}/../full-loop-helper-commit-validators.sh"

mkdir -p "${TEST_ROOT}/tests/bun"
printf 'tests/a.mjs\n' >"${TEST_ROOT}/node-file"
printf 'tests/bun/b.mjs\n' >"${TEST_ROOT}/bun-file"
touch "${TEST_ROOT}/tests/a.mjs" "${TEST_ROOT}/tests/bun/b.mjs"

check() {
	local name="$1" expect="$2" script="$3" files="$4" rc=0
	jq -n --arg s "$script" '{scripts:{test:$s}}' >"${TEST_ROOT}/package.json"
	_validator_test_script_reproducible "${TEST_ROOT}/package.json" test "$TEST_ROOT" "${TEST_ROOT}/${files}" || rc=$?
	if [[ "$rc" -eq "$expect" ]]; then
		printf 'PASS %s\n' "$name"
	else
		printf 'FAIL %s (rc=%s)\n' "$name" "$rc"
		fails=$((fails + 1))
	fi
	return 0
}

chain='node --test tests/*.mjs && bun run tests/bun/b.mjs'
check "chained: node-segment file accepted" 0 "$chain" node-file
check "chained: later-command file rejected" 1 "$chain" bun-file
check "chained: preload in node segment rejected" 1 'node --test --import x tests/*.mjs && true' node-file
check "chained: pipe in node segment rejected" 1 'node --test tests/*.mjs | cat && true' node-file
check "plain node --test still accepted" 0 'node --test tests/*.mjs' node-file
check "non-node script rejected" 1 'jest && node --test tests/*.mjs' node-file

[[ "$fails" -eq 0 ]]
exit $?
