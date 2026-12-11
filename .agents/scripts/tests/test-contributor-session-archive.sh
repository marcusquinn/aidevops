#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit
SOURCE_SESSION_LIB="${SCRIPT_DIR}/../contributor-activity-helper-session.sh"

readonly TEST_RED='\033[0;31m'
readonly TEST_GREEN='\033[0;32m'
readonly RESET='\033[0m'

TESTS_RUN=0
TESTS_PASSED=0
TESTS_FAILED=0
TEST_DIR=""

print_result() {
	local test_name="$1"
	local result="$2"
	local message="${3:-}"

	TESTS_RUN=$((TESTS_RUN + 1))
	if [[ "$result" -eq 0 ]]; then
		echo -e "${TEST_GREEN}PASS${RESET} ${test_name}"
		TESTS_PASSED=$((TESTS_PASSED + 1))
	else
		echo -e "${TEST_RED}FAIL${RESET} ${test_name}"
		if [[ -n "$message" ]]; then
			echo "       ${message}"
		fi
		TESTS_FAILED=$((TESTS_FAILED + 1))
	fi
	return 0
}

setup() {
	TEST_DIR=$(mktemp -d)
	mkdir -p "${TEST_DIR}/home/.local/share/opencode"
	mkdir -p "${TEST_DIR}/home/.aidevops/.agent-workspace/work/opencode-interactive/project-test/opencode"
	unset AIDEVOPS_WORK_DIR
	mkdir -p "${TEST_DIR}/home/.aidevops/.agent-workspace/observability"
	return 0
}

teardown() {
	if [[ -n "$TEST_DIR" && -d "$TEST_DIR" ]]; then
		rm -rf "$TEST_DIR"
	fi
	TEST_DIR=""
	return 0
}

create_session_db() {
	local db_path="$1"
	sqlite3 "$db_path" '
		CREATE TABLE session (
			id TEXT PRIMARY KEY,
			title TEXT,
			parent_id TEXT,
			directory TEXT
		);
		CREATE TABLE message (
			session_id TEXT,
			data TEXT,
			time_created INTEGER
		);
	'
	return 0
}

insert_session_fixture() {
	local db_path="$1"
	local session_id="$2"
	local title="$3"
	local start_ms="$4"
	local directory="$5"
	local assistant_completed=$((start_ms + 10000))
	local user_created=$((assistant_completed + 20000))

	python3 - "$db_path" "$session_id" "$title" "$start_ms" "$directory" "$assistant_completed" "$user_created" <<'PY'
import json
import sqlite3
import sys

db_path = sys.argv[1]
session_id = sys.argv[2]
title = sys.argv[3]
start_ms = int(sys.argv[4])
directory = sys.argv[5]
assistant_completed = int(sys.argv[6])
user_created = int(sys.argv[7])

with sqlite3.connect(db_path) as conn:
    conn.execute(
        "INSERT INTO session(id, title, parent_id, directory) VALUES(?, ?, NULL, ?)",
        (session_id, title, directory),
    )
    conn.execute(
        "INSERT INTO message(session_id, data, time_created) VALUES(?, ?, ?)",
        (session_id, json.dumps({"role": "assistant", "time": {"completed": assistant_completed}}), start_ms),
    )
    conn.execute(
        "INSERT INTO message(session_id, data, time_created) VALUES(?, ?, ?)",
        (session_id, '{"role":"user"}', user_created),
    )
PY
	return 0
}

insert_null_directory_session_fixture() {
	local db_path="$1"
	local session_id="$2"
	local title="$3"
	local start_ms="$4"
	local assistant_completed=$((start_ms + 10000))
	local user_created=$((assistant_completed + 20000))

	sqlite3 "$db_path" <<SQL
INSERT INTO session(id, title, parent_id, directory)
VALUES('${session_id}', '${title}', NULL, NULL);
INSERT INTO message(session_id, data, time_created)
VALUES('${session_id}', '{"role":"assistant","time":{"completed":${assistant_completed}}}', ${start_ms});
INSERT INTO message(session_id, data, time_created)
VALUES('${session_id}', '{"role":"user"}', ${user_created});
SQL
	return 0
}

create_observability_db() {
	local db_path="$1"
	sqlite3 "$db_path" '
		CREATE TABLE llm_requests (
			timestamp TEXT,
			session_id TEXT,
			duration_ms INTEGER,
			project_path TEXT
		);
		CREATE INDEX idx_llm_requests_timestamp ON llm_requests(timestamp);
	'
	return 0
}

insert_machine_interval_fixture() {
	local db_path="$1"
	local session_id="$2"
	local start_ms="$3"
	local completed_ms="$4"
	local directory="$5"
	python3 - "$db_path" "$session_id" "$start_ms" "$completed_ms" "$directory" <<'PY'
import json
import sqlite3
import sys

db_path, session_id, start_ms, completed_ms, directory = sys.argv[1:]
with sqlite3.connect(db_path) as conn:
    conn.execute("INSERT INTO session(id,title,parent_id,directory) VALUES(?,?,NULL,?)", (session_id, "Issue #77: partial observability", directory))
    conn.execute("INSERT INTO message(session_id,data,time_created) VALUES(?,?,?)", (session_id, json.dumps({"role":"assistant","time":{"completed":int(completed_ms)}}), int(start_ms)))
PY
	return 0
}

insert_observability_fixture() {
	local db_path="$1"
	local session_id="$2"
	local duration_ms="$3"
	local project_path="$4"

	sqlite3 "$db_path" <<SQL
INSERT INTO llm_requests(timestamp, session_id, duration_ms, project_path)
VALUES(strftime('%Y-%m-%dT%H:%M:%fZ', 'now'), '${session_id}', ${duration_ms}, '${project_path}');
SQL
	return 0
}

insert_overlapping_attention_fixture() {
	local db_path="$1"
	local session_id="$2"
	local start_ms="$3"
	local directory="$4"
	local assistant_completed=$((start_ms + 10000))
	local user_created=$((assistant_completed + 1800000))

	python3 - "$db_path" "$session_id" "$start_ms" "$directory" "$assistant_completed" "$user_created" <<'PY'
import json
import sqlite3
import sys

db_path, session_id, start_ms, directory, completed, user_created = sys.argv[1:]
with sqlite3.connect(db_path) as conn:
    conn.execute("INSERT INTO session(id,title,parent_id,directory) VALUES(?,?,NULL,?)", (session_id, "Interactive overlap", directory))
    conn.execute("INSERT INTO message(session_id,data,time_created) VALUES(?,?,?)", (session_id, json.dumps({"role":"assistant","time":{"completed":int(completed)}}), int(start_ms)))
    conn.execute("INSERT INTO message(session_id,data,time_created) VALUES(?,?,?)", (session_id, '{"role":"user"}', int(user_created)))
PY
	return 0
}

test_session_time_includes_archive_and_dedupes() {
	local test_name="session time includes OpenCode archive and dedupes"
	setup

	# shellcheck source=../contributor-activity-helper-session.sh
	source "$SOURCE_SESSION_LIB"

	local active_db="${TEST_DIR}/home/.local/share/opencode/opencode.db"
	local archive_db="${TEST_DIR}/home/.local/share/opencode/opencode-archive.db"
	local wrapper_db="${TEST_DIR}/home/.aidevops/.agent-workspace/work/opencode-interactive/project-test/opencode/opencode.db"
	create_session_db "$active_db"
	create_session_db "$archive_db"
	create_session_db "$wrapper_db"

	local now_ms old_ms near_month_ms recent_ms
	now_ms=$(python3 -c 'import time; print(int(time.time() * 1000))')
	recent_ms=$((now_ms - 86400000))
	near_month_ms=$((now_ms - (29 * 86400000)))
	old_ms=$((now_ms - (100 * 86400000)))

	insert_session_fixture "$active_db" "current-interactive" "Current interactive" "$recent_ms" "$TEST_DIR/repo"
	insert_session_fixture "$active_db" "temp-classifier" "NO Issue is a classifier run" "$recent_ms" "/private/tmp/opencode"
	insert_null_directory_session_fixture "$active_db" "global-interactive" "Global interactive" "$recent_ms"
	insert_session_fixture "$archive_db" "current-interactive" "Current interactive duplicate" "$recent_ms" "$TEST_DIR/repo"
	insert_session_fixture "$archive_db" "near-month-interactive" "Near month interactive" "$near_month_ms" "$TEST_DIR/repo"
	insert_session_fixture "$archive_db" "old-worker" "Issue #123: archived worker" "$old_ms" "$TEST_DIR/repo"
	insert_session_fixture "$wrapper_db" "wrapper-interactive" "Wrapper interactive" "$recent_ms" "$TEST_DIR/repo"

	local year_json month_json twenty_eight_json repo_json year_sessions month_sessions twenty_eight_sessions worker_sessions interactive_sessions repo_sessions repo_worker_sessions observed_days
	year_json=$(HOME="${TEST_DIR}/home" session_time --all-dirs --period year --format json)
	month_json=$(HOME="${TEST_DIR}/home" session_time --all-dirs --period month --format json)
	twenty_eight_json=$(HOME="${TEST_DIR}/home" session_time --all-dirs --period 28d --format json)
	repo_json=$(HOME="${TEST_DIR}/home" session_time "${TEST_DIR}/repo" --period year --format json)
	year_sessions=$(echo "$year_json" | jq -r '.total_sessions')
	month_sessions=$(echo "$month_json" | jq -r '.total_sessions')
	twenty_eight_sessions=$(echo "$twenty_eight_json" | jq -r '.total_sessions')
	worker_sessions=$(echo "$year_json" | jq -r '.worker_sessions')
	interactive_sessions=$(echo "$year_json" | jq -r '.interactive_sessions')
	repo_sessions=$(echo "$repo_json" | jq -r '.total_sessions')
	repo_worker_sessions=$(echo "$repo_json" | jq -r '.worker_sessions')
	observed_days=$(echo "$year_json" | jq -r '.observed_days')

	if [[ "$year_sessions" != "6" ]]; then
		print_result "$test_name" 1 "expected 6 year sessions including wrapper DBs, temp workers, and NULL dirs, got ${year_sessions}; JSON: ${year_json}"
		teardown
		return 0
	fi
	if [[ "$month_sessions" != "5" ]]; then
		print_result "$test_name" 1 "expected 5 month sessions in 30-day window, got ${month_sessions}; JSON: ${month_json}"
		teardown
		return 0
	fi
	if [[ "$twenty_eight_sessions" != "4" ]]; then
		print_result "$test_name" 1 "expected 4 sessions in 28-day window, got ${twenty_eight_sessions}; JSON: ${twenty_eight_json}"
		teardown
		return 0
	fi
	if [[ "$worker_sessions" != "2" ]]; then
		print_result "$test_name" 1 "expected archived and temp worker classification, got ${worker_sessions}; JSON: ${year_json}"
		teardown
		return 0
	fi
	if [[ "$interactive_sessions" != "4" ]]; then
		print_result "$test_name" 1 "expected wrapper, NULL-directory, and archive interactive sessions preserved, got ${interactive_sessions}; JSON: ${year_json}"
		teardown
		return 0
	fi
	if [[ "$repo_sessions" != "4" ]]; then
		print_result "$test_name" 1 "expected repo-specific filter to include wrapper repo sessions and exclude temp and NULL dirs, got ${repo_sessions}; JSON: ${repo_json}"
		teardown
		return 0
	fi
	if [[ "$repo_worker_sessions" != "1" ]]; then
		print_result "$test_name" 1 "expected repo-specific worker classification unaffected, got ${repo_worker_sessions}; JSON: ${repo_json}"
		teardown
		return 0
	fi
	if ! awk "BEGIN {exit !(${observed_days} >= 99)}"; then
		print_result "$test_name" 1 "expected observed_days >= 99, got ${observed_days}"
		teardown
		return 0
	fi

	print_result "$test_name" 0
	teardown
	return 0
}

test_session_time_uses_observability_machine_floor() {
	local test_name="session time uses observability as worker machine floor"
	setup

	# shellcheck source=../contributor-activity-helper-session.sh
	source "$SOURCE_SESSION_LIB"

	local active_db="${TEST_DIR}/home/.local/share/opencode/opencode.db"
	local obs_db="${TEST_DIR}/home/.aidevops/.agent-workspace/observability/llm-requests.db"
	create_session_db "$active_db"
	create_observability_db "$obs_db"

	local now_ms recent_ms
	now_ms=$(python3 -c 'import time; print(int(time.time() * 1000))')
	recent_ms=$((now_ms - 60000))

	insert_session_fixture "$active_db" "current-interactive" "Current interactive" "$recent_ms" "$TEST_DIR/repo"
	insert_observability_fixture "$obs_db" "current-interactive" 10000 "$TEST_DIR/repo"
	insert_observability_fixture "$obs_db" "worker-only" 7200000 "$TEST_DIR/repo-feature-auto-20260616-120000-gh123"

	local all_json repo_json worker_machine total_machine repo_worker_machine total_sessions worker_sessions
	all_json=$(HOME="${TEST_DIR}/home" session_time --all-dirs --period day --format json)
	repo_json=$(HOME="${TEST_DIR}/home" session_time "${TEST_DIR}/repo" --period day --format json)
	worker_machine=$(echo "$all_json" | jq -r '.worker_machine_hours')
	total_machine=$(echo "$all_json" | jq -r '.total_machine_hours')
	repo_worker_machine=$(echo "$repo_json" | jq -r '.worker_machine_hours')
	total_sessions=$(echo "$all_json" | jq -r '.total_sessions')
	worker_sessions=$(echo "$all_json" | jq -r '.worker_sessions')

	if [[ "$worker_machine" != "2" && "$worker_machine" != "2.0" ]]; then
		print_result "$test_name" 1 "expected 2.0 worker machine hours from observability, got ${worker_machine}; JSON: ${all_json}"
		teardown
		return 0
	fi
	if [[ "$total_machine" != "2" && "$total_machine" != "2.0" ]]; then
		print_result "$test_name" 1 "expected total machine hours to include observability floor, got ${total_machine}; JSON: ${all_json}"
		teardown
		return 0
	fi
	if [[ "$repo_worker_machine" != "2" && "$repo_worker_machine" != "2.0" ]]; then
		print_result "$test_name" 1 "expected repo filter to include sibling feature-auto worker path, got ${repo_worker_machine}; JSON: ${repo_json}"
		teardown
		return 0
	fi
	if [[ "$total_sessions" != "2" || "$worker_sessions" != "1" ]]; then
		print_result "$test_name" 1 "observability hours/count population did not reconcile; total=${total_sessions} workers=${worker_sessions}"
		teardown
		return 0
	fi

	print_result "$test_name" 0
	teardown
	return 0
}

test_profile_periods_scan_once_and_union_attention() {
	local test_name="profile periods scan once and union overlapping human attention"
	setup
	# shellcheck source=../contributor-activity-helper-session.sh
	source "$SOURCE_SESSION_LIB"
	local active_db="${TEST_DIR}/home/.local/share/opencode/opencode.db"
	create_session_db "$active_db"
	local now_ms start_ms counter output human scans semantics start_bound end_bound
	now_ms=$(python3 -c 'import time; print(int(time.time() * 1000))')
	start_ms=$(python3 -c 'import datetime as d,time; today=d.datetime.now().date(); print(int(d.datetime.combine(today-d.timedelta(days=1),d.time(12)).timestamp()*1000))')
	insert_overlapping_attention_fixture "$active_db" "overlap-one" "$start_ms" "$TEST_DIR/repo"
	insert_overlapping_attention_fixture "$active_db" "overlap-two" "$start_ms" "$TEST_DIR/repo"
	counter="${TEST_DIR}/scan-count"
	output=$(HOME="${TEST_DIR}/home" AIDEVOPS_SESSION_SCAN_COUNTER="$counter" session_time --all-dirs --period profile --format json)
	human=$(echo "$output" | jq -r '.day.total_human_hours')
	scans=$(wc -l <"$counter" | tr -d ' ')
	semantics=$(echo "$output" | jq -r '.day.period_semantics')
	start_bound=$(echo "$output" | jq -r '.day.period_start_ms')
	end_bound=$(echo "$output" | jq -r '.day.period_end_ms')
	if [[ "$human" != "0.5" ]]; then
		print_result "$test_name" 1 "expected overlapping 0.5h attention intervals to union to 0.5h, got ${human}"
		teardown
		return 0
	fi
	if [[ "$scans" != "1" ]]; then
		print_result "$test_name" 1 "expected one session DB scan for four profile windows, got ${scans}"
		teardown
		return 0
	fi
	if [[ "$semantics" != "completed-local-calendar-days" || "$start_bound" -ge "$start_ms" || "$end_bound" -le "$start_ms" ]]; then
		print_result "$test_name" 1 "profile day did not expose completed local-calendar-day bounds"
		teardown
		return 0
	fi
	print_result "$test_name" 0
	teardown
	return 0
}

test_cross_repo_all_batches_and_reuses_cycle_cache() {
	local test_name="cross-repo all batches one DB scan and reuses the cycle cache"
	setup
	# shellcheck source=../contributor-activity-helper-session.sh
	source "$SOURCE_SESSION_LIB"
	local repo_one="${TEST_DIR}/repo-one" repo_two="${TEST_DIR}/repo-two"
	mkdir -p "$repo_one/.git" "$repo_two/.git"
	local active_db="${TEST_DIR}/home/.local/share/opencode/opencode.db"
	create_session_db "$active_db"
	local now_ms recent_ms counter cache output cached_output scans day_sessions year_sessions cached_sessions
	now_ms=$(python3 -c 'import time; print(int(time.time() * 1000))')
	recent_ms=$((now_ms - 60000))
	insert_session_fixture "$active_db" "repo-one-session" "Repo one" "$recent_ms" "$repo_one"
	insert_session_fixture "$active_db" "repo-two-session" "Repo two" "$recent_ms" "$repo_two"
	counter="${TEST_DIR}/scan-count"
	cache="${TEST_DIR}/session-periods.json"
	output=$(HOME="${TEST_DIR}/home" AIDEVOPS_SESSION_SCAN_COUNTER="$counter" \
		AIDEVOPS_SESSION_TIME_BATCH_CACHE="$cache" \
		cross_repo_session_time "$repo_one" "$repo_two" --period all --format json)
	scans=$(wc -l <"$counter" | tr -d ' ')
	day_sessions=$(printf '%s' "$output" | jq -r '.day.total_sessions')
	year_sessions=$(printf '%s' "$output" | jq -r '.year.total_sessions')
	cached_output=$(HOME="${TEST_DIR}/home" AIDEVOPS_SESSION_SCAN_COUNTER="$counter" \
		AIDEVOPS_SESSION_TIME_BATCH_CACHE="$cache" AIDEVOPS_SESSION_TIME_CACHE_ONLY=1 \
		session_time "$repo_one" --period all --format json)
	cached_sessions=$(printf '%s' "$cached_output" | jq -r '.day.total_sessions')
	if [[ "$scans" != "1" || "$day_sessions" != "2" || "$year_sessions" != "2" || "$cached_sessions" != "1" ]]; then
		print_result "$test_name" 1 "scans=${scans} day=${day_sessions} year=${year_sessions} cached=${cached_sessions}; ${output}"
		teardown
		return 0
	fi
	if [[ "$(wc -l <"$counter" | tr -d ' ')" != "1" ]]; then
		print_result "$test_name" 1 "cache read triggered another database scan"
		teardown
		return 0
	fi
	print_result "$test_name" 0
	teardown
	return 0
}

test_single_period_cycle_cache_round_trip() {
	local test_name="single-period cycle cache round-trips without rescanning"
	setup
	# shellcheck source=../contributor-activity-helper-session.sh
	source "$SOURCE_SESSION_LIB"
	local repo_path="${TEST_DIR}/repo-one" uncached_repo="${TEST_DIR}/repo-two"
	mkdir -p "$repo_path/.git" "$uncached_repo/.git"
	local active_db="${TEST_DIR}/home/.local/share/opencode/opencode.db"
	create_session_db "$active_db"
	local now_ms recent_ms counter cache initial cached scans
	now_ms=$(python3 -c 'import time; print(int(time.time() * 1000))')
	recent_ms=$((now_ms - 60000))
	insert_session_fixture "$active_db" "repo-one-session" "Repo one" "$recent_ms" "$repo_path"
	counter="${TEST_DIR}/scan-count"
	cache="${TEST_DIR}/session-periods.json"
	initial=$(HOME="${TEST_DIR}/home" AIDEVOPS_SESSION_SCAN_COUNTER="$counter" \
		AIDEVOPS_SESSION_TIME_BATCH_CACHE="$cache" \
		session_time "$repo_path" --period month --format json)
	cached=$(HOME="${TEST_DIR}/home" AIDEVOPS_SESSION_SCAN_COUNTER="$counter" \
		AIDEVOPS_SESSION_TIME_BATCH_CACHE="$cache" AIDEVOPS_SESSION_TIME_CACHE_ONLY=1 \
		session_time "$repo_path" --period month --format json)
	local cache_miss_rejected=0
	if HOME="${TEST_DIR}/home" AIDEVOPS_SESSION_SCAN_COUNTER="$counter" \
		AIDEVOPS_SESSION_TIME_BATCH_CACHE="$cache" AIDEVOPS_SESSION_TIME_CACHE_ONLY=1 \
		session_time "$uncached_repo" --period month --format json; then
		cache_miss_rejected=1
	fi
	scans=$(wc -l <"$counter" | tr -d ' ')
	if [[ "$scans" != "1" || "$cache_miss_rejected" != "0" || "$(printf '%s' "$initial" | jq -Sc .)" != "$(printf '%s' "$cached" | jq -Sc .)" ]]; then
		print_result "$test_name" 1 "scans=${scans}; miss_rejected=${cache_miss_rejected}; initial=${initial}; cached=${cached}"
	else
		print_result "$test_name" 0
	fi
	teardown
	return 0
}

test_session_time_repo_filter_treats_path_metacharacters_literally() {
	local test_name="session time repo filter treats SQL path metacharacters literally"
	setup

	# shellcheck source=../contributor-activity-helper-session.sh
	source "$SOURCE_SESSION_LIB"

	local active_db="${TEST_DIR}/home/.local/share/opencode/opencode.db"
	create_session_db "$active_db"

	local now_ms recent_ms repo_path sibling_path wildcard_path quote_path
	now_ms=$(python3 -c 'import time; print(int(time.time() * 1000))')
	recent_ms=$((now_ms - 60000))
	repo_path="${TEST_DIR}/repo_100%\\literal"
	sibling_path="${TEST_DIR}/repo_100%\\literal-feature-auto-20260616-120000-gh123"
	wildcard_path="${TEST_DIR}/repoX100Y\\literal"
	quote_path="${TEST_DIR}/repo_100%\\literal' OR 1=1 --"

	insert_session_fixture "$active_db" "exact-special" "Exact special" "$recent_ms" "$repo_path"
	insert_session_fixture "$active_db" "sibling-special" "Issue #123: sibling special" "$recent_ms" "$sibling_path"
	insert_session_fixture "$active_db" "wildcard-looking" "Wildcard looking" "$recent_ms" "$wildcard_path"
	insert_session_fixture "$active_db" "quote-injection-looking" "Quote injection looking" "$recent_ms" "$quote_path"

	local repo_json repo_sessions repo_worker_sessions
	repo_json=$(HOME="${TEST_DIR}/home" session_time "$repo_path" --period day --format json)
	repo_sessions=$(echo "$repo_json" | jq -r '.total_sessions')
	repo_worker_sessions=$(echo "$repo_json" | jq -r '.worker_sessions')

	if [[ "$repo_sessions" != "2" ]]; then
		print_result "$test_name" 1 "expected literal filter to include exact+sibling only, got ${repo_sessions}; JSON: ${repo_json}"
		teardown
		return 0
	fi
	if [[ "$repo_worker_sessions" != "1" ]]; then
		print_result "$test_name" 1 "expected only sibling worker classification, got ${repo_worker_sessions}; JSON: ${repo_json}"
		teardown
		return 0
	fi

	print_result "$test_name" 0
	teardown
	return 0
}

test_partial_observability_unions_with_message_generation() {
	local test_name="partial observability unions with complete message generation"
	setup
	# shellcheck source=../contributor-activity-helper-session.sh
	source "$SOURCE_SESSION_LIB"
	local active_db="${TEST_DIR}/home/.local/share/opencode/opencode.db"
	local obs_db="${TEST_DIR}/home/.aidevops/.agent-workspace/observability/llm-requests.db"
	create_session_db "$active_db"
	create_observability_db "$obs_db"
	local now_ms message_start message_end
	now_ms=$(python3 -c 'import time; print(int(time.time() * 1000))')
	message_start=$((now_ms - 4 * 3600000))
	message_end=$((now_ms - 1 * 3600000))
	insert_machine_interval_fixture "$active_db" "partial-worker" "$message_start" "$message_end" "$TEST_DIR/repo"
	insert_observability_fixture "$obs_db" "partial-worker" 7200000 "$TEST_DIR/repo"
	local output machine
	output=$(HOME="${TEST_DIR}/home" session_time --all-dirs --period day --format json)
	machine=$(printf '%s' "$output" | jq -r '.worker_machine_hours')
	if [[ "$machine" != "4" && "$machine" != "4.0" ]]; then
		print_result "$test_name" 1 "expected 3h message + 2h observability with 1h overlap to union to 4h, got ${machine}; ${output}"
		teardown
		return 0
	fi
	print_result "$test_name" 0
	teardown
	return 0
}

test_observability_sql_filters_old_and_other_roots() {
	local test_name="observability SQL filters timestamp and root before row conversion"
	setup
	# shellcheck source=../contributor-activity-helper-session.sh
	source "$SOURCE_SESSION_LIB"
	local obs_db="${TEST_DIR}/home/.aidevops/.agent-workspace/observability/llm-requests.db"
	create_observability_db "$obs_db"
	python3 - "$obs_db" "$TEST_DIR/repo" <<'PY'
import datetime as dt
import sqlite3
import sys

db_path, root = sys.argv[1:]
old = (dt.datetime.now(dt.timezone.utc) - dt.timedelta(days=500)).isoformat().replace("+00:00", "Z")
now = dt.datetime.now(dt.timezone.utc).isoformat().replace("+00:00", "Z")
with sqlite3.connect(db_path) as conn:
    conn.executemany("INSERT INTO llm_requests VALUES(?,?,?,?)", [(old, f"old-{i}", 1000, root) for i in range(1000)])
    conn.execute("INSERT INTO llm_requests VALUES(?,?,?,?)", (now, "wanted", 60000, root))
    conn.execute("INSERT INTO llm_requests VALUES(?,?,?,?)", (now, "other-root", 60000, root + "X"))
    conn.execute("INSERT INTO llm_requests VALUES(?,?,?,?)", (now, "bad-number", "corrupt", root))
PY
	local counter="${TEST_DIR}/obs-selected-count"
	local plan_file="${TEST_DIR}/obs-query-plan"
	local output selected sessions
	output=$(HOME="${TEST_DIR}/home" AIDEVOPS_OBS_ROW_COUNTER="$counter" AIDEVOPS_OBS_QUERY_PLAN_FILE="$plan_file" session_time "$TEST_DIR/repo" --period day --format json)
	selected=$(awk '{sum += $1} END {print sum + 0}' "$counter")
	sessions=$(printf '%s' "$output" | jq -r '.total_sessions')
	if [[ "$selected" != "1" || "$sessions" != "1" ]] || ! grep -qF 'idx_llm_requests_timestamp' "$plan_file"; then
		print_result "$test_name" 1 "expected indexed SQL range to return one current matching row, selected=${selected} sessions=${sessions} plan=$(<"$plan_file"); ${output}"
		teardown
		return 0
	fi
	print_result "$test_name" 0
	teardown
	return 0
}

test_malformed_numeric_rows_and_invalid_period() {
	local test_name="malformed numeric rows are skipped and invalid periods rejected"
	setup
	# shellcheck source=../contributor-activity-helper-session.sh
	source "$SOURCE_SESSION_LIB"
	local active_db="${TEST_DIR}/home/.local/share/opencode/opencode.db"
	create_session_db "$active_db"
	sqlite3 "$active_db" "
		INSERT INTO session VALUES('bad-created','Bad created',NULL,'${TEST_DIR}/repo');
		INSERT INTO message VALUES('bad-created','{\"role\":\"assistant\",\"time\":{\"completed\":\"broken\"}}','not-a-number');"
	local output skipped
	output=$(HOME="${TEST_DIR}/home" session_time --all-dirs --period day --format json)
	skipped=$(printf '%s' "$output" | jq -r '.skipped_malformed_rows')
	if [[ "$skipped" -lt 1 ]]; then
		print_result "$test_name" 1 "corrupt numeric row was not counted as skipped: ${output}"
		teardown
		return 0
	fi
	if HOME="${TEST_DIR}/home" session_time --all-dirs --period nonsense --format json >/dev/null 2>&1; then
		print_result "$test_name" 1 "invalid period unexpectedly succeeded"
		teardown
		return 0
	fi
	print_result "$test_name" 0
	teardown
	return 0
}

assert_missing_option_fails_cleanly() {
	local function_name="$1"
	local option_name="$2"
	local stderr_file="$3"
	if "$function_name" "$option_name" >"${stderr_file}.out" 2>"$stderr_file"; then
		return 1
	fi
	if grep -qF "Error: ${option_name} requires an argument" "$stderr_file"; then
		return 0
	fi
	return 1
}

test_value_options_validate_before_shift() {
	local test_name="session value options fail cleanly before shift"
	setup
	# shellcheck source=../contributor-activity-helper-session.sh
	source "$SOURCE_SESSION_LIB"
	local stderr_file="${TEST_DIR}/option-error"
	local failed=0
	assert_missing_option_fails_cleanly session_time --period "$stderr_file" || failed=1
	assert_missing_option_fails_cleanly session_time --format "$stderr_file" || failed=1
	assert_missing_option_fails_cleanly session_time --db-path "$stderr_file" || failed=1
	assert_missing_option_fails_cleanly cross_repo_session_time --period "$stderr_file" || failed=1
	assert_missing_option_fails_cleanly cross_repo_session_time --format "$stderr_file" || failed=1
	if [[ "$failed" -ne 0 ]]; then
		print_result "$test_name" 1 "a value-taking option did not return an explicit diagnostic"
		teardown
		return 0
	fi
	print_result "$test_name" 0
	teardown
	return 0
}

test_explicit_db_is_existing_read_only_file_and_cutoff_is_safe() {
	local test_name="explicit session DBs are existing read-only files and cutoffs are bounded"
	setup
	# shellcheck source=../contributor-activity-helper-session.sh
	source "$SOURCE_SESSION_LIB"
	local db_path="${TEST_DIR}/explicit.db"
	local missing_path="${TEST_DIR}/must-not-exist.db"
	create_session_db "$db_path"
	local now_ms
	now_ms=$(($(date +%s) * 1000))
	insert_session_fixture "$db_path" "explicit-session" "Explicit session" "$((now_ms - 60000))" "$TEST_DIR/repo"
	chmod 444 "$db_path"
	local output sessions
	output=$(HOME="${TEST_DIR}/home" session_time --all-dirs --db-path "$db_path" --period day --format json)
	sessions=$(printf '%s' "$output" | jq -r '.total_sessions')
	HOME="${TEST_DIR}/home" session_time --all-dirs --db-path "$missing_path" --period day --format json >/dev/null
	local cutoff_ok=0
	PYTHONPATH="${SCRIPT_DIR}/.." python3 - <<'PY' || cutoff_ok=1
from session_time_db import safe_cutoff

epoch = "1970-01-01T00:00:00.000Z"
assert safe_cutoff(-1) == epoch
assert safe_cutoff("corrupt") == epoch
assert safe_cutoff(10**500) == epoch
PY
	local missing_created="no"
	[[ -e "$missing_path" ]] && missing_created="yes"
	if [[ "$sessions" != "1" || -e "$missing_path" || "$cutoff_ok" -ne 0 ]]; then
		print_result "$test_name" 1 "read-only explicit DB or safe cutoff contract failed: sessions=${sessions} missing_created=${missing_created}"
		teardown
		return 0
	fi
	print_result "$test_name" 0
	teardown
	return 0
}

test_session_engine_sibling_modules_deploy_together() {
	local test_name="session engine loads deployed sibling modules"
	setup
	local deploy_dir="${TEST_DIR}/deployed"
	mkdir -p "$deploy_dir"
	cp "${SCRIPT_DIR}/../session-time-interval-engine.py" "${SCRIPT_DIR}/../session_time_common.py" \
		"${SCRIPT_DIR}/../session_time_db.py" "${SCRIPT_DIR}/../session_time_db_roots.py" \
		"${SCRIPT_DIR}/../session_time_aggregate.py" "${SCRIPT_DIR}/../session_time_archive.py" \
		"${SCRIPT_DIR}/../session_time_incremental.py" "${SCRIPT_DIR}/../session_time_incremental_obs.py" \
		"${SCRIPT_DIR}/../session_time_state.py" "${SCRIPT_DIR}/../session_time_store.py" "${SCRIPT_DIR}/../session_time_codec.py" \
		"${SCRIPT_DIR}/../opencode_db_compat.py" "${SCRIPT_DIR}/../opencode_db_discovery.py" "$deploy_dir/"
	cp -R "${SCRIPT_DIR}/../profile_harness_metrics" "$deploy_dir/"
	local output
	output=$(HOME="${TEST_DIR}/home" python3 "${deploy_dir}/session-time-interval-engine.py" --all-dirs --period day)
	if [[ "$(printf '%s' "$output" | jq -r '.status')" != "unavailable" ]]; then
		print_result "$test_name" 1 "isolated deployed engine did not load sibling modules: ${output}"
		teardown
		return 0
	fi
	print_result "$test_name" 0
	teardown
	return 0
}

test_session_time_includes_external_harnesses() {
	local test_name="session engine includes external harnesses and respects explicit db isolation"
	setup
	local fake_home="${TEST_DIR}/home"
	local ag_dir="${fake_home}/.gemini/antigravity/brain/conv-ext/.system_generated/logs"
	local codex_dir="${fake_home}/.codex/sessions/2026/12/09"
	mkdir -p "$ag_dir" "$codex_dir"
	local day_ts
	day_ts=$(python3 -c 'import datetime as dt; d = dt.datetime.now(dt.timezone.utc).date() - dt.timedelta(days=1); print(d.isoformat())')
	cat >"${ag_dir}/transcript.jsonl" <<EOF
{"type":"USER_INPUT","created_at":"${day_ts}T10:00:00Z"}
{"type":"PLANNER_RESPONSE","created_at":"${day_ts}T10:01:00Z","model":"gemini-4-neon-tiered-high","input_tokens":100,"output_tokens":20}
{"type":"TOOL_RESULT","created_at":"${day_ts}T10:02:00Z"}
{"type":"USER_INPUT","created_at":"${day_ts}T10:05:00Z"}
{"type":"PLANNER_RESPONSE","created_at":"${day_ts}T10:06:00Z","model":"gemini-4-neon-tiered-high","input_tokens":100,"output_tokens":20}
EOF
	cat >"${codex_dir}/rollout-worker.jsonl" <<EOF
{"type":"session_meta","timestamp":"${day_ts}T11:00:00Z","payload":{"id":"cx-w1","cwd":"/demo/repo","source":"exec"}}
{"type":"event_msg","timestamp":"${day_ts}T11:00:05Z","payload":{"type":"user_message","message":"run"}}
{"type":"token_usage_record","timestamp":"${day_ts}T11:01:05Z","payload":{"response_id":"r1","model":"gpt-5.4","usage":{"input_tokens":500,"cached_input_tokens":200,"output_tokens":50}}}
EOF
	local out
	out=$(HOME="$fake_home" python3 "${SCRIPT_DIR}/../session-time-interval-engine.py" --all-dirs --period week)
	local summary
	summary=$(printf '%s' "$out" | jq -r '[.status, .interactive_sessions, .worker_sessions, (.harnesses | join(","))] | @tsv' 2>/dev/null || true)
	if [[ "$summary" != $'ok\t1\t1\tantigravity,codex' ]]; then
		print_result "$test_name" 1 "unexpected external harness session summary: ${summary} raw=${out}"
		teardown
		return 0
	fi
	# Explicit --db-path must NOT pull in external harnesses
	local explicit_db="${TEST_DIR}/empty.db"
	create_session_db "$explicit_db"
	local isolated_out
	isolated_out=$(HOME="$fake_home" python3 "${SCRIPT_DIR}/../session-time-interval-engine.py" --all-dirs --period week --db-path "$explicit_db")
	if [[ "$(printf '%s' "$isolated_out" | jq -r '.total_sessions')" != "0" ]]; then
		print_result "$test_name" 1 "explicit --db-path leaked external harnesses: ${isolated_out}"
		teardown
		return 0
	fi
	print_result "$test_name" 0
	teardown
	return 0
}

test_incremental_time_order_matches_full_scan() {
	local test_name="incremental sessions replay cross-chunk and later-run time inversions"
	setup
	local db_path="${TEST_DIR}/ordered.db"
	create_session_db "$db_path"
	local result=0
	PYTHONPATH="${SCRIPT_DIR}/.." python3 - "$db_path" "${TEST_DIR}/state.json" <<'PY' || result=1
import json
import sqlite3
import sys
import time
from pathlib import Path

from session_time_db import query_session_db
from session_time_incremental import scan_session_source
from session_time_state import Scan, empty_state, load_state, save_state

db_path, state_path = map(Path, sys.argv[1:])
base = 1_000_000
with sqlite3.connect(db_path) as connection:
    connection.execute("INSERT INTO session VALUES ('s', 'Ordered session', NULL, '/project')")
    connection.executemany(
        "INSERT INTO message(rowid, session_id, data, time_created) VALUES (?, 's', ?, ?)",
        [(1, json.dumps({"role": "assistant", "time": {"completed": base + 90000}}), base + 60000),
         (50001, '{"role":"user"}', base),
         (50002, '{"role":"user"}', base + 100000),
         (50003, 'malformed', base + 110000)],
    )

def check(rows, skipped):
    expected, ok, expected_skipped = query_session_db(db_path, "", 0)
    assert ok and skipped == expected_skipped == 1
    assert json.dumps(rows, sort_keys=True) == json.dumps(expected, sort_keys=True)

def fresh_entry():
    return {"rowid": 0, "sessions": {}, "skipped": 0, "complete": False}

def fresh_scan(checkpoint=lambda: None):
    return Scan(0, base + 10_000_000, time.monotonic() + 60, checkpoint)

entry = fresh_entry()
rows, ok, done, persisted = scan_session_source(db_path, entry, fresh_scan())
assert ok and done and persisted
check(rows, entry["skipped"])
assert rows[0]["human"] == [(base + 90000, base + 100000)]

# Resume from a real serialized checkpoint between the two rowid chunks.
state = empty_state()
state["sessions"][str(db_path)] = fresh_entry()
scan = fresh_scan()
def stop_after_chunk():
    save_state(state_path, state)
    scan.deadline = 0
scan.checkpoint = stop_after_chunk
_, ok, done, _ = scan_session_source(db_path, state["sessions"][str(db_path)], scan)
assert ok and not done
entry = load_state(state_path)["sessions"][str(db_path)]
assert entry["rowid"] == 50000
rows, ok, done, persisted = scan_session_source(db_path, entry, fresh_scan())
assert ok and done and persisted
check(rows, entry["skipped"])

# A later insertion can also precede the last timestamp in saved state.
with sqlite3.connect(db_path) as connection:
    connection.execute("INSERT INTO message VALUES ('s', '{\"role\":\"user\"}', ?)", (base + 95000,))
rows, ok, done, persisted = scan_session_source(db_path, entry, fresh_scan())
assert ok and done and persisted
check(rows, entry["skipped"])
assert rows[0]["human"] == [(base + 90000, base + 95000)]

# Pre-fix aggregates must be rebuilt, not trusted without ordering metadata.
# Use a separate legacy file: state_path already has a valid SQLite checkpoint,
# which correctly takes precedence over a subsequently created JSON sidecar.
legacy_path = state_path.with_name("obsolete-state.json")
legacy_path.write_text(json.dumps({"version": 1, "sessions": {"old": entry}, "obs": {}}))
assert load_state(legacy_path) == empty_state()
PY
	print_result "$test_name" "$result"
	teardown
	return 0
}

# OpenCode 2 tables (GH#40778), columns from @opencode/core 2.4.2 migration
# 20260804233008_loose_psylocke; session_v2 keeps the columns the collector reads.
create_v2_session_db() {
	local db_path="$1"
	sqlite3 "$db_path" '
		CREATE TABLE session_v2 (
			id text PRIMARY KEY, project_id text NOT NULL, parent_id text, slug text NOT NULL,
			directory text NOT NULL, title text, version text NOT NULL,
			time_created integer NOT NULL, time_updated integer NOT NULL
		);
		CREATE TABLE session_message (
			id text PRIMARY KEY, session_id text NOT NULL, type text NOT NULL, seq integer NOT NULL,
			time_created integer NOT NULL, time_updated integer NOT NULL, data text NOT NULL
		);
	'
	return 0
}

# OpenCode 1.19 runs the V2 migrations too, so its database holds empty V2
# tables beside the V1 rows it writes, and a session migrated into session_v2
# keeps its V1 rows. Copies a populated V2 database, adds V1 rows, and checks
# that every collection path reads both generations; the later copy wins.
check_mixed_session_generations() {
	local v2_db="$1"
	local directory="$2"
	local mixed_db="$3"
	local now_ms="$4"
	PYTHONPATH="${SCRIPT_DIR}/.." python3 - "$v2_db" "$directory" "$mixed_db" "$now_ms" <<'PY' || return 1
import json
import shutil
import sqlite3
import sys
import time
from pathlib import Path

from session_time_db import query_session_db
from session_time_db_roots import query_session_db_roots
from session_time_incremental import scan_session_source
from session_time_state import Scan

v2_path, directory, mixed_path, now = Path(sys.argv[1]), sys.argv[2], Path(sys.argv[3]), int(sys.argv[4])
v2_rows, ok, _ = query_session_db(v2_path, "", 0)
assert ok and len(v2_rows) == 1
start, completed = v2_rows[0]["machine"][0]


def same(left, right):
    key = lambda row: row["session_id"]
    return json.dumps(sorted(left, key=key), sort_keys=True) == json.dumps(sorted(right, key=key), sort_keys=True)


shutil.copyfile(v2_path, mixed_path)
with sqlite3.connect(mixed_path) as connection:
    connection.executescript("""
        CREATE TABLE session (id TEXT PRIMARY KEY, title TEXT, parent_id TEXT, directory TEXT);
        CREATE TABLE message (session_id TEXT, data TEXT, time_created INTEGER);
    """)
    connection.executemany("INSERT INTO session VALUES (?, ?, NULL, ?)",
                           [("ses_v1", "Interactive V1 chat", directory), ("ses_root", "Interactive V2 chat", directory)])
    connection.executemany("INSERT INTO message VALUES (?, ?, ?)", [
        ("ses_v1", json.dumps({"role": "assistant", "time": {"completed": start + 10000}}), start),
        ("ses_v1", '{"role":"user"}', start + 30000),
        ("ses_root", json.dumps({"role": "assistant", "time": {"completed": completed}}), start)])
mixed, ok, skipped = query_session_db(mixed_path, "", 0)
assert ok and skipped == 0 and sorted(row["session_id"] for row in mixed) == ["ses_root", "ses_v1"]
assert [row for row in mixed if row["session_id"] == "ses_root"] == v2_rows
by_root, failure, _ = query_session_db_roots(mixed_path, [directory], 0)
assert failure is None and same(by_root[directory], mixed)
scan = Scan(0, now + 3 * 3600000, time.monotonic() + 60, lambda: None)
rows, ok, done, persisted = scan_session_source(mixed_path, {"rowid": 0, "sessions": {}, "skipped": 0}, scan)
assert ok and done and persisted and same(rows, mixed)
PY
	return 0
}

test_opencode_v2_sessions_are_read_from_session_v2() {
	local test_name="OpenCode 2 session_v2/session_message rows count as interactive time"
	setup
	# shellcheck source=../contributor-activity-helper-session.sh
	source "$SOURCE_SESSION_LIB"
	local active_db="${TEST_DIR}/home/.local/share/opencode/opencode.db"
	local empty_db="${TEST_DIR}/home/.aidevops/.agent-workspace/work/opencode-interactive/project-test/opencode/opencode.db"
	create_v2_session_db "$active_db"
	: >"$empty_db"
	local now_ms result=0
	now_ms=$(python3 -c 'import time; print(int(time.time() * 1000))')
	PYTHONPATH="${SCRIPT_DIR}/.." python3 - "$active_db" "$TEST_DIR/repo" "$now_ms" <<'PY' || result=1
import json
import sqlite3
import sys
import time
from pathlib import Path

from session_time_db import query_session_db
from session_time_incremental import scan_session_source
from session_time_state import Scan

db_path, directory, now = Path(sys.argv[1]), sys.argv[2], int(sys.argv[3])
start = now - 3 * 3600000
completed = start + 600000
with sqlite3.connect(db_path) as connection:
    connection.executemany(
        "INSERT INTO session_v2 VALUES (?, 'proj', ?, 'slug', ?, ?, '2.4.2', ?, ?)",
        [("ses_root", None, directory, "Interactive V2 chat", start, start),
         ("ses_child", "ses_root", directory, "Subagent", start, start)],
    )
    # A system row between the assistant reply and the next prompt must not
    # break the 30-minute human-attention gap; child sessions are excluded.
    connection.executemany(
        "INSERT INTO session_message VALUES (?, ?, ?, ?, ?, ?, ?)",
        [("msg_1", "ses_root", "user", 1, start, start, json.dumps({"time": {"created": start}})),
         ("msg_2", "ses_root", "assistant", 2, start, completed,
          json.dumps({"time": {"created": start, "completed": completed}, "content": []})),
         ("msg_3", "ses_root", "system", 3, completed + 1000, completed + 1000,
          json.dumps({"time": {"created": completed + 1000}, "text": "update"})),
         ("msg_4", "ses_root", "user", 4, completed + 1800000, completed + 1800000,
          json.dumps({"time": {"created": completed + 1800000}})),
         ("msg_5", "ses_child", "assistant", 1, start, completed,
          json.dumps({"time": {"created": start, "completed": completed}}))],
    )

expected, ok, skipped = query_session_db(db_path, "", 0)
assert ok and skipped == 0 and [row["session_id"] for row in expected] == ["ses_root"]
assert expected[0]["human"] == [(completed, completed + 1800000)]
assert expected[0]["machine"] == [(start, completed)]

# A V1 watermark never applies to the V2 message table; V1 state is dropped.
entry = {"rowid": 999, "sessions": {"stale": {}}, "skipped": 3, "complete": False}
rows, ok, done, persisted = scan_session_source(db_path, entry, Scan(0, now + 3 * 3600000, time.monotonic() + 60, lambda: None))
assert ok and done and persisted and entry["rowid"] == 0 and entry["generations"]["opencode-v2"]["rowid"] == 5
assert json.dumps(rows, sort_keys=True) == json.dumps(expected, sort_keys=True)
PY
	check_mixed_session_generations "$active_db" "$TEST_DIR/repo" "${TEST_DIR}/mixed.db" "$now_ms" || result=1
	local output
	output=$(HOME="${TEST_DIR}/home" session_time --all-dirs --period day --format json)
	if [[ "$result" -ne 0 ]] || ! printf '%s' "$output" | jq -e '
		.status == "ok" and .interactive_sessions == 1 and .worker_sessions == 0
		and .interactive_human_hours == 0.5 and .interactive_machine_hours == 0.2' >/dev/null; then
		print_result "$test_name" 1 "python_checks=${result}; ${output}"
		teardown
		return 0
	fi
	print_result "$test_name" 0
	teardown
	return 0
}

test_unsupported_session_schema_reports_unavailable() {
	local test_name="an unreadable session schema reports unavailable, not ok or incomplete"
	setup
	# shellcheck source=../contributor-activity-helper-session.sh
	source "$SOURCE_SESSION_LIB"
	local active_db="${TEST_DIR}/home/.local/share/opencode/opencode.db"
	local obs_db="${TEST_DIR}/home/.aidevops/.agent-workspace/observability/llm-requests.db"
	# Neither session generation: the reporter's failure mode, where only the
	# observability rows remained and the period still claimed status ok.
	sqlite3 "$active_db" 'CREATE TABLE session_message (id text PRIMARY KEY, session_id text, type text, data text);'
	create_observability_db "$obs_db"
	insert_observability_fixture "$obs_db" "ses_unread" 60000 "$TEST_DIR/repo"
	local direct profile
	direct=$(HOME="${TEST_DIR}/home" session_time --all-dirs --period day --format json 2>/dev/null)
	profile=$(HOME="${TEST_DIR}/home" AIDEVOPS_SESSION_TIME_STATE_FILE="${TEST_DIR}/state.json" \
		session_time --all-dirs --period profile --format json 2>/dev/null)
	if ! printf '%s' "$direct" | jq -e '.status == "unavailable" and .reason == "unsupported-session-schema"' >/dev/null ||
		! printf '%s' "$profile" | jq -e '[.[] | .status] | unique == ["unavailable"]' >/dev/null; then
		print_result "$test_name" 1 "direct=${direct}; profile=${profile}"
		teardown
		return 0
	fi
	print_result "$test_name" 0
	teardown
	return 0
}

test_state_snapshot_batches_multi_root_without_db_scan() {
	local test_name="fresh incremental state snapshot batches multi-root without rescanning SQLite"
	setup
	# shellcheck source=../contributor-activity-helper-session.sh
	source "$SOURCE_SESSION_LIB"
	local repo_one="${TEST_DIR}/repo-one" repo_two="${TEST_DIR}/repo-two"
	mkdir -p "$repo_one/.git" "$repo_two/.git"
	local active_db="${TEST_DIR}/home/.local/share/opencode/opencode.db"
	create_session_db "$active_db"
	local now_ms settled_ms state_file counter cache output cached_one scans
	now_ms=$(python3 -c 'import time; print(int(time.time() * 1000))')
	settled_ms=$((now_ms - 3 * 3600000))
	insert_session_fixture "$active_db" "snap-one" "Repo one" "$settled_ms" "$repo_one"
	insert_session_fixture "$active_db" "snap-two" "Repo two" "$settled_ms" "$repo_two"
	state_file="${TEST_DIR}/session-time-state.json"
	HOME="${TEST_DIR}/home" AIDEVOPS_SESSION_TIME_STATE_FILE="$state_file" \
		session_time --all-dirs --period profile --format json >/dev/null
	counter="${TEST_DIR}/snapshot-scans"
	cache="${TEST_DIR}/snapshot-periods.json"
	output=$(HOME="${TEST_DIR}/home" AIDEVOPS_SESSION_SCAN_COUNTER="$counter" \
		AIDEVOPS_SESSION_TIME_STATE_FILE="$state_file" \
		AIDEVOPS_SESSION_TIME_STATE_SNAPSHOT=1 \
		AIDEVOPS_SESSION_TIME_BATCH_CACHE="$cache" \
		cross_repo_session_time "$repo_one" "$repo_two" --period all --format json)
	cached_one=$(HOME="${TEST_DIR}/home" AIDEVOPS_SESSION_SCAN_COUNTER="$counter" \
		AIDEVOPS_SESSION_TIME_BATCH_CACHE="$cache" AIDEVOPS_SESSION_TIME_CACHE_ONLY=1 \
		session_time "$repo_one" --period all --format json)
	scans=0
	[[ -f "$counter" ]] && scans=$(wc -l <"$counter" | tr -d ' ')
	if [[ "$scans" != "0" ]] ||
		! printf '%s' "$output" | jq -e '.day.total_sessions == 2 and .month.total_sessions == 2' >/dev/null ||
		! printf '%s' "$cached_one" | jq -e '.day.total_sessions == 1 and .status != "unavailable"' >/dev/null; then
		print_result "$test_name" 1 "scans=${scans}; out=${output}; cached=${cached_one}"
		teardown
		return 0
	fi
	# Stale snapshot falls back to live SQLite query cleanly.
	python3 -c 'import glob, os, sys, time; old = time.time() - 7200; [os.utime(f, (old, old)) for f in glob.glob(sys.argv[1] + "*")]' "${state_file%.json}.db"
	HOME="${TEST_DIR}/home" AIDEVOPS_SESSION_SCAN_COUNTER="$counter" \
		AIDEVOPS_SESSION_TIME_STATE_FILE="$state_file" \
		AIDEVOPS_SESSION_TIME_STATE_SNAPSHOT=1 \
		AIDEVOPS_SESSION_TIME_STATE_MAX_AGE_SECONDS=60 \
		session_time "$repo_one" --period day --format json >/dev/null
	scans=0
	[[ -f "$counter" ]] && scans=$(wc -l <"$counter" | tr -d ' ')
	if [[ "$scans" != "1" ]]; then
		print_result "$test_name" 1 "stale snapshot did not fall back to SQLite scan (scans=${scans})"
		teardown
		return 0
	fi
	print_result "$test_name" 0
	teardown
	return 0
}

test_incremental_archive_resumes_and_append_continues() {
	local test_name="incremental archive resumes across budget pauses and continues on append"
	setup
	local archive_db="${TEST_DIR}/home/.local/share/opencode/opencode-archive.db"
	local state_file="${TEST_DIR}/session-time-state.json"
	create_session_db "$archive_db"
	local result=0
	PYTHONPATH="${SCRIPT_DIR}/.." python3 - "$archive_db" "$state_file" <<'PY' || result=1
import json
import sqlite3
import sys
import time
from pathlib import Path

from session_time_incremental import collect_sessions_incremental
from session_time_state import Scan, empty_state, load_state, save_state

archive_db, state_file = map(Path, sys.argv[1:])
home = archive_db.parents[3]
base = 1_000_000
now_ms = base + 20_000_000
with sqlite3.connect(archive_db) as conn:
    conn.executemany(
        "INSERT INTO session VALUES (?, ?, NULL, '/project')",
        [("s1", "First chat"), ("s2", "Second chat"), ("s3", "Third chat")],
    )
    conn.executemany(
        "INSERT INTO message(rowid, session_id, data, time_created) VALUES (?, ?, ?, ?)",
        [(1, "s1", json.dumps({"role": "assistant", "time": {"completed": base + 60000}}), base),
         (50001, "s2", json.dumps({"role": "assistant", "time": {"completed": base + 120000}}), base + 60000)],
    )

# Run 1: pause after chunk 1 (rowid 50000); archive must save identity and resume on Run 2.
state = empty_state()
scan = Scan(0, now_ms, time.monotonic() + 60, lambda: None)
def pause_after_first_chunk():
    save_state(state_file, state)
    scan.deadline = 0
scan.checkpoint = pause_after_first_chunk
_, ok, done, _ = collect_sessions_incremental(home, "", state, scan)
save_state(state_file, state)
assert ok and not done
saved = load_state(state_file)["sessions"][str(archive_db)]
assert saved["rowid"] == 50000 and saved["complete"] is False and saved.get("identity") is not None

# Run 2: resumes from rowid 50000 instead of resetting to 0, finishes and seals complete=True.
state2 = load_state(state_file)
rows2, ok2, done2, _ = collect_sessions_incremental(home, "", state2, Scan(0, now_ms, time.monotonic() + 60, lambda: None))
save_state(state_file, state2)
assert ok2 and done2 and sorted(r["session_id"] for r in rows2) == ["s1", "s2"]
saved2 = load_state(state_file)["sessions"][str(archive_db)]
assert saved2["complete"] is True and saved2["rowid"] == 50001 and saved2.get("anchor") is not None

# Run 3: append-only growth keeps existing s1/s2 state and scans only the new rowid.
with sqlite3.connect(archive_db) as conn:
    conn.execute(
        "INSERT INTO message(rowid, session_id, data, time_created) VALUES (50002, 's3', ?, ?)",
        (json.dumps({"role": "assistant", "time": {"completed": base + 180000}}), base + 120000),
    )
state3 = load_state(state_file)
state3["sessions"][str(archive_db)]["sessions"]["s1"]["marker_kept"] = True
rows3, ok3, done3, _ = collect_sessions_incremental(home, "", state3, Scan(0, now_ms, time.monotonic() + 60, lambda: None))
assert ok3 and done3 and sorted(r["session_id"] for r in rows3) == ["s1", "s2", "s3"]
assert state3["sessions"][str(archive_db)]["sessions"]["s1"].get("marker_kept") is True

# Run 4: deleting an earlier row fails the anchor check and resets cleanly.
with sqlite3.connect(archive_db) as conn:
    conn.execute("DELETE FROM message WHERE rowid = 1")
    conn.execute(
        "INSERT INTO message(rowid, session_id, data, time_created) VALUES (50003, 's3', ?, ?)",
        (json.dumps({"role": "assistant", "time": {"completed": base + 240000}}), base + 180000),
    )
rows4, ok4, done4, _ = collect_sessions_incremental(home, "", state3, Scan(0, now_ms, time.monotonic() + 60, lambda: None))
assert ok4 and done4 and sorted(r["session_id"] for r in rows4) == ["s2", "s3"]
PY
	print_result "$test_name" "$result"
	teardown
	return 0
}

test_settled_boundary_null_tail_and_stale_temp_cleanup() {
	local test_name="NULL time_created does not pin settled boundary and stale state temps are pruned"
	setup
	local live_db="${TEST_DIR}/home/.local/share/opencode/opencode.db"
	local state_file="${TEST_DIR}/session-time-state.json"
	create_session_db "$live_db"
	local result=0
	PYTHONPATH="${SCRIPT_DIR}/.." python3 - "$live_db" "$state_file" <<'PY' || result=1
import json
import os
import sqlite3
import sys
import time
from pathlib import Path

from session_time_incremental import scan_session_source
from session_time_state import Scan, empty_state, save_state

live_db, state_file = map(Path, sys.argv[1:])
now_ms = 21_000_000
with sqlite3.connect(live_db) as conn:
    conn.execute("INSERT INTO session VALUES ('s_tail', 'Live chat', NULL, '/project')")
    conn.executemany(
        "INSERT INTO message(rowid, session_id, data, time_created) VALUES (?, 's_tail', ?, ?)",
        [(1, '{"role":"user"}', None),
         (2, json.dumps({"role": "assistant", "time": {"completed": now_ms - 1000}}), now_ms - 2000),
         (50005, '{"role":"user"}', now_ms - 500)],
    )
entry_live = {"rowid": 0, "sessions": {}, "skipped": 0, "complete": False}
rows_live, ok_live, done_live, persisted_live = scan_session_source(
    live_db, entry_live, Scan(0, now_ms, time.monotonic() + 60, lambda: None)
)
assert ok_live and done_live and not persisted_live
assert entry_live["rowid"] == 1 and len(rows_live) == 1

stale_tmp = state_file.parent / f".{state_file.name}.stale"
fresh_tmp = state_file.parent / f".{state_file.name}.fresh"
stale_tmp.write_text("old")
fresh_tmp.write_text("new")
old_ts = time.time() - 7200
os.utime(stale_tmp, (old_ts, old_ts))
save_state(state_file, empty_state())
assert not stale_tmp.exists() and fresh_tmp.exists()
PY
	print_result "$test_name" "$result"
	teardown
	return 0
}

test_sqlite_state_incremental_checkpoint_and_json_migration() {
	local test_name="SQLite state checkpoints only dirty rows, migrates legacy JSON and keeps 0600 WAL"
	setup
	local state_file="${TEST_DIR}/session-time-state.json"
	local result=0
	PYTHONPATH="${SCRIPT_DIR}/.." python3 - "$state_file" <<'PY' || result=1
import json
import sqlite3
import stat
import sys
from pathlib import Path

from session_time_state import load_state, save_state, state_db_path, STATE_VERSION

state_file = Path(sys.argv[1])
legacy = {"version": STATE_VERSION, "obs": {"o1": {"rowid": 3, "skipped": 0, "rows": {"a": {"intervals": [], "directory": "/p"}}}},
          "sessions": {"/src.db": {"rowid": 7, "skipped": 1, "complete": True, "live_sig": [1, 2],
                                    "sessions": {"s1": {"session_id": "s1", "x": 1}, "s2": {"session_id": "s2", "x": 2}},
                                    "generations": {"g": {"rowid": 2, "sessions": {"s9": {"session_id": "s9"}}, "skipped": 0}}}}}
state_file.write_text(json.dumps(legacy))
state = load_state(state_file)
db_path = state_db_path(state_file)
assert db_path.suffix == ".db" and db_path.exists() and not state_file.exists()
assert stat.S_IMODE(db_path.stat().st_mode) == 0o600
assert state["sessions"] == legacy["sessions"] and state["obs"] == legacy["obs"]

conn = sqlite3.connect(db_path)
conn.execute("PRAGMA journal_mode").fetchone()
assert conn.execute("PRAGMA journal_mode").fetchone()[0] == "wal"
conn.close()

state["sessions"]["/src.db"]["sessions"]["s1"]["x"] = 99
state["sessions"]["/src.db"]["rowid"] = 8
del state["sessions"]["/src.db"]["sessions"]["s2"]
save_state(state_file, state)
reloaded = load_state(state_file)
entry = reloaded["sessions"]["/src.db"]
assert entry["rowid"] == 8 and set(entry["sessions"]) == {"s1"} and entry["sessions"]["s1"]["x"] == 99
assert entry["generations"]["g"]["sessions"] == {"s9": {"session_id": "s9"}}
assert reloaded["obs"] == legacy["obs"]

# Unchanged state writes no item rows.
save_state(state_file, reloaded)
del reloaded["obs"]["o1"]
save_state(state_file, reloaded)
assert load_state(state_file)["obs"] == {}
PY
	print_result "$test_name" "$result"
	teardown
	return 0
}

main() {
	if [[ ! -f "$SOURCE_SESSION_LIB" ]]; then
		echo "Session library not found: ${SOURCE_SESSION_LIB}" >&2
		return 1
	fi
	if ! command -v sqlite3 >/dev/null 2>&1; then
		echo "sqlite3 not available; skipping"
		return 0
	fi

	test_session_time_includes_archive_and_dedupes
	test_session_time_uses_observability_machine_floor
	test_session_time_repo_filter_treats_path_metacharacters_literally
	test_profile_periods_scan_once_and_union_attention
	test_cross_repo_all_batches_and_reuses_cycle_cache
	test_single_period_cycle_cache_round_trip
	test_partial_observability_unions_with_message_generation
	test_observability_sql_filters_old_and_other_roots
	test_malformed_numeric_rows_and_invalid_period
	test_value_options_validate_before_shift
	test_explicit_db_is_existing_read_only_file_and_cutoff_is_safe
	test_session_engine_sibling_modules_deploy_together
	test_incremental_time_order_matches_full_scan
	test_opencode_v2_sessions_are_read_from_session_v2
	test_unsupported_session_schema_reports_unavailable
	test_state_snapshot_batches_multi_root_without_db_scan
	test_incremental_archive_resumes_and_append_continues
	test_sqlite_state_incremental_checkpoint_and_json_migration
	test_settled_boundary_null_tail_and_stale_temp_cleanup
	test_session_time_includes_external_harnesses

	echo ""
	echo "Tests run: ${TESTS_RUN}"
	echo "Passed:    ${TESTS_PASSED}"
	echo "Failed:    ${TESTS_FAILED}"

	if [[ "$TESTS_FAILED" -gt 0 ]]; then
		return 1
	fi
	return 0
}

main "$@"
