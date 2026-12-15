#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PULSE_CLEANUP="${SCRIPT_DIR}/../pulse-cleanup.sh"
GIT_BIN="${AIDEVOPS_TEST_GIT_BIN:-$(PYTHONPATH="${SCRIPT_DIR}/.." python3 -c 'from native_git import real_git; print(real_git())')}"

TEST_ROOT=""
TESTS_RUN=0
TESTS_FAILED=0

# Keep isolated fixture mutations on native Git. The repository-level canonical
# guard is under separate test and must not classify temporary main worktrees.
git() {
	"$GIT_BIN" "$@"
	return $?
}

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

setup_subject() {
	TEST_ROOT=$(mktemp -d)
	TEST_ROOT=$(cd "$TEST_ROOT" && pwd -P) || return 1
	trap teardown EXIT
	export HOME="${TEST_ROOT}/home"
	export AIDEVOPS_REPOS_JSON="${HOME}/.config/aidevops/repos.json"
	export AIDEVOPS_LIFECYCLE_STATE_DIR="${TEST_ROOT}/lifecycle-state"
	export AIDEVOPS_WORKTREE_BASE_DIR="${TEST_ROOT}/Git/_worktrees"
	export LOGFILE="${TEST_ROOT}/pulse.log"
	export AIDEVOPS_CLEANUP_LOG="${TEST_ROOT}/cleanup.log"
	mkdir -p "${HOME}/.config/aidevops" "${HOME}/.aidevops/logs" "${TEST_ROOT}/Git"
	# Fixture-owned ownership registry (GH#34943): the managed-lifetime fence
	# fails closed without one, and the host registry must never be touched.
	# A subshell keeps the registry library from replacing the stubs below.
	export WORKTREE_REGISTRY_DIR="${TEST_ROOT}/registry"
	export WORKTREE_REGISTRY_DB="${WORKTREE_REGISTRY_DIR}/worktree-registry.db"
	(
		# shellcheck source=../shared-worktree-registry.sh
		source "${SCRIPT_DIR}/../shared-worktree-registry.sh" && _init_registry_db
	) || return 1

	is_registered_canonical() { return 1; }
	unregister_worktree() { local wt_path="$1"; : "$wt_path"; return 0; }
	gh() { return 1; }
	gh_pr_list() { return 0; }
	recover_failed_launch_state() { return 0; }
	gh_issue_comment() { return 0; }

	unset _PULSE_CLEANUP_LOADED 2>/dev/null || true
	unset _AUDIT_WORKTREE_REMOVAL_HELPER_LOADED 2>/dev/null || true
	# shellcheck source=../portable-stat.sh
	source "${SCRIPT_DIR}/../portable-stat.sh"
	# shellcheck source=../pulse-cleanup.sh
	source "$PULSE_CLEANUP"
	return 0
}

test_invalid_repo_diagnostic() {
	teardown
	setup_subject || return 1
	local rc=0
	_pc_log_invalid_repo_path_once 'invalid/entry'
	_pc_log_invalid_repo_path_once 'invalid/entry'
	[[ "$(grep -c 'invalid repo path configured' "$LOGFILE")" == 1 ]] || rc=1
	print_result "invalid repository warning is deduplicated" "$rc"
	return 0
}


test_invalid_repo_diagnostic

printf '\n'
printf 'Results: %s/%s passed, %s failed.\n' "$((TESTS_RUN - TESTS_FAILED))" "$TESTS_RUN" "$TESTS_FAILED"

if [[ "$TESTS_FAILED" -gt 0 ]]; then
	exit 1
fi
exit 0
