#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# test-worker-exit-classifier.sh — Exercise classify_worker_exit (GH#20564)
# =============================================================================
# Covers all four classification paths:
#   1. signal_killed:<signum>   — wait_status > 128
#   2. crash_during_startup     — non-zero exit, no session in DB
#   3. crash_during_execution   — non-zero exit, session exists in DB
#   4. process_exit (fallback)  — classifier fails (corrupt/missing DB)
# And: clean exit (wait_status == 0)
#
# Usage: bash tests/test-worker-exit-classifier.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AGENTS_SCRIPTS="$(cd "${SCRIPT_DIR}/.." && pwd)"
REAL_GIT=$(python3 -E -s -B -c 'import sys; sys.path.insert(0, sys.argv[1]); from native_git import real_git; print(real_git())' "$AGENTS_SCRIPTS")

TESTS_RUN=0
TESTS_PASSED=0
TESTS_FAILED=0
TMPDIR_TEST=""

print_result() {
	local test_name="$1"
	local status="$2"
	local message="${3:-}"

	TESTS_RUN=$((TESTS_RUN + 1))
	if [[ "$status" -eq 0 ]]; then
		printf 'PASS %s\n' "$test_name"
		TESTS_PASSED=$((TESTS_PASSED + 1))
	else
		printf 'FAIL %s\n' "$test_name"
		[[ -n "$message" ]] && printf '  %s\n' "$message"
		TESTS_FAILED=$((TESTS_FAILED + 1))
	fi
	return 0
}

assert_eq() {
	local test_name="$1"
	local got="$2"
	local want="$3"
	if [[ "$got" == "$want" ]]; then
		print_result "$test_name" 0
	else
		print_result "$test_name" 1 "got='${got}' want='${want}'"
	fi
	return 0
}

setup() {
	TMPDIR_TEST=$(mktemp -d)
	# HOME-based fixtures must not pick up a dispatching worker's V2 database.
	export AIDEVOPS_OPENCODE_PROFILE=v1
	unset AIDEVOPS_OPENCODE_V2_DATA_HOME AIDEVOPS_OPENCODE_V2_ROOT
	# Provide stub shared-constants.sh functions (print_warning/print_info)
	# so headless-runtime-failure.sh can be sourced without shared-constants.sh
	print_warning() { return 0; }
	print_info()    { return 0; }
	export -f print_warning print_info

	# Source the target file
	# shellcheck source=../headless-runtime-failure.sh
	source "${AGENTS_SCRIPTS}/headless-runtime-failure.sh"
	return 0
}

teardown() {
	[[ -n "$TMPDIR_TEST" && -d "$TMPDIR_TEST" ]] && rm -rf "$TMPDIR_TEST" || true
	return 0
}

_make_db() {
	local db_path="$1"
	sqlite3 "$db_path" \
		"CREATE TABLE IF NOT EXISTS session (id TEXT, title TEXT, time_created INTEGER); CREATE TABLE IF NOT EXISTS message (id TEXT, session_id TEXT, time_created INTEGER, data TEXT); CREATE TABLE IF NOT EXISTS part (id TEXT, message_id TEXT, session_id TEXT, time_created INTEGER, data TEXT);" \
		2>/dev/null
	return 0
}

_insert_assistant_message() {
	local db_path="$1"
	local session_id="$2"
	local ts_ms="$3"
	local completed="${4:-true}"
	local message_data='{"role":"assistant"}'
	if [[ "$completed" == "true" ]]; then
		message_data='{"role":"assistant","time":{"completed":1}}'
	fi
	sqlite3 "$db_path" \
		"INSERT INTO message VALUES ('message-$(date +%s%N)', '${session_id}', ${ts_ms}, '${message_data}');" \
		2>/dev/null
	return 0
}

_insert_assistant_part() {
	local db_path="$1"
	local session_id="$2"
	local ts_ms="$3"
	local role="${4:-assistant}"
	local message_id="message-part-${role}"
	sqlite3 "$db_path" \
		"INSERT INTO message VALUES ('${message_id}', '${session_id}', ${ts_ms}, '{\"role\":\"${role}\"}');" \
		2>/dev/null
	sqlite3 "$db_path" \
		"INSERT INTO part VALUES ('part-${role}', '${message_id}', '${session_id}', ${ts_ms}, '{\"type\":\"text\"}');" \
		2>/dev/null
	return 0
}

_insert_session() {
	local db_path="$1"
	local ts_ms="$2"
	local session_id="${3:-test-id-$(date +%s%N)}"
	sqlite3 "$db_path" \
		"INSERT INTO session VALUES ('${session_id}', 'test session', ${ts_ms});" \
		2>/dev/null
	return 0
}

_now_ms() {
	python3 -c 'import time; print(int(time.time() * 1000))' 2>/dev/null || printf '%s' "0"
	return 0
}

# ---------------------------------------------------------------------------
# Tests
# ---------------------------------------------------------------------------

test_signal_killed_sigterm() {
	# SIGTERM = 15; bash exit status = 128 + 15 = 143
	local result
	result=$(classify_worker_exit 143 0)
	assert_eq "signal_killed:SIGTERM (status=143)" "$result" "signal_killed:15"
	return 0
}

test_signal_killed_sigkill() {
	# SIGKILL = 9; bash exit status = 128 + 9 = 137
	local result
	result=$(classify_worker_exit 137 0)
	assert_eq "signal_killed:SIGKILL (status=137)" "$result" "signal_killed:9"
	return 0
}

test_signal_killed_sighup() {
	# SIGHUP = 1; bash exit status = 128 + 1 = 129
	local result
	result=$(classify_worker_exit 129 0)
	assert_eq "signal_killed:SIGHUP (status=129)" "$result" "signal_killed:1"
	return 0
}

test_clean_exit() {
	# Without start_epoch_ms (==0), zero-session DB query is bypassed
	# and the legacy "clean" path is returned.
	local result
	result=$(classify_worker_exit 0 0)
	assert_eq "clean exit (status=0, no start_ms)" "$result" "clean"
	return 0
}

# t3050: clean exit + zero opencode sessions → worker_noop_zero_output.
# Catches the "wrapper returned 0 but worker never produced model output"
# failure mode (sandbox crash, OpenCode init failure, prompt parse before
# tool use) that previously slipped through as reason=clean.
test_clean_exit_zero_sessions() {
	local db_path="${TMPDIR_TEST}/clean-zero.db"
	_make_db "$db_path"
	local start_ms
	start_ms=$(_now_ms)

	_WORKER_ISOLATED_DB_PATH="$db_path"
	local result
	result=$(classify_worker_exit 0 "$start_ms")
	unset _WORKER_ISOLATED_DB_PATH

	assert_eq "worker_noop_zero_output (clean, empty DB)" "$result" "worker_noop_zero_output"
	return 0
}

# GH#30700: a boot-only fresh session is not model activity.
test_clean_exit_with_boot_session_only() {
	local db_path="${TMPDIR_TEST}/clean-with-sessions.db"
	_make_db "$db_path"
	local start_ms
	start_ms=$(_now_ms)
	_insert_session "$db_path" "$start_ms"

	_WORKER_ISOLATED_DB_PATH="$db_path"
	local result
	result=$(classify_worker_exit 0 "$start_ms")
	unset _WORKER_ISOLATED_DB_PATH

	assert_eq "worker_noop_zero_output (clean, boot session only)" "$result" "worker_noop_zero_output"
	return 0
}

test_clean_exit_fresh_session_with_assistant_message() {
	local db_path="${TMPDIR_TEST}/clean-fresh-assistant-message.db"
	_make_db "$db_path"
	local start_ms
	start_ms=$(_now_ms)
	_insert_session "$db_path" "$start_ms" "fresh-message-session"
	_insert_assistant_message "$db_path" "fresh-message-session" "$start_ms"

	_WORKER_ISOLATED_DB_PATH="$db_path"
	_WORKER_START_EPOCH_MS="$start_ms"
	local result count
	result=$(classify_worker_exit 0 "$start_ms")
	count=$(_hrff_worker_session_count)
	unset _WORKER_ISOLATED_DB_PATH _WORKER_START_EPOCH_MS

	assert_eq "clean (fresh session produced assistant message)" "$result" "clean"
	assert_eq "fresh session assistant message activity count" "$count" "1"
	return 0
}

test_clean_exit_fresh_session_with_assistant_part() {
	local db_path="${TMPDIR_TEST}/clean-fresh-assistant-part.db"
	_make_db "$db_path"
	local start_ms
	start_ms=$(_now_ms)
	_insert_session "$db_path" "$start_ms" "fresh-part-session"
	_insert_assistant_part "$db_path" "fresh-part-session" "$start_ms"

	_WORKER_ISOLATED_DB_PATH="$db_path"
	local result
	result=$(classify_worker_exit 0 "$start_ms")
	unset _WORKER_ISOLATED_DB_PATH

	assert_eq "clean (fresh session produced assistant part)" "$result" "clean"
	return 0
}

# GH#37527: finalization discards an ephemeral isolated DB (or a failed merge
# keeps its rows out of the shared DB) and clears _WORKER_ISOLATED_DB_PATH
# before the EXIT trap runs. The pre-finalization snapshot must prevail over a
# shared DB that lacks this attempt's activity; zero snapshots stay no-op.
test_clean_exit_discarded_isolated_db_uses_snapshot() {
	local home_dir="${TMPDIR_TEST}/discarded-home"
	local iso_dir="${TMPDIR_TEST}/discarded-iso/opencode"
	mkdir -p "${home_dir}/.local/share/opencode" "$iso_dir"
	_make_db "${home_dir}/.local/share/opencode/opencode.db"
	_make_db "${iso_dir}/opencode.db"
	local start_ms
	start_ms=$(_now_ms)
	_insert_session "${iso_dir}/opencode.db" "$start_ms" "discarded-session"
	_insert_assistant_message "${iso_dir}/opencode.db" "discarded-session" "$start_ms"

	local result count zero_result stale_result
	result=$(
		HOME="$home_dir"
		_WORKER_START_EPOCH_MS="$start_ms"
		_hrff_snapshot_attempt_activity "${iso_dir}/opencode.db"
		rm -rf "${TMPDIR_TEST}/discarded-iso"
		_WORKER_ISOLATED_DB_PATH=""
		printf '%s|%s' "$(classify_worker_exit 0 "$start_ms")" "$(_hrff_worker_session_count)"
	)
	count="${result#*|}"
	result="${result%%|*}"
	zero_result=$(
		HOME="$home_dir"
		_WORKER_START_EPOCH_MS="$start_ms"
		_WORKER_ATTEMPT_ACTIVITY_START_MS="$start_ms"
		_WORKER_ATTEMPT_ACTIVITY_COUNT=0
		_WORKER_ISOLATED_DB_PATH=""
		classify_worker_exit 0 "$start_ms"
	)
	stale_result=$(
		HOME="$home_dir"
		_WORKER_ATTEMPT_ACTIVITY_START_MS=1
		_WORKER_ATTEMPT_ACTIVITY_COUNT=5
		_WORKER_ISOLATED_DB_PATH=""
		classify_worker_exit 0 "$start_ms"
	)

	assert_eq "clean (discarded isolated DB snapshot had activity)" "$result" "clean"
	assert_eq "discarded isolated DB snapshot activity count" "$count" "1"
	assert_eq "worker_noop_zero_output (discarded isolated DB snapshot was zero)" "$zero_result" "worker_noop_zero_output"
	assert_eq "worker_noop_zero_output (stale snapshot from another attempt ignored)" "$stale_result" "worker_noop_zero_output"
	return 0
}

test_nonzero_exit_uses_matching_positive_snapshot() {
	local home_dir="${TMPDIR_TEST}/nonzero-snapshot-home"
	mkdir -p "${home_dir}/.local/share/opencode"
	local result
	result=$(
		HOME="$home_dir"
		_WORKER_ISOLATED_DB_PATH=""
		_WORKER_ATTEMPT_ACTIVITY_START_MS=1000
		_WORKER_ATTEMPT_ACTIVITY_COUNT=1
		# Positive evidence survives even when neither DB remains.
		assert_eq "nonzero snapshot without DB" "$(classify_worker_exit 1 1000)" "crash_during_execution"
		assert_eq "signal retains precedence over snapshot" "$(classify_worker_exit 143 1000)" "signal_killed:15"
		_make_db "${home_dir}/.local/share/opencode/opencode.db"
		assert_eq "nonzero snapshot with empty shared DB" "$(classify_worker_exit 1 1000)" "crash_during_execution"
		assert_eq "stale positive snapshot ignored" "$(classify_worker_exit 1 2000)" "crash_during_startup"
		assert_eq "unknown start ignores snapshot" "$(classify_worker_exit 1 0)" "crash_during_startup"
		_WORKER_ATTEMPT_ACTIVITY_COUNT=0
		assert_eq "zero snapshot with empty DB" "$(classify_worker_exit 1 1000)" "crash_during_startup"
		_insert_session "${home_dir}/.local/share/opencode/opencode.db" 1000 "boot-only"
		assert_eq "zero snapshot preserves boot session query" "$(classify_worker_exit 1 1000)" "crash_during_execution"
		unset _WORKER_ATTEMPT_ACTIVITY_COUNT _WORKER_ATTEMPT_ACTIVITY_START_MS
		assert_eq "missing snapshot preserves boot session query" "$(classify_worker_exit 1 1000)" "crash_during_execution"
		printf 'snapshot_failures=%s' "$TESTS_FAILED"
	)
	assert_eq "nonzero snapshot classification cases" "${result##*snapshot_failures=}" "$TESTS_FAILED"
	return 0
}

test_clean_retry_class_requires_typed_terminal_outcome() {
	local clean_class=""
	local complete_class=""
	clean_class=$(_hrff_retry_class_for_reason "clean" "1")
	complete_class=$(_hrff_retry_class_for_reason "worker_complete" "1")

	assert_eq "bare clean outcome is not remediation proof" "$clean_class" "$_HRFF_RETRY_CLASS_UNKNOWN"
	assert_eq "typed worker completion remains remediation proof" "$complete_class" "$_HRFF_RETRY_CLASS_REMEDIATION"
	return 0
}

# Keep the heredoc outside command substitution for the Bash 3.2 parser.
_summarize_exit_trap_accounting() {
	local metrics_file="$1"
	local outcome_file="$2"
	local mode="$3"
	python3 - "$metrics_file" "$outcome_file" "$mode" <<'PY' || return 1
import json
import pathlib
import sys

metrics, outcome, mode = sys.argv[1:]
rows = [json.loads(line) for line in pathlib.Path(metrics).read_text().splitlines()] if pathlib.Path(metrics).is_file() else []
if rows:
    last = rows[-1]
    assert last["attempt_id"] == "exit-accounting-attempt"
    assert last["model"] == "openai/test-model"
    assert last["provider"] == "openai"
    assert last["duration_ms"] == 0
    if mode != "normal":
        assert last["classification_source"] == "exit_trap"
    if mode == "new-run":
        assert last["run_id"] == "second-run"
    print(f'metric={last["result"]}|reason={last["failure_reason"]}|exit={last["exit_code"]}|rows={len(rows)}')
else:
    print("metric=missing")
receipt = dict(line.split("=", 1) for line in pathlib.Path(outcome).read_text().splitlines())
print(f'receipt={receipt["reason"]}')
PY
	return 0
}

# Exercise the real metric writer and external receipt against disposable paths.
# All preservation/release operations are stubbed: never touch a live worker.
_check_exit_trap_accounting() {
	local reason="$1"
	local exit_status="$2"
	local expected_reason="$3"
	local expected_result="$4"
	local mode="${5:-trap}"
	local fixture_reason="$reason"
	local result=""
	result=$(
		(
			SCRIPT_DIR="$AGENTS_SCRIPTS"
			# shellcheck source=../headless-runtime-lib.sh
			source "${AGENTS_SCRIPTS}/headless-runtime-lib.sh"
			METRICS_DIR=$(mktemp -d "${TMPDIR_TEST}/exit-metrics.XXXXXX")
			METRICS_FILE="${METRICS_DIR}/metrics.jsonl"
			HOME="$METRICS_DIR"
			AIDEVOPS_RUN_ID="exit-accounting-run"
			AIDEVOPS_ATTEMPT_ID="exit-accounting-attempt"
			AIDEVOPS_ROUTING_MODEL="openai/test-model"
			_WORKER_START_EPOCH_MS=0
			_WORKER_RUNTIME_LAUNCH_STARTED=1
			_WORKER_DIRTY_WORK_PRESERVED=0
			_WORKER_EXTERNAL_OUTCOME_FILE="${METRICS_DIR}/outcome"
			_WORKER_EXTERNAL_OUTCOME_ID="exit-accounting"
			unset _HEADLESS_RUNTIME_LAST_METRIC_KEY
			_push_wip_commits_on_exit() { return 0; }
			_recover_dirty_worker_pr() { return 0; }
			_escalate_worker_pr_checkpoint() {
				_HRW_RECOVERY_CLASSIFICATION="worker_draft_checkpoint"
				return 0
			}
			_release_dispatch_claim() { printf 'release=%s\n' "$2"; return 0; }
			_release_session_lock() { return 0; }
			_update_dispatch_ledger() { return 0; }
			aidevops_runtime_bundle_lease_release() { return 0; }
			cleanup_headless_git_auth() { return 0; }
			if [[ "$mode" == "dirty" ]]; then
				_WORKER_DIRTY_WORK_PRESERVED=1
			elif [[ "$mode" == "normal" || "$mode" == "new-run" ]]; then
				append_runtime_metric worker fixture openai/test-model openai success 0 "" 1 0
				[[ "$mode" != "new-run" ]] || AIDEVOPS_RUN_ID="second-run"
			elif [[ "$mode" == "write-failure" ]]; then
				METRICS_FILE="${METRICS_DIR}/missing/metrics.jsonl"
			fi
			if [[ "$mode" == "trap" ]]; then
				# The classifier itself is covered above; drive the full real EXIT trap
				# with a deterministic reason, including a zero-status process exit.
				classify_worker_exit() { printf '%s' "$fixture_reason"; return 0; }
				(trap '_exit_trap_handler fixture' EXIT; exit "$exit_status") || true
			else
				_hrff_finalize_exit_trap fixture "$reason" "$exit_status" 1 0
				# Re-entry must not append a second terminal metric for the same run.
				_hrff_record_exit_metric fixture "$expected_reason" "$exit_status" 1
			fi
			_summarize_exit_trap_accounting "$METRICS_FILE" "$_WORKER_EXTERNAL_OUTCOME_FILE" "$mode"
		)
	)
	local expected_metric="metric=${expected_result}|reason=${expected_reason}|exit=${exit_status}|rows=1"
	case "$mode" in
	normal) expected_metric="metric=success|reason=|exit=0|rows=1" ;;
	new-run) expected_metric="metric=${expected_result}|reason=${expected_reason}|exit=${exit_status}|rows=2" ;;
	write-failure) expected_metric="metric=missing" ;;
	esac
	if [[ "$mode" == "dirty" ]]; then
		assert_eq "exit accounting: ${reason}/${mode}" "$result" \
			"${expected_metric}"$'\n'"receipt=${expected_reason}"
	else
		assert_eq "exit accounting: ${reason}/${mode}" "$result" \
			"release=${expected_reason}"$'\n'"${expected_metric}"$'\n'"receipt=${expected_reason}"
	fi
	return 0
}

test_exit_trap_terminal_accounting() {
	_check_exit_trap_accounting clean 0 worker_incomplete_exit failed
	_check_exit_trap_accounting signal_killed:15 143 signal_killed:15 failed
	_check_exit_trap_accounting worker_complete 0 worker_complete success
	_check_exit_trap_accounting worker_draft_checkpoint 0 worker_draft_checkpoint deferred
	_check_exit_trap_accounting merged_pr_reap 0 merged_pr_reap success
	_check_exit_trap_accounting clean 0 worker_draft_checkpoint deferred dirty
	_check_exit_trap_accounting clean 0 worker_incomplete_exit failed normal
	_check_exit_trap_accounting clean 0 worker_incomplete_exit failed new-run
	_check_exit_trap_accounting clean 0 worker_incomplete_exit failed write-failure
	return 0
}

# t3050: clean exit + session before start_ms → worker_noop_zero_output.
# A pre-existing session in the shared DB does not count toward this
# worker's window — must be classified as zero-output.
test_clean_exit_session_before_start() {
	local db_path="${TMPDIR_TEST}/clean-old-session.db"
	_make_db "$db_path"
	local old_ts=$(( $(_now_ms) - 10000 ))
	_insert_session "$db_path" "$old_ts"
	# Worker starts AFTER the old session
	local start_ms
	start_ms=$(_now_ms)

	_WORKER_ISOLATED_DB_PATH="$db_path"
	local result
	result=$(classify_worker_exit 0 "$start_ms")
	unset _WORKER_ISOLATED_DB_PATH

	assert_eq "worker_noop_zero_output (clean, session before start)" "$result" "worker_noop_zero_output"
	return 0
}

test_clean_exit_continued_session_with_assistant_activity() {
	local db_path="${TMPDIR_TEST}/clean-continued-session.db"
	_make_db "$db_path"
	local old_ts=$(( $(_now_ms) - 10000 ))
	local start_ms
	sqlite3 "$db_path" "INSERT INTO session VALUES ('continued-session', 'continued', ${old_ts});"
	start_ms=$(_now_ms)
	_insert_assistant_message "$db_path" "continued-session" "$start_ms"

	_WORKER_ISOLATED_DB_PATH="$db_path"
	local result count
	result=$(classify_worker_exit 0 "$start_ms" "continued-session")
	_WORKER_START_EPOCH_MS="$start_ms"
	_WORKER_PERSISTED_SESSION_ID="continued-session"
	count=$(_hrff_worker_session_count)
	unset _WORKER_ISOLATED_DB_PATH _WORKER_START_EPOCH_MS _WORKER_PERSISTED_SESSION_ID

	assert_eq "clean (continued session produced assistant activity)" "$result" "clean"
	assert_eq "continued session activity count" "$count" "1"
	return 0
}

test_clean_exit_continued_session_placeholder_only() {
	local db_path="${TMPDIR_TEST}/clean-continued-placeholder.db"
	_make_db "$db_path"
	local old_ts=$(( $(_now_ms) - 10000 ))
	local start_ms
	sqlite3 "$db_path" "INSERT INTO session VALUES ('continued-placeholder', 'continued', ${old_ts});"
	start_ms=$(_now_ms)
	_insert_assistant_message "$db_path" "continued-placeholder" "$start_ms" false

	_WORKER_ISOLATED_DB_PATH="$db_path"
	local result
	result=$(classify_worker_exit 0 "$start_ms" "continued-placeholder")
	unset _WORKER_ISOLATED_DB_PATH

	assert_eq "worker_noop_zero_output (continued placeholder only)" "$result" "worker_noop_zero_output"
	return 0
}

test_crash_continued_session_with_part_activity() {
	local db_path="${TMPDIR_TEST}/crash-continued-part.db"
	_make_db "$db_path"
	local old_ts=$(( $(_now_ms) - 10000 ))
	local start_ms
	sqlite3 "$db_path" "INSERT INTO session VALUES ('continued-part', 'continued', ${old_ts});"
	start_ms=$(_now_ms)
	_insert_assistant_part "$db_path" "continued-part" "$start_ms"

	_WORKER_ISOLATED_DB_PATH="$db_path"
	local result
	result=$(classify_worker_exit 1 "$start_ms" "continued-part")
	unset _WORKER_ISOLATED_DB_PATH

	assert_eq "crash_during_execution (continued session part activity)" "$result" "crash_during_execution"
	return 0
}

test_clean_exit_continued_session_with_user_part_only() {
	local db_path="${TMPDIR_TEST}/clean-continued-user-part.db"
	_make_db "$db_path"
	local old_ts=$(( $(_now_ms) - 10000 ))
	local start_ms
	sqlite3 "$db_path" "INSERT INTO session VALUES ('continued-user-part', 'continued', ${old_ts});"
	start_ms=$(_now_ms)
	_insert_assistant_part "$db_path" "continued-user-part" "$start_ms" "user"

	_WORKER_ISOLATED_DB_PATH="$db_path"
	local result
	result=$(classify_worker_exit 0 "$start_ms" "continued-user-part")
	unset _WORKER_ISOLATED_DB_PATH

	assert_eq "worker_noop_zero_output (continued user part only)" "$result" "worker_noop_zero_output"
	return 0
}

# t3050: signal-killed precedence — even with zero sessions, signal
# detection runs FIRST. Confirms Fix 1 (wait_status sentinel) reaches the
# signal_killed branch before the zero-session check.
test_signal_killed_with_zero_sessions() {
	local db_path="${TMPDIR_TEST}/signal-zero.db"
	_make_db "$db_path"
	local start_ms
	start_ms=$(_now_ms)

	_WORKER_ISOLATED_DB_PATH="$db_path"
	local result
	# wait_status=143 (SIGTERM) with zero sessions: must be signal_killed:15
	result=$(classify_worker_exit 143 "$start_ms")
	unset _WORKER_ISOLATED_DB_PATH

	assert_eq "signal_killed:SIGTERM precedence over zero-session" "$result" "signal_killed:15"
	return 0
}

test_crash_during_startup_empty_db() {
	# Non-zero exit, DB exists but has no sessions
	local db_path="${TMPDIR_TEST}/empty.db"
	_make_db "$db_path"
	local start_ms
	start_ms=$(_now_ms)

	_WORKER_ISOLATED_DB_PATH="$db_path"
	local result
	result=$(classify_worker_exit 1 "$start_ms")
	unset _WORKER_ISOLATED_DB_PATH

	assert_eq "crash_during_startup (empty DB)" "$result" "crash_during_startup"
	return 0
}

test_crash_during_startup_no_db() {
	# Non-zero exit, no DB at all — sqlite3 cannot find any DB
	local nonexistent_db="${TMPDIR_TEST}/nonexistent/opencode.db"
	_WORKER_ISOLATED_DB_PATH="$nonexistent_db"
	# Also shadow shared DB by using HOME pointing at non-existent dir
	local result
	result=$(HOME="${TMPDIR_TEST}/nohome" classify_worker_exit 1 0)
	unset _WORKER_ISOLATED_DB_PATH

	# When neither isolated nor shared DB exist, falls back to process_exit
	assert_eq "crash_during_startup fallback (no DB → process_exit)" "$result" "process_exit"
	return 0
}

test_finalized_worker_profile() {
	local HOME="${TMPDIR_TEST}/finalized"
	local AIDEVOPS_OPENCODE_V2_DATA_HOME="${HOME}/custom-data"
	local v1="${HOME}/.local/share/opencode/opencode.db"
	local v2="${AIDEVOPS_OPENCODE_V2_DATA_HOME}/opencode/opencode.db"
	mkdir -p "${v1%/*}" "${v2%/*}"
	_make_db "$v1"
	sqlite3 "$v2" "CREATE TABLE session_v2 (id TEXT, time_created INTEGER);
		CREATE TABLE session_message (session_id TEXT, time_created INTEGER, type TEXT, data TEXT);
		INSERT INTO session_v2 VALUES ('s', 1100);
		INSERT INTO session_message VALUES ('s', 1200, 'assistant', '{\"time\":{\"completed\":1300}}');"

	assert_eq "v1 ignores v2 activity" "$(classify_worker_exit 1 1000)" "crash_during_startup"
	local AIDEVOPS_OPENCODE_PROFILE=v2
	export AIDEVOPS_OPENCODE_PROFILE
	assert_eq "finalized v2 session" "$(classify_worker_exit 1 1000)" "crash_during_execution"
	assert_eq "finalized v2 release activity" "$(_hrff_resolved_attempt_activity_count 1000)" "1"
	assert_eq "live isolated DB wins" "$(_WORKER_ISOLATED_DB_PATH="$v1" classify_worker_exit 1 1000)" "crash_during_startup"

	_make_db "$v2"
	assert_eq "mixed fresh session" "$(classify_worker_exit 1 1000)" "crash_during_execution"
	assert_eq "mixed fresh activity" "$(_hrff_resolved_attempt_activity_count 1000)" "1"
	assert_eq "mixed continuation" "$(classify_worker_exit 1 1150 s)" "crash_during_execution"
	assert_eq "mixed continuation activity" "$(_hrff_resolved_attempt_activity_count 1150 s)" "1"
	assert_eq "mixed old session excluded" "$(classify_worker_exit 0 1150)" "worker_noop_zero_output"
	assert_eq "mixed old message excluded" "$(classify_worker_exit 0 1300 s)" "worker_noop_zero_output"

	_insert_session "$v2" 1100 other
	_insert_assistant_message "$v2" other 1200
	_insert_assistant_message "$v2" other 1250
	assert_eq "mixed concurrent profile scoped" "$(_hrff_resolved_attempt_activity_count 1000)" "1"
	assert_eq "mixed unrelated session excluded" "$(classify_worker_exit 0 1000 absent)" "worker_noop_zero_output"
	local _WORKER_ISOLATED_DB_PATH="$v2"
	AIDEVOPS_OPENCODE_PROFILE=v1
	assert_eq "mixed legacy profile scoped" "$(_hrff_resolved_attempt_activity_count 1000)" "2"
	AIDEVOPS_OPENCODE_PROFILE=unknown
	assert_eq "mixed ambiguous activity" "$(_hrff_resolved_attempt_activity_count 1000 || printf unknown)" "unknown"
	assert_eq "mixed ambiguous exit" "$(classify_worker_exit 1 1000)" "process_exit"
	AIDEVOPS_OPENCODE_PROFILE=v2
	sqlite3 "$v2" "DROP TABLE session_message;"
	local _WORKER_ATTEMPT_ACTIVITY_START_MS=1000 _WORKER_ATTEMPT_ACTIVITY_COUNT=0
	assert_eq "mixed missing messages unknown" "$(classify_worker_exit 0 1000)" "clean"
	assert_eq "mixed unreadable continuation" "$(classify_worker_exit 1 1150 s)" "process_exit"
	return 0
}

test_crash_during_execution_session_in_db() {
	# Non-zero exit, session created after worker start → crash_during_execution
	local db_path="${TMPDIR_TEST}/execution.db"
	_make_db "$db_path"

	local start_ms
	start_ms=$(_now_ms)
	# Insert a session AFTER start time
	_insert_session "$db_path" "$start_ms"

	_WORKER_ISOLATED_DB_PATH="$db_path"
	local result
	result=$(classify_worker_exit 1 "$start_ms")
	unset _WORKER_ISOLATED_DB_PATH

	assert_eq "crash_during_execution (session after start)" "$result" "crash_during_execution"
	return 0
}

test_crash_during_startup_session_before_start() {
	# Non-zero exit, session EXISTS but was created BEFORE this worker started
	# → should be crash_during_startup (session_count == 0 for this worker's window)
	local db_path="${TMPDIR_TEST}/before-start.db"
	_make_db "$db_path"

	# Insert session with timestamp 10 seconds in the past
	local old_ts=$(($(_now_ms) - 10000))
	_insert_session "$db_path" "$old_ts"

	# Worker "start" is now (after the old session)
	local start_ms
	start_ms=$(_now_ms)

	_WORKER_ISOLATED_DB_PATH="$db_path"
	local result
	result=$(classify_worker_exit 1 "$start_ms")
	unset _WORKER_ISOLATED_DB_PATH

	assert_eq "crash_during_startup (session before worker start)" "$result" "crash_during_startup"
	return 0
}

test_classifier_failure_corrupt_db() {
	# Corrupt DB → sqlite3 returns error → process_exit fallback
	local bad_db="${TMPDIR_TEST}/corrupt.db"
	printf 'not a database\n' >"$bad_db"

	local start_ms
	start_ms=$(_now_ms)

	_WORKER_ISOLATED_DB_PATH="$bad_db"
	local result
	result=$(classify_worker_exit 1 "$start_ms")
	unset _WORKER_ISOLATED_DB_PATH

	assert_eq "classifier_failure (corrupt DB → process_exit)" "$result" "process_exit"
	return 0
}

test_no_start_time_empty_db() {
	# start_epoch_ms == 0 → uses count-all query (no time filter)
	# DB is empty → crash_during_startup
	local db_path="${TMPDIR_TEST}/no-start.db"
	_make_db "$db_path"

	_WORKER_ISOLATED_DB_PATH="$db_path"
	local result
	result=$(classify_worker_exit 1 0)
	unset _WORKER_ISOLATED_DB_PATH

	assert_eq "crash_during_startup (no start_ms, empty DB)" "$result" "crash_during_startup"
	return 0
}

test_no_start_time_with_sessions() {
	# start_epoch_ms == 0 → uses count-all query
	# DB has a session → crash_during_execution
	local db_path="${TMPDIR_TEST}/no-start-sessions.db"
	_make_db "$db_path"
	_insert_session "$db_path" "$(_now_ms)"

	_WORKER_ISOLATED_DB_PATH="$db_path"
	local result
	result=$(classify_worker_exit 1 0)
	unset _WORKER_ISOLATED_DB_PATH

	assert_eq "crash_during_execution (no start_ms, session in DB)" "$result" "crash_during_execution"
	return 0
}

test_exit_push_skips_canonical_and_default_branch() {
	# Exercise the actual predicate, not a mocked canonical/linked classification.
	git() { "$REAL_GIT" "$@" || return 1; return 0; }
	local case_dir="${TMPDIR_TEST}/canonical-develop"
	local origin_dir="${case_dir}/origin.git"
	local repo_dir="${case_dir}/repo"
	mkdir -p "$case_dir"
	git init --bare "$origin_dir" >/dev/null 2>&1
	git clone "$origin_dir" "$repo_dir" >/dev/null 2>&1
	git -C "$repo_dir" config user.email "worker@example.invalid"
	git -C "$repo_dir" config user.name "Worker Test"
	git -C "$repo_dir" config commit.gpgsign false
	git -C "$repo_dir" checkout -b develop >/dev/null 2>&1
	printf 'base\n' >"${repo_dir}/tracked.txt"
	git -C "$repo_dir" add tracked.txt
	git -C "$repo_dir" commit -m "test: seed develop" >/dev/null 2>&1
	git -C "$repo_dir" push -u origin develop >/dev/null 2>&1
	git -C "$repo_dir" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/develop
	local seed_head="" before_status="" after_status="" after_head="" remote_head=""
	seed_head=$(git -C "$repo_dir" rev-parse HEAD)
	printf 'dirty\n' >>"${repo_dir}/tracked.txt"
	git -C "$repo_dir" add tracked.txt
	printf 'untracked\n' >"${repo_dir}/new-file.txt"
	before_status=$(git -C "$repo_dir" status --porcelain)
	_WORKER_WORKTREE_PATH="$repo_dir"
	_push_wip_commits_on_exit
	after_head=$(git -C "$repo_dir" rev-parse HEAD)
	after_status=$(git -C "$repo_dir" status --porcelain)
	remote_head=$(git --git-dir="$origin_dir" rev-parse refs/heads/develop)
	assert_eq "canonical develop keeps HEAD" "$after_head" "$seed_head"
	assert_eq "canonical develop keeps staged and untracked changes" "$after_status" "$before_status"
	assert_eq "canonical develop keeps remote head" "$remote_head" "$seed_head"

	# A canonical checkout on a non-default branch is still never worker-owned.
	git -C "$repo_dir" checkout -b feature/canonical >/dev/null 2>&1
	_push_wip_commits_on_exit
	after_head=$(git -C "$repo_dir" rev-parse HEAD)
	after_status=$(git -C "$repo_dir" status --porcelain)
	assert_eq "canonical feature keeps HEAD" "$after_head" "$seed_head"
	assert_eq "canonical feature keeps dirty index" "$after_status" "$before_status"
	local remote_branch=""
	remote_branch=$(git --git-dir="$origin_dir" for-each-ref --format='%(refname)' refs/heads/feature/canonical)
	assert_eq "canonical feature is not pushed" "$remote_branch" ""

	# The default branch is protected even when it is in a linked worktree.
	git -C "$repo_dir" worktree add "${case_dir}/linked" develop >/dev/null 2>&1
	_WORKER_WORKTREE_PATH="${case_dir}/linked"
	printf 'dirty\n' >>"${_WORKER_WORKTREE_PATH}/tracked.txt"
	before_status=$(git -C "$_WORKER_WORKTREE_PATH" status --porcelain)
	_push_wip_commits_on_exit
	after_head=$(git -C "$_WORKER_WORKTREE_PATH" rev-parse HEAD)
	after_status=$(git -C "$_WORKER_WORKTREE_PATH" status --porcelain)
	assert_eq "linked develop keeps HEAD" "$after_head" "$seed_head"
	assert_eq "linked develop keeps dirty state" "$after_status" "$before_status"
	unset _WORKER_WORKTREE_PATH _WORKER_DIRTY_WORK_PRESERVED
	unset -f git
	return 0
}

test_exit_push_preserves_dirty_worktree() {
	# Bypass the production canonical-repository guard for this disposable fixture.
	git() { "$REAL_GIT" "$@" || return 1; return 0; }
	local case_dir="${TMPDIR_TEST}/dirty-preserve"
	local origin_dir="${case_dir}/origin.git"
	local repo_dir="${case_dir}/repo"
	mkdir -p "$case_dir"
	git init --bare "$origin_dir" >/dev/null 2>&1
	git clone "$origin_dir" "$repo_dir" >/dev/null 2>&1
	git -C "$repo_dir" config user.email "worker@example.invalid"
	git -C "$repo_dir" config user.name "Worker Test"
	git -C "$repo_dir" config commit.gpgsign false
	git -C "$repo_dir" checkout -b develop >/dev/null 2>&1
	printf 'base\n' >"${repo_dir}/tracked.txt"
	git -C "$repo_dir" add tracked.txt >/dev/null 2>&1
	git -C "$repo_dir" commit -m "test: seed repository" >/dev/null 2>&1
	git -C "$repo_dir" push -u origin develop >/dev/null 2>&1
	git -C "$repo_dir" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/develop
	git -C "$repo_dir" worktree add -b feature/dirty-preserve "${case_dir}/worker" develop >/dev/null 2>&1
	repo_dir="${case_dir}/worker"
	printf 'base\nchanged\n' >"${repo_dir}/tracked.txt"
	git -C "$repo_dir" add tracked.txt >/dev/null 2>&1
	printf 'changed after staging\n' >>"${repo_dir}/tracked.txt"
	printf 'new\n' >"${repo_dir}/new-file.txt"

	_WORKER_WORKTREE_PATH="$repo_dir"
	_WORKER_DIRTY_WORK_PRESERVED=0
	_push_wip_commits_on_exit
	local preserved="${_WORKER_DIRTY_WORK_PRESERVED:-0}"
	unset _WORKER_WORKTREE_PATH _WORKER_DIRTY_WORK_PRESERVED

	git -C "$repo_dir" fetch origin feature/dirty-preserve >/dev/null 2>&1
	local status=""
	status=$(git -C "$repo_dir" status --porcelain 2>/dev/null || true)
	local pushed_count=""
	pushed_count=$(git -C "$repo_dir" rev-list --count origin/develop..origin/feature/dirty-preserve 2>/dev/null || printf '0')
	local tracked_content=""
	tracked_content=$(git -C "$repo_dir" show "origin/feature/dirty-preserve:tracked.txt" 2>/dev/null || true)
	if [[ "$preserved" == "1" && -z "$status" && "$pushed_count" == "1" && "$tracked_content" == *"changed after staging"* ]]; then
		print_result "exit push preserves staged, unstaged, and untracked work" 0
	else
		print_result "exit push preserves staged, unstaged, and untracked work" 1 \
			"preserved=${preserved} status='${status}' pushed_count=${pushed_count} tracked='${tracked_content}'"
	fi

	# A missing default ref still preserves locally, without publishing the commit.
	git -C "$repo_dir" symbolic-ref --delete refs/remotes/origin/HEAD
	local remote_before="" remote_after="" local_after=""
	remote_before=$(git --git-dir="$origin_dir" rev-parse refs/heads/feature/dirty-preserve)
	printf 'missing default ref\n' >>"${repo_dir}/tracked.txt"
	_WORKER_WORKTREE_PATH="$repo_dir"
	_push_wip_commits_on_exit
	assert_eq "missing default ref marks dirty work preserved" "${_WORKER_DIRTY_WORK_PRESERVED:-0}" "1"
	status=$(git -C "$repo_dir" status --porcelain)
	assert_eq "missing default ref commits local dirty work" "$status" ""
	local_after=$(git -C "$repo_dir" rev-list --count "${remote_before}..HEAD")
	assert_eq "missing default ref creates one preservation commit" "$local_after" "1"
	remote_after=$(git --git-dir="$origin_dir" rev-parse refs/heads/feature/dirty-preserve)
	assert_eq "missing default ref does not push" "$remote_after" "$remote_before"
	# Observe the recovery boundary before it can reuse a stale remote or push HEAD.
	local DISPATCH_REPO_SLUG="owner/repo"
	local recovery_calls=0 recovery_rc=0
	_attempt_orphan_recovery_pr() { recovery_calls=$((recovery_calls + 1)); return 0; }
	_recover_dirty_worker_pr "issue-42" || recovery_rc=$?
	assert_eq "missing base rejects stale-remote recovery" "$recovery_rc" "1"
	assert_eq "missing base never enters remote recovery" "$recovery_calls" "0"
	git -C "$repo_dir" checkout -b feature/issue-42-local-only >/dev/null 2>&1
	recovery_rc=0
	_recover_dirty_worker_pr "issue-42" || recovery_rc=$?
	assert_eq "missing base rejects local-only recovery" "$recovery_rc" "1"
	assert_eq "local-only branch never enters remote recovery" "$recovery_calls" "0"
	git -C "$repo_dir" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/develop
	_push_wip_commits_on_exit
	assert_eq "resolved base clears recovery block" "${_WORKER_BASE_UNRESOLVED:-1}" "0"
	recovery_rc=0
	_recover_dirty_worker_pr "issue-42" || recovery_rc=$?
	assert_eq "resolved base allows recovery" "$recovery_rc" "0"
	assert_eq "resolved base reaches remote recovery" "$recovery_calls" "1"
	unset -f _attempt_orphan_recovery_pr
	unset _WORKER_WORKTREE_PATH _WORKER_DIRTY_WORK_PRESERVED _WORKER_BASE_UNRESOLVED
	unset -f git
	return 0
}

test_exit_push_excludes_deferred_cleanup_marker() {
	# Bypass the production canonical-repository guard for this disposable fixture.
	git() { "$REAL_GIT" "$@" || return 1; return 0; }
	local case_dir="${TMPDIR_TEST}/marker-and-work"
	local origin_dir="${case_dir}/origin.git"
	local repo_dir="${case_dir}/repo"
	local marker_path=".agents/.full-loop-cleanup-deferred"
	mkdir -p "$case_dir"
	git init --bare "$origin_dir" >/dev/null 2>&1
	git clone "$origin_dir" "$repo_dir" >/dev/null 2>&1
	git -C "$repo_dir" config user.email "worker@example.invalid"
	git -C "$repo_dir" config user.name "Worker Test"
	git -C "$repo_dir" config commit.gpgsign false
	git -C "$repo_dir" checkout -b main >/dev/null 2>&1
	printf 'base\n' >"${repo_dir}/tracked.txt"
	git -C "$repo_dir" add tracked.txt >/dev/null 2>&1
	git -C "$repo_dir" commit -m "test: seed repository" >/dev/null 2>&1
	git -C "$repo_dir" push -u origin main >/dev/null 2>&1
	git -C "$repo_dir" worktree add -b feature/marker-and-work "${case_dir}/worker" main >/dev/null 2>&1
	repo_dir="${case_dir}/worker"
	mkdir -p "${repo_dir}/.agents"
	printf 'base\nworker change\n' >"${repo_dir}/tracked.txt"
	printf '12345\n' >"${repo_dir}/${marker_path}"
	# Pre-stage the marker to prove the exit trap removes an existing index entry.
	git -C "$repo_dir" add tracked.txt "$marker_path" >/dev/null 2>&1

	_WORKER_WORKTREE_PATH="$repo_dir"
	_WORKER_DIRTY_WORK_PRESERVED=0
	_push_wip_commits_on_exit
	local preserved="${_WORKER_DIRTY_WORK_PRESERVED:-0}"
	unset _WORKER_WORKTREE_PATH _WORKER_DIRTY_WORK_PRESERVED

	git -C "$repo_dir" fetch origin feature/marker-and-work >/dev/null 2>&1
	local pushed_count=""
	pushed_count=$(git -C "$repo_dir" rev-list --count origin/main..origin/feature/marker-and-work 2>/dev/null || printf '0')
	local marker_in_commit=""
	marker_in_commit=$(git -C "$repo_dir" ls-tree -r --name-only origin/feature/marker-and-work -- "$marker_path" 2>/dev/null || true)
	local marker_in_index=""
	marker_in_index=$(git -C "$repo_dir" diff --cached --name-only -- "$marker_path" 2>/dev/null || true)
	local marker_status=""
	marker_status=$(git -C "$repo_dir" status --porcelain -- "$marker_path" 2>/dev/null || true)
	local tracked_content=""
	tracked_content=$(git -C "$repo_dir" show "origin/feature/marker-and-work:tracked.txt" 2>/dev/null || true)
	if [[ "$preserved" == "1" && "$pushed_count" == "1" && -z "$marker_in_commit" && \
		-z "$marker_in_index" && "$marker_status" == "?? ${marker_path}" && "$tracked_content" == *"worker change"* ]]; then
		print_result "exit push excludes pre-staged deferred-cleanup marker" 0
	else
		print_result "exit push excludes pre-staged deferred-cleanup marker" 1 \
			"preserved=${preserved} pushed_count=${pushed_count} committed='${marker_in_commit}' cached='${marker_in_index}' status='${marker_status}'"
	fi
	unset -f git
	return 0
}

# GH#36608: a repository cloned inside the worktree must not become a gitlink
# in the preservation commit; ordinary worker files are still preserved.
test_exit_push_excludes_new_embedded_repository() {
	# Bypass the production canonical-repository guard for this disposable fixture.
	git() { "$REAL_GIT" "$@" || return 1; return 0; }
	local case_dir="${TMPDIR_TEST}/embedded-repo"
	local origin_dir="${case_dir}/origin.git"
	local other_dir="${case_dir}/other.git"
	local repo_dir="${case_dir}/repo"
	mkdir -p "$case_dir"
	git init --bare "$origin_dir" >/dev/null 2>&1
	git init --bare "$other_dir" >/dev/null 2>&1
	git clone "$origin_dir" "$repo_dir" >/dev/null 2>&1
	git -C "$repo_dir" config user.email "worker@example.invalid"
	git -C "$repo_dir" config user.name "Worker Test"
	git -C "$repo_dir" config commit.gpgsign false
	git -C "$repo_dir" checkout -b main >/dev/null 2>&1
	printf 'base\n' >"${repo_dir}/tracked.txt"
	git -C "$repo_dir" add tracked.txt >/dev/null 2>&1
	git -C "$repo_dir" commit -m "test: seed repository" >/dev/null 2>&1
	git -C "$repo_dir" push -u origin main >/dev/null 2>&1
	git -C "$repo_dir" worktree add -b feature/embedded-repo "${case_dir}/worker" main >/dev/null 2>&1
	repo_dir="${case_dir}/worker"
	git clone "$other_dir" "${repo_dir}/other-repo" >/dev/null 2>&1
	git -C "${repo_dir}/other-repo" config user.email "worker@example.invalid"
	git -C "${repo_dir}/other-repo" config user.name "Worker Test"
	git -C "${repo_dir}/other-repo" config commit.gpgsign false
	printf 'other\n' >"${repo_dir}/other-repo/file.txt"
	git -C "${repo_dir}/other-repo" add file.txt >/dev/null 2>&1
	git -C "${repo_dir}/other-repo" commit -m "test: other repository" >/dev/null 2>&1
	mkdir -p "${repo_dir}/.other-stage"
	printf 'staged copy\n' >"${repo_dir}/.other-stage/file.txt"

	_WORKER_WORKTREE_PATH="$repo_dir"
	_WORKER_DIRTY_WORK_PRESERVED=0
	_push_wip_commits_on_exit
	local preserved="${_WORKER_DIRTY_WORK_PRESERVED:-0}"
	unset _WORKER_WORKTREE_PATH _WORKER_DIRTY_WORK_PRESERVED

	git -C "$repo_dir" fetch origin feature/embedded-repo >/dev/null 2>&1
	local gitlink_in_commit="" stage_in_commit="" gitlink_in_index="" clone_present=0
	gitlink_in_commit=$(git -C "$repo_dir" ls-tree origin/feature/embedded-repo -- other-repo 2>/dev/null || true)
	stage_in_commit=$(git -C "$repo_dir" ls-tree -r --name-only origin/feature/embedded-repo -- .other-stage 2>/dev/null || true)
	gitlink_in_index=$(git -C "$repo_dir" ls-files -s -- other-repo 2>/dev/null || true)
	[[ -f "${repo_dir}/other-repo/file.txt" ]] && clone_present=1
	if [[ "$preserved" == "1" && -z "$gitlink_in_commit" && -z "$gitlink_in_index" && \
		"$stage_in_commit" == ".other-stage/file.txt" && "$clone_present" == "1" ]]; then
		print_result "exit push excludes new embedded repository gitlinks" 0
	else
		print_result "exit push excludes new embedded repository gitlinks" 1 \
			"preserved=${preserved} gitlink='${gitlink_in_commit}' index='${gitlink_in_index}' stage='${stage_in_commit}' clone=${clone_present}"
	fi
	unset -f git
	return 0
}

test_exit_push_ignores_marker_only_dirty_state() {
	# Bypass the production canonical-repository guard for this disposable fixture.
	git() { "$REAL_GIT" "$@" || return 1; return 0; }
	local case_dir="${TMPDIR_TEST}/marker-only"
	local origin_dir="${case_dir}/origin.git"
	local repo_dir="${case_dir}/repo"
	local marker_path=".agents/.full-loop-cleanup-deferred"
	mkdir -p "$case_dir"
	git init --bare "$origin_dir" >/dev/null 2>&1
	git clone "$origin_dir" "$repo_dir" >/dev/null 2>&1
	git -C "$repo_dir" config user.email "worker@example.invalid"
	git -C "$repo_dir" config user.name "Worker Test"
	git -C "$repo_dir" config commit.gpgsign false
	git -C "$repo_dir" checkout -b main >/dev/null 2>&1
	printf 'base\n' >"${repo_dir}/tracked.txt"
	git -C "$repo_dir" add tracked.txt >/dev/null 2>&1
	git -C "$repo_dir" commit -m "test: seed repository" >/dev/null 2>&1
	git -C "$repo_dir" push -u origin main >/dev/null 2>&1
	git -C "$repo_dir" worktree add -b feature/marker-only "${case_dir}/worker" main >/dev/null 2>&1
	repo_dir="${case_dir}/worker"
	mkdir -p "${repo_dir}/.agents"
	printf '12345\n' >"${repo_dir}/${marker_path}"
	git -C "$repo_dir" add "$marker_path" >/dev/null 2>&1

	_WORKER_WORKTREE_PATH="$repo_dir"
	_WORKER_DIRTY_WORK_PRESERVED=0
	_push_wip_commits_on_exit
	local preserved="${_WORKER_DIRTY_WORK_PRESERVED:-0}"
	unset _WORKER_WORKTREE_PATH _WORKER_DIRTY_WORK_PRESERVED

	local ahead_count=""
	ahead_count=$(git -C "$repo_dir" rev-list --count origin/main..HEAD 2>/dev/null || printf '1')
	local marker_in_index=""
	marker_in_index=$(git -C "$repo_dir" diff --cached --name-only -- "$marker_path" 2>/dev/null || true)
	local marker_status=""
	marker_status=$(git -C "$repo_dir" status --porcelain -- "$marker_path" 2>/dev/null || true)
	if [[ "$preserved" == "0" && "$ahead_count" == "0" && -z "$marker_in_index" && \
		"$marker_status" == "?? ${marker_path}" ]]; then
		print_result "exit push ignores marker-only dirty state" 0
	else
		print_result "exit push ignores marker-only dirty state" 1 \
			"preserved=${preserved} ahead=${ahead_count} cached='${marker_in_index}' status='${marker_status}'"
	fi
	unset -f git
	return 0
}

# GH#34040: a blocked handoff may claim preservation only with proof: a pushed
# branch, a verified recovery bundle, or else an explicit work_lost result.
test_secure_branch_commits_proves_durability() {
	# Bypass the production canonical-repository guard for this disposable fixture.
	git() { "$REAL_GIT" "$@" || return 1; return 0; }
	local case_dir="${TMPDIR_TEST}/durability"
	local origin_dir="${case_dir}/origin.git"
	local repo_dir="${case_dir}/repo"
	local AIDEVOPS_WORKER_DIRTY_ARCHIVE_DIR="${case_dir}/archive"
	mkdir -p "$case_dir"
	git init --bare "$origin_dir" >/dev/null 2>&1
	git clone "$origin_dir" "$repo_dir" >/dev/null 2>&1
	git -C "$repo_dir" config user.email "worker@example.invalid"
	git -C "$repo_dir" config user.name "Worker Test"
	git -C "$repo_dir" config commit.gpgsign false
	git -C "$repo_dir" checkout -b main >/dev/null 2>&1
	printf 'base\n' >"${repo_dir}/tracked.txt"
	git -C "$repo_dir" add tracked.txt >/dev/null 2>&1
	git -C "$repo_dir" commit -m "test: seed repository" >/dev/null 2>&1
	git -C "$repo_dir" push -u origin main >/dev/null 2>&1
	git -C "$repo_dir" checkout -b feature/durable >/dev/null 2>&1

	local none_state="" pushed_state="" bundle_state="" lost_state="" lost_rc=0 bundle_heads=""
	_worker_secure_branch_commits "$repo_dir"
	none_state="$_WORKER_COMMIT_DURABILITY"
	printf 'one\n' >>"${repo_dir}/tracked.txt"
	git -C "$repo_dir" commit -am "test: first" >/dev/null 2>&1
	_worker_secure_branch_commits "$repo_dir"
	pushed_state="$_WORKER_COMMIT_DURABILITY"
	printf 'two\n' >>"${repo_dir}/tracked.txt"
	git -C "$repo_dir" commit -am "test: second" >/dev/null 2>&1
	git -C "$repo_dir" remote set-url origin "${case_dir}/missing.git"
	_worker_secure_branch_commits "$repo_dir"
	bundle_state="$_WORKER_COMMIT_DURABILITY"
	bundle_heads=$(git -C "$repo_dir" bundle list-heads "${bundle_state#bundle:}" 2>/dev/null || true)
	chmod 500 "$case_dir"
	AIDEVOPS_WORKER_DIRTY_ARCHIVE_DIR="${case_dir}/blocked/archive"
	_worker_secure_branch_commits "$repo_dir" || lost_rc=$?
	lost_state="$_WORKER_COMMIT_DURABILITY"
	chmod 700 "$case_dir"

	if [[ "$none_state" == "none" && "$pushed_state" == "pushed:feature/durable" && \
		"$bundle_state" == "bundle:${case_dir}/archive/"*"/commits.bundle" && \
		"$bundle_heads" == *"refs/heads/feature/durable"* && \
		"$lost_state" == "work_lost" && "$lost_rc" -eq 1 ]]; then
		print_result "blocked handoff proves commit durability or reports work_lost" 0
	else
		print_result "blocked handoff proves commit durability or reports work_lost" 1 \
			"none=${none_state} pushed=${pushed_state} bundle=${bundle_state} heads='${bundle_heads}' lost=${lost_state} rc=${lost_rc}"
	fi
	unset -f git
	unset _WORKER_COMMIT_DURABILITY
	return 0
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

main() {
	setup
	trap teardown EXIT

	test_signal_killed_sigterm
	test_signal_killed_sigkill
	test_signal_killed_sighup
	test_clean_exit
	test_clean_exit_zero_sessions
	test_clean_exit_with_boot_session_only
	test_clean_exit_fresh_session_with_assistant_message
	test_clean_exit_fresh_session_with_assistant_part
	test_clean_exit_discarded_isolated_db_uses_snapshot
	test_nonzero_exit_uses_matching_positive_snapshot
	test_clean_retry_class_requires_typed_terminal_outcome
	test_exit_trap_terminal_accounting
	test_clean_exit_session_before_start
	test_clean_exit_continued_session_with_assistant_activity
	test_clean_exit_continued_session_placeholder_only
	test_clean_exit_continued_session_with_user_part_only
	test_signal_killed_with_zero_sessions
	test_crash_during_startup_empty_db
	test_crash_during_startup_no_db
	test_finalized_worker_profile
	test_crash_during_execution_session_in_db
	test_crash_during_startup_session_before_start
	test_crash_continued_session_with_part_activity
	test_classifier_failure_corrupt_db
	test_no_start_time_empty_db
	test_no_start_time_with_sessions
	test_exit_push_skips_canonical_and_default_branch
	test_exit_push_preserves_dirty_worktree
	test_exit_push_excludes_deferred_cleanup_marker
	test_exit_push_excludes_new_embedded_repository
	test_exit_push_ignores_marker_only_dirty_state
	test_secure_branch_commits_proves_durability

	printf '\n%d tests: %d passed, %d failed\n' \
		"$TESTS_RUN" "$TESTS_PASSED" "$TESTS_FAILED"

	if [[ "$TESTS_FAILED" -gt 0 ]]; then
		return 1
	fi
	return 0
}

main "$@"
