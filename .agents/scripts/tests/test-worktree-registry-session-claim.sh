#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# test-worktree-registry-session-claim.sh — GH#26950 regression guard.

set -uo pipefail

# These fixtures model non-Codex and OpenCode sessions explicitly.
unset CODEX_THREAD_ID

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
REGISTRY_LIB="${SCRIPT_DIR}/../shared-worktree-registry.sh"
WORKTREE_HELPER="${SCRIPT_DIR}/../worktree-helper.sh"
GIT_BIN="${AIDEVOPS_TEST_GIT_BIN:-$(command -v git)}"
TEST_ROOT=$(mktemp -d)
WORKTREE_REGISTRY_DIR="${TEST_ROOT}/registry"
WORKTREE_REGISTRY_DB="${WORKTREE_REGISTRY_DIR}/worktree-registry.db"
export WORKTREE_REGISTRY_DIR WORKTREE_REGISTRY_DB

TESTS_RUN=0
TESTS_FAILED=0
OWNER_PID=""
CLAIM_PID=""
LOCK_PID=""

cleanup() {
	[[ -n "$OWNER_PID" ]] && kill "$OWNER_PID" >/dev/null 2>&1 || true
	[[ -n "$CLAIM_PID" ]] && kill "$CLAIM_PID" >/dev/null 2>&1 || true
	[[ -n "$LOCK_PID" ]] && kill "$LOCK_PID" >/dev/null 2>&1 || true
	wait "$OWNER_PID" "$CLAIM_PID" 2>/dev/null || true
	rm -rf "$TEST_ROOT"
	return 0
}
trap cleanup EXIT

# shellcheck source=../shared-worktree-registry.sh
source "$REGISTRY_LIB"

print_result() {
	local name="$1"
	local rc="$2"
	TESTS_RUN=$((TESTS_RUN + 1))
	if [[ "$rc" -eq 0 ]]; then
		printf 'PASS %s\n' "$name"
	else
		printf 'FAIL %s\n' "$name"
		TESTS_FAILED=$((TESTS_FAILED + 1))
	fi
	return 0
}

start_live_pids() {
	sleep 300 &
	OWNER_PID=$!
	sleep 300 &
	CLAIM_PID=$!
	return 0
}

reset_registry() {
	rm -rf "$WORKTREE_REGISTRY_DIR"
	return 0
}

owner_info() {
	local wt_path="$1"
	check_worktree_owner "$wt_path" 2>/dev/null || true
	return 0
}

owner_snapshot() {
	local wt_path="$1"
	check_worktree_owner_snapshot "$wt_path" 2>/dev/null || true
	return 0
}

create_linked_worktree_fixture() {
	local canonical_path="$1"
	local linked_path="$2"
	local branch="$3"

	mkdir -p "$canonical_path"
	"$GIT_BIN" -C "$canonical_path" init -q -b main || return 1
	"$GIT_BIN" -C "$canonical_path" config user.name Test || return 1
	"$GIT_BIN" -C "$canonical_path" config user.email test@example.invalid || return 1
	"$GIT_BIN" -C "$canonical_path" config commit.gpgsign false || return 1
	printf 'seed\n' >"${canonical_path}/README.md" || return 1
	"$GIT_BIN" -C "$canonical_path" add README.md || return 1
	"$GIT_BIN" -C "$canonical_path" commit -q -m seed || return 1
	"$GIT_BIN" -C "$canonical_path" worktree add -q -b "$branch" "$linked_path" || return 1
	return 0
}

test_registry_owner_verification_command() {
	reset_registry
	local canonical_path="${TEST_ROOT}/verify-canonical"
	local linked_path="${TEST_ROOT}/verify-linked"
	local session_id="ses_image_worktree"
	create_linked_worktree_fixture "$canonical_path" "$linked_path" "feature/verify-linked" || {
		print_result "registry command verifies exact live session owner" 1
		return 0
	}
	register_worktree "$linked_path" "feature/verify-linked" --owner-pid "$OWNER_PID" --session "$session_id"

	local rc=0 output=""
	output=$("$WORKTREE_HELPER" registry verify-owner "$linked_path" "$session_id") || rc=1
	[[ "$output" == "VERIFIED" ]] || rc=1
	if "$WORKTREE_HELPER" registry verify-owner "$linked_path" "ses_other" >/dev/null 2>&1; then
		rc=1
	fi
	if "$WORKTREE_HELPER" registry verify-owner "$canonical_path" "$session_id" >/dev/null 2>&1; then
		rc=1
	fi
	print_result "registry command verifies exact live session owner" "$rc"
	return 0
}

test_source_preflight_reclaims_only_dead_same_session_owner() {
	reset_registry
	local canonical_path="${TEST_ROOT}/source-canonical"
	local linked_path="${TEST_ROOT}/source-linked"
	local branch="feature/source-linked"
	local session_id="ses_source_restart"
	local rc=0 old_pid="" output=""
	create_linked_worktree_fixture "$canonical_path" "$linked_path" "$branch" || {
		print_result "source preflight repairs only a dead same-session owner" 1
		return 0
	}
	# Exercise ownership from a trusted fixture workspace, independent of the
	# caller's checkout location (CI checkouts need not live under ~/Git).
	local -x AIDEVOPS_GIT_WORKSPACE_ROOT="$TEST_ROOT"
	"$GIT_BIN" -C "$canonical_path" remote add origin https://github.com/example/test.git || rc=1
	printf '{"initialized_repos":[{"slug":"example/test","path":"%s"}]}\n' "$canonical_path" >"${TEST_ROOT}/repos.json"
	export REPOS_JSON="${TEST_ROOT}/repos.json"
	mkdir -p "${TEST_ROOT}/bin"
	printf '#!/usr/bin/env bash\nprintf "WORKTREE_PATH=%%s\\n" "%s"\n' "$linked_path" >"${TEST_ROOT}/bin/pre-edit-check.sh"
	chmod +x "${TEST_ROOT}/bin/pre-edit-check.sh"
	export OPENCODE_SESSION_ID="$session_id" OPENCODE_PID="$CLAIM_PID"
	export AIDEVOPS_OPENCODE_SESSION_ID="$session_id"
	export AIDEVOPS_SOURCE_CONTEXT_SOCKET="${TEST_ROOT}/no-socket"
	sleep 300 &
	old_pid=$!
	register_worktree "$linked_path" "$branch" --owner-pid "$old_pid" --session "$session_id" --task 32884 || rc=1
	kill "$old_pid" || rc=1
	wait "$old_pid" 2>/dev/null || true
	# The broker cannot connect to the intentionally absent socket; ownership must
	# nevertheless be repaired before the proposal is attempted.
	output=$(cd "$canonical_path" && PATH="${TEST_ROOT}/bin:$PATH" "${SCRIPT_DIR}/../interactive-start-helper.sh" \
		--issue 32884 --repo example/test --task restart --source-path README.md 2>&1) || true
	[[ "$output" != *"source worktree owner changed"* ]] || rc=1
	[[ "$(owner_info "$linked_path")" == "${CLAIM_PID}|${session_id}|"* ]] || rc=1
	[[ "$("$WORKTREE_HELPER" registry verify-owner "$linked_path" "$session_id")" == "VERIFIED" ]] || rc=1

	reset_registry
	register_worktree "$linked_path" "$branch" --owner-pid "$OWNER_PID" --session "$session_id" --task 32884 || rc=1
	(cd "$canonical_path" && PATH="${TEST_ROOT}/bin:$PATH" "${SCRIPT_DIR}/../interactive-start-helper.sh" \
		--issue 32884 --repo example/test --task restart --source-path README.md) >/dev/null 2>&1 && rc=1
	[[ "$(owner_info "$linked_path")" == "${OWNER_PID}|${session_id}|"* ]] || rc=1

	reset_registry
	register_worktree "$linked_path" "$branch" --owner-pid "$OWNER_PID" --session ses_other --task 32884 || rc=1
	(cd "$canonical_path" && PATH="${TEST_ROOT}/bin:$PATH" "${SCRIPT_DIR}/../interactive-start-helper.sh" \
		--issue 32884 --repo example/test --task restart --source-path README.md) >/dev/null 2>&1 && rc=1
	[[ "$(owner_info "$linked_path")" == "${OWNER_PID}|ses_other|"* ]] || rc=1
	if [[ "$rc" -ne 0 ]]; then
		printf 'source preflight diagnostic: %s; owner=%s\n' "$output" "$(owner_info "$linked_path")" >&2
	fi
	print_result "source preflight repairs only a dead same-session owner" "$rc"
	return 0
}

test_registry_sqlite_contention_is_bounded() {
	reset_registry
	_init_registry_db || {
		print_result "registry SQLite contention waits boundedly" 1
		return 0
	}
	local lock_sql="${TEST_ROOT}/hold-registry-lock.sql"
	printf '%s\n' \
		'BEGIN EXCLUSIVE;' \
		"INSERT OR REPLACE INTO worktree_owners (worktree_path, branch, owner_pid) VALUES ('/tmp/lock-holder', 'lock-holder', 1);" \
		'.shell sleep 2' \
		'COMMIT;' >"$lock_sql"
	command sqlite3 "$WORKTREE_REGISTRY_DB" <"$lock_sql" &
	LOCK_PID=$!
	sleep 1

	local rc=0 started_at=$SECONDS elapsed=0
	if AIDEVOPS_WORKTREE_REGISTRY_BUSY_TIMEOUT_MS=100 \
		_wt_sqlite3 "$WORKTREE_REGISTRY_DB" \
		"INSERT OR REPLACE INTO worktree_owners (worktree_path, branch, owner_pid) VALUES ('/tmp/bounded-writer', 'bounded-writer', 2);" \
		>/dev/null 2>&1; then
		rc=1
	fi
	elapsed=$((SECONDS - started_at))
	[[ "$elapsed" -lt 2 ]] || rc=1
	wait "$LOCK_PID" || rc=1
	LOCK_PID=""

	AIDEVOPS_WORKTREE_REGISTRY_BUSY_TIMEOUT_MS=1000 \
		_wt_sqlite3 "$WORKTREE_REGISTRY_DB" \
		"INSERT OR REPLACE INTO worktree_owners (worktree_path, branch, owner_pid) VALUES ('/tmp/bounded-writer', 'bounded-writer', 2);" \
		>/dev/null 2>&1 || rc=1
	[[ "$(_wt_sqlite3 "$WORKTREE_REGISTRY_DB" "SELECT COUNT(*) FROM worktree_owners WHERE worktree_path = '/tmp/bounded-writer';")" == "1" ]] || rc=1
	print_result "registry SQLite contention waits boundedly" "$rc"
	return 0
}

test_same_opencode_session_rolls_owner_pid() {
	local wt_path="${TEST_ROOT}/same-session"
	mkdir -p "$wt_path"
	export OPENCODE_SESSION_ID="ses_same_session"
	register_worktree "$wt_path" "feature/same-session" --owner-pid "$OWNER_PID" --session "$OPENCODE_SESSION_ID"

	local rc=0
	claim_worktree_ownership "$wt_path" "feature/same-session" --owner-pid "$CLAIM_PID" --session "$OPENCODE_SESSION_ID" || rc=1
	[[ "$(owner_info "$wt_path")" == "${CLAIM_PID}|${OPENCODE_SESSION_ID}|"* ]] || rc=1
	print_result "same trusted OpenCode session rolls owner PID" "$rc"
	return 0
}

test_parameterized_claim_preserves_metacharacters() {
	reset_registry
	local wt_path="${TEST_ROOT}/quote-'|worktree"
	local session_id="ses_quote_'|session"
	mkdir -p "$wt_path"
	export OPENCODE_SESSION_ID="$session_id"
	register_worktree "$wt_path" "feature/original" --owner-pid "$OWNER_PID" --session "$session_id"

	local rc=0
	claim_worktree_ownership "$wt_path" "feature/quote-'branch" --owner-pid "$CLAIM_PID" \
		--session "$session_id" --batch "batch-'value" --task "task-'value" || rc=1
	local registry_path=""
	registry_path=$(_wt_registry_lookup_path "$wt_path")
	local stored_metadata=""
	stored_metadata=$(
		python3 - "$WORKTREE_REGISTRY_DB" "$registry_path" <<'PY'
import sqlite3
import sys

with sqlite3.connect(sys.argv[1]) as connection:
    row = connection.execute(
        """SELECT branch, owner_session, owner_batch, task_id
           FROM worktree_owners WHERE worktree_path = ?""",
        (sys.argv[2],),
    ).fetchone()
print("|".join(row) if row else "")
PY
	) || rc=1
	[[ "$stored_metadata" == "feature/quote-'branch|${session_id}|batch-'value|task-'value" ]] || rc=1
	print_result "parameterized claim preserves SQL metacharacters" "$rc"
	return 0
}

test_legacy_equivalent_registry_path_resolves() {
	reset_registry
	local real_path="${TEST_ROOT}/legacy-real-path"
	local legacy_path="${TEST_ROOT}/legacy-symlink-path"
	local resolved_path=""
	local rc=0
	mkdir -p "$real_path"
	ln -s "$real_path" "$legacy_path"
	_init_registry_db
	sqlite3 "$WORKTREE_REGISTRY_DB" "
		INSERT INTO worktree_owners (worktree_path, branch, owner_pid)
		VALUES ('$(_wt_sql_escape "$legacy_path")', 'feature/legacy-equivalent-path', ${OWNER_PID});
	"

	resolved_path=$(_wt_registry_lookup_path "$real_path") || rc=1
	[[ "$resolved_path" == "$legacy_path" ]] || rc=1
	print_result "legacy equivalent registry path resolves through batched normalization" "$rc"
	return 0
}

test_different_session_stays_blocked() {
	reset_registry
	local wt_path="${TEST_ROOT}/different-session"
	mkdir -p "$wt_path"
	register_worktree "$wt_path" "feature/different-session" --owner-pid "$OWNER_PID" --session "ses_original"
	export OPENCODE_SESSION_ID="ses_other"

	local rc=0
	if claim_worktree_ownership "$wt_path" "feature/different-session" --owner-pid "$CLAIM_PID" --session "$OPENCODE_SESSION_ID"; then
		rc=1
	fi
	[[ "$(owner_info "$wt_path")" == "${OWNER_PID}|ses_original|"* ]] || rc=1
	print_result "different live session remains blocked" "$rc"
	return 0
}

test_empty_session_cannot_roll_owner_pid() {
	reset_registry
	local wt_path="${TEST_ROOT}/empty-session"
	mkdir -p "$wt_path"
	unset OPENCODE_SESSION_ID
	register_worktree "$wt_path" "feature/empty-session" --owner-pid "$OWNER_PID" --session ""

	local rc=0
	if claim_worktree_ownership "$wt_path" "feature/empty-session" --owner-pid "$CLAIM_PID" --session ""; then
		rc=1
	fi
	[[ "$(owner_info "$wt_path")" == "${OWNER_PID}||"* ]] || rc=1
	print_result "empty session cannot bypass live owner" "$rc"
	return 0
}

test_untrusted_session_cannot_roll_owner_pid() {
	reset_registry
	local wt_path="${TEST_ROOT}/untrusted-session"
	mkdir -p "$wt_path"
	register_worktree "$wt_path" "feature/untrusted-session" --owner-pid "$OWNER_PID" --session "caller-supplied"
	unset OPENCODE_SESSION_ID

	local rc=0
	if claim_worktree_ownership "$wt_path" "feature/untrusted-session" --owner-pid "$CLAIM_PID" --session "caller-supplied"; then
		rc=1
	fi
	[[ "$(owner_info "$wt_path")" == "${OWNER_PID}|caller-supplied|"* ]] || rc=1
	print_result "untrusted session cannot bypass live owner" "$rc"
	return 0
}

test_canonical_paths_are_purged_without_signalling_live_owner() {
	reset_registry
	local canonical_path="${TEST_ROOT}/canonical"
	local linked_path="${TEST_ROOT}/linked"
	mkdir -p "$canonical_path"
	"$GIT_BIN" -C "$canonical_path" init -q -b develop
	"$GIT_BIN" -C "$canonical_path" config user.name Test
	"$GIT_BIN" -C "$canonical_path" config user.email test@example.invalid
	"$GIT_BIN" -C "$canonical_path" config commit.gpgsign false
	printf 'seed\n' >"${canonical_path}/README.md"
	"$GIT_BIN" -C "$canonical_path" add README.md
	"$GIT_BIN" -C "$canonical_path" commit -q -m seed
	"$GIT_BIN" -C "$canonical_path" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/develop
	"$GIT_BIN" -C "$canonical_path" worktree add -q -b feature/linked "$linked_path"

	_init_registry_db
	sqlite3 "$WORKTREE_REGISTRY_DB" "
		INSERT OR REPLACE INTO worktree_owners
			(worktree_path, branch, owner_pid, owner_session)
		VALUES ('$canonical_path', 'develop', $OWNER_PID, 'ses_invalid_canonical');
	"

	local rc=0
	if claim_worktree_ownership "$canonical_path" develop --owner-pid "$CLAIM_PID" --session ses_claim; then
		rc=1
	fi
	local canonical_rows=""
	canonical_rows=$(sqlite3 "$WORKTREE_REGISTRY_DB" "SELECT COUNT(*) FROM worktree_owners WHERE worktree_path = '$canonical_path';")
	[[ "$canonical_rows" == "0" ]] || rc=1
	kill -0 "$OWNER_PID" >/dev/null 2>&1 || rc=1

	sqlite3 "$WORKTREE_REGISTRY_DB" "
		INSERT OR REPLACE INTO worktree_owners
			(worktree_path, branch, owner_pid, owner_session, owner_batch, task_id)
		VALUES ('$canonical_path', 'develop', $OWNER_PID, 'prior-worker', 'generation-7', '22438');
	"
	local canonical_owner="" expected_pid="" expected_session="" expected_batch=""
	local expected_task="" expected_created_at=""
	canonical_owner=$(owner_info "$canonical_path")
	IFS='|' read -r expected_pid expected_session expected_batch expected_task expected_created_at <<<"$canonical_owner"
	if transfer_worktree_ownership_if_expected "$canonical_path" develop \
		--owner-pid "$CLAIM_PID" --session continuation-worker --batch generation-8 --task 22438 \
		--expected-owner-pid "$expected_pid" --expected-session "$expected_session" \
		--expected-batch "$expected_batch" --expected-task "$expected_task" \
		--expected-created-at "$expected_created_at" \
		--expected-process-start "legacy-canonical-owner"; then
		rc=1
	fi
	canonical_rows=$(sqlite3 "$WORKTREE_REGISTRY_DB" "SELECT COUNT(*) FROM worktree_owners WHERE worktree_path = '$canonical_path';")
	[[ "$canonical_rows" == "0" ]] || rc=1
	kill -0 "$OWNER_PID" >/dev/null 2>&1 || rc=1

	export OPENCODE_SESSION_ID="ses_linked_owner"
	claim_worktree_ownership "$linked_path" feature/linked --owner-pid "$CLAIM_PID" --session "$OPENCODE_SESSION_ID" || rc=1
	[[ "$(owner_info "$linked_path")" == "${CLAIM_PID}|${OPENCODE_SESSION_ID}|"* ]] || rc=1
	print_result "canonical rows are purged without signalling live PIDs while linked ownership works" "$rc"
	return 0
}

test_expected_owner_transfer_is_atomic() {
	reset_registry
	local wt_path="${TEST_ROOT}/expected-transfer"
	mkdir -p "$wt_path"
	register_worktree "$wt_path" "feature/expected-transfer" --owner-pid "$OWNER_PID" \
		--session "prior-worker" --batch "generation-7" --task "22438"

	local current_owner="" expected_pid="" expected_session="" expected_batch=""
	local expected_task="" expected_created_at="" expected_process_start=""
	current_owner=$(owner_snapshot "$wt_path")
	IFS='|' read -r expected_pid expected_session expected_batch expected_task expected_created_at expected_process_start <<<"$current_owner"

	local rc=0
	transfer_worktree_ownership_if_expected "$wt_path" "feature/expected-transfer" \
		--owner-pid "$CLAIM_PID" --session "continuation-worker" --batch "generation-8" --task "22438" \
		--expected-owner-pid "$expected_pid" --expected-session "$expected_session" \
		--expected-batch "$expected_batch" --expected-task "$expected_task" \
		--expected-created-at "$expected_created_at" \
		--expected-process-start "$expected_process_start" || rc=1
	[[ "$(owner_info "$wt_path")" == "${CLAIM_PID}|continuation-worker|generation-8|22438|"* ]] || rc=1
	local registry_path=""
	registry_path=$(_wt_registry_lookup_path "$wt_path")
	local transferred_process_start=""
	transferred_process_start=$(sqlite3 "$WORKTREE_REGISTRY_DB" "
        SELECT COALESCE(owner_process_start, '') FROM worktree_owners
        WHERE worktree_path = '$(_wt_sql_escape "$registry_path")';
    ")
	[[ "$transferred_process_start" == "$(_wt_process_start_token_for_pid "$CLAIM_PID")" ]] || rc=1
	print_result "exact expected owner transfers atomically" "$rc"
	return 0
}

test_expected_owner_transfer_rejects_concurrent_mutation() {
	reset_registry
	local wt_path="${TEST_ROOT}/concurrent-transfer"
	mkdir -p "$wt_path"
	register_worktree "$wt_path" "feature/concurrent-transfer" --owner-pid "$OWNER_PID" \
		--session "prior-worker" --batch "generation-7" --task "22438"

	local captured_owner="" expected_pid="" expected_session="" expected_batch=""
	local expected_task="" expected_created_at="" expected_process_start=""
	captured_owner=$(owner_snapshot "$wt_path")
	IFS='|' read -r expected_pid expected_session expected_batch expected_task expected_created_at expected_process_start <<<"$captured_owner"

	register_worktree "$wt_path" "feature/concurrent-transfer" --owner-pid "$CLAIM_PID" \
		--session "competing-worker" --batch "generation-8" --task "22438"
	local rc=0
	if transfer_worktree_ownership_if_expected "$wt_path" "feature/concurrent-transfer" \
		--owner-pid "$OWNER_PID" --session "late-worker" --batch "generation-9" --task "22438" \
		--expected-owner-pid "$expected_pid" --expected-session "$expected_session" \
		--expected-batch "$expected_batch" --expected-task "$expected_task" \
		--expected-created-at "$expected_created_at" \
		--expected-process-start "$expected_process_start"; then
		rc=1
	fi
	[[ "$(owner_info "$wt_path")" == "${CLAIM_PID}|competing-worker|generation-8|22438|"* ]] || rc=1
	print_result "expected-owner transfer rejects concurrent registry mutation" "$rc"
	return 0
}

test_expected_owner_transfer_rejects_recycled_process_generation() {
	reset_registry
	local wt_path="${TEST_ROOT}/recycled-transfer-owner"
	mkdir -p "$wt_path"
	register_worktree "$wt_path" "feature/recycled-transfer-owner" --owner-pid "$OWNER_PID" \
		--session "prior-worker" --batch "generation-7" --task "22438"

	local captured_owner="" expected_pid="" expected_session="" expected_batch=""
	local expected_task="" expected_created_at="" expected_process_start=""
	captured_owner=$(owner_snapshot "$wt_path")
	IFS='|' read -r expected_pid expected_session expected_batch expected_task expected_created_at expected_process_start <<<"$captured_owner"
	local registry_path=""
	registry_path=$(_wt_registry_lookup_path "$wt_path")
	sqlite3 "$WORKTREE_REGISTRY_DB" "
        UPDATE worktree_owners SET owner_process_start = 'recycled-process-generation'
        WHERE worktree_path = '$(_wt_sql_escape "$registry_path")';
    "

	local rc=0
	if transfer_worktree_ownership_if_expected "$wt_path" "feature/recycled-transfer-owner" \
		--owner-pid "$CLAIM_PID" --session "continuation-worker" --batch "generation-8" --task "22438" \
		--expected-owner-pid "$expected_pid" --expected-session "$expected_session" \
		--expected-batch "$expected_batch" --expected-task "$expected_task" \
		--expected-created-at "$expected_created_at" \
		--expected-process-start "$expected_process_start"; then
		rc=1
	fi
	[[ "$(owner_info "$wt_path")" == "${OWNER_PID}|prior-worker|generation-7|22438|"* ]] || rc=1
	print_result "expected-owner transfer rejects recycled process generation" "$rc"
	return 0
}

test_expected_owner_transfer_rejects_missing_option_value_cleanly() {
	reset_registry
	local wt_path="${TEST_ROOT}/missing-option-value"
	mkdir -p "$wt_path"

	local output="" status=0 rc=0
	output=$(transfer_worktree_ownership_if_expected "$wt_path" "feature/missing-option-value" \
		--task 2>&1) || status=$?
	if [[ "$status" -eq 0 || "$output" == *"shift count out of range"* ]]; then
		rc=1
	fi
	print_result "expected-owner transfer rejects a missing option value cleanly" "$rc"
	return 0
}

test_owner_contract_rejects_recycled_process_generation() {
	reset_registry
	local wt_path="${TEST_ROOT}/recycled-owner-contract"
	mkdir -p "$wt_path"
	register_worktree "$wt_path" "feature/recycled-owner-contract" --owner-pid "$OWNER_PID" \
		--session "cleanup:${OWNER_PID}" --task "worktree-removal"
	local registry_path=""
	registry_path=$(_wt_registry_lookup_path "$wt_path")
	sqlite3 "$WORKTREE_REGISTRY_DB" "
        UPDATE worktree_owners SET owner_process_start = 'recycled-process-generation'
        WHERE worktree_path = '$(_wt_sql_escape "$registry_path")';
    "

	local rc=0
	if worktree_has_exact_owner_contract "$wt_path" "$OWNER_PID" \
		"cleanup:${OWNER_PID}" "worktree-removal"; then
		rc=1
	fi
	if unregister_worktree_if_owner_contract "$wt_path" "$OWNER_PID" \
		"cleanup:${OWNER_PID}" "worktree-removal"; then
		rc=1
	fi
	[[ "$(owner_info "$wt_path")" == "${OWNER_PID}|cleanup:${OWNER_PID}||worktree-removal|"* ]] || rc=1
	print_result "owner contract rejects recycled process generation" "$rc"
	return 0
}

test_owner_contract_removal_is_atomic() {
	reset_registry
	local canonical_path="${TEST_ROOT}/atomic-remove-canonical"
	local linked_path="${TEST_ROOT}/atomic-remove-linked"
	local branch="feature/atomic-remove"
	create_linked_worktree_fixture "$canonical_path" "$linked_path" "$branch" || return 1
	register_worktree "$linked_path" "$branch" --owner-pid "$OWNER_PID" \
		--session "created-owner" --batch "" --task ""

	local captured_owner="" expected_pid="" expected_session="" expected_batch=""
	local expected_task="" expected_created_at=""
	captured_owner=$(owner_info "$linked_path")
	IFS='|' read -r expected_pid expected_session expected_batch expected_task expected_created_at <<<"$captured_owner"
	local rc=0
	remove_worktree_if_owner_contract "$linked_path" "$canonical_path" "$branch" \
		"$expected_pid" "$expected_session" "$expected_batch" "$expected_task" \
		"$expected_created_at" || rc=1
	[[ ! -e "$linked_path" ]] || rc=1
	if check_worktree_owner "$linked_path" >/dev/null 2>&1; then
		rc=1
	fi
	print_result "exact owner-contract removal retires worktree and registration atomically" "$rc"
	return 0
}

test_owner_contract_removal_rejects_concurrent_transfer() {
	reset_registry
	local canonical_path="${TEST_ROOT}/atomic-race-canonical"
	local linked_path="${TEST_ROOT}/atomic-race-linked"
	local branch="feature/atomic-race"
	create_linked_worktree_fixture "$canonical_path" "$linked_path" "$branch" || return 1
	register_worktree "$linked_path" "$branch" --owner-pid "$OWNER_PID" \
		--session "created-owner" --batch "" --task ""

	local captured_owner="" expected_pid="" expected_session="" expected_batch=""
	local expected_task="" expected_created_at=""
	captured_owner=$(owner_info "$linked_path")
	IFS='|' read -r expected_pid expected_session expected_batch expected_task expected_created_at <<<"$captured_owner"
	register_worktree "$linked_path" "$branch" --owner-pid "$CLAIM_PID" \
		--session "replacement-owner" --batch "replacement" --task ""
	local rc=0
	if remove_worktree_if_owner_contract "$linked_path" "$canonical_path" "$branch" \
		"$expected_pid" "$expected_session" "$expected_batch" "$expected_task" \
		"$expected_created_at"; then
		rc=1
	fi
	[[ -d "$linked_path" ]] || rc=1
	[[ "$(owner_info "$linked_path")" == "${CLAIM_PID}|replacement-owner|replacement||"* ]] || rc=1
	print_result "owner-contract removal preserves a concurrently transferred worktree" "$rc"
	return 0
}

test_owner_writers_fail_when_process_generation_is_unavailable() {
	reset_registry
	local wt_path="${TEST_ROOT}/writer-token-unavailable"
	local new_path="${TEST_ROOT}/register-token-unavailable"
	mkdir -p "$wt_path" "$new_path"
	register_worktree "$wt_path" "feature/writer-token-unavailable" --owner-pid "$OWNER_PID" \
		--session "prior-worker" --batch "generation-7" --task "22438"
	local owner_snapshot="" expected_pid="" expected_session="" expected_batch=""
	local expected_task="" expected_created_at="" expected_process_start=""
	owner_snapshot=$(check_worktree_owner_snapshot "$wt_path")
	IFS='|' read -r expected_pid expected_session expected_batch expected_task expected_created_at expected_process_start <<<"$owner_snapshot"
	_wt_process_start_token_for_pid() { return 1; }

	local rc=0
	if register_worktree "$new_path" "feature/register-token-unavailable" --owner-pid "$CLAIM_PID"; then
		rc=1
	fi
	if check_worktree_owner "$new_path" >/dev/null 2>&1; then
		rc=1
	fi
	if claim_worktree_ownership "$wt_path" "feature/writer-token-unavailable" \
		--owner-pid "$CLAIM_PID" --session "continuation-worker" --task "22438"; then
		rc=1
	fi
	if transfer_worktree_ownership_if_expected "$wt_path" "feature/writer-token-unavailable" \
		--owner-pid "$CLAIM_PID" --session "continuation-worker" --task "22438" \
		--expected-owner-pid "$expected_pid" --expected-session "$expected_session" \
		--expected-batch "$expected_batch" --expected-task "$expected_task" \
		--expected-created-at "$expected_created_at" \
		--expected-process-start "$expected_process_start"; then
		rc=1
	fi
	[[ "$(owner_snapshot "$wt_path")" == "$owner_snapshot" ]] || rc=1
	print_result "owner writers fail when process generation is unavailable" "$rc"
	return 0
}

test_snapshot_is_read_only() {
	reset_registry
	local wt_path="${TEST_ROOT}/snapshot-source"
	local rc=0 expected="" before=""
	mkdir -p "$wt_path"
	register_worktree "$wt_path" feature/snapshot --owner-pid "$OWNER_PID" --session snapshot || rc=1
	expected=$(check_worktree_owner_snapshot "$wt_path") || rc=1
	before=$(cksum "$WORKTREE_REGISTRY_DB")
	(
		_init_registry_db() { return 1; }
		_wt_sqlite3() { return 1; }
		[[ "$(check_worktree_owner_snapshot "$wt_path")" == "$expected" ]] || exit 1
		[[ "$(check_worktree_owner "$wt_path")" == "${expected%|*}" ]] || exit 1
	) || rc=1
	[[ "$(cksum "$WORKTREE_REGISTRY_DB")" == "$before" ]] || rc=1
	print_result "snapshot reads without migrations or SQLite CLI and preserves database bytes" "$rc"
	return 0
}

test_snapshot_distinguishes_absence_from_failure() {
	reset_registry
	local wt_path="${TEST_ROOT}/snapshot-absent"
	local rc=0 status=0 output="" before=""
	output=$(check_worktree_owner_snapshot "$wt_path") || status=$?
	[[ "$status" -eq 1 && -z "$output" && ! -e "$WORKTREE_REGISTRY_DB" ]] || rc=1
	_init_registry_db || rc=1
	status=0
	output=$(check_worktree_owner_snapshot "$wt_path") || status=$?
	[[ "$status" -eq 1 && -z "$output" ]] || rc=1
	# Missing required schema is unknown, never an invitation to migrate on read.
	sqlite3 "$WORKTREE_REGISTRY_DB" 'DROP TABLE worktree_owners; CREATE TABLE worktree_owners (worktree_path TEXT PRIMARY KEY);' || rc=1
	before=$(cksum "$WORKTREE_REGISTRY_DB")
	status=0
	output=$(check_worktree_owner_snapshot "$wt_path") || status=$?
	[[ "$status" -eq 2 && -z "$output" && "$(cksum "$WORKTREE_REGISTRY_DB")" == "$before" ]] || rc=1
	printf 'not a database\n' >"$WORKTREE_REGISTRY_DB"
	status=0
	output=$(check_worktree_owner "$wt_path") || status=$?
	[[ "$status" -eq 2 && -z "$output" ]] || rc=1
	print_result "snapshot distinguishes absent database and owner from incompatible or corrupt database" "$rc"
	return 0
}

test_snapshot_reads_during_uncommitted_writer() {
	reset_registry
	local wt_path="${TEST_ROOT}/snapshot-concurrent"
	local rc=0 expected="" attempt=0
	local ready="${TEST_ROOT}/snapshot-writer-ready" release="${TEST_ROOT}/snapshot-writer-release"
	mkdir -p "$wt_path"
	register_worktree "$wt_path" feature/snapshot --owner-pid "$OWNER_PID" --session original || rc=1
	expected=$(check_worktree_owner_snapshot "$wt_path") || rc=1
	python3 - "$WORKTREE_REGISTRY_DB" "$ready" "$release" <<'PY' &
from pathlib import Path
import sqlite3
import sys
import time
database, ready, release = sys.argv[1:]
with sqlite3.connect(database) as connection:
    connection.execute("BEGIN IMMEDIATE")
    connection.execute("UPDATE worktree_owners SET owner_session = 'uncommitted'")
    Path(ready).touch()
    deadline = time.monotonic() + 10
    while not Path(release).exists():
        if time.monotonic() >= deadline:
            raise SystemExit(1)
        time.sleep(0.02)
    connection.rollback()
PY
	LOCK_PID=$!
	while [[ ! -f "$ready" && "$attempt" -lt 100 ]]; do
		sleep 0.02
		attempt=$((attempt + 1))
	done
	[[ -f "$ready" ]] || rc=1
	[[ "$(check_worktree_owner_snapshot "$wt_path")" == "$expected" ]] || rc=1
	touch "$release"
	wait "$LOCK_PID" || rc=1
	LOCK_PID=""
	print_result "snapshot reads committed owner while another writer holds its transaction" "$rc"
	return 0
}

test_opencode2_ancestor_walk_resolves_opencode_cli() {
	local rc=0 resolved=""

	# Chain: helper -> zsh (PPID) -> opencode-pty (2000) -> opencode-cli (1000) -> launchd (1)
	resolved=$(
		unset OPENCODE_PID AIDEVOPS_LIFECYCLE_RUNTIME_PID AIDEVOPS_MANAGED_WORKTREE_RUN
		_get_proc_comm() {
			if [[ "$1" == "$PPID" ]]; then
				printf 'zsh'
			elif [[ "$1" == "2000" ]]; then
				printf 'opencode-pty'
			elif [[ "$1" == "1000" ]]; then
				printf 'opencode-cli'
			else
				printf 'launchd'
			fi
		}
		_get_proc_ppid() {
			if [[ "$1" == "$PPID" ]]; then
				printf '2000'
			elif [[ "$1" == "2000" ]]; then
				printf '1000'
			else
				printf '1'
			fi
		}
		_resolve_worktree_owner_pid ""
	)
	[[ "$resolved" == "1000" ]] || rc=1

	# Deeper chain: bash (PPID) -> zsh (3000) -> opencode-pty (2000) -> opencode-cli (1000)
	resolved=$(
		unset OPENCODE_PID AIDEVOPS_LIFECYCLE_RUNTIME_PID AIDEVOPS_MANAGED_WORKTREE_RUN
		_get_proc_comm() {
			if [[ "$1" == "$PPID" ]]; then
				printf 'bash'
			elif [[ "$1" == "3000" ]]; then
				printf 'zsh'
			elif [[ "$1" == "2000" ]]; then
				printf 'opencode-pty'
			elif [[ "$1" == "1000" ]]; then
				printf 'opencode-cli'
			else
				printf 'launchd'
			fi
		}
		_get_proc_ppid() {
			if [[ "$1" == "$PPID" ]]; then
				printf '3000'
			elif [[ "$1" == "3000" ]]; then
				printf '2000'
			elif [[ "$1" == "2000" ]]; then
				printf '1000'
			else
				printf '1'
			fi
		}
		_resolve_worktree_owner_pid ""
	)
	[[ "$resolved" == "1000" ]] || rc=1

	# Negative: tmux boundary must not collapse independent user panes
	resolved=$(
		unset OPENCODE_PID AIDEVOPS_LIFECYCLE_RUNTIME_PID AIDEVOPS_MANAGED_WORKTREE_RUN
		_get_proc_comm() {
			if [[ "$1" == "$PPID" ]]; then
				printf 'zsh'
			elif [[ "$1" == "2000" ]]; then
				printf 'tmux'
			elif [[ "$1" == "1000" ]]; then
				printf 'opencode-cli'
			else
				printf 'launchd'
			fi
		}
		_get_proc_ppid() {
			if [[ "$1" == "$PPID" ]]; then
				printf '2000'
			elif [[ "$1" == "2000" ]]; then
				printf '1000'
			else
				printf '1'
			fi
		}
		_resolve_worktree_owner_pid ""
	)
	[[ "$resolved" == "$PPID" ]] || rc=1

	print_result "OpenCode 2 ancestor walk resolves opencode-cli without collapsing tmux" "$rc"
	return 0
}

test_opencode2_runtime_pid_fallback_validates_comm() {
	local rc=0 resolved=""

	# Fallback to live AI-runtime AIDEVOPS_LIFECYCLE_RUNTIME_PID when non-shell wrapper sits in between
	resolved=$(
		unset OPENCODE_PID AIDEVOPS_MANAGED_WORKTREE_RUN
		export AIDEVOPS_LIFECYCLE_RUNTIME_PID="$OWNER_PID"
		_get_proc_comm() {
			if [[ "$1" == "$PPID" ]]; then
				printf 'python3'
			elif [[ "$1" == "$OWNER_PID" ]]; then
				printf 'opencode-cli'
			else
				printf 'launchd'
			fi
		}
		_get_proc_ppid() { printf '1'; }
		_resolve_worktree_owner_pid ""
	)
	[[ "$resolved" == "$OWNER_PID" ]] || rc=1

	# Negative: non-AI-runtime AIDEVOPS_LIFECYCLE_RUNTIME_PID is ignored
	resolved=$(
		unset OPENCODE_PID AIDEVOPS_MANAGED_WORKTREE_RUN
		export AIDEVOPS_LIFECYCLE_RUNTIME_PID="$OWNER_PID"
		_get_proc_comm() {
			if [[ "$1" == "$PPID" ]]; then
				printf 'python3'
			elif [[ "$1" == "$OWNER_PID" ]]; then
				printf 'sleep'
			else
				printf 'launchd'
			fi
		}
		_get_proc_ppid() { printf '1'; }
		_resolve_worktree_owner_pid ""
	)
	[[ "$resolved" == "$PPID" ]] || rc=1

	print_result "OpenCode 2 AIDEVOPS_LIFECYCLE_RUNTIME_PID fallback validates AI runtime comm" "$rc"
	return 0
}

test_shared_opencode_cli_pid_isolates_different_sessions() {
	reset_registry
	local wt_path="${TEST_ROOT}/shared-v2-service"
	mkdir -p "$wt_path"
	local rc=0
	register_worktree "$wt_path" "feature/shared-v2-service" --owner-pid "$OWNER_PID" --session "ses_alpha" || rc=1

	# Another session sharing the same opencode-cli PID sees the worktree as owned by others.
	if ! (
		export OPENCODE_PID="$OWNER_PID" OPENCODE_SESSION_ID="ses_beta"
		is_worktree_owned_by_others "$wt_path"
	); then
		rc=1
	fi

	# Same session on the same opencode-cli PID sees the worktree as self-owned.
	if (
		export OPENCODE_PID="$OWNER_PID" OPENCODE_SESSION_ID="ses_alpha"
		is_worktree_owned_by_others "$wt_path"
	); then
		rc=1
	fi

	# Explicit PID check ignores ambient session IDs.
	if (
		export OPENCODE_PID="$OWNER_PID" OPENCODE_SESSION_ID="ses_beta"
		is_worktree_owned_by_others_for_pid "$wt_path" "$OWNER_PID"
	); then
		rc=1
	fi

	print_result "shared opencode-cli PID isolates different OpenCode sessions" "$rc"
	return 0
}

test_opencode2_opencode_exe_owner_resolution() {
	local rc=0 resolved=""

	# GH#42578: @opencode/cli 2.4.6 binary comm is opencode.exe (also cover login -zsh)
	resolved=$(
		unset OPENCODE_PID AIDEVOPS_LIFECYCLE_RUNTIME_PID AIDEVOPS_MANAGED_WORKTREE_RUN
		_get_proc_comm() {
			if [[ "$1" == "$PPID" ]]; then
				printf 'bash'
			elif [[ "$1" == "3000" ]]; then
				printf '%s' '-zsh'
			elif [[ "$1" == "2000" ]]; then
				printf 'opencode-pty'
			elif [[ "$1" == "1000" ]]; then
				printf 'opencode.exe'
			else
				printf 'launchd'
			fi
		}
		_get_proc_ppid() {
			if [[ "$1" == "$PPID" ]]; then
				printf '3000'
			elif [[ "$1" == "3000" ]]; then
				printf '2000'
			elif [[ "$1" == "2000" ]]; then
				printf '1000'
			else
				printf '1'
			fi
		}
		_resolve_worktree_owner_pid ""
	)
	[[ "$resolved" == "1000" ]] || rc=1

	# GH#42578: AIDEVOPS_LIFECYCLE_RUNTIME_PID fallback recognizes opencode.exe
	resolved=$(
		unset OPENCODE_PID AIDEVOPS_MANAGED_WORKTREE_RUN
		export AIDEVOPS_LIFECYCLE_RUNTIME_PID="$OWNER_PID"
		_get_proc_comm() {
			if [[ "$1" == "$PPID" ]]; then
				printf 'python3'
			elif [[ "$1" == "$OWNER_PID" ]]; then
				printf 'opencode.exe'
			else
				printf 'launchd'
			fi
		}
		_get_proc_ppid() { printf '1'; }
		_resolve_worktree_owner_pid ""
	)
	[[ "$resolved" == "$OWNER_PID" ]] || rc=1

	print_result "GH#42578: OpenCode 2 opencode.exe resolves via ancestor walk and runtime PID fallback" "$rc"
	return 0
}

test_antigravity_owner_resolution() {
	local rc=0 host="" resolved=""
	_is_ai_runtime_comm language_server && rc=1
	_is_ai_runtime_comm Electron && rc=1
	for host in Antigravity antigravity Code node; do
		resolved=$(
			unset OPENCODE_PID AIDEVOPS_LIFECYCLE_RUNTIME_PID AIDEVOPS_MANAGED_WORKTREE_RUN
			_get_proc_comm() {
				local pid="$1"
				if [[ "$pid" == "$PPID" ]]; then
					printf 'bash'
				elif [[ "$pid" == "$CLAIM_PID" ]]; then
					printf 'language_server'
				elif [[ "$pid" == "$OWNER_PID" ]]; then
					printf '%s' "$host"
				fi
				return 0
			}
			_get_proc_ppid() {
				local pid="$1"
				if [[ "$pid" == "$PPID" ]]; then
					printf '%s' "$CLAIM_PID"
				elif [[ "$pid" == "$CLAIM_PID" ]]; then
					printf '%s' "$OWNER_PID"
				else
					printf '1'
				fi
				return 0
			}
			_resolve_worktree_owner_pid ""
		)
		case "$host" in
		Antigravity | antigravity)
			_is_ai_runtime_comm "$host" || rc=1
			[[ "$resolved" == "$OWNER_PID" ]] || rc=1
			;;
		*) [[ "$resolved" == "$PPID" ]] || rc=1 ;;
		esac
	done
	print_result "GH#43021: cross a language server only to its Antigravity parent" "$rc"
	return 0
}

main() {
	start_live_pids
	test_snapshot_is_read_only
	test_snapshot_distinguishes_absence_from_failure
	test_snapshot_reads_during_uncommitted_writer
	test_registry_sqlite_contention_is_bounded
	test_registry_owner_verification_command
	test_source_preflight_reclaims_only_dead_same_session_owner
	test_same_opencode_session_rolls_owner_pid
	test_parameterized_claim_preserves_metacharacters
	test_legacy_equivalent_registry_path_resolves
	test_different_session_stays_blocked
	test_empty_session_cannot_roll_owner_pid
	test_untrusted_session_cannot_roll_owner_pid
	test_canonical_paths_are_purged_without_signalling_live_owner
	test_expected_owner_transfer_is_atomic
	test_expected_owner_transfer_rejects_concurrent_mutation
	test_expected_owner_transfer_rejects_recycled_process_generation
	test_expected_owner_transfer_rejects_missing_option_value_cleanly
	test_owner_contract_rejects_recycled_process_generation
	test_owner_contract_removal_is_atomic
	test_owner_contract_removal_rejects_concurrent_transfer
	test_opencode2_ancestor_walk_resolves_opencode_cli
	test_opencode2_runtime_pid_fallback_validates_comm
	test_shared_opencode_cli_pid_isolates_different_sessions
	test_opencode2_opencode_exe_owner_resolution
	test_antigravity_owner_resolution
	test_owner_writers_fail_when_process_generation_is_unavailable
	printf 'Results: %s/%s passed, %s failed\n' "$((TESTS_RUN - TESTS_FAILED))" "$TESTS_RUN" "$TESTS_FAILED"
	[[ "$TESTS_FAILED" -eq 0 ]] && return 0
	return 1
}

main "$@"
