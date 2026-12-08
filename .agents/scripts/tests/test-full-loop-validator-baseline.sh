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

# GH#42111: lockfile-less nested scope in a bun-locked repo (or with no HEAD
# node_modules) reproduces pre-existing failures on base, while unlocked HEAD
# node_modules without a matching lockfile still fails closed.
no_lock_repo="${TEST_ROOT}/repo-nolock"
git init -q -b main "$no_lock_repo" || exit 1
cd "$no_lock_repo" || exit 1
git config user.email t@example.com
git config user.name t
mkdir -p nested/tests
printf 'import test from "node:test";\ntest("x", () => { throw new Error("boom"); });\n' >nested/tests/broken.mjs
printf '{"name":"nested","version":"1.0.0","scripts":{"test":"node --test tests/*.mjs"}}\n' >nested/package.json
git add -A && git commit -q -m base
git update-ref refs/remotes/origin/main HEAD

run_nested_case() {
	local name="$1" snap="${TEST_ROOT}/snap-nested-$1" rc=0
	mkdir -p "$snap"
	(cd nested && node --test --test-reporter=spec tests/broken.mjs) >"${snap}/command-1.log" 2>&1
	_validator_baseline_reproduces nested 60 "$snap" 1 "label" npm test 2>/dev/null || rc=$?
	[[ "$rc" -eq 0 ]] && return 0
	return 1
}

run_nested_case no-node-modules
rc=$?
if [[ "$rc" -eq 0 ]]; then
	printf 'PASS lockfile-less scope without HEAD node_modules reproduces on base\n'
else
	printf 'FAIL lockfile-less scope without HEAD node_modules reproduces on base (rc=%s)\n' "$rc"
	fails=$((fails + 1))
fi

mkdir -p nested/node_modules
run_nested_case unlocked-head-node-modules
rc=$?
rm -rf nested/node_modules
if [[ "$rc" -ne 0 ]]; then
	printf 'PASS lockfile-less scope with unlocked HEAD node_modules blocks\n'
else
	printf 'FAIL lockfile-less scope with unlocked HEAD node_modules blocks\n'
	fails=$((fails + 1))
fi

mkdir -p ws
printf '{"name":"ws","version":"1.0.0"}\n' >ws/package.json
printf '{"name":"root","version":"1.0.0","workspaces":["ws"]}\n' >package.json
if command -v bun >/dev/null 2>&1; then
	bun install --ignore-scripts >/dev/null 2>&1 || true
else
	mkdir -p "${TEST_ROOT}/bin"
	printf '#!/usr/bin/env bash\n[[ "$*" == "install --frozen-lockfile --ignore-scripts" ]] || exit 1\nmkdir -p node_modules\n' >"${TEST_ROOT}/bin/bun"
	chmod +x "${TEST_ROOT}/bin/bun"
	PATH="${TEST_ROOT}/bin:${PATH}"
	printf '{"lockfileVersion":1,"configVersion":1,"workspaces":{"":{"name":"root"},"ws":{"name":"ws","version":"1.0.0"}},"packages":{"ws":["ws@workspace:ws"]}}\n' >bun.lock
fi
git add package.json ws/package.json bun.lock && git commit -q -m "add root bun.lock"
git update-ref refs/remotes/origin/main HEAD
mkdir -p node_modules
run_nested_case bun-locked-root
rc=$?
if [[ "$rc" -eq 0 ]]; then
	printf 'PASS lockfile-less nested scope in bun-locked repo reproduces on base\n'
else
	printf 'FAIL lockfile-less nested scope in bun-locked repo reproduces on base (rc=%s)\n' "$rc"
	fails=$((fails + 1))
fi
mkdir -p nested/node_modules
run_nested_case bun-root-unlocked-scope-modules
rc=$?
rm -rf nested/node_modules
if [[ "$rc" -ne 0 ]]; then
	printf 'PASS bun-locked root still blocks unlocked nested scope node_modules\n'
else
	printf 'FAIL bun-locked root still blocks unlocked nested scope node_modules\n'
	fails=$((fails + 1))
fi

[[ "$fails" -eq 0 ]]
exit $?
