#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Surviving Pulse PR identity and policy guards.
set -uo pipefail

# Resolve native Git once from the system default PATH (portable to non-FHS
# hosts such as NixOS); fixtures must bypass the aidevops git wrapper.
TEST_NATIVE_GIT=$(command -p -v git) || {
	printf '%s\n' 'Native Git is unavailable on the system PATH' >&2
	exit 1
}
export TEST_NATIVE_GIT

TESTS_RUN=0
TESTS_FAILED=0
TEST_ROOT=""
FIXTURE_CASE_SEQ=0

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PULSE_CLEANUP="${SCRIPT_DIR}/../pulse-cleanup.sh"

GIT_BIN="${AIDEVOPS_TEST_GIT_BIN:-${TEST_NATIVE_GIT}}"
export GIT_BIN
# Exported to child bash processes (the lifecycle registry runs archive helpers).
# The registry strips every GIT_* variable, so this function must not depend on
# GIT_BIN or it silently fails there and breaks `git check-ref-format`.
git() {
	"${AIDEVOPS_TEST_GIT_BIN:-${TEST_NATIVE_GIT}}" "$@"
	return $?
}
export -f git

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

# GH#34905: cleanup age is confirmed idle time, so backdate every activity
# signal pulse reads (.git file plus admin HEAD and HEAD reflog).
source_pulse_cleanup_with_stubs() {
	LOGFILE="${TEST_ROOT}/pulse.log"
	export LOGFILE
	# Each case owns its audit log and metrics file. A shared log lets one case's
	# entries satisfy or confuse another's assertions, and an exported metrics
	# file from an earlier case would make later worktrees look recently active.
	FIXTURE_CASE_SEQ=$((FIXTURE_CASE_SEQ + 1))
	AIDEVOPS_CLEANUP_LOG="${TEST_ROOT}/cleanup-${FIXTURE_CASE_SEQ}.log"
	export AIDEVOPS_CLEANUP_LOG
	unset AIDEVOPS_HEADLESS_METRICS_FILE
	ORPHAN_WORKTREE_GRACE_SECS=1800
	export ORPHAN_WORKTREE_GRACE_SECS

	is_worktree_owned_by_others() { return 1; }
	unregister_worktree() { local wt_path="$1"; : "$wt_path"; return 0; }
	gh() {
		local target_type="${1:-}"
		local action="${2:-}"
		local args="$*"
		if [[ "$target_type" == "issue" || "$target_type" == "pr" ]] &&
			[[ "$action" == "view" && "$args" == *"--json labels"* ]]; then
			return 0
		fi
		return 1
	}
	gh_pr_list() { return 0; }
	recover_failed_launch_state() { return 0; }
	gh_issue_comment() { return 0; }

	unset _PULSE_CLEANUP_LOADED 2>/dev/null || true
	unset _AUDIT_WORKTREE_REMOVAL_HELPER_LOADED 2>/dev/null || true
	# shellcheck source=../portable-stat.sh
	source "${SCRIPT_DIR}/../portable-stat.sh"
	# shellcheck source=../pulse-cleanup.sh
	source "$PULSE_CLEANUP"
	# This suite isolates branch/PR policy, not host-wide process visibility.
	# Real degraded visibility and managed descendants are exercised by the native
	# managed-lifetime test. Never require sudo to reach the policy under test.
	# Fully initialise the fixture registry: a hand-built one with only
	# worktree_owners lacks the creation tables that archive restore verification
	# needs to enrol its verification copy.
	export WORKTREE_REGISTRY_DB="${TEST_ROOT}/registry.db"
	if [[ ! -s "$WORKTREE_REGISTRY_DB" ]]; then
		(
			# shellcheck source=../shared-worktree-registry.sh
			source "${SCRIPT_DIR}/../shared-worktree-registry.sh" && _init_registry_db
		) || return 1
	fi
	return 0
}
test_no_newline_pr_output_blocks_local_commit_cleanup() {
	source_pulse_cleanup_with_stubs || return 1
	gh_pr_list() { printf '42'; return 0; }

	local reason=""
	reason=$(_evaluate_worktree_removal 1 0 $((25 * 3600)) "feature/has-pr" "testowner/testrepo" 2>/dev/null)
	local cleanup_rc=$?

	local rc=0
	[[ "$cleanup_rc" -eq 1 ]] || rc=1
	[[ -z "$reason" ]] || rc=1
	print_result "no-newline PR output blocks local-commit no-PR cleanup" "$rc" \
		"cleanup_rc=$cleanup_rc reason=$reason"
	return 0
}

test_no_newline_open_pr_output_blocks_clean_fastpath() {
	source_pulse_cleanup_with_stubs || return 1
	gh_pr_list() { printf '42'; return 0; }

	local reason=""
	reason=$(_evaluate_worktree_removal 0 0 3600 "feature/open-pr" "testowner/testrepo" 2>/dev/null)
	local cleanup_rc=$?

	local rc=0
	[[ "$cleanup_rc" -eq 1 ]] || rc=1
	[[ -z "$reason" ]] || rc=1
	print_result "no-newline open PR output blocks clean fast-path cleanup" "$rc" \
		"cleanup_rc=$cleanup_rc reason=$reason"
	return 0
}

test_branch_pr_lookup_uses_null_safe_jq_filter() {
	source_pulse_cleanup_with_stubs || return 1
	local captured_args_file="${TEST_ROOT}/gh-pr-list-args.txt"
	gh_pr_list() {
		local args="$*"
		printf '%s' "$args" >"$captured_args_file"
		return 0
	}

	_pc_branch_has_pr "testowner/testrepo" "feature/missing-number" "open" >/dev/null
	local lookup_rc=$?
	local captured_args=""
	captured_args=$(<"$captured_args_file") || captured_args=""

	local rc=0
	[[ "$lookup_rc" -eq 1 ]] || rc=1
	[[ "$captured_args" == *".[].number // empty"* ]] || rc=1
	print_result "branch PR lookup uses null-safe jq fallback" "$rc" \
		"lookup_rc=$lookup_rc args=$captured_args"
	return 0
}

test_branch_pr_lookup_treats_null_pr_number_as_no_pr() {
	source_pulse_cleanup_with_stubs || return 1
	gh_pr_list() {
		local args="$*"
		if [[ "$args" == *".[].number // empty"* ]]; then
			return 0
		fi
		printf 'null'
		return 0
	}

	_pc_branch_has_pr "testowner/testrepo" "feature/null-number" "open" >/dev/null
	local lookup_rc=$?

	local rc=0
	[[ "$lookup_rc" -eq 1 ]] || rc=1
	print_result "branch PR lookup treats null PR number as no PR" "$rc" \
		"lookup_rc=$lookup_rc"
	return 0
}

test_terminal_pr_identity_and_policy_guards() {
	source_pulse_cleanup_with_stubs || return 1
	gh_pr_list() {
		local args="$*"
		[[ "$args" == *"--state open"* ]] && return 0
		printf 'MERGED\t23080\n'
		return 0
	}
	local record="" reason="" rc=0
	record=$(_pc_terminal_pr_for_branch "testowner/testrepo" "feature/auto-gh23081") || rc=1
	[[ "$record" == $'MERGED\t23080' ]] || rc=1
	print_result "head PR identity outranks embedded issue number" "$rc"
	gh_pr_list() {
		local args="$*"
		[[ "$args" == *"--state open"* ]] && return 0
		printf 'MERGED\tnull\n'
		return 0
	}
	rc=0
	if _pc_terminal_pr_for_branch "testowner/testrepo" "repair/pr-23085-followup" >/dev/null; then rc=1; fi
	print_result "malformed head PR identity cannot fall back to branch token" "$rc"
	gh_pr_list() {
		local args="$*"
		if [[ "$args" == *"--state open"* ]]; then printf '23090\n'; else printf 'MERGED\t23080\n'; fi
		return 0
	}
	rc=0
	if _pc_terminal_pr_for_branch "testowner/testrepo" "feature/auto-gh23081" >/dev/null; then rc=1; fi
	print_result "open head PR vetoes another merged PR for the same branch" "$rc"
	gh() {
		local target_type="${1:-}"
		if [[ "$target_type" == "pr" ]]; then printf 'security\n'; fi
		return 0
	}
	rc=0
	if reason=$(_pc_compact_archive_policy_clear "$TEST_ROOT" 23080 "testowner/testrepo" pr 23081); then rc=1; fi
	[[ "$reason" == "protected-security" ]] || rc=1
	print_result "PR security label protects issue-numbered branch" "$rc"
	gh() {
		local target_type="${1:-}"
		if [[ "$target_type" == "issue" ]]; then printf 'preserve-forensics\n'; fi
		return 0
	}
	rc=0
	if reason=$(_pc_compact_archive_policy_clear "$TEST_ROOT" 23080 "testowner/testrepo" pr 23081); then rc=1; fi
	[[ "$reason" == "protected-preserve-forensics" ]] || rc=1
	print_result "branch issue retention also protects PR archive" "$rc"
	return 0
}

TEST_ROOT=$(mktemp -d)
trap teardown EXIT
# Git reports canonical worktree paths and the managed-lifetime fence refuses
# any other form, so resolve macOS /var -> /private/var like production does.
TEST_ROOT=$(cd "$TEST_ROOT" && pwd -P) || exit 1
export HOME="${TEST_ROOT}/home"
export AIDEVOPS_LIFECYCLE_STATE_DIR="${TEST_ROOT}/lifecycle-state"
mkdir -p "${HOME}/.aidevops/logs"
export AIDEVOPS_REAL_GIT_BIN="$GIT_BIN"
# Production always has an ownership registry; without one the managed
# lifetime fence fails closed before any archive is attempted. A subshell
# keeps the registry library from replacing this file's stubs.
(
	# shellcheck source=../shared-worktree-registry.sh
	source "${SCRIPT_DIR}/../shared-worktree-registry.sh" && _init_registry_db
) || exit 1

echo "=== test-pulse-cleanup-worker-owned-no-pr.sh ==="
test_no_newline_pr_output_blocks_local_commit_cleanup
test_no_newline_open_pr_output_blocks_clean_fastpath
test_branch_pr_lookup_uses_null_safe_jq_filter
test_branch_pr_lookup_treats_null_pr_number_as_no_pr
test_terminal_pr_identity_and_policy_guards

echo ""
echo "Results: $((TESTS_RUN - TESTS_FAILED))/${TESTS_RUN} passed, ${TESTS_FAILED} failed."

if [[ "$TESTS_FAILED" -gt 0 ]]; then
	exit 1
fi

exit 0
