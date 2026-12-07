#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# shellcheck disable=SC2034,SC1090,SC2030,SC2031,SC2317,SC2329
#
# AI Supervisor e2e: Sections 8-11 (live repo, CLI, supervisor integration, error handling)
# Sourced by tests/test-ai-supervisor-e2e.sh; shares its PASS/FAIL state and helpers.

# ─── Section 8: Integration Test Against Live Repo ──────────────────
echo "--- Section 8: Integration Test Against Live Repo ---"

if [[ "$LIVE_MODE" == "true" ]]; then
	# Test 8.1: Context builder works with real GitHub data
	echo "Test 8.1: Context builder with real GitHub data"
	_test_live_context() {
		(
			BLUE='' GREEN='' YELLOW='' RED='' NC=''
			SUPERVISOR_DB="$TEST_TMP/db/test-live.db"
			SUPERVISOR_LOG="/dev/null"
			SCRIPT_DIR="$SCRIPTS_DIR"
			REPO_PATH="$REPO_DIR"

			sqlite3 "$SUPERVISOR_DB" "
				CREATE TABLE IF NOT EXISTS tasks (
					id TEXT PRIMARY KEY, status TEXT, description TEXT,
					batch_id TEXT, repo TEXT, pr_url TEXT, error TEXT,
					retries INTEGER DEFAULT 0, updated_at TEXT DEFAULT (datetime('now'))
				);
				CREATE TABLE IF NOT EXISTS state_log (
					id INTEGER PRIMARY KEY AUTOINCREMENT,
					task_id TEXT, from_state TEXT, to_state TEXT,
					reason TEXT, timestamp TEXT DEFAULT (datetime('now'))
				);
			"

			source "$SUPERVISOR_DIR/_common.sh"
			source "$SUPERVISOR_DIR/ai-context.sh"

			local context
			context=$(build_ai_context "$REPO_DIR" "quick" 2>/dev/null)
			local rc=$?

			if [[ $rc -ne 0 ]]; then
				echo "FAIL: live context build failed with rc=$rc"
				exit 1
			fi

			# Should have real issue data
			if printf '%s' "$context" | grep -q "Open GitHub Issues" 2>/dev/null; then
				# Verify it has actual issue rows (not just the header)
				local has_issues
				has_issues=$(printf '%s' "$context" | grep -c "^| #" || echo 0)
				if [[ "$has_issues" -gt 0 ]]; then
					exit 0
				fi
			fi

			# Even if no issues, the section header should exist
			if printf '%s' "$context" | grep -q "No open issues" 2>/dev/null; then
				exit 0
			fi

			echo "FAIL: live context missing issue data"
			exit 1
		)
	}

	if command -v gh &>/dev/null && gh auth status &>/dev/null 2>&1; then
		if _test_live_context 2>/dev/null; then
			pass "context builder works with real GitHub data"
		else
			fail "context builder failed with real GitHub data"
		fi
	else
		skip "gh CLI not authenticated — skipping live context test"
	fi

	# Test 8.2: has_actionable_work() against live repo
	echo "Test 8.2: has_actionable_work() against live repo"
	_test_live_actionable() {
		(
			BLUE='' GREEN='' YELLOW='' RED='' NC=''
			SUPERVISOR_DB="$TEST_TMP/db/test-live-actionable.db"
			SUPERVISOR_LOG="/dev/null"
			SCRIPT_DIR="$SCRIPTS_DIR"
			REPO_PATH="$REPO_DIR"
			SUPERVISOR_VERBOSE="true"

			sqlite3 "$SUPERVISOR_DB" "
				CREATE TABLE IF NOT EXISTS tasks (
					id TEXT PRIMARY KEY, status TEXT, description TEXT,
					batch_id TEXT, repo TEXT, pr_url TEXT, error TEXT,
					retries INTEGER DEFAULT 0, updated_at TEXT DEFAULT (datetime('now'))
				);
				CREATE TABLE IF NOT EXISTS state_log (
					id INTEGER PRIMARY KEY AUTOINCREMENT,
					task_id TEXT, from_state TEXT, to_state TEXT,
					reason TEXT, timestamp TEXT DEFAULT (datetime('now'))
				);
			"

			source "$SUPERVISOR_DIR/_common.sh"
			source "$SUPERVISOR_DIR/ai-reason.sh"

			# This should work against the real repo — either finding work or not
			has_actionable_work "$REPO_DIR" 2>/dev/null
			local rc=$?

			# rc=0 means actionable work found, rc=1 means nothing to do
			# Both are valid outcomes — we just verify it doesn't crash
			if [[ $rc -ne 0 && $rc -ne 1 ]]; then
				echo "FAIL: unexpected return code $rc"
				exit 1
			fi

			exit 0
		)
	}

	if command -v gh &>/dev/null && gh auth status &>/dev/null 2>&1; then
		if _test_live_actionable 2>/dev/null; then
			pass "has_actionable_work() runs successfully against live repo"
		else
			fail "has_actionable_work() crashed against live repo"
		fi
	else
		skip "gh CLI not authenticated — skipping live actionable test"
	fi

	# Test 8.3: Full dry-run pipeline against live repo
	echo "Test 8.3: Full dry-run pipeline against live repo"
	_test_live_dry_run() {
		(
			BLUE='' GREEN='' YELLOW='' RED='' NC=''
			SUPERVISOR_DB="$TEST_TMP/db/test-live-dryrun.db"
			SUPERVISOR_LOG="/dev/null"
			SCRIPT_DIR="$SCRIPTS_DIR"
			REPO_PATH="$REPO_DIR"
			AI_REASON_LOG_DIR="$TEST_TMP/logs/live-dryrun"

			sqlite3 "$SUPERVISOR_DB" "
				CREATE TABLE IF NOT EXISTS tasks (
					id TEXT PRIMARY KEY, status TEXT, description TEXT,
					batch_id TEXT, repo TEXT, pr_url TEXT, error TEXT,
					retries INTEGER DEFAULT 0, updated_at TEXT DEFAULT (datetime('now'))
				);
				CREATE TABLE IF NOT EXISTS state_log (
					id INTEGER PRIMARY KEY AUTOINCREMENT,
					task_id TEXT, from_state TEXT, to_state TEXT,
					reason TEXT, timestamp TEXT DEFAULT (datetime('now'))
				);
			"

			source "$SUPERVISOR_DIR/_common.sh"
			source "$SUPERVISOR_DIR/ai-context.sh"
			source "$SUPERVISOR_DIR/ai-reason.sh"

			resolve_ai_cli() {
				echo "test-cli"
				return 0
			}
			resolve_model() {
				echo "test/model"
				return 0
			}

			local result
			result=$(run_ai_reasoning "$REPO_DIR" "dry-run" 2>/dev/null)
			local rc=$?

			if [[ $rc -ne 0 ]]; then
				echo "FAIL: live dry-run failed with rc=$rc"
				exit 1
			fi

			# Verify the log was created with real data
			local log_file
			log_file=$(find "$TEST_TMP/logs/live-dryrun" -name "reason-*.md" 2>/dev/null | head -1)

			if [[ -z "$log_file" ]]; then
				echo "FAIL: no reasoning log created"
				exit 1
			fi

			# Log should contain real TODO.md data
			if ! grep -q "TODO.md State" "$log_file" 2>/dev/null; then
				echo "FAIL: log missing TODO.md state from live repo"
				exit 1
			fi

			exit 0
		)
	}

	if _test_live_dry_run 2>/dev/null; then
		pass "full dry-run pipeline works against live repo"
	else
		fail "full dry-run pipeline failed against live repo"
	fi
else
	skip "Live context test (use --live flag)"
	skip "Live actionable work test (use --live flag)"
	skip "Live dry-run pipeline test (use --live flag)"
fi

echo ""

# ─── Section 9: CLI Interface Tests ────────────────────────────────
echo "--- Section 9: CLI Interface Tests ---"

# Test 9.1: ai-context.sh --help
echo "Test 9.1: ai-context.sh --help"
_ctx_help=$(bash "$SUPERVISOR_DIR/ai-context.sh" --help 2>&1 || true)
if printf '%s' "$_ctx_help" | grep -q "Usage:"; then
	pass "ai-context.sh --help shows usage"
else
	fail "ai-context.sh --help broken (output: ${_ctx_help:0:80})"
fi

# Test 9.2: ai-reason.sh --help
echo "Test 9.2: ai-reason.sh --help"
_rsn_help=$(bash "$SUPERVISOR_DIR/ai-reason.sh" --help 2>&1 || true)
if printf '%s' "$_rsn_help" | grep -q "Usage:"; then
	pass "ai-reason.sh --help shows usage"
else
	fail "ai-reason.sh --help broken"
fi

# Test 9.3: ai-actions.sh --help
echo "Test 9.3: ai-actions.sh --help"
_act_help=$(bash "$SUPERVISOR_DIR/ai-actions.sh" --help 2>&1 || true)
if printf '%s' "$_act_help" | grep -q "Usage:"; then
	pass "ai-actions.sh --help shows usage"
else
	fail "ai-actions.sh --help broken"
fi

# Test 9.4: ai-actions.sh requires --plan or pipeline subcommand
echo "Test 9.4: ai-actions.sh requires --plan or pipeline"
_actions_output=$(bash "$SUPERVISOR_DIR/ai-actions.sh" 2>&1 || true)
if printf '%s' "$_actions_output" | grep -q "plan"; then
	pass "ai-actions.sh shows error when no --plan provided"
else
	fail "ai-actions.sh missing required arg validation"
fi

echo ""

# ─── Section 10: Supervisor Integration ─────────────────────────────
echo "--- Section 10: Supervisor Integration ---"

# Test 10.1: supervisor-helper.sh sources all AI modules
echo "Test 10.1: supervisor-helper.sh sources AI modules"
if bash -u "$SCRIPTS_DIR/supervisor-helper.sh" help >/dev/null 2>&1; then
	pass "supervisor-helper.sh help runs with AI modules sourced"
else
	fail "supervisor-helper.sh help failed"
	bash -u "$SCRIPTS_DIR/supervisor-helper.sh" help 2>&1 | head -5
fi

# Test 10.2: supervisor-helper.sh has ai-status command
echo "Test 10.2: supervisor-helper.sh has ai-status command"
_help_output=$(bash "$SCRIPTS_DIR/supervisor-helper.sh" help 2>/dev/null || true)
if printf '%s' "$_help_output" | grep -qi "ai-status\|ai_status\|ai.status"; then
	pass "supervisor-helper.sh help mentions ai-status command"
else
	skip "ai-status command not yet in help output (may be in t1085.5 PR)"
fi

echo ""

# ─── Section 11: Error Handling ─────────────────────────────────────
echo "--- Section 11: Error Handling ---"

# Test 11.1: Actions handle missing repo slug gracefully
echo "Test 11.1: Actions handle missing repo slug"
_test_missing_repo_slug() {
	(
		BLUE='' GREEN='' YELLOW='' RED='' NC=''
		SUPERVISOR_DB="$TEST_TMP/db/test-no-slug.db"
		SUPERVISOR_LOG="/dev/null"
		SCRIPT_DIR="$SCRIPTS_DIR"
		REPO_PATH="$REPO_DIR"
		AI_ACTIONS_LOG_DIR="$TEST_TMP/logs/no-slug"

		sqlite3 "$SUPERVISOR_DB" "
			CREATE TABLE IF NOT EXISTS tasks (
				id TEXT PRIMARY KEY, status TEXT, description TEXT,
				batch_id TEXT, repo TEXT, pr_url TEXT, error TEXT,
				retries INTEGER DEFAULT 0, updated_at TEXT DEFAULT (datetime('now'))
			);
			CREATE TABLE IF NOT EXISTS state_log (
				id INTEGER PRIMARY KEY AUTOINCREMENT,
				task_id TEXT, from_state TEXT, to_state TEXT,
				reason TEXT, timestamp TEXT DEFAULT (datetime('now'))
			);
		"

		source "$SUPERVISOR_DIR/_common.sh"
		source "$SUPERVISOR_DIR/ai-actions.sh"

		# Return empty slug to simulate missing remote
		detect_repo_slug() {
			echo ""
			return 0
		}
		commit_and_push_todo() { return 0; }
		find_task_issue_number() {
			echo ""
			return 0
		}

		# comment_on_issue requires repo slug — should fail gracefully
		local plan='[{"type":"comment_on_issue","issue_number":1,"body":"test","reasoning":"test"}]'
		local result
		result=$(execute_action_plan "$plan" "$REPO_DIR" "execute" 2>/dev/null)

		# Should have 1 failed action
		local failed
		failed=$(printf '%s' "$result" | jq -r '.failed' 2>/dev/null)
		if [[ "$failed" != "1" ]]; then
			echo "FAIL: expected 1 failed, got: $failed"
			exit 1
		fi

		exit 0
	)
}

if _test_missing_repo_slug 2>/dev/null; then
	pass "actions handle missing repo slug gracefully"
else
	fail "missing repo slug handling broken"
fi

# Test 11.2: Actions handle missing gh CLI
echo "Test 11.2: Actions handle missing gh CLI"
_test_missing_gh() {
	(
		BLUE='' GREEN='' YELLOW='' RED='' NC=''
		SUPERVISOR_DB="$TEST_TMP/db/test-no-gh.db"
		SUPERVISOR_LOG="/dev/null"
		SCRIPT_DIR="$SCRIPTS_DIR"
		REPO_PATH="$REPO_DIR"
		AI_ACTIONS_LOG_DIR="$TEST_TMP/logs/no-gh"

		sqlite3 "$SUPERVISOR_DB" "
			CREATE TABLE IF NOT EXISTS tasks (
				id TEXT PRIMARY KEY, status TEXT, description TEXT,
				batch_id TEXT, repo TEXT, pr_url TEXT, error TEXT,
				retries INTEGER DEFAULT 0, updated_at TEXT DEFAULT (datetime('now'))
			);
			CREATE TABLE IF NOT EXISTS state_log (
				id INTEGER PRIMARY KEY AUTOINCREMENT,
				task_id TEXT, from_state TEXT, to_state TEXT,
				reason TEXT, timestamp TEXT DEFAULT (datetime('now'))
			);
		"

		source "$SUPERVISOR_DIR/_common.sh"
		source "$SUPERVISOR_DIR/ai-actions.sh"

		detect_repo_slug() {
			echo "test/repo"
			return 0
		}
		commit_and_push_todo() { return 0; }
		find_task_issue_number() {
			echo ""
			return 0
		}

		# Create a mock PATH with no gh command
		local no_gh_dir="$TEST_TMP/no-gh-bin"
		mkdir -p "$no_gh_dir"
		# Only provide essential commands (sqlite3, jq, etc.)
		for cmd in sqlite3 jq date wc tr sed grep head cut mktemp mv tail printf bash; do
			local cmd_path
			cmd_path=$(command -v "$cmd" 2>/dev/null || true)
			[[ -n "$cmd_path" ]] && ln -sf "$cmd_path" "$no_gh_dir/$cmd" 2>/dev/null || true
		done

		local result
		result=$(PATH="$no_gh_dir" execute_action_plan \
			'[{"type":"comment_on_issue","issue_number":1,"body":"test","reasoning":"test"}]' \
			"$REPO_DIR" "execute" 2>/dev/null)

		# Should fail gracefully (gh not found)
		local failed
		failed=$(printf '%s' "$result" | jq -r '.failed' 2>/dev/null)
		if [[ "$failed" != "1" ]]; then
			echo "FAIL: expected 1 failed when gh missing, got failed=$failed"
			exit 1
		fi

		exit 0
	)
}

if _test_missing_gh 2>/dev/null; then
	pass "actions handle missing gh CLI gracefully"
else
	fail "missing gh CLI handling broken"
fi

echo ""

