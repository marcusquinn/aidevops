#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Verify the remaining Pulse cleanup libraries still source under nounset.
set -uo pipefail

TESTS_RUN=0
TESTS_FAILED=0
TEST_ROOT=""

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PULSE_CLEANUP="${SCRIPT_DIR}/../pulse-cleanup.sh"
print_result() {
	local name="$1"
	local rc="$2"
	local extra="${3:-}"
	TESTS_RUN=$((TESTS_RUN + 1))
	if [[ "$rc" -eq 0 ]]; then
		printf 'PASS %s\n' "$name"
	else
		printf 'FAIL %s %s\n' "$name" "$extra"
		TESTS_FAILED=$((TESTS_FAILED + 1))
	fi
	return 0
}

teardown() {
	if [[ -n "$TEST_ROOT" && -d "$TEST_ROOT" ]]; then
		rm -rf "$TEST_ROOT"
	fi
	return 0
}

test_sources_under_set_u() {
	(
		set -u
		LOGFILE="${TEST_ROOT}/pulse-u.log"
		export LOGFILE
		AIDEVOPS_CLEANUP_LOG="${TEST_ROOT}/cleanup-u.log"
		export AIDEVOPS_CLEANUP_LOG
		unset _PULSE_CLEANUP_LOADED 2>/dev/null || true
		unset _AUDIT_WORKTREE_REMOVAL_HELPER_LOADED 2>/dev/null || true
		# shellcheck source=../pulse-cleanup.sh
		source "$PULSE_CLEANUP" || exit 7
		# Force-evaluate the previously-broken code path; failure would be an
		# unbound-variable abort, not a function return.
		if declare -F _cleanup_merged_prs_for_all_repos >/dev/null 2>&1; then
			# We don't actually run the function (it needs jq + repos.json);
			# referencing the variable directly is enough to catch unset.
			: "${_PULSE_CLEANUP_SCRIPT_DIR:?missing _PULSE_CLEANUP_SCRIPT_DIR}"
		else
			exit 6
		fi
		exit 0
	)
	local sub_rc=$?
	local rc=0
	[[ "$sub_rc" -eq 0 ]] || rc=1
	print_result "pulse-cleanup.sh sources cleanly under set -u" "$rc" "subshell_rc=$sub_rc"
	return 0
}

TEST_ROOT=$(mktemp -d)
trap teardown EXIT
export HOME="${TEST_ROOT}/home"
mkdir -p "${HOME}/.aidevops/logs"

echo "=== test-pulse-cleanup-preserves-dirty.sh ==="
test_sources_under_set_u

echo ""
echo "Results: $((TESTS_RUN - TESTS_FAILED))/${TESTS_RUN} passed, ${TESTS_FAILED} failed."

if [[ "$TESTS_FAILED" -gt 0 ]]; then
	exit 1
fi

exit 0
