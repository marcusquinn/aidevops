#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# aidevops:suite-timeout=600
#
# Regression test for GH#23074: pulse orphan cleanup must not permanently remove
# worker-style worktrees that have local commits and no PR while worker ownership
# signals are active/recent.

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
backdate_worktree_activity() {
	local wt_path="$1"
	local stamp="$2"
	local admin_dir="" signal=""
	admin_dir=$(git -C "$wt_path" rev-parse --absolute-git-dir) || return 1
	for signal in "$wt_path/.git" "$admin_dir/HEAD" "$admin_dir/logs/HEAD"; do
		[[ -e "$signal" ]] || continue
		touch -t "$stamp" "$signal" || return 1
	done
	return 0
}

# Create a linked worktree the way production does: through the worker-lifecycle
# registry. Registry-authorised retirement (GH#38667) refuses trees that were
# never enrolled, so a plain `git worktree add` fixture can no longer be removed.
# The creator is a short-lived fixture process and the state directory is
# fixture-owned, so the host registry is never read or written.
# Args: repo_dir, wt_path, then either a branch name or --detach.
create_lifecycle_worktree() {
	local repo_dir="$1"
	local wt_path="$2"
	local branch_arg="$3"
	local registry="${SCRIPT_DIR}/../../worker-lifecycle/worker-registry.py"
	local creator_pid="" rc=0
	local mode_args=(-b "$branch_arg")
	[[ "$branch_arg" == "--detach" ]] && mode_args=(--detach)
	sleep 120 &
	creator_pid=$!
	python3 "$registry" --state-dir "${AIDEVOPS_LIFECYCLE_STATE_DIR:?}" create-worktree \
		--repo "$repo_dir" --path "$wt_path" --ref HEAD --pid "$creator_pid" \
		--session-id fixture-creator --initialize -- "${mode_args[@]}" >/dev/null || rc=$?
	kill "$creator_pid" 2>/dev/null || true
	wait "$creator_pid" 2>/dev/null || true
	return "$rc"
}

# Register fixture repositories so registry retirement may archive their trees.
# Written after the fixture's own commits: a registered canonical checkout makes
# the Git mutation guard refuse them.
register_fixture_repo() {
	local repo_dir="$1"
	local config="${HOME}/.config/aidevops/repos.json"
	local current='{"initialized_repos":[]}'
	mkdir -p "${config%/*}"
	[[ -f "$config" ]] && current=$(<"$config")
	jq --arg path "$repo_dir" '.initialized_repos += [{"slug":"testowner/testrepo","path":$path}]' \
		<<<"$current" >"${config}.tmp" || return 1
	chmod 600 "${config}.tmp"
	mv "${config}.tmp" "$config"
	return 0
}

setup_repo_with_worker_worktree() {
	local repo_dir="$1"
	local wt_path="$2"
	local branch_name="$3"
	local age_spec="${4:-30 hours ago}"

	mkdir -p "$repo_dir"
	(
		cd "$repo_dir" || exit 1
		git init -q -b main
		git config user.email "test@example.invalid"
		git config user.name "Test Worker"
		printf 'base\n' >README.md
		git add README.md
		git commit -q -m "init"
	)
	create_lifecycle_worktree "$repo_dir" "$wt_path" "$branch_name" || return 1
	(
		cd "$wt_path" || exit 1
		printf 'worker change\n' >worker.txt
		git add worker.txt
		git commit -q -m "worker commit"
	)
	local old_ts
	old_ts=$(date -u -v-30H +%Y%m%d%H%M 2>/dev/null \
		|| date -u -d "$age_spec" +%Y%m%d%H%M 2>/dev/null \
		|| printf '202601010000\n')
	if [[ "$age_spec" == "8 days ago" ]]; then
		old_ts=$(date -u -v-8d +%Y%m%d%H%M 2>/dev/null \
			|| date -u -d "$age_spec" +%Y%m%d%H%M 2>/dev/null \
			|| printf '202601010000\n')
	fi
	backdate_worktree_activity "$wt_path" "$old_ts"
	register_fixture_repo "$repo_dir" || return 1
	return 0
}

setup_repo_with_detached_review_worktree() {
	local repo_dir="$1"
	local wt_path="$2"
	local age_spec="${3:-2 days ago}"
	mkdir -p "$repo_dir"
	(
		cd "$repo_dir" || exit 1
		git init -q -b main
		git config user.email "test@example.invalid"
		git config user.name "Test Worker"
		printf 'base\n' >README.md
		git add README.md
		git commit -q -m "init"
		git worktree add -q --detach "$wt_path" main
	)
	(
		cd "$wt_path" || exit 1
		printf 'review change\n' >review.txt
		git add review.txt
		git commit -q -m "review commit"
	)
	local old_ts
	old_ts=$(date -u -v-2d +%Y%m%d%H%M 2>/dev/null \
		|| date -u -d "$age_spec" +%Y%m%d%H%M 2>/dev/null \
		|| printf '202601010000\n')
	backdate_worktree_activity "$wt_path" "$old_ts"
	return 0
}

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
	capture_worktree_process_cwds() { return 0; }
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

test_closed_issue_local_commit_no_pr_removes_before_age_threshold() {
	local repo_dir="${TEST_ROOT}/repo-closed-issue"
	local wt_path="${TEST_ROOT}/worker-wt-closed-issue"
	local branch_name="feature/auto-20260507-190804-gh23077"
	setup_repo_with_worker_worktree "$repo_dir" "$wt_path" "$branch_name" || return 1
	source_pulse_cleanup_with_stubs || return 1
	gh() {
		if [[ "${1:-}" == "issue" && "${2:-}" == "view" && "${3:-}" == "23077" ]]; then
			printf '%s\n' "CLOSED"
			return 0
		fi
		return 1
	}

	local now_epoch
	now_epoch=$(date +%s)
	AIDEVOPS_HEADLESS_METRICS_FILE="${TEST_ROOT}/missing-closed-issue-metrics.jsonl"
	export AIDEVOPS_HEADLESS_METRICS_FILE

	_cleanup_single_worktree "$repo_dir" "$wt_path" "$branch_name" "$now_epoch" "testowner/testrepo" "main" >/dev/null 2>&1
	local cleanup_rc=$?

	local branch_exists=1
	git -C "$repo_dir" rev-parse --verify "refs/heads/${branch_name}" >/dev/null 2>&1 && branch_exists=0

	local rc=0
	[[ "$cleanup_rc" -eq 0 ]] || rc=1
	[[ ! -d "$wt_path" ]] || rc=1
	[[ "$branch_exists" -eq 0 ]] || rc=1
	grep -q 'worktree-removed.*archived-failed-worker.*mode=compact-archive' "$AIDEVOPS_CLEANUP_LOG" 2>/dev/null || rc=1
	grep -q 'recovery_path=branch-preserved-closed-issue' "$AIDEVOPS_CLEANUP_LOG" 2>/dev/null || rc=1
	grep -q 'archive_outcome=verified delete_outcome=removed' "$AIDEVOPS_CLEANUP_LOG" 2>/dev/null || rc=1
	print_result "closed issue local commits/no PR archives before age threshold" "$rc" \
		"cleanup_rc=$cleanup_rc branch_exists=$branch_exists log=$(cat "$AIDEVOPS_CLEANUP_LOG" 2>/dev/null)"
	return 0
}

test_closed_pr_reference_local_commit_no_pr_removes_before_age_threshold() {
	local repo_dir="${TEST_ROOT}/repo-closed-pr-ref"
	local repo_hash="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	local wt_path="${TEST_ROOT}/aidevops-${repo_hash}-ci-repair-pr23078-bbbbbbbbbbbb-cccccccccccc-a1"
	local branch_name="repair/${repo_hash}-pr-23078-bbbbbbbbbbbb-cccccccccccc-a1"
	setup_repo_with_worker_worktree "$repo_dir" "$wt_path" "$branch_name" || return 1
	touch "$wt_path/.git"
	source_pulse_cleanup_with_stubs || return 1
	gh() {
		if [[ "${1:-}" == "pr" && "${2:-}" == "view" && "${3:-}" == "23078" ]]; then
			printf '%s\n' "CLOSED"
			return 0
		fi
		return 1
	}

	local now_epoch
	now_epoch=$(date +%s)
	AIDEVOPS_HEADLESS_METRICS_FILE="${TEST_ROOT}/missing-closed-pr-metrics.jsonl"
	export AIDEVOPS_HEADLESS_METRICS_FILE

	_cleanup_single_worktree "$repo_dir" "$wt_path" "$branch_name" "$now_epoch" "testowner/testrepo" "main" >/dev/null 2>&1
	local cleanup_rc=$?

	local branch_exists=1
	git -C "$repo_dir" rev-parse --verify "refs/heads/${branch_name}" >/dev/null 2>&1 && branch_exists=0

	local rc=0
	[[ "$cleanup_rc" -eq 0 ]] || rc=1
	[[ ! -d "$wt_path" ]] || rc=1
	[[ "$branch_exists" -eq 0 ]] || rc=1
	grep -q 'worktree-removed.*archived-post-pr-cleanup.*mode=compact-archive' "$AIDEVOPS_CLEANUP_LOG" 2>/dev/null || rc=1
	grep -q 'pr_state=pr-CLOSED' "$AIDEVOPS_CLEANUP_LOG" 2>/dev/null || rc=1
	grep -q 'recovery_path=branch-preserved-terminal-pr-23078' "$AIDEVOPS_CLEANUP_LOG" 2>/dev/null || rc=1
	print_result "closed PR reference local commits/no PR archives before age threshold" "$rc" \
		"cleanup_rc=$cleanup_rc branch_exists=$branch_exists log=$(cat "$AIDEVOPS_CLEANUP_LOG" 2>/dev/null)"
	return 0
}

test_open_ci_repair_dirty_worktree_is_preserved() {
	local repo_dir="${TEST_ROOT}/repo-open-ci-repair"
	local repo_hash="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	local wt_path="${TEST_ROOT}/aidevops-${repo_hash}-ci-repair-pr23084-bbbbbbbbbbbb-cccccccccccc-a1"
	local branch_name="repair/${repo_hash}-pr-23084-bbbbbbbbbbbb-cccccccccccc-a1"
	setup_repo_with_worker_worktree "$repo_dir" "$wt_path" "$branch_name" "8 days ago" || return 1
	printf 'dirty repair state\n' >"$wt_path/dirty-repair.txt"
	source_pulse_cleanup_with_stubs || return 1
	gh() {
		if [[ "${1:-}" == "pr" && "${2:-}" == "view" && "${3:-}" == "23084" ]]; then
			printf '%s\n' "OPEN"
			return 0
		fi
		return 1
	}

	local now_epoch
	now_epoch=$(date +%s)
	AIDEVOPS_HEADLESS_METRICS_FILE="${TEST_ROOT}/missing-open-ci-repair-metrics.jsonl"
	export AIDEVOPS_HEADLESS_METRICS_FILE

	_cleanup_single_worktree "$repo_dir" "$wt_path" "$branch_name" "$now_epoch" "testowner/testrepo" "main" >/dev/null 2>&1
	local cleanup_rc=$?

	local rc=0
	[[ "$cleanup_rc" -eq 1 ]] || rc=1
	[[ -d "$wt_path" ]] || rc=1
	[[ -f "$wt_path/dirty-repair.txt" ]] || rc=1
	print_result "open ci-repair PR preserves stale dirty worktree" "$rc" \
		"cleanup_rc=$cleanup_rc log=$(cat "$AIDEVOPS_CLEANUP_LOG" 2>/dev/null)"
	return 0
}

test_open_head_pr_outranks_embedded_terminal_reference() {
	source_pulse_cleanup_with_stubs || return 1
	gh_pr_list() {
		printf '%s\n' "OPEN"
		return 0
	}
	gh() {
		if [[ "${1:-}" == "pr" && "${2:-}" == "view" && "${3:-}" == "23085" ]]; then
			printf '%s\n' "CLOSED"
			return 0
		fi
		return 1
	}

	local terminal_state=""
	terminal_state=$(_pc_terminal_pr_for_branch "testowner/testrepo" "repair/pr-23085-followup" 2>/dev/null)
	local lookup_rc=$?
	local rc=0
	[[ "$lookup_rc" -eq 1 ]] || rc=1
	[[ -z "$terminal_state" ]] || rc=1
	print_result "open head PR outranks embedded terminal PR reference" "$rc" \
		"lookup_rc=$lookup_rc terminal_state=$terminal_state"
	return 0
}

test_merged_branch_pr_removes_before_age_threshold() {
	local repo_dir="${TEST_ROOT}/repo-merged-branch-pr"
	local wt_path="${TEST_ROOT}/worker-wt-merged-branch-pr"
	local branch_name="feature/auto-20260507-190806"
	setup_repo_with_worker_worktree "$repo_dir" "$wt_path" "$branch_name" || return 1
	source_pulse_cleanup_with_stubs || return 1
	gh_pr_list() {
		local args="$*"
		[[ "$args" == *"--state open"* ]] && return 0
		if [[ "$args" == *"--json state,number"* ]]; then
			printf 'MERGED\t23080\n'
			return 0
		fi
		printf '%s\n' 'MERGED'
		return 0
	}

	local now_epoch
	now_epoch=$(date +%s)
	AIDEVOPS_HEADLESS_METRICS_FILE="${TEST_ROOT}/missing-merged-branch-pr-metrics.jsonl"
	export AIDEVOPS_HEADLESS_METRICS_FILE

	_cleanup_single_worktree "$repo_dir" "$wt_path" "$branch_name" "$now_epoch" "testowner/testrepo" "main" >/dev/null 2>&1
	local cleanup_rc=$?

	local branch_exists=1
	git -C "$repo_dir" rev-parse --verify "refs/heads/${branch_name}" >/dev/null 2>&1 && branch_exists=0

	local rc=0
	[[ "$cleanup_rc" -eq 0 ]] || rc=1
	[[ ! -d "$wt_path" ]] || rc=1
	[[ "$branch_exists" -eq 0 ]] || rc=1
	grep -q 'worktree-removed.*archived-post-pr-cleanup.*mode=compact-archive' "$AIDEVOPS_CLEANUP_LOG" 2>/dev/null || rc=1
	grep -q 'pr_state=pr-MERGED' "$AIDEVOPS_CLEANUP_LOG" 2>/dev/null || rc=1
	grep -q 'recovery_path=branch-preserved-terminal-pr' "$AIDEVOPS_CLEANUP_LOG" 2>/dev/null || rc=1
	print_result "merged branch PR archives before age threshold" "$rc" \
		"cleanup_rc=$cleanup_rc branch_exists=$branch_exists log=$(cat "$AIDEVOPS_CLEANUP_LOG" 2>/dev/null)"
	return 0
}

test_closed_issue_dirty_worktree_compacts_and_preserves_branch() {
	local repo_dir="${TEST_ROOT}/repo-closed-issue-dirty"
	local wt_path="${TEST_ROOT}/worker-wt-closed-issue-dirty"
	local branch_name="feature/auto-20260507-190807-gh23081"
	setup_repo_with_worker_worktree "$repo_dir" "$wt_path" "$branch_name" || return 1
	printf 'dirty edit\n' >>"${wt_path}/worker.txt"
	source_pulse_cleanup_with_stubs || return 1
	gh() {
		if [[ "${1:-}" == "issue" && "${2:-}" == "view" && "${3:-}" == "23081" ]]; then
			printf '%s\n' "CLOSED"
			return 0
		fi
		return 1
	}

	local now_epoch
	now_epoch=$(date +%s)
	AIDEVOPS_HEADLESS_METRICS_FILE="${TEST_ROOT}/missing-closed-issue-dirty-metrics.jsonl"
	export AIDEVOPS_HEADLESS_METRICS_FILE
	mkdir -p "$HOME/.aidevops/logs/worker-failure-excerpts"
	printf 'bounded failure context for issue 23081\n' >"$HOME/.aidevops/logs/worker-failure-excerpts/issue-23081-20260810T000000Z-1.log"

	_cleanup_single_worktree "$repo_dir" "$wt_path" "$branch_name" "$now_epoch" "testowner/testrepo" "main" >/dev/null 2>&1
	local cleanup_rc=$?

	local branch_exists=1 archive_manifest=""
	git -C "$repo_dir" rev-parse --verify "refs/heads/${branch_name}" >/dev/null 2>&1 && branch_exists=0
	for archive_manifest in "$HOME"/.aidevops/recovery/archives/testowner__testrepo/23081/*/manifest.json; do
		[[ -f "$archive_manifest" ]] || archive_manifest=""
	done

	local rc=0
	[[ "$cleanup_rc" -eq 0 ]] || rc=1
	[[ ! -d "$wt_path" ]] || rc=1
	[[ "$branch_exists" -eq 0 ]] || rc=1
	[[ -n "$archive_manifest" ]] || rc=1
	[[ -z "$archive_manifest" ]] || jq -e '.reason == "failed-worker" and .dirty_state == "dirty"' "$archive_manifest" >/dev/null || rc=1
	[[ -z "$archive_manifest" ]] || grep -q 'bounded failure context for issue 23081' "${archive_manifest%/manifest.json}/failure.log" 2>/dev/null || rc=1
	grep -q 'dirty=1' "$AIDEVOPS_CLEANUP_LOG" 2>/dev/null || rc=1
	grep -q 'worktree-removed.*archived-failed-worker.*mode=compact-archive' "$AIDEVOPS_CLEANUP_LOG" 2>/dev/null || rc=1
	grep -q 'recovery_path=branch-preserved-closed-issue' "$AIDEVOPS_CLEANUP_LOG" 2>/dev/null || rc=1
	print_result "closed issue dirty worktree compacts and preserves branch" "$rc" \
		"cleanup_rc=$cleanup_rc branch_exists=$branch_exists archive=$archive_manifest pulse=$(cat "$LOGFILE" 2>/dev/null) log=$(cat "$AIDEVOPS_CLEANUP_LOG" 2>/dev/null)"
	return 0
}

# The late-owner-write guard (GH#34943) no longer lives in this layer: removal is
# delegated to the worker-lifecycle registry, which archives the tree itself and
# refuses removal when the source fingerprint changes after that archive. The
# shell-level override of worktree_managed_require_removal_proof this case used
# is never reached on that path, so its assertion could not fire. Coverage lives
# in worker-lifecycle/tests (test_retirement.py, test_reclaim.py).

test_failed_compact_archive_preserves_dirty_worktree() {
	local repo_dir="${TEST_ROOT}/repo-compact-failure"
	local wt_path="${TEST_ROOT}/worker-wt-compact-failure"
	local branch_name="feature/auto-20260507-190809-gh23085"
	setup_repo_with_worker_worktree "$repo_dir" "$wt_path" "$branch_name" || return 1
	printf 'dirty edit\n' >>"${wt_path}/worker.txt"
	source_pulse_cleanup_with_stubs || return 1
	gh() {
		local command_name="${1:-}"
		local subcommand_name="${2:-}"
		local target_number="${3:-}"
		if [[ "$command_name" == "issue" && "$subcommand_name" == "view" && "$target_number" == "23085" ]]; then
			printf '%s\n' "CLOSED"
			return 0
		fi
		return 1
	}

	local now_epoch
	now_epoch=$(date +%s)
	AIDEVOPS_HEADLESS_METRICS_FILE="${TEST_ROOT}/missing-compact-failure-metrics.jsonl"
	export AIDEVOPS_HEADLESS_METRICS_FILE
	AIDEVOPS_WORKTREE_ARCHIVE_HELPER="/usr/bin/false"
	export AIDEVOPS_WORKTREE_ARCHIVE_HELPER

	_cleanup_single_worktree "$repo_dir" "$wt_path" "$branch_name" "$now_epoch" "testowner/testrepo" "main" >/dev/null 2>&1
	local cleanup_rc=$?
	unset AIDEVOPS_WORKTREE_ARCHIVE_HELPER

	local branch_exists=1 rc=0
	git -C "$repo_dir" rev-parse --verify "refs/heads/${branch_name}" >/dev/null 2>&1 && branch_exists=0
	[[ "$cleanup_rc" -ne 0 ]] || rc=1
	[[ -d "$wt_path" ]] || rc=1
	[[ "$branch_exists" -eq 0 ]] || rc=1
	grep -q 'dirty edit' "${wt_path}/worker.txt" 2>/dev/null || rc=1
	grep -q 'compact recovery archive creation or verification failed' "$LOGFILE" 2>/dev/null || rc=1
	grep -q 'worktree-skipped.*compact-archive-failed' "$AIDEVOPS_CLEANUP_LOG" 2>/dev/null || rc=1
	print_result "failed compact archive preserves dirty worktree" "$rc" \
		"cleanup_rc=$cleanup_rc worktree_exists=$([[ -d "$wt_path" ]] && printf yes || printf no) branch_exists=$branch_exists pulse=$(cat "$LOGFILE" 2>/dev/null) log=$(cat "$AIDEVOPS_CLEANUP_LOG" 2>/dev/null)"
	return 0
}

test_terminal_worktree_respects_live_owner_signal() {
	local repo_dir="${TEST_ROOT}/repo-terminal-owner"
	local repo_hash="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	local wt_path="${TEST_ROOT}/aidevops-${repo_hash}-ci-repair-pr23083-bbbbbbbbbbbb-cccccccccccc-a1"
	local branch_name="repair/${repo_hash}-pr-23083-bbbbbbbbbbbb-cccccccccccc-a1"
	setup_repo_with_worker_worktree "$repo_dir" "$wt_path" "$branch_name" || return 1
	source_pulse_cleanup_with_stubs || return 1
	is_worktree_owned_by_others() { return 0; }
	gh() {
		local command_name="${1:-}"
		local subcommand_name="${2:-}"
		local target_number="${3:-}"
		if [[ "$command_name" == "pr" && "$subcommand_name" == "view" && "$target_number" == "23083" ]]; then
			printf '%s\n' "MERGED"
			return 0
		fi
		return 1
	}

	local now_epoch
	now_epoch=$(date +%s)
	AIDEVOPS_HEADLESS_METRICS_FILE="${TEST_ROOT}/missing-terminal-owner-metrics.jsonl"
	export AIDEVOPS_HEADLESS_METRICS_FILE

	_cleanup_single_worktree "$repo_dir" "$wt_path" "$branch_name" "$now_epoch" "testowner/testrepo" "main" >/dev/null 2>&1
	local cleanup_rc=$?

	local rc=0
	[[ "$cleanup_rc" -ne 0 ]] || rc=1
	[[ -d "$wt_path" ]] || rc=1
	grep -q "worktree-skipped: ${wt_path} — owned-skip" "$AIDEVOPS_CLEANUP_LOG" 2>/dev/null || rc=1
	print_result "terminal worktree respects live owner signal" "$rc" \
		"cleanup_rc=$cleanup_rc log=$(cat "$AIDEVOPS_CLEANUP_LOG" 2>/dev/null)"
	return 0
}

test_terminal_worktree_respects_recent_worker_metric() {
	local repo_dir="${TEST_ROOT}/repo-terminal-recent-metric"
	local wt_path="${TEST_ROOT}/worker-wt-terminal-recent-metric"
	local branch_name="feature/auto-20260507-190812-gh23088"
	setup_repo_with_worker_worktree "$repo_dir" "$wt_path" "$branch_name" || return 1
	source_pulse_cleanup_with_stubs || return 1
	gh() {
		if [[ "${1:-}" == "issue" && "${2:-}" == "view" && "${3:-}" == "23088" ]]; then
			printf '%s\n' "CLOSED"
			return 0
		fi
		return 1
	}

	local now_epoch
	now_epoch=$(date +%s)
	local metrics_file="${TEST_ROOT}/terminal-recent-metrics.jsonl"
	printf '{"ts":%s,"issue_number":23088,"session_key":"issue-23088","result":"running"}\n' "$now_epoch" >"$metrics_file"
	AIDEVOPS_HEADLESS_METRICS_FILE="$metrics_file"
	export AIDEVOPS_HEADLESS_METRICS_FILE

	_cleanup_single_worktree "$repo_dir" "$wt_path" "$branch_name" "$now_epoch" "testowner/testrepo" "main" >/dev/null 2>&1
	local cleanup_rc=$?
	local rc=0
	[[ "$cleanup_rc" -ne 0 ]] || rc=1
	[[ -d "$wt_path" ]] || rc=1
	grep -q 'worktree-skipped.*active-worker-metric.*mode=skipped' "$AIDEVOPS_CLEANUP_LOG" 2>/dev/null || rc=1
	print_result "terminal worktree respects recent worker metric" "$rc" \
		"cleanup_rc=$cleanup_rc log=$(cat "$AIDEVOPS_CLEANUP_LOG" 2>/dev/null)"
	return 0
}

test_fix_numeric_closed_issue_worktree_archives() {
	local repo_dir="${TEST_ROOT}/repo-fix-numeric-closed-issue"
	local wt_path="${TEST_ROOT}/worker-wt-fix-numeric-closed-issue"
	local branch_name="fix/23082-overload-ci"
	setup_repo_with_worker_worktree "$repo_dir" "$wt_path" "$branch_name" || return 1
	source_pulse_cleanup_with_stubs || return 1
	gh() {
		if [[ "${1:-}" == "issue" && "${2:-}" == "view" && "${3:-}" == "23082" ]]; then
			printf '%s\n' "CLOSED"
			return 0
		fi
		return 1
	}

	local now_epoch
	now_epoch=$(date +%s)
	AIDEVOPS_HEADLESS_METRICS_FILE="${TEST_ROOT}/missing-fix-numeric-closed-issue-metrics.jsonl"
	export AIDEVOPS_HEADLESS_METRICS_FILE

	_cleanup_single_worktree "$repo_dir" "$wt_path" "$branch_name" "$now_epoch" "testowner/testrepo" "main" >/dev/null 2>&1
	local cleanup_rc=$?

	local branch_exists=1
	git -C "$repo_dir" rev-parse --verify "refs/heads/${branch_name}" >/dev/null 2>&1 && branch_exists=0

	local rc=0
	[[ "$cleanup_rc" -eq 0 ]] || rc=1
	[[ ! -d "$wt_path" ]] || rc=1
	[[ "$branch_exists" -eq 0 ]] || rc=1
	grep -q 'issue=23082' "$AIDEVOPS_CLEANUP_LOG" 2>/dev/null || rc=1
	grep -q 'recovery_path=branch-preserved-closed-issue' "$AIDEVOPS_CLEANUP_LOG" 2>/dev/null || rc=1
	print_result "fix numeric closed issue worktree archives" "$rc" \
		"cleanup_rc=$cleanup_rc branch_exists=$branch_exists log=$(cat "$AIDEVOPS_CLEANUP_LOG" 2>/dev/null)"
	return 0
}

test_recent_metric_blocks_local_commit_no_pr_removal() {
	local repo_dir="${TEST_ROOT}/repo"
	local wt_path="${TEST_ROOT}/worker-wt"
	local branch_name="feature/auto-20260507-190801-gh23074"
	setup_repo_with_worker_worktree "$repo_dir" "$wt_path" "$branch_name" || return 1
	source_pulse_cleanup_with_stubs || return 1

	local now_epoch
	now_epoch=$(date +%s)
	local metrics_file="${TEST_ROOT}/headless-runtime-metrics.jsonl"
	printf '{"ts":%s,"issue_number":23074,"session_key":"issue-23074","result":"watchdog_stall_continue"}\n' "$now_epoch" >"$metrics_file"
	AIDEVOPS_HEADLESS_METRICS_FILE="$metrics_file"
	export AIDEVOPS_HEADLESS_METRICS_FILE

	_cleanup_single_worktree "$repo_dir" "$wt_path" "$branch_name" "$now_epoch" "testowner/testrepo" "main" >/dev/null 2>&1
	local cleanup_rc=$?

	local rc=0
	[[ "$cleanup_rc" -eq 1 ]] || rc=1
	[[ -d "$wt_path" ]] || rc=1
	grep -q 'worktree-skipped.*active-worker-metric.*mode=skipped' "$AIDEVOPS_CLEANUP_LOG" 2>/dev/null || rc=1
	grep -q 'recent_session_guard=active' "$AIDEVOPS_CLEANUP_LOG" 2>/dev/null || rc=1
	grep -q 'commits=1' "$AIDEVOPS_CLEANUP_LOG" 2>/dev/null || rc=1
	print_result "recent metric blocks local commits/no PR permanent cleanup" "$rc" \
		"cleanup_rc=$cleanup_rc log=$(cat "$AIDEVOPS_CLEANUP_LOG" 2>/dev/null)"
	return 0
}

test_local_commit_no_pr_skips_without_recent_metric() {
	local repo_dir="${TEST_ROOT}/repo-no-metric"
	local wt_path="${TEST_ROOT}/worker-wt-no-metric"
	local branch_name="feature/manual-20260507-190802-gh23075"
	setup_repo_with_worker_worktree "$repo_dir" "$wt_path" "$branch_name" || return 1
	source_pulse_cleanup_with_stubs || return 1

	local now_epoch
	now_epoch=$(date +%s)
	AIDEVOPS_HEADLESS_METRICS_FILE="${TEST_ROOT}/missing-metrics.jsonl"
	export AIDEVOPS_HEADLESS_METRICS_FILE

	_cleanup_single_worktree "$repo_dir" "$wt_path" "$branch_name" "$now_epoch" "testowner/testrepo" "main" >/dev/null 2>&1
	local cleanup_rc=$?

	local rc=0
	[[ "$cleanup_rc" -eq 1 ]] || rc=1
	[[ -d "$wt_path" ]] || rc=1
	grep -q "${wt_path}.*idle-unverified-or-pending.*idle_window_secs=604800" "$AIDEVOPS_CLEANUP_LOG" 2>/dev/null || rc=1
	print_result "local commits/no PR skip without safety proof" "$rc" \
		"cleanup_rc=$cleanup_rc log=$(cat "$AIDEVOPS_CLEANUP_LOG" 2>/dev/null)"
	return 0
}

test_young_local_commit_logs_not_age_eligible() {
	local repo_dir="${TEST_ROOT}/repo-young-local-commit"
	local wt_path="${TEST_ROOT}/worker-wt-young-local-commit"
	local branch_name="feature/auto-20260507-190805-gh23079"
	setup_repo_with_worker_worktree "$repo_dir" "$wt_path" "$branch_name" || return 1
	source_pulse_cleanup_with_stubs || return 1
	touch "$wt_path/.git"

	local now_epoch
	now_epoch=$(date +%s)
	AIDEVOPS_HEADLESS_METRICS_FILE="${TEST_ROOT}/missing-young-metrics.jsonl"
	export AIDEVOPS_HEADLESS_METRICS_FILE

	_cleanup_single_worktree "$repo_dir" "$wt_path" "$branch_name" "$now_epoch" "testowner/testrepo" "main" >/dev/null 2>&1
	local cleanup_rc=$?

	local rc=0
	[[ "$cleanup_rc" -eq 1 ]] || rc=1
	[[ -d "$wt_path" ]] || rc=1
	grep -q "${wt_path}.*idle-unverified-or-pending" "$AIDEVOPS_CLEANUP_LOG" 2>/dev/null || rc=1
	print_result "young local commit requires confirmed idle" "$rc" \
		"cleanup_rc=$cleanup_rc log=$(cat "$AIDEVOPS_CLEANUP_LOG" 2>/dev/null)"
	return 0
}

test_local_only_repo_worktree_logs_explicit_skip() {
	local repo_dir="${TEST_ROOT}/repo-local-only"
	local wt_path="${TEST_ROOT}/worker-wt-local-only"
	local branch_name="chore/aidevops-init"
	setup_repo_with_worker_worktree "$repo_dir" "$wt_path" "$branch_name" || return 1
	source_pulse_cleanup_with_stubs || return 1
	printf 'local init artifact\n' >"$wt_path/.aidevops.json"
	mkdir -p "${HOME}/.config/aidevops"
	cat >"${HOME}/.config/aidevops/repos.json" <<JSON
{"initialized_repos":[{"slug":"testowner/local-only","path":"${repo_dir}","local_only":true}]}
JSON

	# Local-only skip rows are emitted by the resumable pass, not by
	# cleanup_worktrees (which excludes local_only repos), so exercise that audit.
	_pc_log_local_only_worktree_skips "${HOME}/.config/aidevops/repos.json" >/dev/null 2>&1
	local cleanup_rc=$?

	local rc=0
	[[ "$cleanup_rc" -eq 0 ]] || rc=1
	[[ -d "$wt_path" ]] || rc=1
	grep -q 'worktree-skipped.*local-only-repo.*mode=skipped' "$AIDEVOPS_CLEANUP_LOG" 2>/dev/null || rc=1
	print_result "local-only repo worktree logs explicit skip" "$rc" \
		"cleanup_rc=$cleanup_rc log=$(cat "$AIDEVOPS_CLEANUP_LOG" 2>/dev/null)"
	return 0
}

test_stale_local_commit_no_pr_removes_worktree_preserves_branch() {
	local repo_dir="${TEST_ROOT}/repo-stale-local-commit"
	local wt_path="${TEST_ROOT}/worker-wt-stale-local-commit"
	local branch_name="feature/auto-20260507-190803-gh23076"
	setup_repo_with_worker_worktree "$repo_dir" "$wt_path" "$branch_name" "8 days ago" || return 1
	source_pulse_cleanup_with_stubs || return 1

	local now_epoch
	now_epoch=$(date +%s)
	AIDEVOPS_HEADLESS_METRICS_FILE="${TEST_ROOT}/missing-stale-metrics.jsonl"
	export AIDEVOPS_HEADLESS_METRICS_FILE

	_cleanup_single_worktree "$repo_dir" "$wt_path" "$branch_name" "$now_epoch" "testowner/testrepo" "main" >/dev/null 2>&1
	local cleanup_rc=$?

	local branch_exists=1
	git -C "$repo_dir" rev-parse --verify "refs/heads/${branch_name}" >/dev/null 2>&1 && branch_exists=0

	local rc=0
	[[ "$cleanup_rc" -eq 1 ]] || rc=1
	[[ -d "$wt_path" ]] || rc=1
	[[ "$branch_exists" -eq 0 ]] || rc=1
	[[ ! -d "$HOME/.aidevops/recovery/archives/testowner__testrepo/23076" ]] || rc=1
	grep -q "${wt_path}.*idle-unverified-or-pending" "$AIDEVOPS_CLEANUP_LOG" 2>/dev/null || rc=1
	print_result "old local commits remain without confirmed idle" "$rc" \
		"cleanup_rc=$cleanup_rc branch_exists=$branch_exists log=$(cat "$AIDEVOPS_CLEANUP_LOG" 2>/dev/null)"
	return 0
}

test_stale_detached_review_cruft_removes_without_branch() {
	local repo_dir="${TEST_ROOT}/repo-detached-review"
	local wt_path="${TEST_ROOT}/aidevops-pr1234-review-response"
	setup_repo_with_detached_review_worktree "$repo_dir" "$wt_path" || return 1
	source_pulse_cleanup_with_stubs || return 1
	gh() {
		local target_type="${1:-}"
		local action="${2:-}"
		local target_number="${3:-}"
		local args="$*"
		if [[ "$target_type" == "pr" && "$action" == "view" &&
			"$target_number" == "1234" ]]; then
			if [[ "$args" == *"--json state"* ]]; then
				printf '%s\n' "MERGED"
			fi
			return 0
		fi
		return 1
	}

	local now_epoch
	now_epoch=$(date +%s)
	AIDEVOPS_HEADLESS_METRICS_FILE="${TEST_ROOT}/missing-detached-review-metrics.jsonl"
	export AIDEVOPS_HEADLESS_METRICS_FILE

	_cleanup_single_worktree "$repo_dir" "$wt_path" "" "$now_epoch" "testowner/testrepo" "main" >/dev/null 2>&1
	local cleanup_rc=$?

	local rc=0
	[[ "$cleanup_rc" -ne 0 ]] || rc=1
	[[ -d "$wt_path" ]] || rc=1
	print_result "detached review name and age do not authorize removal" "$rc" \
		"cleanup_rc=$cleanup_rc log=$(cat "$AIDEVOPS_CLEANUP_LOG" 2>/dev/null)"
	return 0
}

test_stale_clean_auto_worktree_removes_folder_preserves_branch() {
	local repo_dir="${TEST_ROOT}/repo-clean-auto"
	local wt_path="${TEST_ROOT}/aidevops-feature-auto-20260507-190806-gh23080"
	local branch_name="feature/auto-20260507-190806-gh23080"
	setup_repo_with_worker_worktree "$repo_dir" "$wt_path" "$branch_name" "2 days ago" || return 1
	source_pulse_cleanup_with_stubs || return 1

	local now_epoch
	now_epoch=$(date +%s)
	AIDEVOPS_HEADLESS_METRICS_FILE="${TEST_ROOT}/missing-clean-auto-metrics.jsonl"
	export AIDEVOPS_HEADLESS_METRICS_FILE

	_cleanup_single_worktree "$repo_dir" "$wt_path" "$branch_name" "$now_epoch" "testowner/testrepo" "main" >/dev/null 2>&1
	local cleanup_rc=$?

	local branch_exists=1
	git -C "$repo_dir" rev-parse --verify "refs/heads/${branch_name}" >/dev/null 2>&1 && branch_exists=0

	local rc=0
	[[ "$cleanup_rc" -eq 1 ]] || rc=1
	[[ -d "$wt_path" ]] || rc=1
	[[ "$branch_exists" -eq 0 ]] || rc=1
	grep -q "${wt_path}.*idle-unverified-or-pending" "$AIDEVOPS_CLEANUP_LOG" 2>/dev/null || rc=1
	print_result "old generated name does not authorize removal" "$rc" \
		"cleanup_rc=$cleanup_rc branch_exists=$branch_exists log=$(cat "$AIDEVOPS_CLEANUP_LOG" 2>/dev/null)"
	return 0
}

test_clean_generated_worktree_waits_for_archive_threshold() {
	local repo_dir="${TEST_ROOT}/repo-clean-auto-young"
	local wt_path="${TEST_ROOT}/aidevops-feature-auto-20260507-190813-gh23089"
	local branch_name="feature/auto-20260507-190813-gh23089"
	setup_repo_with_worker_worktree "$repo_dir" "$wt_path" "$branch_name" || return 1
	local old_ts=""
	old_ts=$(date -u -v-4H +%Y%m%d%H%M 2>/dev/null ||
		date -u -d "4 hours ago" +%Y%m%d%H%M 2>/dev/null ||
		printf '202601010000\n')
	backdate_worktree_activity "$wt_path" "$old_ts"
	source_pulse_cleanup_with_stubs || return 1

	local now_epoch
	now_epoch=$(date +%s)
	AIDEVOPS_HEADLESS_METRICS_FILE="${TEST_ROOT}/missing-clean-auto-young-metrics.jsonl"
	export AIDEVOPS_HEADLESS_METRICS_FILE

	_cleanup_single_worktree "$repo_dir" "$wt_path" "$branch_name" "$now_epoch" "testowner/testrepo" "main" >/dev/null 2>&1
	local cleanup_rc=$?
	local rc=0
	[[ "$cleanup_rc" -ne 0 ]] || rc=1
	[[ -d "$wt_path" ]] || rc=1
	grep -q "${wt_path}.*idle-unverified-or-pending" "$AIDEVOPS_CLEANUP_LOG" 2>/dev/null || rc=1
	print_result "clean generated worker waits for confirmed idle" "$rc" \
		"cleanup_rc=$cleanup_rc log=$(cat "$AIDEVOPS_CLEANUP_LOG" 2>/dev/null)"
	return 0
}

test_dirty_auto_under_seven_days_is_preserved() {
	local repo_dir="${TEST_ROOT}/repo-dirty-auto-young"
	local wt_path="${TEST_ROOT}/aidevops-feature-auto-20260507-190807-gh23081"
	local branch_name="feature/auto-20260507-190807-gh23081"
	setup_repo_with_worker_worktree "$repo_dir" "$wt_path" "$branch_name" "2 days ago" || return 1
	printf 'dirty work\n' >"$wt_path/dirty.txt"
	source_pulse_cleanup_with_stubs || return 1

	local now_epoch
	now_epoch=$(date +%s)
	AIDEVOPS_HEADLESS_METRICS_FILE="${TEST_ROOT}/missing-dirty-auto-young-metrics.jsonl"
	export AIDEVOPS_HEADLESS_METRICS_FILE

	_cleanup_single_worktree "$repo_dir" "$wt_path" "$branch_name" "$now_epoch" "testowner/testrepo" "main" >/dev/null 2>&1
	local cleanup_rc=$?

	local rc=0
	[[ "$cleanup_rc" -eq 1 ]] || rc=1
	[[ -d "$wt_path" ]] || rc=1
	grep -q "${wt_path}.*idle-unverified-or-pending" "$AIDEVOPS_CLEANUP_LOG" 2>/dev/null || rc=1
	print_result "dirty generated auto worktree under 7 days is preserved" "$rc" \
		"cleanup_rc=$cleanup_rc log=$(cat "$AIDEVOPS_CLEANUP_LOG" 2>/dev/null)"
	return 0
}

test_dirty_auto_over_seven_days_compacts_and_preserves_branch() {
	local repo_dir="${TEST_ROOT}/repo-dirty-auto-stale"
	local wt_path="${TEST_ROOT}/aidevops-feature-auto-20260507-190808-gh23092"
	local branch_name="feature/auto-20260507-190808-gh23092"
	setup_repo_with_worker_worktree "$repo_dir" "$wt_path" "$branch_name" "8 days ago" || return 1
	printf 'dirty work\n' >"$wt_path/dirty.txt"
	source_pulse_cleanup_with_stubs || return 1

	local now_epoch
	now_epoch=$(date +%s)
	AIDEVOPS_HEADLESS_METRICS_FILE="${TEST_ROOT}/missing-dirty-auto-stale-metrics.jsonl"
	export AIDEVOPS_HEADLESS_METRICS_FILE

	_cleanup_single_worktree "$repo_dir" "$wt_path" "$branch_name" "$now_epoch" "testowner/testrepo" "main" >/dev/null 2>&1
	local cleanup_rc=$?

	local branch_exists=1
	git -C "$repo_dir" rev-parse --verify "refs/heads/${branch_name}" >/dev/null 2>&1 && branch_exists=0
	local archive_manifest=""
	for archive_manifest in "$HOME"/.aidevops/recovery/archives/testowner__testrepo/23092/*/manifest.json; do
		[[ -f "$archive_manifest" ]] || archive_manifest=""
	done

	local rc=0
	[[ "$cleanup_rc" -eq 1 ]] || rc=1
	[[ -f "$wt_path/dirty.txt" ]] || rc=1
	[[ "$branch_exists" -eq 0 ]] || rc=1
	[[ -z "$archive_manifest" ]] || rc=1
	grep -q "${wt_path}.*idle-unverified-or-pending" "$AIDEVOPS_CLEANUP_LOG" 2>/dev/null || rc=1
	print_result "old dirty generated worktree remains without confirmed idle" "$rc" \
		"cleanup_rc=$cleanup_rc branch_exists=$branch_exists archive=$archive_manifest pulse=$(cat "$LOGFILE" 2>/dev/null) log=$(cat "$AIDEVOPS_CLEANUP_LOG" 2>/dev/null)"
	return 0
}

test_preserve_forensics_marker_blocks_compact_cleanup() {
	local repo_dir="${TEST_ROOT}/repo-preserve-forensics"
	local wt_path="${TEST_ROOT}/aidevops-feature-auto-20260507-190810-gh23086"
	local branch_name="feature/auto-20260507-190810-gh23086"
	setup_repo_with_worker_worktree "$repo_dir" "$wt_path" "$branch_name" "8 days ago" || return 1
	printf 'retain full worker evidence\n' >"$wt_path/.aidevops-preserve-forensics"
	source_pulse_cleanup_with_stubs || return 1

	local now_epoch
	now_epoch=$(date +%s)
	AIDEVOPS_HEADLESS_METRICS_FILE="${TEST_ROOT}/missing-forensics-metrics.jsonl"
	export AIDEVOPS_HEADLESS_METRICS_FILE

	# Isolate this prerequisite stub so it cannot affect subsequent cases.
	(
		_pc_confirmed_idle_archive_ready() { return 0; }
		_cleanup_single_worktree "$repo_dir" "$wt_path" "$branch_name" "$now_epoch" "testowner/testrepo" "main"
	) >/dev/null 2>&1
	local cleanup_rc=$?
	local rc=0
	[[ "$cleanup_rc" -ne 0 ]] || rc=1
	[[ -d "$wt_path" && -f "$wt_path/.aidevops-preserve-forensics" ]] || rc=1
	grep -q 'worktree-skipped.*preserve-forensics.*mode=skipped' "$AIDEVOPS_CLEANUP_LOG" 2>/dev/null || rc=1
	print_result "preserve-forensics marker retains full worker worktree" "$rc" \
		"cleanup_rc=$cleanup_rc log=$(cat "$AIDEVOPS_CLEANUP_LOG" 2>/dev/null)"
	return 0
}

test_unclear_archive_attribution_preserves_worktree() {
	local repo_dir="${TEST_ROOT}/repo-unclear-attribution"
	local wt_path="${TEST_ROOT}/aidevops-feature-auto-unattributed"
	local branch_name="feature/auto-unattributed"
	setup_repo_with_worker_worktree "$repo_dir" "$wt_path" "$branch_name" "8 days ago" || return 1
	source_pulse_cleanup_with_stubs || return 1

	local now_epoch
	now_epoch=$(date +%s)
	AIDEVOPS_HEADLESS_METRICS_FILE="${TEST_ROOT}/missing-unattributed-metrics.jsonl"
	export AIDEVOPS_HEADLESS_METRICS_FILE

	_cleanup_single_worktree "$repo_dir" "$wt_path" "$branch_name" "$now_epoch" "testowner/testrepo" "main" >/dev/null 2>&1
	local cleanup_rc=$?
	local rc=0
	[[ "$cleanup_rc" -ne 0 ]] || rc=1
	[[ -d "$wt_path" ]] || rc=1
	grep -q "${wt_path}.*idle-unverified-or-pending" "$AIDEVOPS_CLEANUP_LOG" 2>/dev/null || rc=1
	print_result "unattributed worktree requires confirmed idle" "$rc" \
		"cleanup_rc=$cleanup_rc log=$(cat "$AIDEVOPS_CLEANUP_LOG" 2>/dev/null)"
	return 0
}

test_old_unattributed_worktree_is_archived_and_removed() {
	local repo_dir="${TEST_ROOT}/repo-old-unattributed"
	local wt_path="${TEST_ROOT}/aidevops-feature-auto-old-unattributed"
	local branch_name="feature/auto-old-unattributed"
	setup_repo_with_worker_worktree "$repo_dir" "$wt_path" "$branch_name" "30 days ago" || return 1
	local old_ts
	old_ts=$(date -u -v-30d +%Y%m%d%H%M 2>/dev/null || date -u -d "30 days ago" +%Y%m%d%H%M) || return 1
	backdate_worktree_activity "$wt_path" "$old_ts" || return 1
	source_pulse_cleanup_with_stubs || return 1

	local now_epoch
	now_epoch=$(date +%s)
	AIDEVOPS_HEADLESS_METRICS_FILE="${TEST_ROOT}/missing-old-unattributed-metrics.jsonl"
	export AIDEVOPS_HEADLESS_METRICS_FILE

	# Earlier cases share this archive root, so only a manifest created by this
	# case counts as evidence that age alone authorized archival.
	local archive_manifest="" manifests_before=0 manifests_after=0
	for archive_manifest in "$HOME"/.aidevops/recovery/archives/testowner__testrepo/unattributed/*/manifest.json; do
		[[ -f "$archive_manifest" ]] && manifests_before=$((manifests_before + 1))
	done
	_cleanup_single_worktree "$repo_dir" "$wt_path" "$branch_name" "$now_epoch" "testowner/testrepo" "main" >/dev/null 2>&1
	local cleanup_rc=$?
	for archive_manifest in "$HOME"/.aidevops/recovery/archives/testowner__testrepo/unattributed/*/manifest.json; do
		[[ -f "$archive_manifest" ]] && manifests_after=$((manifests_after + 1))
	done
	local rc=0
	[[ "$cleanup_rc" -ne 0 && -d "$wt_path" && "$manifests_after" -eq "$manifests_before" ]] || rc=1
	grep -q "${wt_path}.*idle-unverified-or-pending" "$AIDEVOPS_CLEANUP_LOG" 2>/dev/null || rc=1
	print_result "thirty-day age alone does not authorize archival" "$rc" \
		"cleanup_rc=$cleanup_rc archive=$archive_manifest"
	return 0
}

test_security_label_blocks_compact_cleanup() {
	local repo_dir="${TEST_ROOT}/repo-security-label"
	local wt_path="${TEST_ROOT}/aidevops-feature-auto-20260507-190811-gh23087"
	local branch_name="feature/auto-20260507-190811-gh23087"
	setup_repo_with_worker_worktree "$repo_dir" "$wt_path" "$branch_name" "8 days ago" || return 1
	source_pulse_cleanup_with_stubs || return 1
	gh() {
		local target_type="${1:-}"
		local action="${2:-}"
		local args="$*"
		if [[ "$target_type" == "issue" && "$action" == "view" &&
			"$args" == *"--json labels"* ]]; then
			printf '%s\n' "security"
			return 0
		fi
		return 1
	}

	local now_epoch
	now_epoch=$(date +%s)
	AIDEVOPS_HEADLESS_METRICS_FILE="${TEST_ROOT}/missing-security-metrics.jsonl"
	export AIDEVOPS_HEADLESS_METRICS_FILE

	(
		_pc_confirmed_idle_archive_ready() { return 0; }
		_cleanup_single_worktree "$repo_dir" "$wt_path" "$branch_name" "$now_epoch" "testowner/testrepo" "main"
	) >/dev/null 2>&1
	local cleanup_rc=$?
	local rc=0
	[[ "$cleanup_rc" -ne 0 ]] || rc=1
	[[ -d "$wt_path" ]] || rc=1
	grep -q 'worktree-skipped.*protected-security.*mode=skipped' "$AIDEVOPS_CLEANUP_LOG" 2>/dev/null || rc=1
	print_result "security label retains full worker worktree" "$rc" \
		"cleanup_rc=$cleanup_rc log=$(cat "$AIDEVOPS_CLEANUP_LOG" 2>/dev/null)"
	return 0
}

test_stale_dirty_attributed_worker_archives_before_removal() {
	local repo_dir="${TEST_ROOT}/repo-stale-dirty-attributed"
	local wt_path="${TEST_ROOT}/worker-wt-stale-dirty-attributed"
	local branch_name="fix/23090-stale-dirty-worker"
	setup_repo_with_worker_worktree "$repo_dir" "$wt_path" "$branch_name" "8 days ago" || return 1
	git -C "$wt_path" reset -q --hard main || return 1
	printf 'unfinished dirty worker state\n' >"$wt_path/unfinished.txt"
	# The reset rewrites HEAD and its reflog, which is real idle-clock
	# activity (GH#34905); restore the 8-day idle evidence afterwards.
	local idle_stamp
	idle_stamp=$(date -u -v-8d +%Y%m%d%H%M 2>/dev/null ||
		date -u -d "8 days ago" +%Y%m%d%H%M) || return 1
	backdate_worktree_activity "$wt_path" "$idle_stamp" || return 1
	source_pulse_cleanup_with_stubs || return 1

	local now_epoch
	now_epoch=$(date +%s)
	AIDEVOPS_HEADLESS_METRICS_FILE="${TEST_ROOT}/missing-stale-dirty-attributed-metrics.jsonl"
	export AIDEVOPS_HEADLESS_METRICS_FILE

	_cleanup_single_worktree "$repo_dir" "$wt_path" "$branch_name" "$now_epoch" "testowner/testrepo" "main" >/dev/null 2>&1
	local cleanup_rc=$?
	local archive_manifest=""
	for archive_manifest in "$HOME"/.aidevops/recovery/archives/testowner__testrepo/23090/*/manifest.json; do
		[[ -f "$archive_manifest" ]] || archive_manifest=""
	done
	local rc=0
	[[ "$cleanup_rc" -eq 1 ]] || rc=1
	[[ -f "$wt_path/unfinished.txt" ]] || rc=1
	[[ -z "$archive_manifest" ]] || rc=1
	grep -q "${wt_path}.*idle-unverified-or-pending" "$AIDEVOPS_CLEANUP_LOG" 2>/dev/null || rc=1
	print_result "attributed dirty work remains without confirmed idle" "$rc" \
		"cleanup_rc=$cleanup_rc archive=$archive_manifest log=$(cat "$AIDEVOPS_CLEANUP_LOG" 2>/dev/null)"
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

test_abandoned_profile_publication_is_archived_recoverably() {
	local repo_dir="${TEST_ROOT}/profile-repo"
	local wt_path="${TEST_ROOT}/profile-repo-profile-readme-20260901000000-123-456"
	local recovery_root="${TEST_ROOT}/profile-recovery"
	local git_dir=""
	local common_dir=""
	local canonical_head=""
	local resolved_wt_path=""
	local old_ts=""

	mkdir -p "$repo_dir"
	git -C "$repo_dir" init -q -b main
	git -C "$repo_dir" config user.email "test@example.invalid"
	git -C "$repo_dir" config user.name "Test Profile"
	printf 'base\n' >"${repo_dir}/README.md"
	git -C "$repo_dir" add README.md
	git -C "$repo_dir" commit -q -m init
	create_lifecycle_worktree "$repo_dir" "$wt_path" --detach || return 1
	printf 'recoverable generated state\n' >"${wt_path}/profile.tmp"
	git_dir=$(git -C "$wt_path" rev-parse --path-format=absolute --git-dir)
	resolved_wt_path=$(cd "$wt_path" && pwd -P)
	common_dir=$(git -C "$repo_dir" rev-parse --path-format=absolute --git-common-dir)
	canonical_head=$(git -C "$repo_dir" rev-parse HEAD)
	jq -n --arg path "$resolved_wt_path" --arg common "$common_dir" --arg head "$canonical_head" '
		{schema:"aidevops-profile-publication/v1",producer:"profile-readme",worktree_path:$path,canonical_common_dir:$common,canonical_head:$head,created_epoch:1}
	' >"${git_dir}/aidevops-profile-publication.json"
	old_ts=$(date -u -v-3H +%Y%m%d%H%M 2>/dev/null || date -u -d '3 hours ago' +%Y%m%d%H%M)
	backdate_worktree_activity "$wt_path" "$old_ts"
	register_fixture_repo "$repo_dir" || return 1

	AIDEVOPS_WORKTREE_TRASH_ROOT="$recovery_root"
	AIDEVOPS_WORKTREE_ARCHIVE_ROOT="$recovery_root"
	ORPHAN_PROFILE_PUBLICATION_ARCHIVE_SECS=7200
	export AIDEVOPS_WORKTREE_TRASH_ROOT AIDEVOPS_WORKTREE_ARCHIVE_ROOT ORPHAN_PROFILE_PUBLICATION_ARCHIVE_SECS
	source_pulse_cleanup_with_stubs || return 1
	local now_epoch=""
	now_epoch=$(date +%s)
	_cleanup_single_worktree "$repo_dir" "$wt_path" "" "$now_epoch" "testowner/testrepo" "main" >/dev/null 2>&1
	local cleanup_rc=$?
	local rc=0
	[[ "$cleanup_rc" -eq 0 ]] || rc=1
	[[ ! -d "$wt_path" && -d "$recovery_root" ]] || rc=1
	grep -q 'profile-publication.*recoverable' "$AIDEVOPS_CLEANUP_LOG" 2>/dev/null || rc=1
	print_result "abandoned marked profile publication is archived recoverably" "$rc" "cleanup_rc=$cleanup_rc"
	return 0
}

write_profile_publication_intent() {
	local repo_dir="$1"
	local wt_path="$2"
	local recorded_path="${3:-}"
	local common_dir=""
	local canonical_head=""
	local resolved_wt_path=""
	local intent_dir=""
	local intent_path=""
	local intent_id=""
	common_dir=$(git -C "$repo_dir" rev-parse --path-format=absolute --git-common-dir) || return 1
	canonical_head=$(git -C "$wt_path" rev-parse HEAD) || return 1
	resolved_wt_path=$(cd "$wt_path" && pwd -P) || return 1
	[[ -n "$recorded_path" ]] || recorded_path="$resolved_wt_path"
	intent_id=$(basename "$wt_path")
	intent_dir="${common_dir}/aidevops-profile-publication-intents"
	intent_path="${intent_dir}/${intent_id}.json"
	mkdir -p "$intent_dir"
	chmod 700 "$intent_dir"
	jq -n --arg id "$intent_id" --arg path "${recorded_path:-$resolved_wt_path}" \
		--arg common "$common_dir" --arg head "$canonical_head" --argjson created "$(date +%s)" '
		{schema:"aidevops-profile-publication-intent/v1",producer:"profile-readme",intent_id:$id,worktree_path:$path,canonical_common_dir:$common,canonical_head:$head,created_epoch:$created}
	' >"$intent_path"
	chmod 600 "$intent_path"
	return 0
}

setup_profile_publication_worktree() {
	local repo_dir="$1"
	local wt_path="$2"
	mkdir -p "$repo_dir"
	git -C "$repo_dir" init -q -b main
	git -C "$repo_dir" config user.email "test@example.invalid"
	git -C "$repo_dir" config user.name "Test Profile"
	printf 'base\n' >"${repo_dir}/README.md"
	git -C "$repo_dir" add README.md
	git -C "$repo_dir" commit -q -m init
	create_lifecycle_worktree "$repo_dir" "$wt_path" --detach || return 1
	local old_ts=""
	old_ts=$(date -u -v-3H +%Y%m%d%H%M 2>/dev/null || date -u -d '3 hours ago' +%Y%m%d%H%M)
	backdate_worktree_activity "$wt_path" "$old_ts"
	register_fixture_repo "$repo_dir" || return 1
	return 0
}

test_markerless_profile_publication_intent_is_archived_recoverably() {
	local repo_dir="${TEST_ROOT}/intent-profile-repo"
	local wt_path="${TEST_ROOT}/intent-profile-repo-profile-readme-20260901000000-123-456"
	local recovery_root="${TEST_ROOT}/intent-profile-recovery"
	setup_profile_publication_worktree "$repo_dir" "$wt_path" || return 1
	write_profile_publication_intent "$repo_dir" "$wt_path" || return 1
	printf 'recoverable generated state\n' >"${wt_path}/profile.tmp"
	AIDEVOPS_WORKTREE_TRASH_ROOT="$recovery_root"
	AIDEVOPS_WORKTREE_ARCHIVE_ROOT="$recovery_root"
	ORPHAN_PROFILE_PUBLICATION_ARCHIVE_SECS=7200
	export AIDEVOPS_WORKTREE_TRASH_ROOT AIDEVOPS_WORKTREE_ARCHIVE_ROOT ORPHAN_PROFILE_PUBLICATION_ARCHIVE_SECS
	source_pulse_cleanup_with_stubs || return 1
	_PC_PROFILE_PUBLICATION_LEGACY_RECOVERIES=0
	local now_epoch=""
	now_epoch=$(date +%s)
	_cleanup_single_worktree "$repo_dir" "$wt_path" "" "$now_epoch" "testowner/testrepo" "main" >/dev/null 2>&1
	local cleanup_rc=$?
	local common_dir=""
	common_dir=$(git -C "$repo_dir" rev-parse --path-format=absolute --git-common-dir)
	local rc=0
	[[ "$cleanup_rc" -eq 0 ]] || rc=1
	[[ ! -d "$wt_path" && -d "$recovery_root" ]] || rc=1
	[[ ! -e "${common_dir}/aidevops-profile-publication-intents/$(basename "$wt_path").json" ]] || rc=1
	grep -q 'provenance=intent' "$AIDEVOPS_CLEANUP_LOG" 2>/dev/null || rc=1
	print_result "markerless profile publication with durable intent is archived recoverably" "$rc" \
		"cleanup_rc=$cleanup_rc audit=$(cat "$AIDEVOPS_CLEANUP_LOG" 2>/dev/null) pulse=$(cat "$LOGFILE" 2>/dev/null)"
	return 0
}

test_malformed_profile_publication_intent_fails_closed() {
	local repo_dir="${TEST_ROOT}/malformed-profile-repo"
	local wt_path="${TEST_ROOT}/malformed-profile-repo-profile-readme-20260901000000-123-456"
	local recovery_root="${TEST_ROOT}/malformed-profile-recovery"
	setup_profile_publication_worktree "$repo_dir" "$wt_path" || return 1
	write_profile_publication_intent "$repo_dir" "$wt_path" "${wt_path}-wrong" || return 1
	printf 'must remain in place\n' >"${wt_path}/profile.tmp"
	AIDEVOPS_WORKTREE_TRASH_ROOT="$recovery_root"
	AIDEVOPS_WORKTREE_ARCHIVE_ROOT="$recovery_root"
	export AIDEVOPS_WORKTREE_TRASH_ROOT AIDEVOPS_WORKTREE_ARCHIVE_ROOT
	source_pulse_cleanup_with_stubs || return 1
	_PC_PROFILE_PUBLICATION_LEGACY_RECOVERIES=0
	local now_epoch=""
	now_epoch=$(date +%s)
	_cleanup_single_worktree "$repo_dir" "$wt_path" "" "$now_epoch" "testowner/testrepo" "main" >/dev/null 2>&1
	local cleanup_rc=$?
	local rc=0
	[[ "$cleanup_rc" -ne 0 ]] || rc=1
	[[ -d "$wt_path" && ! -d "$recovery_root" ]] || rc=1
	print_result "malformed profile publication intent fails closed without legacy fallback" "$rc" "cleanup_rc=$cleanup_rc"
	return 0
}

test_legacy_markerless_profile_publication_is_archived_recoverably() {
	local repo_dir="${TEST_ROOT}/legacy-profile-repo"
	local wt_path="${TEST_ROOT}/legacy-profile-repo-profile-readme-20260901000000-123-456"
	local recovery_root="${TEST_ROOT}/legacy-profile-recovery"
	setup_profile_publication_worktree "$repo_dir" "$wt_path" || return 1
	printf 'legacy recoverable state\n' >"${wt_path}/profile.tmp"
	AIDEVOPS_WORKTREE_TRASH_ROOT="$recovery_root"
	AIDEVOPS_WORKTREE_ARCHIVE_ROOT="$recovery_root"
	export AIDEVOPS_WORKTREE_ARCHIVE_ROOT
	ORPHAN_PROFILE_PUBLICATION_LEGACY_RECOVERY_CAP=10
	export AIDEVOPS_WORKTREE_TRASH_ROOT ORPHAN_PROFILE_PUBLICATION_LEGACY_RECOVERY_CAP
	source_pulse_cleanup_with_stubs || return 1
	_PC_PROFILE_PUBLICATION_LEGACY_RECOVERIES=0
	local now_epoch=""
	now_epoch=$(date +%s)
	_cleanup_single_worktree "$repo_dir" "$wt_path" "" "$now_epoch" "testowner/testrepo" "main" >/dev/null 2>&1
	local cleanup_rc=$?
	local rc=0
	[[ "$cleanup_rc" -eq 0 ]] || rc=1
	[[ ! -d "$wt_path" && -d "$recovery_root" ]] || rc=1
	[[ "$_PC_PROFILE_PUBLICATION_LEGACY_RECOVERIES" -eq 1 ]] || rc=1
	grep -q 'provenance=legacy' "$AIDEVOPS_CLEANUP_LOG" 2>/dev/null || rc=1
	print_result "legacy markerless profile publication is bounded and archived recoverably" "$rc" \
		"cleanup_rc=$cleanup_rc count=$_PC_PROFILE_PUBLICATION_LEGACY_RECOVERIES audit=$(cat "$AIDEVOPS_CLEANUP_LOG" 2>/dev/null) pulse=$(cat "$LOGFILE" 2>/dev/null)"
	return 0
}

test_stale_profile_publication_intent_is_removed() {
	local repo_dir="${TEST_ROOT}/stale-intent-profile-repo"
	local wt_path="${TEST_ROOT}/stale-intent-profile-repo-profile-readme-20260901000000-123-456"
	setup_profile_publication_worktree "$repo_dir" "$wt_path" || return 1
	write_profile_publication_intent "$repo_dir" "$wt_path" || return 1
	local common_dir=""
	common_dir=$(git -C "$repo_dir" rev-parse --path-format=absolute --git-common-dir)
	local intent_path=""
	intent_path="${common_dir}/aidevops-profile-publication-intents/$(basename "$wt_path").json"
	git -C "$repo_dir" worktree remove --force "$wt_path"
	local old_epoch=$(( $(date +%s) - 10800 ))
	local temporary="${intent_path}.tmp"
	jq --argjson created "$old_epoch" '.created_epoch = $created' "$intent_path" >"$temporary"
	mv "$temporary" "$intent_path"
	source_pulse_cleanup_with_stubs || return 1
	_pc_cleanup_stale_profile_publication_intents "$repo_dir" "$(date +%s)"
	local rc=0
	[[ ! -e "$intent_path" ]] || rc=1
	print_result "stale profile publication intent without a worktree is removed" "$rc"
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
# Match this suite's mocked shell CWD census in native registry subprocesses.
# Host process visibility is tested independently by the native lifecycle suite.
export TEST_PYTHON_BIN
TEST_PYTHON_BIN=$(command -v python3)
export AIDEVOPS_FIXTURE_PROC="${TEST_ROOT}/proc"
mkdir -p "$AIDEVOPS_FIXTURE_PROC/self"
python3() {
	local script="${1:-}"
	local -a options=()
	while [[ "$script" == -B || "$script" == -E || "$script" == -s ]]; do
		options+=("$script")
		shift
		script="${1:-}"
	done
	if [[ "$script" == */worker-registry.py ]]; then
		"$TEST_PYTHON_BIN" "${options[@]}" -c '
import os, runpy, sys
from pathlib import Path
script = sys.argv[1]
sys.path.insert(0, str(Path(script).resolve().parent))
from worker_lifecycle import legacy_proc
inspect = legacy_proc.require_idle_proc
legacy_proc.require_idle_proc = lambda path: inspect(path, Path(os.environ["AIDEVOPS_FIXTURE_PROC"]))
sys.argv = sys.argv[1:]
runpy.run_path(script, run_name="__main__")
' "$@"
	else
		"$TEST_PYTHON_BIN" "${options[@]}" "$@"
	fi
	return $?
}
export -f python3
# Native registry callers use type -P instead of exported shell functions.
mkdir -p "${TEST_ROOT}/bin"
{
	printf '#!/usr/bin/env bash\n'
	declare -f python3
	printf 'python3 "$@"\n'
} >"${TEST_ROOT}/bin/python3"
chmod +x "${TEST_ROOT}/bin/python3"
export PATH="${TEST_ROOT}/bin:${PATH}"
export AIDEVOPS_REAL_GIT_BIN="$GIT_BIN"
# Production always has an ownership registry; without one the managed
# lifetime fence fails closed before any archive is attempted. A subshell
# keeps the registry library from replacing this file's stubs.
(
	# shellcheck source=../shared-worktree-registry.sh
	source "${SCRIPT_DIR}/../shared-worktree-registry.sh" && _init_registry_db
) || exit 1

echo "=== test-pulse-cleanup-worker-owned-no-pr.sh ==="
test_recent_metric_blocks_local_commit_no_pr_removal
test_local_commit_no_pr_skips_without_recent_metric
test_young_local_commit_logs_not_age_eligible
test_local_only_repo_worktree_logs_explicit_skip
test_closed_issue_local_commit_no_pr_removes_before_age_threshold
test_closed_pr_reference_local_commit_no_pr_removes_before_age_threshold
test_open_ci_repair_dirty_worktree_is_preserved
test_open_head_pr_outranks_embedded_terminal_reference
test_merged_branch_pr_removes_before_age_threshold
test_closed_issue_dirty_worktree_compacts_and_preserves_branch
test_failed_compact_archive_preserves_dirty_worktree
test_terminal_worktree_respects_live_owner_signal
test_terminal_worktree_respects_recent_worker_metric
test_fix_numeric_closed_issue_worktree_archives
test_stale_local_commit_no_pr_removes_worktree_preserves_branch
test_stale_detached_review_cruft_removes_without_branch
test_stale_clean_auto_worktree_removes_folder_preserves_branch
test_clean_generated_worktree_waits_for_archive_threshold
test_dirty_auto_under_seven_days_is_preserved
test_dirty_auto_over_seven_days_compacts_and_preserves_branch
test_preserve_forensics_marker_blocks_compact_cleanup
test_unclear_archive_attribution_preserves_worktree
test_old_unattributed_worktree_is_archived_and_removed
test_security_label_blocks_compact_cleanup
test_stale_dirty_attributed_worker_archives_before_removal
test_no_newline_pr_output_blocks_local_commit_cleanup
test_no_newline_open_pr_output_blocks_clean_fastpath
test_branch_pr_lookup_uses_null_safe_jq_filter
test_branch_pr_lookup_treats_null_pr_number_as_no_pr
test_terminal_pr_identity_and_policy_guards
test_abandoned_profile_publication_is_archived_recoverably
test_markerless_profile_publication_intent_is_archived_recoverably
test_malformed_profile_publication_intent_fails_closed
test_legacy_markerless_profile_publication_is_archived_recoverably
test_stale_profile_publication_intent_is_removed

echo ""
echo "Results: $((TESTS_RUN - TESTS_FAILED))/${TESTS_RUN} passed, ${TESTS_FAILED} failed."

if [[ "$TESTS_FAILED" -gt 0 ]]; then
	exit 1
fi

exit 0
