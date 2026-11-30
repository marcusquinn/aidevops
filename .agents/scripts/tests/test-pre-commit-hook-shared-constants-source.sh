#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# test-pre-commit-hook-shared-constants-source.sh — validate_shared_constants_source
# in pre-commit-hook.sh (GH#40783) blocks an added line that sources
# shared-constants.sh with 2>/dev/null, allows the plain form, ignores a
# pre-existing match on an unchanged line, comments and test files, and is a
# no-op with no files. The hook functions run against throwaway Git repositories.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
SCRIPTS_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)" || exit 1
HOOK_SCRIPT="${SCRIPTS_DIR}/pre-commit-hook.sh"

TESTS_RUN=0
TESTS_FAILED=0
TEST_ROOT=$(mktemp -d)
trap 'rm -rf "$TEST_ROOT"' EXIT

print_result() {
	local name="$1" failed="$2" detail="${3:-}"
	TESTS_RUN=$((TESTS_RUN + 1))
	if [[ "$failed" -eq 0 ]]; then
		printf 'PASS %s\n' "$name"
		return 0
	fi
	printf 'FAIL %s\n' "$name"
	[[ -z "$detail" ]] || printf '       %s\n' "$detail"
	TESTS_FAILED=$((TESTS_FAILED + 1))
	return 0
}

print_error() { local msg="$1"; printf '[ERROR] %s\n' "$msg" >&2; return 0; }
print_warning() { local msg="$1"; printf '[WARNING] %s\n' "$msg" >&2; return 0; }
print_info() { local msg="$1"; printf '[INFO] %s\n' "$msg" >&2; return 0; }

# Load only the functions under test; main "$@" must not run.
for fn in staged_diff _shared_constants_source_hits validate_shared_constants_source; do
	fn_src=$(awk -v name="$fn" '$0 ~ "^" name "\\(\\)" { c=1 } c { print } c && /^}$/ { c=0 }' "$HOOK_SCRIPT")
	[[ -n "$fn_src" ]] || { printf 'FAIL %s not found in %s\n' "$fn" "$HOOK_SCRIPT"; exit 1; }
	# shellcheck disable=SC1090  # evaluating the extracted hook function is the point
	eval "$fn_src"
done

init_repo() {
	local name="$1"
	mkdir -p "${TEST_ROOT}/${name}"
	cd "${TEST_ROOT}/${name}" || exit 1
	git init -q
	git config user.email "sc-source-test@example.invalid"
	git config user.name "Shared Constants Source Test"
	git config commit.gpgsign false
	return 0
}

# shellcheck disable=SC2016  # fixture bodies are literal shell source
BASE_BODY='#!/usr/bin/env bash
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
f() {
	return 0
}
'
# shellcheck disable=SC2016  # fixture bodies are literal shell source
ADDED_SILENCED='source "$SCRIPT_DIR/shared-constants.sh" 2>/dev/null || true
'
# shellcheck disable=SC2016  # fixture bodies are literal shell source
ADDED_PLAIN='source "$SCRIPT_DIR/shared-constants.sh" || true
'
# shellcheck disable=SC2016  # fixture bodies are literal shell source
ADDED_COMMENT='# never: source "$SCRIPT_DIR/shared-constants.sh" 2>/dev/null
'
ADDED_UNRELATED='readonly UNRELATED=1
'

run_validator() {
	local out_var="$1"
	shift
	local captured="" rc=0
	captured=$(validate_shared_constants_source "$@" 2>&1) || rc=$?
	printf -v "$out_var" '%s' "$captured"
	return "$rc"
}

# commit_then_stage <path> <base body> <staged body>
commit_then_stage() {
	local path="$1" base="$2" staged="$3"
	mkdir -p "$(dirname "$path")"
	printf '%s' "$base" >"$path"
	git add "$path" && git commit -q --no-verify -m base
	printf '%s' "$staged" >"$path"
	git add "$path"
	return 0
}

out="" rc=0
init_repo added_silenced
commit_then_stage s.sh "$BASE_BODY" "${BASE_BODY}${ADDED_SILENCED}"
run_validator out s.sh || rc=$?
if [[ "$rc" -eq 1 ]] && grep -qF 's.sh:6: source' <<<"$out"; then
	print_result "added silenced source line blocks and names file:line" 0
else
	print_result "added silenced source line blocks and names file:line" 1 "rc=${rc} out=[${out}]"
fi

rc=0
init_repo added_plain
commit_then_stage s.sh "$BASE_BODY" "${BASE_BODY}${ADDED_PLAIN}"
run_validator out s.sh || rc=$?
print_result "plain source line passes" "$rc" "out=[${out}]"

rc=0
init_repo legacy_unchanged
commit_then_stage s.sh "${BASE_BODY}${ADDED_SILENCED}" "${BASE_BODY}${ADDED_SILENCED}${ADDED_UNRELATED}"
run_validator out s.sh || rc=$?
print_result "pre-existing silenced line on an unchanged line never blocks" "$rc" "out=[${out}]"

rc=0
init_repo added_comment
commit_then_stage s.sh "$BASE_BODY" "${BASE_BODY}${ADDED_COMMENT}"
run_validator out s.sh || rc=$?
print_result "comment mentioning the pattern passes" "$rc" "out=[${out}]"

rc=0
init_repo test_fixture
commit_then_stage .agents/scripts/tests/test-x.sh "$BASE_BODY" "${BASE_BODY}${ADDED_SILENCED}"
run_validator out .agents/scripts/tests/test-x.sh || rc=$?
print_result "test files are exempt" "$rc" "out=[${out}]"

rc=0
init_repo no_files
run_validator out || rc=$?
print_result "no files is a no-op pass (installer dry-run)" "$rc" "out=[${out}]"

if [[ "$TESTS_FAILED" -gt 0 ]]; then
	printf '%s/%s test(s) failed\n' "$TESTS_FAILED" "$TESTS_RUN"
	exit 1
fi
printf 'All %s tests passed\n' "$TESTS_RUN"
exit 0
