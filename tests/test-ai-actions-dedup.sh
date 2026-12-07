#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# shellcheck disable=SC2034,SC1090,SC2317,SC2329,SC2181
# SC2181: subshell test functions propagate the subshell exit status
#
# test-ai-actions-dedup.sh - sourced by test-ai-actions.sh (shares PASS/FAIL/TOTAL, pass/fail, REPO_DIR)
# Tests 11-22: CLI, target extraction, dedup, state hash, extraction, pipeline

# ─── Test 11: CLI help flag ────────────────────────────────────────
echo "Test 11: CLI --help flag"
_help_output=$(bash "$ACTIONS_SCRIPT" --help 2>/dev/null || true)
if printf '%s' "$_help_output" | grep -q "Usage:"; then
	pass "CLI --help shows usage"
else
	fail "CLI --help does not show usage (output: ${_help_output:0:80})"
fi

# ─── Test 12: Supervisor-helper.sh sources all modules ──────────────
echo "Test 12: supervisor-helper.sh sources ai-actions.sh"
if bash -u "$REPO_DIR/.agents/scripts/supervisor-helper.sh" help >/dev/null 2>&1; then
	pass "supervisor-helper.sh help runs with ai-actions.sh sourced"
else
	fail "supervisor-helper.sh help failed after ai-actions.sh addition"
	bash -u "$REPO_DIR/.agents/scripts/supervisor-helper.sh" help 2>&1 | head -5
fi

# ─── Test 13: _extract_action_target returns correct keys ───────────
echo "Test 13: Target extraction for dedup"

_test_target_extraction() {
	(
		BLUE='' GREEN='' YELLOW='' RED='' NC=''
		SUPERVISOR_DB="/tmp/test-$$.db"
		SUPERVISOR_LOG="/dev/null"
		SCRIPT_DIR="$REPO_DIR/.agents/scripts"
		REPO_PATH="$REPO_DIR"
		AI_ACTIONS_LOG_DIR="/tmp/test-ai-actions-logs-$$"
		db() { sqlite3 -cmd ".timeout 5000" "$@" 2>/dev/null || true; }
		log_info() { :; }
		log_success() { :; }
		log_warn() { :; }
		log_error() { :; }
		log_verbose() { :; }
		sql_escape() { printf '%s' "$1" | sed "s/'/''/g"; }
		detect_repo_slug() { echo "test/repo"; }
		commit_and_push_todo() { :; }
		find_task_issue_number() { echo ""; }
		build_ai_context() { echo "# test"; }
		run_ai_reasoning() { echo '[]'; }

		source "$ACTIONS_SCRIPT"

		local failures=0

		# Issue-based actions
		local target
		target=$(_extract_action_target '{"issue_number":1572}' "comment_on_issue")
		[[ "$target" == "issue:1572" ]] || {
			echo "FAIL: comment_on_issue target=$target"
			failures=$((failures + 1))
		}

		target=$(_extract_action_target '{"issue_number":42}' "flag_for_review")
		[[ "$target" == "issue:42" ]] || {
			echo "FAIL: flag_for_review target=$target"
			failures=$((failures + 1))
		}

		# Task-based actions
		target=$(_extract_action_target '{"task_id":"t1143"}' "adjust_priority")
		[[ "$target" == "task:t1143" ]] || {
			echo "FAIL: adjust_priority target=$target"
			failures=$((failures + 1))
		}

		# Title-based actions
		target=$(_extract_action_target '{"title":"Add retry logic"}' "create_task")
		[[ "$target" == "title:Add retry logic" ]] || {
			echo "FAIL: create_task target=$target"
			failures=$((failures + 1))
		}

		rm -rf "/tmp/test-ai-actions-logs-$$" "/tmp/test-$$.db"
		exit "$failures"
	)
	[[ $? -eq 0 ]] && return 0
	return 1
}

if _test_target_extraction 2>/dev/null; then
	pass "target extraction returns correct keys for all action types"
else
	fail "target extraction has errors"
fi

# ─── Test 14: Cycle-aware dedup with state hash (t1179) ─────────────
echo "Test 14: Cycle-aware dedup — state hash comparison"

_test_cycle_aware_dedup() {
	(
		BLUE='' GREEN='' YELLOW='' RED='' NC=''
		SUPERVISOR_DB="/tmp/test-cycle-dedup-$$.db"
		SUPERVISOR_LOG="/dev/null"
		SCRIPT_DIR="$REPO_DIR/.agents/scripts"
		REPO_PATH="$REPO_DIR"
		AI_ACTIONS_LOG_DIR="/tmp/test-ai-actions-logs-$$"
		AI_ACTION_DEDUP_WINDOW=5
		AI_ACTION_CYCLE_AWARE_DEDUP="true"
		mkdir -p "$AI_ACTIONS_LOG_DIR"
		db() { sqlite3 -cmd ".timeout 5000" "$@" 2>/dev/null || true; }
		log_info() { :; }
		log_success() { :; }
		log_warn() { :; }
		log_error() { :; }
		log_verbose() { :; }
		sql_escape() { printf '%s' "$1" | sed "s/'/''/g"; }
		detect_repo_slug() { echo "test/repo"; }
		commit_and_push_todo() { :; }
		find_task_issue_number() { echo ""; }
		build_ai_context() { echo "# test"; }
		run_ai_reasoning() { echo '[]'; }

		source "$ACTIONS_SCRIPT"

		local failures=0

		# Create the dedup table
		sqlite3 "$SUPERVISOR_DB" "
			CREATE TABLE IF NOT EXISTS action_dedup_log (
				id INTEGER PRIMARY KEY AUTOINCREMENT,
				cycle_id TEXT NOT NULL,
				action_type TEXT NOT NULL,
				target TEXT NOT NULL,
				status TEXT NOT NULL DEFAULT 'executed',
				state_hash TEXT DEFAULT '',
				created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%SZ','now'))
			);
		"

		# Record an action with state_hash "abc123"
		_record_action_dedup "cycle-001" "comment_on_issue" "issue:100" "executed" "abc123"

		# Same action, same state hash → should be duplicate (return 0)
		if ! _is_duplicate_action "comment_on_issue" "issue:100" "abc123"; then
			echo "FAIL: same state hash should be detected as duplicate"
			failures=$((failures + 1))
		fi

		# Same action, different state hash → should NOT be duplicate (return 1)
		if _is_duplicate_action "comment_on_issue" "issue:100" "def456"; then
			echo "FAIL: different state hash should allow action through"
			failures=$((failures + 1))
		fi

		# Different target → should NOT be duplicate
		if _is_duplicate_action "comment_on_issue" "issue:200" "abc123"; then
			echo "FAIL: different target should not be duplicate"
			failures=$((failures + 1))
		fi

		# Same action, "unknown" state hash → should fall back to basic dedup (duplicate)
		if ! _is_duplicate_action "comment_on_issue" "issue:100" "unknown"; then
			echo "FAIL: unknown state hash should fall back to basic dedup (suppress)"
			failures=$((failures + 1))
		fi

		# Same action, empty state hash → should fall back to basic dedup (duplicate)
		if ! _is_duplicate_action "comment_on_issue" "issue:100" ""; then
			echo "FAIL: empty state hash should fall back to basic dedup (suppress)"
			failures=$((failures + 1))
		fi

		rm -rf "/tmp/test-ai-actions-logs-$$" "$SUPERVISOR_DB"
		exit "$failures"
	)
	[[ $? -eq 0 ]] && return 0
	return 1
}

if _test_cycle_aware_dedup 2>/dev/null; then
	pass "cycle-aware dedup correctly compares state hashes"
else
	fail "cycle-aware dedup has errors"
fi

# ─── Test 15: Cycle-aware dedup disabled falls back to basic ────────
echo "Test 15: Cycle-aware dedup disabled — basic dedup only"

_test_cycle_aware_disabled() {
	(
		BLUE='' GREEN='' YELLOW='' RED='' NC=''
		SUPERVISOR_DB="/tmp/test-cycle-disabled-$$.db"
		SUPERVISOR_LOG="/dev/null"
		SCRIPT_DIR="$REPO_DIR/.agents/scripts"
		REPO_PATH="$REPO_DIR"
		AI_ACTIONS_LOG_DIR="/tmp/test-ai-actions-logs-$$"
		AI_ACTION_DEDUP_WINDOW=5
		AI_ACTION_CYCLE_AWARE_DEDUP="false"
		mkdir -p "$AI_ACTIONS_LOG_DIR"
		db() { sqlite3 -cmd ".timeout 5000" "$@" 2>/dev/null || true; }
		log_info() { :; }
		log_success() { :; }
		log_warn() { :; }
		log_error() { :; }
		log_verbose() { :; }
		sql_escape() { printf '%s' "$1" | sed "s/'/''/g"; }
		detect_repo_slug() { echo "test/repo"; }
		commit_and_push_todo() { :; }
		find_task_issue_number() { echo ""; }
		build_ai_context() { echo "# test"; }
		run_ai_reasoning() { echo '[]'; }

		source "$ACTIONS_SCRIPT"

		local failures=0

		# Create the dedup table
		sqlite3 "$SUPERVISOR_DB" "
			CREATE TABLE IF NOT EXISTS action_dedup_log (
				id INTEGER PRIMARY KEY AUTOINCREMENT,
				cycle_id TEXT NOT NULL,
				action_type TEXT NOT NULL,
				target TEXT NOT NULL,
				status TEXT NOT NULL DEFAULT 'executed',
				state_hash TEXT DEFAULT '',
				created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%SZ','now'))
			);
		"

		# Record an action with state_hash "abc123"
		_record_action_dedup "cycle-001" "comment_on_issue" "issue:100" "executed" "abc123"

		# With cycle-aware disabled, different state hash should STILL be duplicate
		if ! _is_duplicate_action "comment_on_issue" "issue:100" "def456"; then
			echo "FAIL: with cycle-aware disabled, different state hash should still be duplicate"
			failures=$((failures + 1))
		fi

		rm -rf "/tmp/test-ai-actions-logs-$$" "$SUPERVISOR_DB"
		exit "$failures"
	)
	[[ $? -eq 0 ]] && return 0
	return 1
}

if _test_cycle_aware_disabled 2>/dev/null; then
	pass "cycle-aware dedup disabled correctly falls back to basic dedup"
else
	fail "cycle-aware dedup disabled mode has errors"
fi

# ─── Test 16: _compute_target_state_hash for task targets ───────────
echo "Test 16: State hash computation for task targets"

_test_state_hash_task() {
	(
		BLUE='' GREEN='' YELLOW='' RED='' NC=''
		SUPERVISOR_DB="/tmp/test-hash-$$.db"
		SUPERVISOR_LOG="/dev/null"
		SCRIPT_DIR="$REPO_DIR/.agents/scripts"
		REPO_PATH="$REPO_DIR"
		AI_ACTIONS_LOG_DIR="/tmp/test-ai-actions-logs-$$"
		db() { sqlite3 -cmd ".timeout 5000" "$@" 2>/dev/null || true; }
		log_info() { :; }
		log_success() { :; }
		log_warn() { :; }
		log_error() { :; }
		log_verbose() { :; }
		sql_escape() { printf '%s' "$1" | sed "s/'/''/g"; }
		detect_repo_slug() { echo "test/repo"; }
		commit_and_push_todo() { :; }
		find_task_issue_number() { echo ""; }
		build_ai_context() { echo "# test"; }
		run_ai_reasoning() { echo '[]'; }

		source "$ACTIONS_SCRIPT"

		local failures=0

		# Test with a task that exists in TODO.md (use a known task ID)
		# The hash should be non-empty and deterministic
		local hash1 hash2
		hash1=$(_compute_target_state_hash "task:t1179" "$REPO_DIR" "")
		hash2=$(_compute_target_state_hash "task:t1179" "$REPO_DIR" "")

		if [[ -z "$hash1" ]]; then
			echo "FAIL: state hash for existing task should not be empty"
			failures=$((failures + 1))
		fi

		if [[ "$hash1" != "$hash2" ]]; then
			echo "FAIL: state hash should be deterministic ($hash1 != $hash2)"
			failures=$((failures + 1))
		fi

		# Test with a non-existent task — should return "unknown"
		local hash_missing
		hash_missing=$(_compute_target_state_hash "task:t99999" "$REPO_DIR" "")
		if [[ "$hash_missing" != "unknown" ]]; then
			echo "FAIL: non-existent task should return 'unknown', got '$hash_missing'"
			failures=$((failures + 1))
		fi

		# Test title target — should check TODO.md for existence
		local hash_title
		hash_title=$(_compute_target_state_hash "title:Add cycle-aware dedup" "$REPO_DIR" "")
		if [[ -z "$hash_title" || "$hash_title" == "unknown" ]]; then
			echo "FAIL: title target should compute a hash, got '$hash_title'"
			failures=$((failures + 1))
		fi

		rm -rf "/tmp/test-ai-actions-logs-$$" "$SUPERVISOR_DB"
		exit "$failures"
	)
	[[ $? -eq 0 ]] && return 0
	return 1
}

if _test_state_hash_task 2>/dev/null; then
	pass "state hash computation works for task and title targets"
else
	fail "state hash computation has errors"
fi

# ─── Test 17: _record_action_dedup stores state_hash ────────────────
echo "Test 17: Dedup record stores state_hash"

_test_record_state_hash() {
	(
		BLUE='' GREEN='' YELLOW='' RED='' NC=''
		SUPERVISOR_DB="/tmp/test-record-hash-$$.db"
		SUPERVISOR_LOG="/dev/null"
		SCRIPT_DIR="$REPO_DIR/.agents/scripts"
		REPO_PATH="$REPO_DIR"
		AI_ACTIONS_LOG_DIR="/tmp/test-ai-actions-logs-$$"
		db() { sqlite3 -cmd ".timeout 5000" "$@" 2>/dev/null || true; }
		log_info() { :; }
		log_success() { :; }
		log_warn() { :; }
		log_error() { :; }
		log_verbose() { :; }
		sql_escape() { printf '%s' "$1" | sed "s/'/''/g"; }
		detect_repo_slug() { echo "test/repo"; }
		commit_and_push_todo() { :; }
		find_task_issue_number() { echo ""; }
		build_ai_context() { echo "# test"; }
		run_ai_reasoning() { echo '[]'; }

		source "$ACTIONS_SCRIPT"

		local failures=0

		# Create the dedup table with state_hash column
		sqlite3 "$SUPERVISOR_DB" "
			CREATE TABLE IF NOT EXISTS action_dedup_log (
				id INTEGER PRIMARY KEY AUTOINCREMENT,
				cycle_id TEXT NOT NULL,
				action_type TEXT NOT NULL,
				target TEXT NOT NULL,
				status TEXT NOT NULL DEFAULT 'executed',
				state_hash TEXT DEFAULT '',
				created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%SZ','now'))
			);
		"

		# Record with state hash
		_record_action_dedup "cycle-test" "comment_on_issue" "issue:42" "executed" "hash123abc"

		# Verify it was stored
		local stored_hash
		stored_hash=$(sqlite3 "$SUPERVISOR_DB" "SELECT state_hash FROM action_dedup_log WHERE target='issue:42' LIMIT 1;")
		if [[ "$stored_hash" != "hash123abc" ]]; then
			echo "FAIL: stored state_hash should be 'hash123abc', got '$stored_hash'"
			failures=$((failures + 1))
		fi

		# Record without state hash (backward compat)
		_record_action_dedup "cycle-test2" "create_task" "title:Test" "executed"
		local stored_empty
		stored_empty=$(sqlite3 "$SUPERVISOR_DB" "SELECT state_hash FROM action_dedup_log WHERE target='title:Test' LIMIT 1;")
		if [[ "$stored_empty" != "" ]]; then
			echo "FAIL: missing state_hash should store empty string, got '$stored_empty'"
			failures=$((failures + 1))
		fi

		rm -rf "/tmp/test-ai-actions-logs-$$" "$SUPERVISOR_DB"
		exit "$failures"
	)
	[[ $? -eq 0 ]] && return 0
	return 1
}

if _test_record_state_hash 2>/dev/null; then
	pass "dedup record correctly stores state_hash"
else
	fail "dedup record state_hash storage has errors"
fi

# ─── Test 18: extract_action_plan edge cases (t1201) ────────────────
echo "Test 18: extract_action_plan — markdown fence stripping and fallback parsing"

_test_extract_action_plan() {
	(
		BLUE='' GREEN='' YELLOW='' RED='' NC=''
		SUPERVISOR_DB="/tmp/test-extract-$$.db"
		SUPERVISOR_LOG="/dev/null"
		SCRIPT_DIR="$REPO_DIR/.agents/scripts"
		REPO_PATH="$REPO_DIR"
		AI_ACTIONS_LOG_DIR="/tmp/test-ai-actions-logs-$$"
		db() { sqlite3 -cmd ".timeout 5000" "$@" 2>/dev/null || true; }
		log_info() { :; }
		log_success() { :; }
		log_warn() { :; }
		log_error() { :; }
		log_verbose() { :; }
		sql_escape() { printf '%s' "$1" | sed "s/'/''/g"; }
		detect_repo_slug() { echo "test/repo"; }
		commit_and_push_todo() { :; }
		find_task_issue_number() { echo ""; }
		build_ai_context() { echo "# test"; }
		run_ai_reasoning() { echo '[]'; }

		# extract_action_plan is defined in ai-reason.sh — source it for this test
		# shellcheck source=../.agents/scripts/supervisor/ai-reason.sh
		source "$REPO_DIR/.agents/scripts/supervisor/ai-reason.sh"

		source "$ACTIONS_SCRIPT"

		local failures=0

		# Empty response
		local result
		result=$(extract_action_plan "")
		if [[ -n "$result" ]]; then
			echo "FAIL: empty response should return empty string, got: $result"
			failures=$((failures + 1))
		fi

		# Whitespace-only response
		result=$(extract_action_plan "   
	")
		if [[ -n "$result" ]]; then
			echo "FAIL: whitespace-only response should return empty string, got: $result"
			failures=$((failures + 1))
		fi

		# Pure JSON array (no fencing)
		result=$(extract_action_plan '[{"type":"comment_on_issue","issue_number":1,"body":"test","reasoning":"r"}]')
		if [[ -z "$result" ]]; then
			echo "FAIL: pure JSON array should be parsed successfully"
			failures=$((failures + 1))
		fi

		# Markdown-fenced JSON (```json ... ```)
		result=$(extract_action_plan '```json
[{"type":"comment_on_issue","issue_number":1,"body":"test","reasoning":"r"}]
```')
		if [[ -z "$result" ]]; then
			echo "FAIL: markdown-fenced JSON should be extracted and parsed"
			failures=$((failures + 1))
		fi

		# Non-JSON response (preamble text)
		result=$(extract_action_plan "Here is my analysis of the project state...")
		if [[ -n "$result" ]]; then
			echo "FAIL: non-JSON response should return empty string, got: $result"
			failures=$((failures + 1))
		fi

		# Empty array (valid — model has no actions)
		result=$(extract_action_plan '[]')
		if [[ "$result" != "[]" ]]; then
			echo "FAIL: empty array should parse to '[]', got: $result"
			failures=$((failures + 1))
		fi

		# Array embedded in preamble text
		result=$(extract_action_plan 'Here is my action plan:
[{"type":"comment_on_issue","issue_number":1,"body":"test","reasoning":"r"}]
That is all.')
		if [[ -z "$result" ]]; then
			echo "FAIL: array embedded in text should be extracted via bracket fallback"
			failures=$((failures + 1))
		fi

		rm -rf "/tmp/test-ai-actions-logs-$$" "$SUPERVISOR_DB"
		exit "$failures"
	)
	[[ $? -eq 0 ]] && return 0
	return 1
}

if _test_extract_action_plan 2>/dev/null; then
	pass "extract_action_plan handles empty, whitespace, fenced, and embedded JSON"
else
	fail "extract_action_plan edge case handling has errors"
fi

# ─── Test 19: adjust_priority new_priority validation (t1126, t1201) ─
echo "Test 19: adjust_priority — new_priority required and validated"

_test_adjust_priority_validation() {
	(
		BLUE='' GREEN='' YELLOW='' RED='' NC=''
		SUPERVISOR_DB="/tmp/test-adj-$$.db"
		SUPERVISOR_LOG="/dev/null"
		SCRIPT_DIR="$REPO_DIR/.agents/scripts"
		REPO_PATH="$REPO_DIR"
		AI_ACTIONS_LOG_DIR="/tmp/test-ai-actions-logs-$$"
		db() { sqlite3 -cmd ".timeout 5000" "$@" 2>/dev/null || true; }
		log_info() { :; }
		log_success() { :; }
		log_warn() { :; }
		log_error() { :; }
		log_verbose() { :; }
		sql_escape() { printf '%s' "$1" | sed "s/'/''/g"; }
		detect_repo_slug() { echo "test/repo"; }
		commit_and_push_todo() { :; }
		find_task_issue_number() { echo ""; }
		build_ai_context() { echo "# test"; }
		run_ai_reasoning() { echo '[]'; }

		source "$ACTIONS_SCRIPT"

		local failures=0

		# Valid values must be accepted
		for prio in high medium low critical; do
			local result
			result=$(validate_action_fields "{\"type\":\"adjust_priority\",\"task_id\":\"t100\",\"new_priority\":\"$prio\"}" "adjust_priority")
			if [[ -n "$result" ]]; then
				echo "FAIL: new_priority='$prio' should be valid, got: $result"
				failures=$((failures + 1))
			fi
		done

		# Invalid values must be rejected
		for prio in urgent URGENT "very high" "1" ""; do
			local result
			result=$(validate_action_fields "{\"type\":\"adjust_priority\",\"task_id\":\"t100\",\"new_priority\":\"$prio\"}" "adjust_priority")
			# Empty string is treated as absent (no new_priority field) — that's OK
			if [[ "$prio" == "" ]]; then
				continue
			fi
			if [[ -z "$result" ]]; then
				echo "FAIL: new_priority='$prio' should be invalid but was accepted"
				failures=$((failures + 1))
			fi
		done

		# Missing new_priority is OK (executor infers from reasoning)
		local result
		result=$(validate_action_fields '{"type":"adjust_priority","task_id":"t100"}' "adjust_priority")
		if [[ -n "$result" ]]; then
			echo "FAIL: missing new_priority should be accepted (executor infers), got: $result"
			failures=$((failures + 1))
		fi

		# Invalid: missing task_id
		result=$(validate_action_fields '{"type":"adjust_priority","new_priority":"high"}' "adjust_priority")
		if [[ -z "$result" ]]; then
			echo "FAIL: adjust_priority without task_id should be rejected"
			failures=$((failures + 1))
		fi

		rm -rf "/tmp/test-ai-actions-logs-$$" "$SUPERVISOR_DB"
		exit "$failures"
	)
	[[ $? -eq 0 ]] && return 0
	return 1
}

if _test_adjust_priority_validation 2>/dev/null; then
	pass "adjust_priority new_priority validation accepts valid values and rejects invalid ones"
else
	fail "adjust_priority new_priority validation has errors"
fi

# ─── Test 20: Pipeline handles empty model response (t1204) ─────────
echo "Test 20: Pipeline — empty model response returns rc=0 with empty actions"

_test_pipeline_empty_response() {
	(
		set +e
		BLUE='' GREEN='' YELLOW='' RED='' NC=''
		SUPERVISOR_DB="/tmp/test-pipeline-empty-$$.db"
		SUPERVISOR_LOG="/dev/null"
		SCRIPT_DIR="$REPO_DIR/.agents/scripts"
		REPO_PATH="$REPO_DIR"
		AI_ACTIONS_LOG_DIR="/tmp/test-ai-actions-logs-$$"
		mkdir -p "$AI_ACTIONS_LOG_DIR"
		db() { sqlite3 -cmd ".timeout 5000" "$@" 2>/dev/null || true; }
		log_info() { :; }
		log_success() { :; }
		log_warn() { :; }
		log_error() { :; }
		log_verbose() { :; }
		sql_escape() { printf '%s' "$1" | sed "s/'/''/g"; }
		detect_repo_slug() { echo "test/repo"; }
		commit_and_push_todo() { :; }
		find_task_issue_number() { echo ""; }
		build_ai_context() { echo "# test"; }

		# Stub run_ai_reasoning to simulate empty model response (the failure mode
		# observed in the 8 consecutive rc=1 failures on Feb 18: 'expected array, got ')
		run_ai_reasoning() {
			echo ""
			return 0
		}
		export -f run_ai_reasoning

		source "$ACTIONS_SCRIPT"

		local result rc
		result=$(run_ai_actions_pipeline "$REPO_DIR" "dry-run" 2>/dev/null)
		rc=$?

		local failures=0

		# rc must be 0 — empty response is not a hard error (t1187, t1197)
		if [[ $rc -ne 0 ]]; then
			echo "FAIL: empty model response should return rc=0, got rc=$rc"
			failures=$((failures + 1))
		fi

		# Result must be valid JSON with executed=0
		local executed
		executed=$(printf '%s' "$result" | jq -r '.executed // "MISSING"' 2>/dev/null || echo "PARSE_ERROR")
		if [[ "$executed" != "0" ]]; then
			echo "FAIL: empty response should produce executed=0, got executed=$executed (result=$result)"
			failures=$((failures + 1))
		fi

		# Actions array must be empty
		local action_count
		action_count=$(printf '%s' "$result" | jq '.actions | length' 2>/dev/null || echo -1)
		if [[ "$action_count" != "0" ]]; then
			echo "FAIL: empty response should produce 0 actions, got $action_count"
			failures=$((failures + 1))
		fi

		rm -rf "/tmp/test-ai-actions-logs-$$" "$SUPERVISOR_DB"
		exit "$failures"
	)
	[[ $? -eq 0 ]] && return 0
	return 1
}

if _test_pipeline_empty_response 2>/dev/null; then
	pass "pipeline: empty model response returns rc=0 with empty actions (t1204)"
else
	fail "pipeline: empty model response handling broken (t1204)"
fi

# ─── Test 21: Pipeline handles malformed JSON response (t1204) ───────
echo "Test 21: Pipeline — malformed JSON response returns rc=0 with empty actions"

_test_pipeline_malformed_json() {
	(
		set +e
		BLUE='' GREEN='' YELLOW='' RED='' NC=''
		SUPERVISOR_DB="/tmp/test-pipeline-malformed-$$.db"
		SUPERVISOR_LOG="/dev/null"
		SCRIPT_DIR="$REPO_DIR/.agents/scripts"
		REPO_PATH="$REPO_DIR"
		AI_ACTIONS_LOG_DIR="/tmp/test-ai-actions-logs-$$"
		mkdir -p "$AI_ACTIONS_LOG_DIR"
		db() { sqlite3 -cmd ".timeout 5000" "$@" 2>/dev/null || true; }
		log_info() { :; }
		log_success() { :; }
		log_warn() { :; }
		log_error() { :; }
		log_verbose() { :; }
		sql_escape() { printf '%s' "$1" | sed "s/'/''/g"; }
		detect_repo_slug() { echo "test/repo"; }
		commit_and_push_todo() { :; }
		find_task_issue_number() { echo ""; }
		build_ai_context() { echo "# test"; }

		# Stub run_ai_reasoning to simulate malformed/non-JSON model response
		# (the exact failure mode: model returns prose instead of JSON array)
		run_ai_reasoning() {
			echo "I cannot provide a JSON response at this time. The system is experiencing issues."
			return 0
		}
		export -f run_ai_reasoning

		source "$ACTIONS_SCRIPT"

		local result rc
		result=$(run_ai_actions_pipeline "$REPO_DIR" "dry-run" 2>/dev/null)
		rc=$?

		local failures=0

		# rc must be 0 — non-JSON response is treated as empty plan, not hard error (t1189, t1197)
		if [[ $rc -ne 0 ]]; then
			echo "FAIL: malformed JSON response should return rc=0, got rc=$rc"
			failures=$((failures + 1))
		fi

		# Result must be valid JSON with executed=0
		local executed
		executed=$(printf '%s' "$result" | jq -r '.executed // "MISSING"' 2>/dev/null || echo "PARSE_ERROR")
		if [[ "$executed" != "0" ]]; then
			echo "FAIL: malformed JSON should produce executed=0, got executed=$executed (result=$result)"
			failures=$((failures + 1))
		fi

		# Actions array must be empty
		local action_count
		action_count=$(printf '%s' "$result" | jq '.actions | length' 2>/dev/null || echo -1)
		if [[ "$action_count" != "0" ]]; then
			echo "FAIL: malformed JSON should produce 0 actions, got $action_count"
			failures=$((failures + 1))
		fi

		rm -rf "/tmp/test-ai-actions-logs-$$" "$SUPERVISOR_DB"
		exit "$failures"
	)
	[[ $? -eq 0 ]] && return 0
	return 1
}

if _test_pipeline_malformed_json 2>/dev/null; then
	pass "pipeline: malformed JSON response returns rc=0 with empty actions (t1204)"
else
	fail "pipeline: malformed JSON response handling broken (t1204)"
fi

# ─── Test 22: Pipeline handles valid empty-actions response (t1204) ──
echo "Test 22: Pipeline — valid empty-actions response '[]' passes through cleanly"

_test_pipeline_valid_empty_array() {
	(
		set +e
		BLUE='' GREEN='' YELLOW='' RED='' NC=''
		SUPERVISOR_DB="/tmp/test-pipeline-empty-array-$$.db"
		SUPERVISOR_LOG="/dev/null"
		SCRIPT_DIR="$REPO_DIR/.agents/scripts"
		REPO_PATH="$REPO_DIR"
		AI_ACTIONS_LOG_DIR="/tmp/test-ai-actions-logs-$$"
		mkdir -p "$AI_ACTIONS_LOG_DIR"
		db() { sqlite3 -cmd ".timeout 5000" "$@" 2>/dev/null || true; }
		log_info() { :; }
		log_success() { :; }
		log_warn() { :; }
		log_error() { :; }
		log_verbose() { :; }
		sql_escape() { printf '%s' "$1" | sed "s/'/''/g"; }
		detect_repo_slug() { echo "test/repo"; }
		commit_and_push_todo() { :; }
		find_task_issue_number() { echo ""; }
		build_ai_context() { echo "# test"; }

		# Stub run_ai_reasoning to return a valid empty JSON array
		# (the correct model response when no actions are needed)
		run_ai_reasoning() {
			echo "[]"
			return 0
		}
		export -f run_ai_reasoning

		source "$ACTIONS_SCRIPT"

		local result rc
		result=$(run_ai_actions_pipeline "$REPO_DIR" "dry-run" 2>/dev/null)
		rc=$?

		local failures=0

		# rc must be 0
		if [[ $rc -ne 0 ]]; then
			echo "FAIL: valid empty-actions response should return rc=0, got rc=$rc"
			failures=$((failures + 1))
		fi

		# Result must be valid JSON
		if ! printf '%s' "$result" | jq . >/dev/null 2>&1; then
			echo "FAIL: result is not valid JSON: $result"
			failures=$((failures + 1))
		fi

		# executed must be 0 (no actions to execute)
		local executed
		executed=$(printf '%s' "$result" | jq -r '.executed // "MISSING"' 2>/dev/null || echo "PARSE_ERROR")
		if [[ "$executed" != "0" ]]; then
			echo "FAIL: empty-actions response should produce executed=0, got executed=$executed"
			failures=$((failures + 1))
		fi

		# failed must be 0
		local failed
		failed=$(printf '%s' "$result" | jq -r '.failed // "MISSING"' 2>/dev/null || echo "PARSE_ERROR")
		if [[ "$failed" != "0" ]]; then
			echo "FAIL: empty-actions response should produce failed=0, got failed=$failed"
			failures=$((failures + 1))
		fi

		# actions array must exist and be empty
		local action_count
		action_count=$(printf '%s' "$result" | jq '.actions | length' 2>/dev/null || echo -1)
		if [[ "$action_count" != "0" ]]; then
			echo "FAIL: empty-actions response should produce 0 actions, got $action_count"
			failures=$((failures + 1))
		fi

		rm -rf "/tmp/test-ai-actions-logs-$$" "$SUPERVISOR_DB"
		exit "$failures"
	)
	[[ $? -eq 0 ]] && return 0
	return 1
}

if _test_pipeline_valid_empty_array 2>/dev/null; then
	pass "pipeline: valid empty-actions '[]' response passes through cleanly (t1204)"
else
	fail "pipeline: valid empty-actions '[]' response handling broken (t1204)"
fi

