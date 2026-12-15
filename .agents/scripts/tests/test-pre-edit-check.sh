#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
HELPER="${SCRIPT_DIR}/../pre-edit-check.sh"
GIT_BIN="$(command -p -v git)"

readonly TEST_RED='\033[0;31m'
readonly TEST_GREEN='\033[0;32m'
readonly TEST_RESET='\033[0m'

TESTS_RUN=0
TESTS_FAILED=0
TEST_ROOT=""
TEST_REGISTRY_DIR=""
TEST_REGISTRY_DB=""
TEST_WORKTREE_BASE=""
COLLISION_TASK=""
COLLISION_ORIGINAL_BRANCH=""
COLLISION_ORIGINAL_SHA=""
COLLISION_ADVANCED_SHA=""
COLLISION_TARGET_TREE=""
COLLISION_FRESH_PATH=""

print_result() {
	local test_name="$1"
	local passed="$2"
	local message="${3:-}"
	TESTS_RUN=$((TESTS_RUN + 1))

	if [[ "$passed" -eq 0 ]]; then
		printf '%bPASS%b %s\n' "$TEST_GREEN" "$TEST_RESET" "$test_name"
		return 0
	fi

	printf '%bFAIL%b %s\n' "$TEST_RED" "$TEST_RESET" "$test_name"
	if [[ -n "$message" ]]; then
		printf '       %s\n' "$message"
	fi
	TESTS_FAILED=$((TESTS_FAILED + 1))
	return 0
}

# The release publisher ignores TERM, and its dummy sleep descendants inherit
# that disposition. Only pass PIDs captured from this test's own sleep jobs.
_stop_dummy_pid() {
	kill -KILL "$@" >/dev/null 2>&1 || true
	wait "$@" 2>/dev/null || true
	return 0
}

test_signal_immune_holder_teardown() {
	local pid started
	if (
		trap '' HUP INT TERM
		sleep 5 &
		pid=$!
		started=$SECONDS
		_stop_dummy_pid "$pid"
		((SECONDS - started < 4)) && ! kill -0 "$pid" 2>/dev/null
	); then
		print_result "Signal-immune holder stops promptly" 0
	else
		print_result "Signal-immune holder stops promptly" 1
	fi
	return 0
}

setup_test_repo() {
	TEST_ROOT=$(mktemp -d)
	# Worktree creation canonicalizes its base (GH#35781), so path assertions
	# must use the physical fixture path; macOS TMPDIR is under the /var symlink.
	TEST_ROOT=$(cd "$TEST_ROOT" && pwd -P) || return 1
	TEST_WORKTREE_BASE="$(dirname "$TEST_ROOT")/$(basename "$TEST_ROOT")-worktrees"
	TEST_REGISTRY_DIR="${TEST_ROOT}/.registry"
	TEST_REGISTRY_DB="${TEST_REGISTRY_DIR}/worktree-registry.db"
	# The SQLite owner registry and lifecycle admissions are separate stores.
	export AIDEVOPS_LIFECYCLE_STATE_DIR="${TEST_ROOT}/.git/lifecycle"
	"$GIT_BIN" -C "$TEST_ROOT" init -b main >/dev/null 2>&1 || {
		"$GIT_BIN" -C "$TEST_ROOT" init >/dev/null 2>&1
		"$GIT_BIN" -C "$TEST_ROOT" checkout -b main >/dev/null 2>&1
	}
	"$GIT_BIN" -C "$TEST_ROOT" config user.name "Aidevops Test"
	"$GIT_BIN" -C "$TEST_ROOT" config user.email "test@example.com"
	"$GIT_BIN" -C "$TEST_ROOT" config core.hooksPath /dev/null
	"$GIT_BIN" -C "$TEST_ROOT" config commit.gpgsign false
	printf 'test\n' >"${TEST_ROOT}/README.md"
	"$GIT_BIN" -C "$TEST_ROOT" add README.md
	"$GIT_BIN" -C "$TEST_ROOT" commit -m "test: seed repo" >/dev/null 2>&1
	return 0
}

teardown_test_repo() {
	if [[ -n "$TEST_ROOT" && -d "$TEST_ROOT" ]]; then
		rm -rf "$TEST_ROOT"
	fi
	if [[ -n "$TEST_WORKTREE_BASE" && -d "$TEST_WORKTREE_BASE" ]]; then
		rm -rf "$TEST_WORKTREE_BASE"
	fi
	return 0
}

run_helper() {
	local target_dir="$1"
	shift
	(
		cd "$target_dir" || exit 1
		# GH#41847: isolate from caller PTY stdin so non-TTY assertions stay deterministic.
		AIDEVOPS_WORKTREE_BASE_DIR="$TEST_WORKTREE_BASE" \
			WORKTREE_REGISTRY_DIR="$TEST_REGISTRY_DIR" \
			WORKTREE_REGISTRY_DB="$TEST_REGISTRY_DB" \
			"$HELPER" "$@" </dev/null
	)
	return $?
}

ensure_registry_schema() {
	mkdir -p "$TEST_REGISTRY_DIR"
	sqlite3 "$TEST_REGISTRY_DB" "
        CREATE TABLE IF NOT EXISTS worktree_owners (
            worktree_path TEXT PRIMARY KEY,
            branch        TEXT,
            owner_pid     INTEGER,
            owner_session TEXT DEFAULT '',
            owner_batch   TEXT DEFAULT '',
            task_id       TEXT DEFAULT '',
            created_at    TEXT DEFAULT (strftime('%Y-%m-%dT%H:%M:%SZ', 'now'))
        );
    " >/dev/null 2>&1
	return 0
}

test_blocks_headless_edits_on_main_with_worktree_guidance() {
	local output=""
	local exit_code=0
	output=$(FULL_LOOP_HEADLESS=true run_helper "$TEST_ROOT" 2>&1) || exit_code=$?

	if [[ "$exit_code" -eq 2 ]] && [[ "$output" == *"canonical checkouts are read-only session mirrors"* ]] && [[ "$output" == *"CANONICAL_WORKTREE=true"* ]] && [[ "$output" == *"ACTION_REQUIRED=create_or_use_linked_worktree"* ]]; then
		print_result "blocks headless edits on main with worktree guidance" 0
		return 0
	fi

	print_result "blocks headless edits on main with worktree guidance" 1 "exit=${exit_code} output=${output}"
	return 0
}

test_allows_linked_worktree_edits() {
	local worktree_path="${TEST_ROOT}/linked-worktree"
	"$GIT_BIN" -C "$TEST_ROOT" worktree add "$worktree_path" -b bugfix/test-linked-worktree >/dev/null 2>&1

	local output=""
	local exit_code=0
	output=$(run_helper "$worktree_path" 2>&1) || exit_code=$?

	if [[ "$exit_code" -eq 0 ]] && [[ "$output" == *"OK"* ]] && [[ "$output" == *"In linked worktree on ref: "* ]]; then
		print_result "allows edits from linked worktree paths" 0
		return 0
	fi

	print_result "allows edits from linked worktree paths" 1 "exit=${exit_code} output=${output}"
	return 0
}

test_feature_auto_branch_checkpoint_note_matches_caller_mode() {
	local interactive_wt="${TEST_ROOT}/auto-checkpoint-interactive"
	local headless_wt="${TEST_ROOT}/auto-checkpoint-headless"
	"$GIT_BIN" -C "$TEST_ROOT" worktree add "$interactive_wt" -b feature/auto-20261209-gh42294-int >/dev/null 2>&1
	"$GIT_BIN" -C "$TEST_ROOT" worktree add "$headless_wt" -b feature/auto-20261209-gh42294-hl >/dev/null 2>&1

	local interactive_out=""
	local interactive_rc=0
	interactive_out=$(AIDEVOPS_SESSION_ORIGIN="" AIDEVOPS_HEADLESS="" FULL_LOOP_HEADLESS="" \
		run_helper "$interactive_wt" 2>&1) || interactive_rc=$?

	if [[ "$interactive_rc" -eq 0 ]] && [[ "$interactive_out" != *"command not found"* ]] &&
		[[ "$interactive_out" == *"NOTE:"*"Worker checkpoint branch claimed by this session."* ]]; then
		print_result "feature/auto-* branch prints interactive checkpoint note without command not found" 0
	else
		print_result "feature/auto-* branch prints interactive checkpoint note without command not found" 1 \
			"exit=${interactive_rc} output=${interactive_out}"
	fi

	local headless_out=""
	local headless_rc=0
	headless_out=$(AIDEVOPS_HEADLESS="true" AIDEVOPS_SESSION_ORIGIN="" FULL_LOOP_HEADLESS="" \
		run_helper "$headless_wt" 2>&1) || headless_rc=$?

	if [[ "$headless_rc" -eq 0 ]] && [[ "$headless_out" != *"command not found"* ]] &&
		[[ "$headless_out" != *"Worker checkpoint branch claimed by this session."* ]]; then
		print_result "feature/auto-* branch omits interactive checkpoint note for headless worker" 0
	else
		print_result "feature/auto-* branch omits interactive checkpoint note for headless worker" 1 \
			"exit=${headless_rc} output=${headless_out}"
	fi
	return 0
}

test_namespaced_task_assignee_lookup() {
	local task_id="to01j2abc3def4gh5jkm6npq7rst-42.3"
	printf '%s\n' "- [ ] ${task_id} Namespaced assignee fixture assignee:other@example" >"${TEST_ROOT}/TODO.md"
	"$GIT_BIN" -C "$TEST_ROOT" add TODO.md
	"$GIT_BIN" -C "$TEST_ROOT" commit -m "test: add namespaced assignee fixture" >/dev/null 2>&1
	local worktree_path="${TEST_ROOT}/namespaced-assignee-worktree"
	"$GIT_BIN" -C "$TEST_ROOT" worktree add "$worktree_path" -b "feature/${task_id}-migration" >/dev/null 2>&1

	local output=""
	local exit_code=0
	output=$(AIDEVOPS_IDENTITY="me@example" run_helper "$worktree_path" 2>&1) || exit_code=$?
	if [[ "$exit_code" -eq 0 ]] && [[ "$output" == *"Task ${task_id} is claimed by assignee:other@example"* ]]; then
		print_result "preserves namespaced task ID in assignee lookup" 0
		return 0
	fi

	print_result "preserves namespaced task ID in assignee lookup" 1 "exit=${exit_code} output=${output}"
	return 0
}

test_malformed_task_assignee_fails_closed() {
	printf '%s\n' "- [ ] t7 Prefix task assignee:other@example" >>"${TEST_ROOT}/TODO.md"
	"$GIT_BIN" -C "$TEST_ROOT" add TODO.md
	"$GIT_BIN" -C "$TEST_ROOT" commit -m "test: add malformed-prefix fixture" >/dev/null 2>&1
	local worktree_path="${TEST_ROOT}/malformed-assignee-worktree"
	"$GIT_BIN" -C "$TEST_ROOT" worktree add "$worktree_path" -b "feature/t7.0-malformed" >/dev/null 2>&1

	local output=""
	local exit_code=0
	output=$(AIDEVOPS_IDENTITY="me@example" run_helper "$worktree_path" 2>&1) || exit_code=$?
	if [[ "$exit_code" -eq 0 ]] && [[ "$output" != *"Task t7 is claimed"* ]]; then
		print_result "malformed task-like branch does not match valid prefix assignee" 0
		return 0
	fi

	print_result "malformed task-like branch does not match valid prefix assignee" 1 "exit=${exit_code} output=${output}"
	return 0
}

test_worker_env_does_not_bypass_canonical_guard() {
	local output=""
	local exit_code=0
	output=$(WORKER_WORKTREE_PATH="$TEST_ROOT" WORKER_WORKTREE_BRANCH="forged/worker" \
		FULL_LOOP_HEADLESS=true run_helper "$TEST_ROOT" 2>&1) || exit_code=$?

	if [[ "$exit_code" -eq 2 ]] && [[ "$output" == *"CANONICAL_WORKTREE=true"* ]] && [[ "$output" == *"ACTION_REQUIRED=create_or_use_linked_worktree"* ]]; then
		print_result "worker environment cannot bypass canonical worktree guard" 0
		return 0
	fi

	print_result "worker environment cannot bypass canonical worktree guard" 1 "exit=${exit_code} output=${output}"
	return 0
}

test_warns_when_canonical_repo_is_off_main() {
	"$GIT_BIN" -C "$TEST_ROOT" switch -c develop >/dev/null 2>&1
	"$GIT_BIN" -C "$TEST_ROOT" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/develop

	local output=""
	local exit_code=0
	output=$(run_helper "$TEST_ROOT" 2>&1) || exit_code=$?
	local canonical_rows=0
	if [[ -f "$TEST_REGISTRY_DB" ]]; then
		canonical_rows=$(sqlite3 "$TEST_REGISTRY_DB" "SELECT COUNT(*) FROM worktree_owners WHERE worktree_path = '$TEST_ROOT';")
	fi

	if [[ "$exit_code" -eq 2 ]] && [[ "$output" == *"CANONICAL_WORKTREE=true"* ]] && [[ "$output" == *"ACTION_REQUIRED=create_or_use_linked_worktree"* ]] && [[ "$canonical_rows" -eq 0 ]]; then
		print_result "blocks canonical origin-default develop before ownership claim" 0
		return 0
	fi

	print_result "blocks canonical origin-default develop before ownership claim" 1 "exit=${exit_code} rows=${canonical_rows} output=${output}"
	return 0
}

test_blocks_when_linked_worktree_owned_by_another_live_process() {
	local worktree_path="${TEST_ROOT}/owned-worktree"
	"$GIT_BIN" -C "$TEST_ROOT" worktree add "$worktree_path" -b bugfix/owned-worktree >/dev/null 2>&1

	ensure_registry_schema
	sqlite3 "$TEST_REGISTRY_DB" "
        INSERT OR REPLACE INTO worktree_owners
            (worktree_path, branch, owner_pid, owner_session)
        VALUES
            ('$worktree_path',
             'bugfix/owned-worktree',
             $$,
             'other-session');
    " >/dev/null 2>&1

	local output=""
	local exit_code=0
	local claim_pid=""
	sleep 30 >/dev/null 2>&1 &
	claim_pid=$!
	output=$(PRE_EDIT_OWNER_PID="$claim_pid" run_helper "$worktree_path" 2>&1) || exit_code=$?
	_stop_dummy_pid "$claim_pid"

	if [[ "$exit_code" -eq 2 ]] && [[ "$output" == *"WORKTREE_OWNERSHIP_CONFLICT=true"* ]] && [[ "$output" == *"WORKTREE_OWNER_PID=$$"* ]] && [[ "$output" == *"ACTION_REQUIRED=create_worktree"* ]]; then
		print_result "blocks linked worktree edits when owned by another live process" 0
		return 0
	fi

	print_result "blocks linked worktree edits when owned by another live process" 1 "exit=${exit_code} output=${output}"
	return 0
}

test_allows_headless_child_of_exact_wrapper_owner() {
	local owner_session="${1:-issue-28426}"
	local worktree_path="${TEST_ROOT}/wrapper-owned-${owner_session}"
	local branch="bugfix/wrapper-owned-${owner_session}"
	"$GIT_BIN" -C "$TEST_ROOT" worktree add "$worktree_path" -b "$branch" >/dev/null 2>&1

	ensure_registry_schema
	sqlite3 "$TEST_REGISTRY_DB" "
        INSERT OR REPLACE INTO worktree_owners
            (worktree_path, branch, owner_pid, owner_session, task_id)
        VALUES
            ('$worktree_path', '$branch', $$, '$owner_session', '28426');
    " >/dev/null 2>&1

	local output=""
	local exit_code=0
	output=$(AIDEVOPS_SESSION_ORIGIN=worker AIDEVOPS_HEADLESS=true \
		AIDEVOPS_WORKTREE_OWNER_PID="$$" \
		AIDEVOPS_WORKTREE_OWNER_SESSION="$owner_session" \
		AIDEVOPS_WORKTREE_OWNER_TASK="28426" \
		AIDEVOPS_WORKTREE_OWNER_PATH="$worktree_path" \
		PRE_EDIT_OWNER_PID="$BASHPID" run_helper "$worktree_path" 2>&1) || exit_code=$?

	local registry_owner=""
	registry_owner=$(sqlite3 "$TEST_REGISTRY_DB" "SELECT owner_pid || '|' || owner_session || '|' || task_id FROM worktree_owners WHERE worktree_path = '$worktree_path';")
	if [[ "$exit_code" -eq 0 && "$output" == *"OK"* && "$output" != *"WORKTREE_OWNERSHIP_CONFLICT=true"* && "$registry_owner" == "$$|$owner_session|28426" ]]; then
		print_result "allows headless child without replacing exact wrapper owner: ${owner_session}" 0
		return 0
	fi

	print_result "allows headless child without replacing exact wrapper owner: ${owner_session}" 1 "exit=${exit_code} owner=${registry_owner} output=${output}"
	return 0
}

test_headless_wrapper_owner_proof_fails_closed() {
	local worktree_path="${TEST_ROOT}/wrapper-proof-mismatch-worktree"
	"$GIT_BIN" -C "$TEST_ROOT" worktree add "$worktree_path" -b bugfix/wrapper-proof-mismatch >/dev/null 2>&1

	ensure_registry_schema
	sqlite3 "$TEST_REGISTRY_DB" "
        INSERT OR REPLACE INTO worktree_owners
            (worktree_path, branch, owner_pid, owner_session, task_id)
        VALUES
            ('$worktree_path', 'bugfix/wrapper-proof-mismatch', $$, 'issue-28426', '28426');
    " >/dev/null 2>&1

	local proof_case=""
	local proof_pid=""
	local proof_session=""
	local proof_task=""
	local proof_path=""
	local output=""
	local exit_code=0
	for proof_case in mismatched-session mismatched-task mismatched-path non-ancestor-pid; do
		proof_pid="$$"
		proof_session="issue-28426"
		proof_task="28426"
		proof_path="$worktree_path"
		case "$proof_case" in
		mismatched-session) proof_session="issue-99999" ;;
		mismatched-task) proof_task="99999" ;;
		mismatched-path) proof_path="$TEST_ROOT" ;;
		non-ancestor-pid) proof_pid="1" ;;
		esac

		output=""
		exit_code=0
		output=$(AIDEVOPS_SESSION_ORIGIN=worker AIDEVOPS_HEADLESS=true \
			AIDEVOPS_WORKTREE_OWNER_PID="$proof_pid" \
			AIDEVOPS_WORKTREE_OWNER_SESSION="$proof_session" \
			AIDEVOPS_WORKTREE_OWNER_TASK="$proof_task" \
			AIDEVOPS_WORKTREE_OWNER_PATH="$proof_path" \
			PRE_EDIT_OWNER_PID="$BASHPID" run_helper "$worktree_path" 2>&1) || exit_code=$?
		if [[ "$exit_code" -eq 2 && "$output" == *"WORKTREE_OWNERSHIP_CONFLICT=true"* ]]; then
			print_result "headless wrapper proof fails closed: ${proof_case}" 0
		else
			print_result "headless wrapper proof fails closed: ${proof_case}" 1 "exit=${exit_code} output=${output}"
		fi
	done
	return 0
}

# GH#41760: a tool process without the wrapper's environment proof is still the
# owner's own when the registry owner is a live ancestor and the caller is a
# headless worker. Unrelated, non-headless and non-dispatch rows stay blocked.
test_ancestor_owner_without_env_proof() {
	local worktree_path="${TEST_ROOT}/ancestor-no-proof-worktree"
	"$GIT_BIN" -C "$TEST_ROOT" worktree add "$worktree_path" -b bugfix/ancestor-no-proof >/dev/null 2>&1
	ensure_registry_schema

	local unrelated_pid=""
	sleep 300 >/dev/null 2>&1 &
	unrelated_pid=$!

	local proof_case=""
	local row_pid=""
	local row_task=""
	local origin=""
	local expect_exit=0
	local output=""
	local exit_code=0
	local registry_owner=""
	for proof_case in ancestor-headless interactive-origin unrelated-pid no-task; do
		row_pid="$$"
		row_task="41760"
		origin="worker"
		expect_exit=0
		case "$proof_case" in
		interactive-origin)
			origin="interactive"
			expect_exit=2
			;;
		unrelated-pid)
			row_pid="$unrelated_pid"
			expect_exit=2
			;;
		no-task)
			row_task=""
			expect_exit=2
			;;
		esac
		sqlite3 "$TEST_REGISTRY_DB" "
			INSERT OR REPLACE INTO worktree_owners
				(worktree_path, branch, owner_pid, owner_session, task_id)
			VALUES
				('$worktree_path', 'bugfix/ancestor-no-proof', $row_pid, 'issue-41760', '$row_task');
		" >/dev/null 2>&1

		output=""
		exit_code=0
		output=$(OPENCODE_PID="" OPENCODE_SESSION_ID="" AIDEVOPS_SESSION_ORIGIN="$origin" AIDEVOPS_HEADLESS=true \
			AIDEVOPS_WORKTREE_OWNER_PID="" AIDEVOPS_WORKTREE_OWNER_SESSION="" \
			AIDEVOPS_WORKTREE_OWNER_TASK="" AIDEVOPS_WORKTREE_OWNER_PATH="" \
			PRE_EDIT_OWNER_PID="$BASHPID" run_helper "$worktree_path" 2>&1) || exit_code=$?
		registry_owner=$(sqlite3 "$TEST_REGISTRY_DB" "SELECT owner_pid FROM worktree_owners WHERE worktree_path = '$worktree_path';")

		if [[ "$expect_exit" -eq 0 && "$exit_code" -eq 0 && "$output" != *"WORKTREE_OWNERSHIP_CONFLICT=true"* &&
			"$registry_owner" == "$$" ]]; then
			print_result "ancestor owner without env proof is admitted: ${proof_case}" 0
		elif [[ "$expect_exit" -eq 2 && "$exit_code" -eq 2 && "$output" == *"WORKTREE_OWNERSHIP_CONFLICT=true"* &&
			"$output" == *"WORKTREE_OWNER_PROOF_REJECTED="* ]]; then
			print_result "ancestor owner fallback fails closed: ${proof_case}" 0
		else
			print_result "ancestor owner fallback: ${proof_case}" 1 "exit=${exit_code} owner=${registry_owner} output=${output}"
		fi
	done
	_stop_dummy_pid "$unrelated_pid"
	return 0
}

# GH#41783: a refusal names the first failing proof check as
# WORKTREE_OWNER_MATCH_FAILED=<token>. One case per token reachable without root
# (liveness and ancestry_ppid_unreadable need an unreadable process table).
test_owner_match_failed_tokens() {
	local worktree_path="${TEST_ROOT}/match-failed-worktree"
	"$GIT_BIN" -C "$TEST_ROOT" worktree add "$worktree_path" -b bugfix/match-failed >/dev/null 2>&1
	ensure_registry_schema

	local foreign_pid=""
	sleep 300 >/dev/null 2>&1 &
	foreign_pid=$!

	local token_case=""
	local expected_token=""
	local origin=""
	local headless=""
	local proof_pid=""
	local proof_session=""
	local proof_task=""
	local proof_path=""
	local output=""
	local exit_code=0
	for token_case in origin headless pid session task path ancestry; do
		expected_token="$token_case"
		origin="worker"
		headless="true"
		proof_pid="$foreign_pid"
		proof_session="issue-41783"
		proof_task="41783"
		proof_path="$worktree_path"
		case "$token_case" in
		origin) origin="interactive" ;;
		headless) headless="" ;;
		pid) proof_pid="" ;;
		session) proof_session="issue-99999" ;;
		task) proof_task="99999" ;;
		path) proof_path="$TEST_ROOT" ;;
		esac
		sqlite3 "$TEST_REGISTRY_DB" "
			INSERT OR REPLACE INTO worktree_owners
				(worktree_path, branch, owner_pid, owner_session, task_id)
			VALUES
				('$worktree_path', 'bugfix/match-failed', $foreign_pid, 'issue-41783', '41783');
		" >/dev/null 2>&1

		output=""
		exit_code=0
		output=$(OPENCODE_PID="" OPENCODE_SESSION_ID="" AIDEVOPS_SESSION_ORIGIN="$origin" AIDEVOPS_HEADLESS="$headless" \
			FULL_LOOP_HEADLESS="" WORKER_SESSION_KEY="" WORKER_ISSUE_NUMBER="" WORKER_WORKTREE_PATH="" \
			AIDEVOPS_WORKTREE_OWNER_PID="$proof_pid" AIDEVOPS_WORKTREE_OWNER_SESSION="$proof_session" \
			AIDEVOPS_WORKTREE_OWNER_TASK="$proof_task" AIDEVOPS_WORKTREE_OWNER_PATH="$proof_path" \
			PRE_EDIT_OWNER_PID="$BASHPID" run_helper "$worktree_path" 2>&1) || exit_code=$?

		if [[ "$exit_code" -eq 2 && "$output" == *"WORKTREE_OWNERSHIP_CONFLICT=true"* &&
			"$output" == *"WORKTREE_OWNER_MATCH_FAILED=${expected_token}"$'\n'* ]]; then
			print_result "foreign owner refusal reports WORKTREE_OWNER_MATCH_FAILED=${expected_token}" 0
		else
			print_result "foreign owner refusal reports WORKTREE_OWNER_MATCH_FAILED=${expected_token}" 1 "exit=${exit_code} output=${output}"
		fi
	done
	_stop_dummy_pid "$foreign_pid"
	return 0
}

# GH#41783: the dispatcher-assigned worker identity (session key, task, worktree
# path) admits a worker whose registry owner is its own live launcher even when
# no ancestry or ownership proof tuple reaches the tool process (the OpenCode
# plugin tool path, first call or after a compaction). Any mismatch fails closed.
test_session_key_owner_without_ancestry() {
	local worktree_path="${TEST_ROOT}/session-key-worktree"
	"$GIT_BIN" -C "$TEST_ROOT" worktree add "$worktree_path" -b bugfix/session-key >/dev/null 2>&1
	ensure_registry_schema

	# A live launcher that is not an ancestor of the helper process.
	local launcher_pid=""
	sleep 300 >/dev/null 2>&1 &
	launcher_pid=$!

	local key_case=""
	local origin=""
	local key_session=""
	local key_task=""
	local key_path=""
	local expect_exit=0
	local output=""
	local exit_code=0
	local registry_owner=""
	for key_case in matching-identity interactive-origin session-mismatch task-mismatch path-mismatch no-identity; do
		origin="worker"
		key_session="issue-41783"
		key_task="41783"
		key_path="$worktree_path"
		expect_exit=0
		case "$key_case" in
		interactive-origin)
			origin="interactive"
			expect_exit=2
			;;
		session-mismatch)
			key_session="issue-99999"
			expect_exit=2
			;;
		task-mismatch)
			key_task="99999"
			expect_exit=2
			;;
		path-mismatch)
			key_path="$TEST_ROOT"
			expect_exit=2
			;;
		no-identity)
			key_session=""
			key_task=""
			key_path=""
			expect_exit=2
			;;
		esac
		sqlite3 "$TEST_REGISTRY_DB" "
			INSERT OR REPLACE INTO worktree_owners
				(worktree_path, branch, owner_pid, owner_session, task_id)
			VALUES
				('$worktree_path', 'bugfix/session-key', $launcher_pid, 'issue-41783', '41783');
		" >/dev/null 2>&1

		output=""
		exit_code=0
		output=$(OPENCODE_PID="" OPENCODE_SESSION_ID="" AIDEVOPS_SESSION_ORIGIN="$origin" AIDEVOPS_HEADLESS=true \
			WORKER_SESSION_KEY="$key_session" WORKER_ISSUE_NUMBER="$key_task" WORKER_WORKTREE_PATH="$key_path" \
			AIDEVOPS_WORKTREE_OWNER_PID="" AIDEVOPS_WORKTREE_OWNER_SESSION="" \
			AIDEVOPS_WORKTREE_OWNER_TASK="" AIDEVOPS_WORKTREE_OWNER_PATH="" \
			PRE_EDIT_OWNER_PID="$BASHPID" run_helper "$worktree_path" 2>&1) || exit_code=$?
		registry_owner=$(sqlite3 "$TEST_REGISTRY_DB" "SELECT owner_pid FROM worktree_owners WHERE worktree_path = '$worktree_path';")

		if [[ "$expect_exit" -eq 0 && "$exit_code" -eq 0 && "$output" != *"WORKTREE_OWNERSHIP_CONFLICT=true"* &&
			"$registry_owner" == "$launcher_pid" ]]; then
			print_result "session-key identity admits own live launcher: ${key_case}" 0
		elif [[ "$expect_exit" -eq 2 && "$exit_code" -eq 2 && "$output" == *"WORKTREE_OWNERSHIP_CONFLICT=true"* &&
			"$output" == *"WORKTREE_OWNER_SESSION_PROOF_REJECTED="* && "$output" == *"WORKTREE_OWNER_MATCH_FAILED="* ]]; then
			print_result "session-key identity fails closed: ${key_case}" 0
		else
			print_result "session-key identity: ${key_case}" 1 "exit=${exit_code} owner=${registry_owner} output=${output}"
		fi
	done
	_stop_dummy_pid "$launcher_pid"
	return 0
}

test_rejects_forged_proof_for_unrelated_live_owner() {
	local owner_session="${1:-issue-28426}"
	local worktree_path="${TEST_ROOT}/unrelated-live-owner-${owner_session}"
	local branch="bugfix/unrelated-live-owner-${owner_session}"
	"$GIT_BIN" -C "$TEST_ROOT" worktree add "$worktree_path" -b "$branch" >/dev/null 2>&1

	local unrelated_pid=""
	sleep 30 >/dev/null 2>&1 &
	unrelated_pid=$!
	ensure_registry_schema
	sqlite3 "$TEST_REGISTRY_DB" "
        INSERT OR REPLACE INTO worktree_owners
            (worktree_path, branch, owner_pid, owner_session, task_id)
        VALUES
            ('$worktree_path', '$branch', $unrelated_pid, '$owner_session', '28426');
    " >/dev/null 2>&1

	local output=""
	local exit_code=0
	output=$(AIDEVOPS_SESSION_ORIGIN=worker AIDEVOPS_HEADLESS=true \
		AIDEVOPS_WORKTREE_OWNER_PID="$unrelated_pid" \
		AIDEVOPS_WORKTREE_OWNER_SESSION="$owner_session" \
		AIDEVOPS_WORKTREE_OWNER_TASK="28426" \
		AIDEVOPS_WORKTREE_OWNER_PATH="$worktree_path" \
		PRE_EDIT_OWNER_PID="$BASHPID" run_helper "$worktree_path" 2>&1) || exit_code=$?
	_stop_dummy_pid "$unrelated_pid"

	if [[ "$exit_code" -eq 2 && "$output" == *"WORKTREE_OWNERSHIP_CONFLICT=true"* ]]; then
		print_result "rejects copied proof for unrelated live owner process: ${owner_session}" 0
		return 0
	fi

	print_result "rejects copied proof for unrelated live owner process: ${owner_session}" 1 "exit=${exit_code} output=${output}"
	return 0
}

test_allows_same_opencode_session_pid_rollover() {
	local worktree_path="${TEST_ROOT}/same-session-worktree"
	"$GIT_BIN" -C "$TEST_ROOT" worktree add "$worktree_path" -b bugfix/same-session-worktree >/dev/null 2>&1

	ensure_registry_schema
	local original_pid=""
	local rollover_pid=""
	sleep 30 >/dev/null 2>&1 &
	original_pid=$!
	sleep 30 >/dev/null 2>&1 &
	rollover_pid=$!
	OPENCODE_PID="" OPENCODE_SESSION_ID="ses_pre_edit_rollover" PRE_EDIT_OWNER_PID="$original_pid" run_helper "$worktree_path" >/dev/null 2>&1

	local output=""
	local exit_code=0
	output=$(OPENCODE_PID="" OPENCODE_SESSION_ID="ses_pre_edit_rollover" PRE_EDIT_OWNER_PID="$rollover_pid" run_helper "$worktree_path" 2>&1) || exit_code=$?
	_stop_dummy_pid "$original_pid" "$rollover_pid"

	local stored_owner=""
	stored_owner=$(sqlite3 -separator '|' "$TEST_REGISTRY_DB" "
		SELECT owner_pid, owner_session FROM worktree_owners
		WHERE branch = 'bugfix/same-session-worktree';
	" 2>/dev/null || true)
	if [[ "$exit_code" -eq 0 ]] && [[ "$output" != *"WORKTREE_OWNERSHIP_CONFLICT=true"* ]] && [[ "$stored_owner" == "${rollover_pid}|ses_pre_edit_rollover" ]]; then
		print_result "allows same OpenCode session after owner PID rollover" 0
		return 0
	fi

	print_result "allows same OpenCode session after owner PID rollover" 1 "exit=${exit_code} owner=${stored_owner} output=${output}"
	return 0
}

test_headless_planning_path_requires_worktree() {
	# Ensure repo is on main for this test
	"$GIT_BIN" -C "$TEST_ROOT" switch main >/dev/null 2>&1 || true

	local output=""
	local exit_code=0
	output=$(FULL_LOOP_HEADLESS=true run_helper "$TEST_ROOT" --loop-mode --file "README.md" 2>&1) || exit_code=$?

	if [[ "$output" == *"LOOP_DECISION=worktree_created"* && "$output" != *"WORKTREE_PATH=${TEST_WORKTREE_BASE}/"* ]]; then
		print_result "headless planning worktree stays inside fixture base" 1 "$output"
		return 0
	fi
	if [[ "$exit_code" -ne 0 || "$output" == *"LOOP_DECISION=worktree"* || "$output" == *"LOOP_DECISION=worktree_created"* ]]; then
		print_result "headless planning path requires a linked worktree" 0
		return 0
	fi

	print_result "headless planning path requires a linked worktree" 1 "exit=${exit_code} output=${output}"
	return 0
}

test_interactive_allowlisted_path_still_requires_worktree() {
	"$GIT_BIN" -C "$TEST_ROOT" switch main >/dev/null 2>&1 || true
	local output=""
	local exit_code=0
	output=$(run_helper "$TEST_ROOT" --file "README.md" 2>&1) || exit_code=$?

	if [[ "$exit_code" -eq 2 ]] && [[ "$output" == *"ACTION_REQUIRED=create_or_use_linked_worktree"* ]]; then
		print_result "interactive allowlisted path still requires a linked worktree" 0
		return 0
	fi

	print_result "interactive allowlisted path still requires a linked worktree" 1 "exit=${exit_code} output=${output}"
	return 0
}

test_path_traversal_blocked_on_main() {
	# Ensure repo is on main for this test
	"$GIT_BIN" -C "$TEST_ROOT" switch main >/dev/null 2>&1 || true

	local output=""
	local exit_code=0
	output=$(FULL_LOOP_HEADLESS=true run_helper "$TEST_ROOT" --loop-mode --file "todo/../secret.py" 2>&1) || exit_code=$?

	if [[ "$exit_code" -eq 2 ]] && [[ "$output" == *"LOOP_DECISION=worktree"* ]]; then
		print_result "path traversal (todo/../secret.py) blocked on main" 0
		return 0
	fi

	print_result "path traversal (todo/../secret.py) blocked on main" 1 "exit=${exit_code} output=${output}"
	return 0
}

test_absolute_path_outside_repo_blocked_on_main() {
	# Ensure repo is on main for this test
	"$GIT_BIN" -C "$TEST_ROOT" switch main >/dev/null 2>&1 || true

	local output=""
	local exit_code=0
	output=$(FULL_LOOP_HEADLESS=true run_helper "$TEST_ROOT" --loop-mode --file "/etc/passwd" 2>&1) || exit_code=$?

	if [[ "$exit_code" -eq 2 ]] && [[ "$output" == *"LOOP_DECISION=worktree"* ]]; then
		print_result "absolute path outside repo (/etc/passwd) blocked on main" 0
		return 0
	fi

	print_result "absolute path outside repo (/etc/passwd) blocked on main" 1 "exit=${exit_code} output=${output}"
	return 0
}

test_todo_subdir_path_requires_worktree() {
	# Ensure repo is on main for this test
	"$GIT_BIN" -C "$TEST_ROOT" switch main >/dev/null 2>&1 || true
	mkdir -p "${TEST_ROOT}/todo"

	local output=""
	local exit_code=0
	output=$(FULL_LOOP_HEADLESS=true run_helper "$TEST_ROOT" --loop-mode --file "todo/tasks/t001-brief.md" 2>&1) || exit_code=$?

	if [[ "$exit_code" -ne 0 || "$output" == *"LOOP_DECISION=worktree"* || "$output" == *"LOOP_DECISION=worktree_created"* ]]; then
		print_result "todo/ subdir path requires a linked worktree" 0
		return 0
	fi

	print_result "todo/ subdir path requires a linked worktree" 1 "exit=${exit_code} output=${output}"
	return 0
}

test_auto_creates_git_path_worktree_from_ansi_helper_output() {
	local repo_parent="${TEST_ROOT}/ansi-case/Git"
	local repo_path="${repo_parent}/aidevops"
	mkdir -p "$repo_path"
	"$GIT_BIN" -C "$repo_path" init -b main >/dev/null 2>&1 || {
		"$GIT_BIN" -C "$repo_path" init >/dev/null 2>&1
		"$GIT_BIN" -C "$repo_path" checkout -b main >/dev/null 2>&1
	}
	"$GIT_BIN" -C "$repo_path" config user.name "Aidevops Test"
	"$GIT_BIN" -C "$repo_path" config user.email "test@example.com"
	"$GIT_BIN" -C "$repo_path" config core.hooksPath /dev/null
	"$GIT_BIN" -C "$repo_path" config commit.gpgsign false
	printf 'test\n' >"${repo_path}/README.md"
	"$GIT_BIN" -C "$repo_path" add README.md
	"$GIT_BIN" -C "$repo_path" commit -m "test: seed ansi repo" >/dev/null 2>&1

	local output=""
	local exit_code=0
	output=$(FULL_LOOP_HEADLESS=true run_helper "$repo_path" --loop-mode --task "https://github.com/marcusquinn/aidevops/issues/22136" 2>&1) || exit_code=$?

	local worktree_path=""
	worktree_path=$(printf '%s\n' "$output" | awk -F= '/^WORKTREE_PATH=/{print $2; exit}')
	if [[ "$exit_code" -eq 0 ]] && [[ "$output" == *"LOOP_DECISION=worktree_created"* ]] && [[ -n "$worktree_path" ]] && [[ -d "$worktree_path" ]]; then
		print_result "auto-creates /Git worktree despite ANSI helper output" 0
		return 0
	fi

	print_result "auto-creates /Git worktree despite ANSI helper output" 1 "exit=${exit_code} path=${worktree_path} output=${output}"
	return 0
}

setup_task_branch_collision_fixture() {
	local remote_path="${TEST_ROOT}/fixture-remote.git"
	"$GIT_BIN" init -q --bare "$remote_path"
	"$GIT_BIN" -C "$TEST_ROOT" remote add origin "$remote_path"
	"$GIT_BIN" -C "$TEST_ROOT" push -q -u origin main
	"$GIT_BIN" -C "$TEST_ROOT" remote set-head origin main

	COLLISION_TASK="Implement issue #28956 stale collision"
	local output=""
	local exit_code=0
	output=$(OPENCODE_SESSION_ID=collision-session AIDEVOPS_WORKTREE_BASE_DIR="$TEST_WORKTREE_BASE" \
		FULL_LOOP_HEADLESS=true run_helper "$TEST_ROOT" --loop-mode --task "$COLLISION_TASK" 2>&1) || exit_code=$?
	local original_path=""
	COLLISION_ORIGINAL_BRANCH=$(printf '%s\n' "$output" | awk -F= '/^WORKTREE_BRANCH=/{print $2; exit}')
	original_path=$(printf '%s\n' "$output" | awk -F= '/^WORKTREE_PATH=/{print substr($0, index($0, "=") + 1); exit}')
	COLLISION_ORIGINAL_SHA=$("$GIT_BIN" -C "$original_path" rev-parse HEAD 2>/dev/null || true)
	if [[ "$exit_code" -ne 0 || "$output" != *"WORKTREE_PROVENANCE=fresh"* || -z "$COLLISION_ORIGINAL_SHA" ]]; then
		print_result "creates first task worktree with fresh provenance" 1 "exit=${exit_code} output=${output}"
		return 1
	fi
	print_result "creates first task worktree with fresh provenance" 0

	"$GIT_BIN" -C "$TEST_ROOT" worktree remove --force "$original_path"
	ensure_registry_schema
	sqlite3 "$TEST_REGISTRY_DB" "DELETE FROM worktree_owners WHERE worktree_path = '$original_path';"
	COLLISION_TARGET_TREE=$("$GIT_BIN" -C "$TEST_ROOT" rev-parse "${COLLISION_ORIGINAL_SHA}^{tree}")
	COLLISION_ADVANCED_SHA=$(printf 'remote advance\n' | "$GIT_BIN" -C "$TEST_ROOT" commit-tree \
		"$COLLISION_TARGET_TREE" -p "$COLLISION_ORIGINAL_SHA")
	"$GIT_BIN" -C "$TEST_ROOT" push -q origin "${COLLISION_ADVANCED_SHA}:refs/heads/main"
	return 0
}

test_stale_task_branch_is_replaced_and_owned_continuation_resumes() {
	local output=""
	local exit_code=0
	output=$(OPENCODE_SESSION_ID=collision-session AIDEVOPS_WORKTREE_BASE_DIR="$TEST_WORKTREE_BASE" \
		FULL_LOOP_HEADLESS=true run_helper "$TEST_ROOT" --loop-mode --task "$COLLISION_TASK" 2>&1) || exit_code=$?
	local fresh_branch=""
	fresh_branch=$(printf '%s\n' "$output" | awk -F= '/^WORKTREE_BRANCH=/{print $2; exit}')
	COLLISION_FRESH_PATH=$(printf '%s\n' "$output" | awk -F= '/^WORKTREE_PATH=/{print substr($0, index($0, "=") + 1); exit}')
	local fresh_sha=""
	fresh_sha=$("$GIT_BIN" -C "$COLLISION_FRESH_PATH" rev-parse HEAD 2>/dev/null || true)
	local preserved_sha=""
	preserved_sha=$("$GIT_BIN" -C "$TEST_ROOT" rev-parse "refs/heads/${COLLISION_ORIGINAL_BRANCH}" 2>/dev/null || true)
	if [[ "$exit_code" -eq 0 && "$fresh_branch" == "${COLLISION_ORIGINAL_BRANCH}-fresh" &&
		"$fresh_sha" == "$COLLISION_ADVANCED_SHA" && "$preserved_sha" == "$COLLISION_ORIGINAL_SHA" &&
		"$output" == *"WORKTREE_PROVENANCE=fresh_collision"* ]]; then
		print_result "stale inactive task branch creates one fresh collision branch" 0
	else
		print_result "stale inactive task branch creates one fresh collision branch" 1 \
			"exit=${exit_code} original=${preserved_sha} fresh=${fresh_sha} target=${COLLISION_ADVANCED_SHA} output=${output}"
	fi

	output=""
	exit_code=0
	output=$(OPENCODE_SESSION_ID=foreign-session AIDEVOPS_WORKTREE_BASE_DIR="$TEST_WORKTREE_BASE" \
		FULL_LOOP_HEADLESS=true run_helper "$TEST_ROOT" --loop-mode --task "$COLLISION_TASK" 2>&1) || exit_code=$?
	local branch_key_count=0
	branch_key_count=$(printf '%s\n' "$output" | grep -c '^WORKTREE_BRANCH=' || true)
	if [[ "$exit_code" -eq 2 && "$branch_key_count" -eq 1 &&
		"$output" == *"WORKTREE_COLLISION=active_ownership_unverified"* ]]; then
		print_result "foreign session cannot reuse an active task worktree" 0
	else
		print_result "foreign session cannot reuse an active task worktree" 1 "exit=${exit_code} output=${output}"
	fi

	output=""
	exit_code=0
	output=$(OPENCODE_SESSION_ID=collision-session AIDEVOPS_WORKTREE_BASE_DIR="$TEST_WORKTREE_BASE" \
		FULL_LOOP_HEADLESS=true run_helper "$TEST_ROOT" --loop-mode --task "$COLLISION_TASK" 2>&1) || exit_code=$?
	local repeated_path=""
	repeated_path=$(printf '%s\n' "$output" | awk -F= '/^WORKTREE_PATH=/{print substr($0, index($0, "=") + 1); exit}')
	local fresh_root=""
	local repeated_root=""
	fresh_root=$("$GIT_BIN" -C "$COLLISION_FRESH_PATH" rev-parse --show-toplevel 2>/dev/null || true)
	repeated_root=$("$GIT_BIN" -C "$repeated_path" rev-parse --show-toplevel 2>/dev/null || true)
	if [[ "$exit_code" -eq 0 && "$repeated_root" == "$fresh_root" &&
		"$output" == *"WORKTREE_PROVENANCE=continuation_active"* ]]; then
		print_result "repeated task resumes its correctly owned active worktree" 0
	else
		print_result "repeated task resumes its correctly owned active worktree" 1 "exit=${exit_code} output=${output}"
	fi
	return 0
}

test_unique_task_branch_fails_closed() {
	local unique_task="Issue #29999 unique collision"
	local unique_branch="bugfix/gh29999-issue-29999-unique-collision"
	local unique_sha=""
	unique_sha=$(printf 'unique task commit\n' | "$GIT_BIN" -C "$TEST_ROOT" commit-tree \
		"$COLLISION_TARGET_TREE" -p "$COLLISION_ADVANCED_SHA")
	"$GIT_BIN" -C "$TEST_ROOT" branch "$unique_branch" "$unique_sha"
	local output=""
	local exit_code=0
	output=$(OPENCODE_SESSION_ID=collision-session AIDEVOPS_WORKTREE_BASE_DIR="$TEST_WORKTREE_BASE" \
		FULL_LOOP_HEADLESS=true run_helper "$TEST_ROOT" --loop-mode --task "$unique_task" 2>&1) || exit_code=$?
	local unique_after=""
	unique_after=$("$GIT_BIN" -C "$TEST_ROOT" rev-parse "refs/heads/${unique_branch}")
	if [[ "$exit_code" -eq 2 && "$unique_after" == "$unique_sha" &&
		"$output" == *"WORKTREE_COLLISION=unique_commits"* &&
		"$output" == *"ACTION_REQUIRED=inspect_existing_task_branch"* ]]; then
		print_result "inactive task branch with unique commits fails closed unchanged" 0
	else
		print_result "inactive task branch with unique commits fails closed unchanged" 1 "exit=${exit_code} output=${output}"
	fi
	return 0
}

test_task_branch_remote_refresh_failure_fails_closed() {
	local origin_url=""
	origin_url=$("$GIT_BIN" -C "$TEST_ROOT" remote get-url origin)
	"$GIT_BIN" -C "$TEST_ROOT" remote set-url origin "${TEST_ROOT}/missing-remote.git"
	local output=""
	local exit_code=0
	output=$(OPENCODE_SESSION_ID=collision-session AIDEVOPS_WORKTREE_BASE_DIR="$TEST_WORKTREE_BASE" \
		FULL_LOOP_HEADLESS=true run_helper "$TEST_ROOT" --loop-mode --task "Issue #30000 refresh failure" 2>&1) || exit_code=$?
	"$GIT_BIN" -C "$TEST_ROOT" remote set-url origin "$origin_url"
	local refresh_branch_created=0
	if "$GIT_BIN" -C "$TEST_ROOT" show-ref --verify --quiet refs/heads/bugfix/gh30000-issue-30000-refresh-failure; then
		refresh_branch_created=1
	fi
	if [[ "$exit_code" -eq 2 && "$output" == *"WORKTREE_COLLISION=target_refresh_failed"* &&
		"$output" == *"ACTION_REQUIRED=refresh_target"* &&
		"$output" == *"NEXT_STEP: Restore remote access, refresh the target branch"* &&
		"$refresh_branch_created" -eq 0 ]]; then
		print_result "remote refresh failure does not create a task branch" 0
	else
		print_result "remote refresh failure does not create a task branch" 1 "exit=${exit_code} output=${output}"
	fi
	return 0
}

# GH#36370: a creation failure that reports no collision must not send the
# caller looking for a branch collision that does not exist.
test_creation_refusal_without_collision() {
	local saved_base="$TEST_WORKTREE_BASE"
	TEST_WORKTREE_BASE="${TEST_ROOT}/worktree-base-is-a-file"
	printf 'not a directory\n' >"$TEST_WORKTREE_BASE"
	local output=""
	local exit_code=0
	output=$(OPENCODE_SESSION_ID=refusal-session FULL_LOOP_HEADLESS=true \
		run_helper "$TEST_ROOT" --loop-mode --task "Issue #30001 creation refusal" 2>&1) || exit_code=$?
	rm -f "$TEST_WORKTREE_BASE"
	TEST_WORKTREE_BASE="$saved_base"
	if [[ "$exit_code" -eq 2 && "$output" == *"WORKTREE_COLLISION=unreported"* &&
		"$output" == *"ACTION_REQUIRED=inspect_creation_refusal"* &&
		"$output" == *"REFUSAL: Worktree base directory refused: configured path is not a directory"* &&
		"$output" == *"No branch collision was reported"* &&
		"$output" != *"Inspect the reported branch collision"* ]]; then
		print_result "creation refusal without collision is not reported as a collision" 0
	else
		print_result "creation refusal without collision is not reported as a collision" 1 "exit=${exit_code} output=${output}"
	fi
	return 0
}

test_suite_stdin_isolated_under_pty() {
	local output=""
	local exit_code=0
	output=$(python3 - "${BASH_SOURCE[0]}" <<'PY' 2>&1
import os
import pty
import subprocess
import sys

master_fd, slave_fd = pty.openpty()
try:
    proc = subprocess.run(
        ["bash", sys.argv[1], "--pty-probe"],
        stdin=slave_fd,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        check=False,
    )
finally:
    os.close(slave_fd)
    os.close(master_fd)
sys.stdout.write(proc.stdout)
sys.exit(proc.returncode)
PY
	) || exit_code=$?

	if [[ "$exit_code" -eq 0 ]] && [[ "$output" == *"blocks canonical origin-default develop before ownership claim"* ]] && [[ "$output" != *"FAIL"* ]]; then
		print_result "suite isolates helper stdin under a caller PTY" 0
	else
		print_result "suite isolates helper stdin under a caller PTY" 1 "exit=${exit_code} output=${output}"
	fi
	return 0
}

main() {
	trap teardown_test_repo EXIT
	setup_test_repo

	if [[ "${1:-}" == "--pty-probe" ]]; then
		test_warns_when_canonical_repo_is_off_main
		if [[ "$TESTS_FAILED" -ne 0 ]]; then
			exit 1
		fi
		return 0
	fi

	test_signal_immune_holder_teardown
	test_blocks_headless_edits_on_main_with_worktree_guidance
	test_allows_linked_worktree_edits
	test_feature_auto_branch_checkpoint_note_matches_caller_mode
	test_namespaced_task_assignee_lookup
	test_malformed_task_assignee_fails_closed
	test_worker_env_does_not_bypass_canonical_guard
	test_warns_when_canonical_repo_is_off_main
	test_blocks_when_linked_worktree_owned_by_another_live_process
	test_allows_headless_child_of_exact_wrapper_owner
	# GH#33303: manual dispatch must accept the same exact-wrapper proof as pulse.
	test_allows_headless_child_of_exact_wrapper_owner "manual-cli-28426-1790835194"
	test_headless_wrapper_owner_proof_fails_closed
	test_ancestor_owner_without_env_proof
	test_owner_match_failed_tokens
	test_session_key_owner_without_ancestry
	test_rejects_forged_proof_for_unrelated_live_owner
	test_rejects_forged_proof_for_unrelated_live_owner "manual-cli-28426-1790835194"
	test_allows_same_opencode_session_pid_rollover
	test_headless_planning_path_requires_worktree
	test_interactive_allowlisted_path_still_requires_worktree
	test_path_traversal_blocked_on_main
	test_absolute_path_outside_repo_blocked_on_main
	test_todo_subdir_path_requires_worktree
	test_auto_creates_git_path_worktree_from_ansi_helper_output
	setup_task_branch_collision_fixture
	test_stale_task_branch_is_replaced_and_owned_continuation_resumes
	test_unique_task_branch_fails_closed
	test_task_branch_remote_refresh_failure_fails_closed
	test_creation_refusal_without_collision
	test_suite_stdin_isolated_under_pty

	printf '\nRan %s tests, %s failed\n' "$TESTS_RUN" "$TESTS_FAILED"
	if [[ "$TESTS_FAILED" -ne 0 ]]; then
		exit 1
	fi

	return 0
}

main "$@"
