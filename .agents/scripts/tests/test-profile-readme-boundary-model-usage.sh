#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Session-time, model-usage, lock and archive scenarios.
# Sourced by test-profile-readme-boundary.sh (GH#41811); not run alone.

test_session_time_vars_default_missing_null_values() {
	local test_name="session time vars default missing and null values"

	TEST_DIR=$(make_canonical_temp_dir) || return 1
	local stdout_file="${TEST_DIR}/stdout"
	local stderr_file="${TEST_DIR}/stderr"

	# shellcheck source=../profile-readme-data-lib.sh
	source "${SOURCE_DATA_LIB}"
	# shellcheck source=../profile-readme-render-lib.sh
	source "${SOURCE_RENDER_LIB}"

	local valid_json null_json empty_json assignments
	valid_json='{"interactive_human_hours":1.2,"interactive_machine_hours":0.3,"worker_human_hours":2,"worker_machine_hours":3,"total_human_hours":4,"total_machine_hours":5,"interactive_sessions":6,"worker_sessions":7}'
	null_json='{"interactive_human_hours":null,"interactive_machine_hours":null,"worker_human_hours":null,"worker_machine_hours":null,"total_human_hours":null,"total_machine_hours":null,"interactive_sessions":null,"worker_sessions":null}'
	empty_json='{}'

	if ! _generate_session_time_vars "${empty_json}" "${null_json}" "${valid_json}" "${valid_json}" >"${stdout_file}" 2>"${stderr_file}"; then
		print_result "${test_name}" 1 "session time var generation failed"
		return 0
	fi

	assignments=$(<"${stdout_file}")
	if grep -q 'printf: null' "${stderr_file}"; then
		print_result "${test_name}" 1 "printf emitted null numeric warning"
		return 0
	fi
	if grep -q 'null' "${stdout_file}"; then
		print_result "${test_name}" 1 "rendered shell assignments contain raw null"
		return 0
	fi

	local day_human day_interactive_machine day_worker_human day_worker day_total day_interactive day_workers
	local week_human week_interactive_machine week_worker_human week_worker week_total week_interactive week_workers
	local month_human month_interactive_machine month_worker_human month_worker month_total month_interactive month_workers
	local year_human year_interactive_machine year_worker_human year_worker year_total year_interactive year_workers
	eval "${assignments}"
	if [[ "${day_human}" != "0.0" || "${day_worker}" != "0.0" || "${day_total}" != "0.0" ]]; then
		print_result "${test_name}" 1 "missing day hour fields did not default to 0.0"
		return 0
	fi
	if [[ "${day_interactive}" != "0" || "${day_workers}" != "0" || "${week_interactive}" != "0" || "${week_workers}" != "0" ]]; then
		print_result "${test_name}" 1 "missing/null count fields did not default to 0"
		return 0
	fi
	if [[ "${month_human}" != "1.2" || "${month_worker_human}" != "2.0" || "${month_worker}" != "3.0" || "${month_total}" != "9.0" || "${month_interactive}" != "6" || "${month_workers}" != "7" ]]; then
		print_result "${test_name}" 1 "valid session data rendering changed"
		return 0
	fi
	if [[ "${year_human}" != "1.2" ]]; then
		print_result "${test_name}" 1 "user AI session hours were not limited to attended interactive time"
		return 0
	fi

	print_result "${test_name}" 0
	return 0
}

test_work_with_ai_worker_counts_above_thousand() {
	local test_name="work with AI worker counts above one thousand render"

	TEST_DIR=$(make_canonical_temp_dir) || return 1
	mkdir -p "${TEST_DIR}/home"

	# shellcheck source=../profile-readme-data-lib.sh
	source "${SOURCE_DATA_LIB}"
	# shellcheck source=../profile-readme-render-lib.sh
	source "${SOURCE_RENDER_LIB}"

	local screen_json day_json week_json month_json year_json output_file
	screen_json='{"today_hours":1,"week_hours":2,"month_hours":3,"year_hours":4}'
	day_json='{"interactive_human_hours":1,"interactive_machine_hours":0.5,"worker_human_hours":2,"worker_machine_hours":3,"total_human_hours":4,"total_machine_hours":5,"interactive_sessions":22,"worker_sessions":55}'
	week_json='{"interactive_human_hours":10,"interactive_machine_hours":1.5,"worker_human_hours":20,"worker_machine_hours":30,"total_human_hours":40,"total_machine_hours":50,"interactive_sessions":183,"worker_sessions":1080}'
	month_json='{"interactive_human_hours":100,"interactive_machine_hours":23.4,"worker_human_hours":200,"worker_machine_hours":300,"total_human_hours":400,"total_machine_hours":500,"interactive_sessions":497,"worker_sessions":1518}'
	year_json="${month_json}"
	output_file="${TEST_DIR}/work-with-ai.md"

	if ! HOME="${TEST_DIR}/home" _generate_work_with_ai_table \
		"${screen_json}" "${day_json}" "${week_json}" "${month_json}" "${year_json}" >"${output_file}"; then
		print_result "${test_name}" 1 "Work with AI table generation failed"
		return 0
	fi

	if ! grep -qF '| Worker sessions | 55 | 1,080 | 1,518 | 1,518 |' "${output_file}"; then
		print_result "${test_name}" 1 "four-digit worker session counts were not preserved and comma-formatted"
		return 0
	fi
	if ! grep -qF '| Metric | Yesterday | Prior 7 Days | Prior 28 Days | Prior 365 Days |' "${output_file}" ||
		! grep -qF 'Periods are completed local calendar days ending at midnight; today is excluded.' "${output_file}"; then
		print_result "${test_name}" 1 "completed-calendar-day labels or disclosure were not rendered"
		return 0
	fi

	if grep -qF '| Worker sessions | 55 | 0 | 0 | 0 |' "${output_file}"; then
		print_result "${test_name}" 1 "worker session counts regressed to zero after double-formatting"
		return 0
	fi

	if ! grep -qF '| Interactive human attention | 1.0h | 10.0h | 100.0h | 100.0h |' "${output_file}"; then
		print_result "${test_name}" 1 "user AI session hours were not limited to attended interactive time"
		return 0
	fi

	if grep -qF '| Interactive human attention | 1.5h | 11.5h | 123.4h | 123.4h |' "${output_file}"; then
		print_result "${test_name}" 1 "user AI session hours still include AI generation time"
		return 0
	fi

	print_result "${test_name}" 0
	return 0
}

test_work_with_ai_unavailable_is_not_zero() {
	local test_name="work with AI renders collector failures as unavailable"
	TEST_DIR=$(make_canonical_temp_dir) || return 1
	mkdir -p "${TEST_DIR}/home"
	# shellcheck source=../profile-readme-data-lib.sh
	source "${SOURCE_DATA_LIB}"
	# shellcheck source=../profile-readme-render-lib.sh
	source "${SOURCE_RENDER_LIB}"
	local screen_json unavailable_json output_file
	screen_json='{"today_hours":null,"week_hours":null,"month_hours":null,"year_hours":null,"periods":{"day":{"status":"unavailable"},"week":{"status":"unavailable"},"month":{"status":"unavailable"},"year":{"status":"unavailable"}}}'
	unavailable_json='{"status":"unavailable"}'
	output_file="${TEST_DIR}/unavailable.md"
	HOME="${TEST_DIR}/home" _generate_work_with_ai_table "$screen_json" "$unavailable_json" "$unavailable_json" "$unavailable_json" "$unavailable_json" >"$output_file"
	# Linux labels its row "Input activity (Linux)"; other platforms "Screen time".
	if ! grep -qE '^\| (Screen time|Input activity)' "$output_file" || ! grep -qF '| unavailable | unavailable | unavailable | unavailable |' "$output_file"; then
		print_result "$test_name" 1 "unavailable cells were not visibly rendered"
		return 0
	fi
	if grep -qF 'unavailableh' "$output_file"; then
		print_result "$test_name" 1 "unavailable status was formatted as a numeric hour value"
		return 0
	fi
	print_result "$test_name" 0
	return 0
}

test_model_usage_renders_activity_metrics_without_costs() {
	local test_name="model usage renders cache and session activity without cost or savings claims"
	TEST_DIR=$(make_canonical_temp_dir) || return 1
	# shellcheck source=../profile-readme-data-lib.sh
	source "$SOURCE_DATA_LIB"
	# shellcheck source=../profile-readme-render-lib.sh
	source "$SOURCE_RENDER_LIB"
	local model_json token_totals output_file
	# GH#32744: cache writes count as prompt tokens, and a dated model ID merges
	# into its undated display name instead of rendering a duplicate row.
	model_json='[{"model":"model-a","requests":2,"input_tokens":100,"output_tokens":900,"cache_read_tokens":850,"cache_write_tokens":100,"session_count":2,"total_session_count":3,"session_hours":1.5,"cost_total":0},{"model":"model-a-20250610","requests":1,"input_tokens":0,"output_tokens":0,"cache_read_tokens":50,"cache_write_tokens":0,"session_count":1,"total_session_count":3,"session_hours":0.5,"cost_total":0}]'
	token_totals=$(_token_totals_from_model_usage "$model_json")
	output_file="${TEST_DIR}/model-usage.md"
	_render_model_usage_table "AI Model Usage" "$model_json" "$token_totals" >"$output_file"

	if ! grep -Fq '| Model | Requests | Input | Output | Cache read | Cache write | Cache Hit-Rate % | Session Count | Session Hours |' "$output_file" ||
		! grep -Fq '| model-a | 3 | 100 | 900 | 900 | 100 | 81.8% | 3 | 2.0h |' "$output_file" ||
		! grep -Fq '| **Total** | **3** | **100** | **900** | **900** | **100** | **81.8%** | **3** | **2.0h** |' "$output_file" ||
		[[ "$(grep -c '^| model-a' "$output_file")" != "1" ]]; then
		print_result "$test_name" 1 "activity metric columns or values are missing"
		return 0
	fi
	if grep -Eq 'API Cost|Cache savings|Model savings|total saved|all-Opus' "$output_file"; then
		print_result "$test_name" 1 "obsolete cost or savings output remains"
		return 0
	fi
	print_result "$test_name" 0
	return 0
}

test_observability_model_usage_calculates_sessions_and_hours() {
	local test_name="observability model usage calculates distinct sessions and generation hours"
	TEST_DIR=$(make_canonical_temp_dir) || return 1
	# shellcheck source=../profile-readme-data-lib.sh
	source "$SOURCE_DATA_LIB"
	OBS_DB_FILE="${TEST_DIR}/llm-requests.db"
	sqlite3 "$OBS_DB_FILE" "
		CREATE TABLE llm_requests (
			timestamp TEXT, session_id TEXT, model_id TEXT, duration_ms INTEGER,
			tokens_input INTEGER, tokens_output INTEGER, tokens_cache_read INTEGER,
			tokens_cache_write INTEGER, cost REAL
		);
		INSERT INTO llm_requests VALUES
			('2026-09-01T00:00:00Z', 'session-1', 'model-a', 3600000, 10, 1, 100, 0, 1.0),
			('2026-09-01T01:00:00Z', 'session-1', 'model-a', 1800000, 20, 2, 200, 0, 1.0),
			('2026-09-01T02:00:00Z', 'session-2', 'model-a', 1800000, 30, 3, 300, 0, 1.0),
			('2026-09-01T03:00:00Z', 'session-2', 'model-b', 3600000, 40, 4, 400, 0, 1.0),
			('2026-09-01T04:00:00Z', 'session-2', 'model-c', 'corrupt', 50, 5, 500, 0, 1.0);"

	local result
	result=$(_get_model_usage_from_obs_db "")
	if ! printf '%s' "$result" | jq -e '
		(INDEX(.model)) as $models
		| ($models["model-a"].requests == 3)
		and ($models["model-a"].session_count == 2)
		and ($models["model-a"].total_session_count == 2)
		and ($models["model-a"].session_hours == 2)
		and ($models["model-b"].session_count == 1)
		and ($models["model-b"].session_hours == 1)
		and ($models["model-c"].session_hours == null)
	' >/dev/null; then
		print_result "$test_name" 1 "unexpected observability aggregation: ${result}"
		return 0
	fi
	print_result "$test_name" 0
	return 0
}

test_opencode_model_usage_deduplicates_variants_and_rejects_partial_duration() {
	local test_name="OpenCode model usage deduplicates normalized sessions and leaves incomplete duration unavailable"
	TEST_DIR=$(make_canonical_temp_dir) || return 1
	# shellcheck source=../profile-readme-data-lib.sh
	source "$SOURCE_DATA_LIB"
	OPENCODE_DB_FILE="${TEST_DIR}/opencode.db"
	OPENCODE_ARCHIVE_DB_FILE="${TEST_DIR}/missing-archive.db"
	sqlite3 "$OPENCODE_DB_FILE" "
		CREATE TABLE message (id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER, time_updated INTEGER, data TEXT);
		INSERT INTO message VALUES
			('message-1', 'session-1', 0, 0, json_object('role', 'assistant', 'modelID', 'model-a-20260101', 'tokens', json_object('input', 10, 'output', 1, 'cache', json_object('read', 100, 'write', 0)), 'time', json_object('created', 0, 'completed', 3600000))),
			('message-2', 'session-1', 0, 0, json_object('role', 'assistant', 'modelID', 'model-a-20260202', 'tokens', json_object('input', 20, 'output', 2, 'cache', json_object('read', 200, 'write', 0)), 'time', json_object('created', 3600000, 'completed', 7200000))),
			('message-3', 'session-1', 0, 0, json_object('role', 'assistant', 'modelID', 'model-b', 'tokens', json_object('input', 30, 'output', 3, 'cache', json_object('read', 300, 'write', 0)), 'time', json_object('created', 7200000))),
			('message-4', 'session-1', 0, 0, json_object('role', 'assistant', 'modelID', 'model-c', 'tokens', json_object('input', 40, 'output', 4, 'cache', json_object('read', 400, 'write', 0)), 'time', json_object('created', 'corrupt', 'completed', 'corrupt')));"

	local result
	result=$(_get_model_usage_from_opencode)
	if ! printf '%s' "$result" | jq -e '
		(INDEX(.model)) as $models
		| ($models["model-a"].requests == 2)
		and ($models["model-a"].session_count == 1)
		and ($models["model-a"].total_session_count == 1)
		and ($models["model-a"].session_hours == 2)
		and ($models["model-b"].session_hours == null)
		and ($models["model-c"].session_hours == null)
	' >/dev/null; then
		print_result "$test_name" 1 "unexpected OpenCode aggregation: ${result}"
		return 0
	fi
	print_result "$test_name" 0
	return 0
}

test_jsonl_model_usage_rejects_partial_duration() {
	local test_name="JSONL model usage leaves partial duration unavailable"
	TEST_DIR=$(make_canonical_temp_dir) || return 1
	# shellcheck source=../profile-readme-data-lib.sh
	source "$SOURCE_DATA_LIB"
	METRICS_FILE="${TEST_DIR}/metrics.jsonl"
	cat >"$METRICS_FILE" <<'EOF'
{"model":"model-a","session_id":"session-1","duration_ms":3600000,"input_tokens":10,"output_tokens":1,"cache_read_tokens":100,"cache_write_tokens":0,"cost_total":1,"recorded_at":"2026-09-01T00:00:00Z"}
{"model":"model-a","session_id":"session-2","input_tokens":20,"output_tokens":2,"cache_read_tokens":200,"cache_write_tokens":0,"cost_total":1,"recorded_at":"2026-09-01T01:00:00Z"}
EOF

	local result
	result=$(_get_model_usage_from_jsonl all)
	if ! printf '%s' "$result" | jq -e '.[0].session_count == 2 and .[0].total_session_count == 2 and .[0].session_hours == null' >/dev/null; then
		print_result "$test_name" 1 "unexpected JSONL aggregation: ${result}"
		return 0
	fi
	print_result "$test_name" 0
	return 0
}

test_screen_json_paths_are_optional_and_fail_visibly() {
	local test_name="screen JSON paths are optional and invalid payloads remain visibly unavailable"
	TEST_DIR=$(make_canonical_temp_dir) || return 1
	# shellcheck source=../profile-readme-render-lib.sh
	source "$SOURCE_RENDER_LIB"
	local assignments screen_today screen_status screen_source
	assignments=$(_generate_screen_time_vars '{}')
	eval "$assignments"
	if [[ "$screen_today" != "$PROFILE_STATUS_UNAVAILABLE" || "$screen_status" != "$PROFILE_STATUS_UNAVAILABLE" || "$screen_source" != "$PROFILE_STATUS_UNAVAILABLE" ]]; then
		print_result "$test_name" 1 "missing paths were not rendered unavailable: ${assignments}"
		return 0
	fi
	local warning_file="${TEST_DIR}/screen-warning"
	assignments=$(_generate_screen_time_vars '' 2>"$warning_file")
	eval "$assignments"
	if [[ "$screen_today" != "$PROFILE_STATUS_UNAVAILABLE" || "$screen_status" != "$PROFILE_STATUS_UNAVAILABLE" || "$screen_source" != "$PROFILE_STATUS_UNAVAILABLE" ]] ||
		! grep -qF 'screen-time payload is invalid' "$warning_file"; then
		print_result "$test_name" 1 "empty screen payload failure was not visible"
		return 0
	fi
	assignments=$(_generate_screen_time_vars 'not-json' 2>"$warning_file")
	eval "$assignments"
	if [[ "$screen_status" != "$PROFILE_STATUS_UNAVAILABLE" || "$screen_source" != "$PROFILE_STATUS_UNAVAILABLE" ]] ||
		! grep -qF 'screen-time payload is invalid' "$warning_file"; then
		print_result "$test_name" 1 "malformed screen payload failure was not visible"
		return 0
	fi
	# macOS input-activity row reuses the screen formatting; null periods stay unavailable.
	local input_row input_note
	eval "$(_generate_input_activity_vars '{"today_hours":1.25,"week_hours":7,"month_hours":20,"year_hours":null,"periods":{"month":{"status":"ok","source":"macos-input-activity:idle-cutoff-300s"}}}' "Input activity (Mac)")"
	if [[ "$input_row" != "| Input activity (Mac) | 1.3h | 7h | 20h | unavailable |" || "$input_note" != *"from macos-input-activity:idle-cutoff-300s"* ]]; then
		print_result "$test_name" 1 "macOS input-activity row or note malformed: ${input_row} / ${input_note}"
		return 0
	fi
	# Linux evidence names whether a desktop or only terminals were measured.
	if [[ "$(_input_evidence_note '{"evidence":["tty-atime"]}')" != *"terminal input only; no desktop session"* ||
	"$(_input_evidence_note '{"evidence":["gnome-idle-monitor","tty-atime"]}')" != *"desktop and terminal input"* ||
	"$(_input_evidence_note '{"evidence":["graphical-idle-unavailable","tty-atime"]}')" != *"idle time was unreadable"* ||
	-n "$(_input_evidence_note '{}')" ]]; then
		print_result "$test_name" 1 "Linux input evidence note did not distinguish desktop from terminal input"
		return 0
	fi
	print_result "$test_name" 0
	return 0
}

test_top_apps_batches_jq_processing() {
	local test_name="top-app rendering batches jq processing"
	TEST_DIR=$(make_canonical_temp_dir) || return 1
	# shellcheck source=../profile-readme-render-lib.sh
	source "$SOURCE_RENDER_LIB"
	local db_path="${TEST_DIR}/knowledgeC.db"
	local now core_now
	now=$(date +%s)
	# Production reports completed calendar days and excludes today. Place the
	# fixture one day back so it remains inside the prior-day windows.
	core_now=$((now - 978307200 - 86400))
	sqlite3 "$db_path" "
		CREATE TABLE ZOBJECT (ZSTREAMNAME TEXT,ZCREATIONDATE REAL,ZVALUEINTEGER INTEGER,ZSTARTDATE REAL,ZENDDATE REAL,ZVALUESTRING TEXT);
		WITH RECURSIVE rows(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM rows WHERE i < 10)
		INSERT INTO ZOBJECT (ZSTREAMNAME,ZSTARTDATE,ZENDDATE,ZVALUESTRING)
		SELECT '/app/usage', ${core_now} - 86400 - i*600, ${core_now} - 86400 - i*600 + 300, 'fixture.app.' || i FROM rows;"
	local real_jq wrapper_dir count_file
	real_jq=$(command -v jq)
	wrapper_dir="${TEST_DIR}/bin"
	count_file="${TEST_DIR}/jq-count"
	mkdir -p "$wrapper_dir"
	cat >"${wrapper_dir}/jq" <<EOF
#!/usr/bin/env bash
printf '1\n' >>"${count_file}"
exec "${real_jq}" "\$@"
EOF
	chmod +x "${wrapper_dir}/jq"
	local result
	result=$(
		uname() { printf '%s\n' Darwin; }
		SCRIPT_DIR="${SOURCE_RENDER_LIB%/*}"
		PATH="${wrapper_dir}:${PATH}"
		export SCRIPT_DIR PATH
		AIDEVOPS_KNOWLEDGE_DB="$db_path" AIDEVOPS_SCREEN_TIME_NOW_EPOCH="$now" _get_top_apps
	)
	local jq_calls app_count
	jq_calls=$(wc -l <"$count_file" | tr -d ' ')
	app_count=$(printf '%s' "$result" | "$real_jq" -r 'length')
	if [[ "$jq_calls" -gt 2 || "$app_count" != "10" ]]; then
		print_result "$test_name" 1 "expected 10 apps with at most two jq processes, apps=${app_count} jq_calls=${jq_calls}"
		return 0
	fi
	print_result "$test_name" 0
	return 0
}

test_profile_update_lock_is_bounded() {
	local test_name="profile update lock uses portable mtime and remains token-owned, race-safe, and stale-recoverable"
	TEST_DIR=$(make_canonical_temp_dir) || return 1
	local result
	result=$(
		set -- help
		# shellcheck source=../profile-readme-helper.sh
		source "$SOURCE_HELPER" >/dev/null
		HOME="${TEST_DIR}/home"
		export HOME
		local delegated_mtime
		delegated_mtime=$(
			_file_mtime_epoch() { printf '%s\n' 1234567890; }
			_profile_lock_mtime "${TEST_DIR}/delegation-probe"
		)
		if [[ "$delegated_mtime" != "1234567890" ]]; then
			printf '%s\n' portable-mtime-not-used
			return 0
		fi
		_acquire_profile_update_lock
		local owner_token="$PROFILE_UPDATE_LOCK_TOKEN"
		if HOME="$HOME" bash -c 'set -- help; source "$1" >/dev/null; _acquire_profile_update_lock' _ "$SOURCE_HELPER" 2>/dev/null; then
			printf '%s\n' overlap-accepted
			return 0
		fi
		# Public CLI commands skip benign overlap successfully, without entering
		# publication or changing the existing owner's lock.
		local action
		for action in update update-contributions; do
			if ! HOME="$HOME" bash "$SOURCE_HELPER" "$action" >/dev/null 2>&1; then
				printf '%s\n' overlap-recorded-as-failure
				return 0
			fi
			[[ "$(_profile_lock_owner "$(_profile_update_lock_dir)")" == "$owner_token|"* ]] || {
				printf '%s\n' overlap-changed-owner
				return 0
			}
		done
		PROFILE_UPDATE_LOCK_TOKEN="not-the-owner"
		if _release_profile_update_lock 2>/dev/null; then
			printf '%s\n' non-owner-released
			return 0
		fi
		local lock_dir
		lock_dir=$(_profile_update_lock_dir)
		[[ -d "$lock_dir" ]] || {
			printf '%s\n' lock-lost
			return 0
		}
		PROFILE_UPDATE_LOCK_TOKEN="$owner_token"
		_release_profile_update_lock

		# A fresh PID-less directory receives a grace period rather than deletion.
		mkdir -p "$lock_dir"
		PROFILE_UPDATE_LOCK_GRACE_SECONDS=60
		if _acquire_profile_update_lock 2>/dev/null; then
			printf '%s\n' pidless-grace-bypassed
			return 0
		fi
		PROFILE_UPDATE_LOCK_GRACE_SECONDS=0
		_acquire_profile_update_lock
		local recovered_token="$PROFILE_UPDATE_LOCK_TOKEN"
		[[ -n "$recovered_token" && "$recovered_token" != "$owner_token" ]] || {
			printf '%s\n' token-not-unique
			return 0
		}
		printf '%s\n' stale-recovered
		_release_profile_update_lock
	)
	if [[ "$result" != "stale-recovered" ]]; then
		print_result "$test_name" 1 "unexpected lock result: ${result}"
		return 0
	fi
	print_result "$test_name" 0
	return 0
}

test_all_time_model_usage_prefers_larger_complete_source() {
	local test_name="all-time model usage prefers larger complete source"

	# Simulate the OpenCode-schema drift case where message JSON all-time data is
	# stale for one current model even though its older aggregate request count is
	# larger than observability's complete current population.
	_get_model_usage_from_obs_db() {
		local date_filter="${1:-}"
		if [[ -n "${date_filter}" ]]; then
			printf '%s\n' '[{"model":"obs-model","requests":20,"input_tokens":200,"output_tokens":20,"cache_read_tokens":2000,"cache_write_tokens":0,"cost_total":2}]'
			return 0
		fi
		printf '%s\n' '[{"model":"obs-model","requests":30,"input_tokens":300,"output_tokens":30,"cache_read_tokens":3000,"cache_write_tokens":0,"cost_total":3}]'
		return 0
	}

	_get_model_usage_from_opencode() {
		printf '%s\n' '[{"model":"obs-model","requests":10,"input_tokens":100,"output_tokens":10,"cache_read_tokens":1000,"cache_write_tokens":0,"cost_total":1},{"model":"old-model","requests":100,"input_tokens":1000,"output_tokens":100,"cache_read_tokens":10000,"cache_write_tokens":0,"cost_total":10}]'
		return 0
	}

	local result model
	result=$(_get_model_usage all)
	model=$(printf '%s' "${result}" | jq -r '.[0].model')

	if [[ "${model}" != "obs-model" ]]; then
		print_result "${test_name}" 1 "expected obs-model, got ${model}"
		return 0
	fi

	print_result "${test_name}" 0
	return 0
}

test_model_usage_undercut_handles_missing_candidate_model() {
	local test_name="model usage undercut handles missing candidate model"
	local candidate_json reference_json

	# shellcheck source=../profile-readme-data-lib.sh
	source "${SOURCE_DATA_LIB}"

	candidate_json='[{"model":"other-model","requests":5,"input_tokens":50,"output_tokens":5,"cache_read_tokens":500}]'
	reference_json='[{"model":"missing-model","requests":1,"input_tokens":10,"output_tokens":1,"cache_read_tokens":100}]'

	if ! _model_usage_undercuts_reference "${candidate_json}" "${reference_json}"; then
		print_result "${test_name}" 1 "missing candidate model did not undercut reference"
		return 0
	fi

	print_result "${test_name}" 0
	return 0
}

test_all_time_token_totals_prefers_largest_population() {
	local test_name="all-time token totals prefer largest population"

	_token_totals_from_obs_db() {
		local period="${1:-30d}"
		[[ "${period}" == "all" ]] || return 1
		printf '%s\n' '{"total_input":20,"total_output":20,"total_cache_read":20,"total_cache_write":0}'
		return 0
	}

	_token_totals_from_opencode_db() {
		printf '%s\n' '{"total_input":10,"total_output":10,"total_cache_read":10,"total_cache_write":0}'
		return 0
	}

	_token_totals_from_jsonl() {
		local period="${1:-30d}"
		[[ "${period}" == "all" ]] || return 1
		printf '%s\n' '{"total_input":5,"total_output":5,"total_cache_read":5,"total_cache_write":0}'
		return 0
	}

	local result total_all
	result=$(_get_token_totals all)
	total_all=$(printf '%s' "${result}" | jq -r '.total_all')

	if [[ "${total_all}" != "60" ]]; then
		print_result "${test_name}" 1 "expected total_all=60, got ${total_all}"
		return 0
	fi

	print_result "${test_name}" 0
	return 0
}

test_token_totals_from_selected_model_population_are_equivalent() {
	local test_name="selected model population derives equivalent token totals"
	local model_json expected actual
	model_json='[
		{"model":"one","requests":2,"input_tokens":100,"output_tokens":20,"cache_read_tokens":300,"cache_write_tokens":10,"cost_total":1},
		{"model":"two","requests":3,"input_tokens":50,"output_tokens":30,"cache_read_tokens":100,"cache_write_tokens":5,"cost_total":2}
	]'
	expected=$(_token_totals_enrich '{"total_input":150,"total_output":50,"total_cache_read":400,"total_cache_write":15}')
	actual=$(_token_totals_from_model_usage "$model_json")
	if [[ "$(printf '%s' "$actual" | jq -S -c .)" != "$(printf '%s' "$expected" | jq -S -c .)" ]]; then
		print_result "$test_name" 1 "expected=${expected} actual=${actual}"
		return 0
	fi
	print_result "$test_name" 0
	return 0
}

_assert_profile_bundle_jsonl_fallbacks() {
	local test_name="$1"
	local calls_file="$2"
	local bundle=""
	: >"$calls_file"
	_get_model_usage_from_obs_db() {
		local date_filter="${1:-}"
		[[ -n "$date_filter" ]] && printf '%s\n' recent-empty >>"$calls_file" || printf '%s\n' all-empty >>"$calls_file"
		printf '%s\n' '[]'
		return 0
	}
	_get_model_usage_from_opencode() {
		printf '%s\n' opencode-empty >>"$calls_file"
		printf '%s\n' '[]'
		return 0
	}
	_get_model_usage_from_jsonl() {
		local period="$1"
		printf 'jsonl-%s\n' "$period" >>"$calls_file"
		printf '[{"model":"fallback-%s","requests":1,"input_tokens":1,"output_tokens":1,"cache_read_tokens":1,"cache_write_tokens":0,"cost_total":1}]\n' "$period"
		return 0
	}
	bundle=$(_get_profile_model_usage_bundle)
	if [[ "$(printf '%s' "$bundle" | jq -r '.week[0].model')" != "fallback-7d" ||
	"$(printf '%s' "$bundle" | jq -r '.recent[0].model')" != "fallback-30d" ||
	"$(printf '%s' "$bundle" | jq -r '.all[0].model')" != "fallback-all" ||
	"$(grep -c '^jsonl-' "$calls_file" || true)" != "3" ]]; then
		print_result "$test_name" 1 "fallback selection changed: calls=$(tr '\n' ' ' <"$calls_file") bundle=${bundle}"
		return 1
	fi
	: >"$calls_file"
	_get_model_usage_from_jsonl() {
		local period="$1"
		printf 'jsonl-empty-%s\n' "$period" >>"$calls_file"
		printf '%s\n' '[]'
		return 0
	}
	bundle=$(_get_profile_model_usage_bundle)
	if [[ "$(printf '%s' "$bundle" | jq -r '.week | length')" != "0" ||
	"$(printf '%s' "$bundle" | jq -r '.recent | length')" != "0" ||
	"$(printf '%s' "$bundle" | jq -r '.all | length')" != "0" ||
	"$(grep -c '^jsonl-empty-' "$calls_file" || true)" != "3" ]]; then
		print_result "$test_name" 1 "empty fallback should remain empty only after JSONL check: calls=$(tr '\n' ' ' <"$calls_file") bundle=${bundle}"
		return 1
	fi
	return 0
}

test_profile_model_bundle_scans_each_population_once() {
	local test_name="profile model bundle scans each required population once"
	TEST_DIR=$(make_canonical_temp_dir) || return 1
	local calls_file="${TEST_DIR}/model-source-calls"
	local stub_week_json='[{"model":"obs","requests":1,"input_tokens":10,"output_tokens":1,"cache_read_tokens":100,"cache_write_tokens":0,"cost_total":1}]'
	_get_model_usage_from_obs_db() {
		local date_filter="${1:-}"
		case "$date_filter" in
		7d)
			printf '%s\n' week >>"$calls_file"
			printf '%s\n' "$stub_week_json"
			;;
		30d)
			printf '%s\n' recent >>"$calls_file"
			printf '%s\n' '[{"model":"obs","requests":2,"input_tokens":20,"output_tokens":2,"cache_read_tokens":200,"cache_write_tokens":1,"cost_total":1}]'
			;;
		*)
			printf '%s\n' all >>"$calls_file"
			printf '%s\n' '[{"model":"obs","requests":5,"input_tokens":50,"output_tokens":5,"cache_read_tokens":500,"cache_write_tokens":2,"cost_total":2}]'
			;;
		esac
		return 0
	}
	_get_model_usage_from_opencode() {
		printf '%s\n' opencode >>"$calls_file"
		printf '%s\n' '[{"model":"obs","requests":4,"input_tokens":40,"output_tokens":4,"cache_read_tokens":400,"cache_write_tokens":2,"cost_total":2}]'
		return 0
	}
	_get_model_usage_from_jsonl() {
		local period="$1"
		printf 'jsonl-%s\n' "$period" >>"$calls_file"
		printf '%s\n' '[]'
		return 0
	}

	local bundle week_total recent_total all_total
	bundle=$(_get_profile_model_usage_bundle)
	week_total=$(_token_totals_from_model_usage "$(printf '%s' "$bundle" | jq -c '.week')")
	recent_total=$(_token_totals_from_model_usage "$(printf '%s' "$bundle" | jq -c '.recent')")
	all_total=$(_token_totals_from_model_usage "$(printf '%s' "$bundle" | jq -c '.all')")
	if [[ "$(grep -c '^week$' "$calls_file" || true)" != "1" ||
	"$(grep -c '^recent$' "$calls_file" || true)" != "1" ||
	"$(grep -c '^all$' "$calls_file" || true)" != "1" ||
	"$(grep -c '^opencode$' "$calls_file" || true)" != "1" ||
	"$(grep -c '^jsonl-' "$calls_file" || true)" != "0" ]]; then
		print_result "$test_name" 1 "unexpected source calls: $(tr '\n' ' ' <"$calls_file")"
		return 0
	fi
	if [[ "$(printf '%s' "$week_total" | jq -r '.total_all')" != "111" ||
	"$(printf '%s' "$recent_total" | jq -r '.total_all')" != "223" ||
	"$(printf '%s' "$all_total" | jq -r '.total_all')" != "557" ]]; then
		print_result "$test_name" 1 "derived totals mismatch week=${week_total} recent=${recent_total} all=${all_total}"
		return 0
	fi
	# Active observability with zero 7d rows must keep week empty without falling back to JSONL.
	: >"$calls_file"
	stub_week_json='[]'
	bundle=$(_get_profile_model_usage_bundle)
	if [[ "$(printf '%s' "$bundle" | jq -r '.week | length')" != "0" ||
	"$(grep -c '^jsonl-' "$calls_file" || true)" != "0" ]]; then
		print_result "$test_name" 1 "empty 7d obs leaked JSONL fallback: calls=$(tr '\n' ' ' <"$calls_file") bundle=${bundle}"
		return 0
	fi
	_assert_profile_bundle_jsonl_fallbacks "$test_name" "$calls_file" || return 0
	print_result "$test_name" 0
	return 0
}

test_incomplete_observability_keeps_published_model_usage() {
	local test_name="incomplete observability keeps published model usage instead of fallback populations"
	TEST_DIR=$(make_canonical_temp_dir) || return 1
	local calls_file="${TEST_DIR}/model-source-calls" readme="${TEST_DIR}/README.md"
	cat >"$readme" <<'EOF'
<!-- STATS-START -->
## Work with AI

| Metric | Yesterday |

## AI Model Usage (last 7 days)

| model-a | 3 |

_3 total tokens processed. 50% cache hit rate._

## AI Model Usage (last 30 days)

| model-a | 7 |

_7 total tokens processed. 50% cache hit rate._

## AI Model Usage (all time)

| model-a | 9 |

_9 total tokens processed. 50% cache hit rate._
<!-- STATS-END -->

## AI Model Usage notes outside the stats markers
EOF
	local result
	result=$(
		# t19429: a timed-out or still-indexing observability source must not be
		# replaced by the legacy JSONL or OpenCode populations.
		_get_model_usage_from_obs_db() {
			printf '%s\n' obs >>"$calls_file"
			return "$PROFILE_SOURCE_INCOMPLETE"
		}
		_get_model_usage_from_opencode() {
			printf '%s\n' opencode >>"$calls_file"
			printf '%s\n' '[{"model":"opencode","requests":1}]'
			return 0
		}
		_get_model_usage_from_jsonl() {
			printf '%s\n' jsonl >>"$calls_file"
			printf '%s\n' '[{"model":"jsonl","requests":12}]'
			return 0
		}
		# shellcheck source=../profile-readme-render-lib.sh
		source "$SOURCE_RENDER_LIB"
		[[ "$(_get_profile_model_usage_bundle | jq -r '.status')" == "incomplete" ]] || {
			printf '%s\n' bundle-not-incomplete
			return 0
		}
		if grep -Eq '^(opencode|jsonl)$' "$calls_file"; then
			printf '%s\n' fallback-population-read
			return 0
		fi
		local preserved
		preserved=$(_render_preserved_model_usage_sections "$readme")
		if [[ "$preserved" != *"## AI Model Usage (last 7 days)"*"| model-a | 3 |"*"## AI Model Usage (last 30 days)"*"| model-a | 7 |"*"## AI Model Usage (all time)"*"| model-a | 9 |"* ]] ||
			[[ "$preserved" == *"Work with AI"* || "$preserved" == *"outside the stats markers"* ]]; then
			printf 'sections-not-preserved:%s\n' "$preserved"
			return 0
		fi
		[[ "$(_render_preserved_model_usage_sections "${TEST_DIR}/missing.md")" == *"still being indexed"* ]] || {
			printf '%s\n' no-placeholder
			return 0
		}
		printf '%s\n' preserved
	)
	if [[ "$result" != "preserved" ]]; then
		print_result "$test_name" 1 "unexpected result: ${result}"
		return 0
	fi
	print_result "$test_name" 0
	return 0
}

test_incomplete_session_time_keeps_published_work_section() {
	local test_name="incomplete session-time keeps the published Work with AI section"
	TEST_DIR=$(make_canonical_temp_dir) || return 1
	local readme="${TEST_DIR}/README.md"
	cat >"$readme" <<'EOF'
<!-- STATS-START -->
## Work with AI

| Interactive human attention | 3.5h |

## AI Model Usage (all time)

| model-a | 9 |
<!-- STATS-END -->
EOF
	local result
	result=$(
		# shellcheck source=../profile-readme-render-lib.sh
		source "$SOURCE_RENDER_LIB"
		local kept
		kept=$(_render_preserved_work_with_ai_section "$readme") || {
			printf '%s\n' no-section
			return 0
		}
		if [[ "$kept" != *"| Interactive human attention | 3.5h |"* || "$kept" == *"model-a"* ]]; then
			printf 'wrong-section:%s\n' "$kept"
			return 0
		fi
		if _render_preserved_work_with_ai_section "${TEST_DIR}/missing.md" >/dev/null; then
			printf '%s\n' missing-readme-rendered
			return 0
		fi
		printf '%s\n' preserved
	)
	if [[ "$result" != "preserved" ]]; then
		print_result "$test_name" 1 "unexpected result: ${result}"
		return 0
	fi
	print_result "$test_name" 0
	return 0
}

test_opencode_usage_upper_bound_and_incomplete_warning() {
	local test_name="OpenCode upper bound skips full scan when obs dominates and incomplete session-time warns"
	TEST_DIR=$(make_canonical_temp_dir) || return 1
	local oc_db="${TEST_DIR}/opencode.db"
	local stub_dir="${TEST_DIR}/stubs"
	local err_file="${TEST_DIR}/session-err.log"
	mkdir -p "$stub_dir"
	sqlite3 "$oc_db" "CREATE TABLE message (session_id TEXT, data TEXT);
		INSERT INTO message VALUES ('s1', '{\"role\":\"assistant\",\"modelID\":\"m1\",\"tokens\":{\"input\":10,\"output\":5,\"cache\":{\"read\":0,\"write\":0}},\"time\":{\"created\":1000,\"completed\":2000}}');
		INSERT INTO message VALUES ('s1', '{\"role\":\"user\"}');"
	cat >"${stub_dir}/contributor-activity-helper.sh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' '{"day":{"status":"incomplete","incomplete_sources":["opencode-archive.db (500/900)"]},"week":{"status":"incomplete"},"28d":{"status":"incomplete"},"year":{"status":"incomplete"}}'
EOF
	chmod +x "${stub_dir}/contributor-activity-helper.sh"

	local result scan_marker="${TEST_DIR}/full-scan-called"
	result=$(
		unset _PROFILE_README_DATA_LIB_LOADED
		# shellcheck source=../profile-readme-data-lib.sh
		source "$SOURCE_DATA_LIB"
		OPENCODE_DB_FILE="$oc_db"
		OPENCODE_ARCHIVE_DB_FILE="${TEST_DIR}/missing-archive.db"
		_profile_sqlite_read() {
			printf 'called\n' >>"$scan_marker"
			printf '%s\n' '[{"model":"m1","requests":1,"input_tokens":10,"output_tokens":5,"cache_read_tokens":0,"cache_write_tokens":0}]'
			return 0
		}
		skipped=$(_get_model_usage_from_opencode 2)
		if [[ -n "$skipped" || -e "$scan_marker" ]]; then
			printf 'unexpected-scan:%s\n' "$skipped"
			return 0
		fi
		scanned=$(_get_model_usage_from_opencode 1)
		if [[ ! -f "$scan_marker" || "$(printf '%s' "$scanned" | jq -r '.[0].model')" != "m1" ]]; then
			printf 'missing-scan:%s\n' "$scanned"
			return 0
		fi
		SCRIPT_DIR="$stub_dir" AIDEVOPS_SESSION_TIME_STATE_FILE="${TEST_DIR}/state.json" \
			_get_profile_session_times >/dev/null 2>"$err_file"
		grep -Fq 'session-time collection incomplete (opencode-archive.db (500/900))' "$err_file" || {
			printf 'missing-warn:%s\n' "$(cat "$err_file")"
			return 0
		}
		printf '%s\n' ok
	)
	if [[ "$result" != "ok" ]]; then
		print_result "$test_name" 1 "unexpected result: ${result}"
		return 0
	fi
	print_result "$test_name" 0
	return 0
}

test_archive_capture_python39_zip_compatibility() {
	local test_name="publication archive capture supports Python 3.9 zip and rejects incomplete records"
	TEST_DIR=$(make_canonical_temp_dir) || return 1
	if python3 - "${SOURCE_HELPER%/*}" "$TEST_DIR" <<'PY'; then
import json
from pathlib import Path
import sys
from unittest.mock import patch

sys.path.insert(0, sys.argv[1])
import worktree_archive_deletions as capture

# Model the Python 3.9 zip signature even on newer Linux CI interpreters.
def legacy_zip(*iterables):
    return zip(*iterables)

root = Path(sys.argv[2])
oid = "a" * 40
raw = f":100644 000000 {oid} {'0' * 40} D\0deleted.txt\0".encode()
with patch.object(capture, "zip", legacy_zip, create=True):
    for name, payload in (("empty", b""), ("deleted", raw)):
        archive = root / name
        archive.mkdir()
        with patch.object(capture, "git", side_effect=lambda *args: payload if "--raw" in args else b""):
            capture.capture(root, archive)
        assert (archive / "diff.patch").read_bytes() == b""
        assert (archive / "staged.patch").read_bytes() == b""
        if payload:
            expected = [[b"deleted.txt".hex(), "100644", oid]]
            assert json.loads((archive / capture.NAME).read_text()) == {
                "staged": expected, "unstaged": expected}
        else:
            assert not (archive / capture.NAME).exists()
    with patch.object(capture, "git", return_value=b"orphan-header\0"):
        try:
            capture.capture(root, root)
        except ValueError as error:
            assert str(error) == "incomplete deletion record"
        else:
            raise AssertionError("incomplete deletion record accepted")
PY
		print_result "$test_name" 0
	else
		print_result "$test_name" 1 "Python 3.9-compatible capture or malformed-record guard failed"
	fi
	return 0
}

test_usage_rollup_message_replays() {
	local test_name="Usage rollup deduplicates messages across refreshes and rebuilds"
	TEST_DIR=$(make_canonical_temp_dir) || return 1
	if (
		# shellcheck source=../profile-readme-usage-rollup-lib.sh
		source "${SCRIPT_DIR}/../profile-readme-usage-rollup-lib.sh"
		OBS_DB_FILE="${TEST_DIR}/source.db"
		PROFILE_USAGE_ROLLUP_DB_FILE="${TEST_DIR}/rollup.db"
		PROFILE_USAGE_ROLLUP_CHUNK_ROWS=1
		sqlite3 "$OBS_DB_FILE" "
			CREATE TABLE llm_requests(timestamp,model_id,session_id,message_id,tokens_input,tokens_output,
				tokens_cache_read,tokens_cache_write,cost,duration_ms);
			INSERT INTO llm_requests VALUES(strftime('%Y-%m-%dT%H','now','-1 hour'),'demo','s','a',10,1,90,0,1,3600000);" || exit 1
		[[ "$(_profile_usage_rollup_refresh)" == complete ]] || exit 1
		sqlite3 "$OBS_DB_FILE" "
			INSERT INTO llm_requests VALUES(strftime('%Y-%m-%dT%H','now'),'demo','s','a',10,1,90,0,1,3600000),
				(strftime('%Y-%m-%dT%H','now'),'demo','s','b',100,1,0,0,1,3600000);" || exit 1
		local pass period
		for pass in incremental repeat rebuild; do
			if [[ "$pass" == rebuild ]]; then
				# Simulate a fully indexed v1 ledger with inflated totals.
				sqlite3 "$PROFILE_USAGE_ROLLUP_DB_FILE" "
					UPDATE rollup_meta SET value='1' WHERE key='schema_version';
					UPDATE usage_rollup SET requests=99;" || exit 1
				PROFILE_USAGE_ROLLUP_CHUNK_ROWS=20
			fi
			[[ "$(_profile_usage_rollup_refresh)" == complete ]] || exit 1
			for period in 7d 30d all; do
				_profile_usage_rollup_query "$period" | jq -e 'length == 1 and (.[0] |
					.requests == 2 and .input_tokens == 110 and .output_tokens == 2 and
					.session_count == 1 and .session_hours == 2 and .cost_total == 2 and
					100 * .cache_read_tokens / (.input_tokens + .cache_read_tokens + .cache_write_tokens) == 45)' >/dev/null || {
					printf 'Incorrect usage after %s (%s)\n' "$pass" "$period"
					exit 1
				}
			done
		done
		sqlite3 "$OBS_DB_FILE" "
			INSERT INTO llm_requests SELECT timestamp,model_id,'other',message_id,10,1,90,0,1,1 FROM llm_requests WHERE rowid=1;
			INSERT INTO llm_requests VALUES
				('now','demo','s',NULL,10,1,90,0,1,1),('now','demo','s',NULL,10,1,90,0,1,1),
				('now','demo','','a',10,1,90,0,1,1),('now','demo','','a',10,1,90,0,1,1);" || exit 1
		[[ "$(_profile_usage_rollup_refresh)" == complete ]] || exit 1
		[[ "$(_profile_usage_rollup_total_requests "$PROFILE_USAGE_ROLLUP_DB_FILE")" == 7 ]] || exit 1
		[[ "$(sqlite3 "$OBS_DB_FILE" 'SELECT COUNT(*) FROM llm_requests;')" == 8 ]] || exit 1
		# The former replay becomes the first surviving row after shrink.
		sqlite3 "$OBS_DB_FILE" "DELETE FROM llm_requests WHERE rowid != 2;" || exit 1
		[[ "$(_profile_usage_rollup_refresh)" == complete ]] || exit 1
		[[ "$(_profile_usage_rollup_total_requests "$PROFILE_USAGE_ROLLUP_DB_FILE")" == 1 ]]
	); then
		print_result "$test_name" 0
	else
		print_result "$test_name" 1 "Unexpected rollup during refresh, migration or source shrink"
	fi
	return 0
}

test_harness_usage_table_and_synthetic_model_filter() {
	local test_name="AI Harness Usage table renders for multi-harness data and rollup scrubs synthetic models"
	TEST_DIR=$(make_canonical_temp_dir) || return 1
	local obs_db="${TEST_DIR}/llm-requests.db"
	local rollup_db="${TEST_DIR}/profile-usage-rollup.db"
	local readme="${TEST_DIR}/README.md"
	local now_iso
	now_iso=$(date -u +%Y-%m-%dT%H:%M:%SZ)
	sqlite3 "$obs_db" "CREATE TABLE llm_requests (timestamp TEXT, model_id TEXT, session_id TEXT, tokens_input INTEGER, tokens_output INTEGER, tokens_cache_read INTEGER, tokens_cache_write INTEGER, cost REAL, duration_ms REAL);
		INSERT INTO llm_requests VALUES ('${now_iso}', 'claude-opus-4-6', 's1', 100, 50, 200, 10, 0.1, 1000);
		INSERT INTO llm_requests VALUES ('${now_iso}', 'fake-model', 's2', 500, 500, 0, 0, 0.0, 500);
		INSERT INTO llm_requests VALUES ('${now_iso}', '<synthetic>', 's3', 100, 100, 0, 0, 0.0, 500);"
	cat >"$readme" <<'EOF'
<!-- STATS-START -->
## AI Model Usage (all time)

| model-a | 9 |

## AI Harness Usage

| Harness | Requests (30d) | Tokens (30d) | Requests (all time) | Tokens (all time) | Sessions (all time) |
| --- | ---: | ---: | ---: | ---: | ---: |
| OpenCode | 9 | 100 | 9 | 100 | 1 |
<!-- STATS-END -->
EOF
	local result
	result=$(
		unset _PROFILE_README_DATA_LIB_LOADED _PROFILE_README_RENDER_LIB_LOADED _PROFILE_README_USAGE_ROLLUP_LIB_LOADED
		# shellcheck source=../profile-readme-data-lib.sh
		source "$SOURCE_DATA_LIB"
		# shellcheck source=../profile-readme-render-lib.sh
		source "$SOURCE_RENDER_LIB"
		OBS_DB_FILE="$obs_db"
		PROFILE_USAGE_ROLLUP_DB_FILE="$rollup_db"
		[[ "$(_profile_usage_rollup_refresh)" == "$PROFILE_USAGE_ROLLUP_COMPLETE" ]] || {
			printf '%s\n' rollup-failed
			return 0
		}
		local queried
		queried=$(_profile_usage_rollup_query all)
		if [[ "$(printf '%s' "$queried" | jq -r 'length')" != "1" || "$(printf '%s' "$queried" | jq -r '.[0].model')" != "claude-opus-4-6" ]]; then
			printf 'synthetic-leaked:%s\n' "$queried"
			return 0
		fi
		# Single opencode harness suppresses table
		local single_out
		single_out=$(_render_harness_usage_table '[{"harness":"opencode","label":"OpenCode","requests_30d":1,"tokens_30d":10,"requests_all":1,"tokens_all":10,"sessions_all":1}]')
		[[ -z "$single_out" ]] || {
			printf 'unexpected-single-table:%s\n' "$single_out"
			return 0
		}
		# Multi-harness renders table with totals and Herdr attribution note
		local multi_out
		multi_out=$(_render_harness_usage_table '[{"harness":"opencode","label":"OpenCode","requests_30d":10,"tokens_30d":2000,"requests_all":20,"tokens_all":5000,"sessions_all":3},{"harness":"antigravity","label":"Antigravity","requests_30d":5,"tokens_30d":1000,"requests_all":5,"tokens_all":1000,"sessions_all":2}]')
		if [[ "$multi_out" != *"## AI Harness Usage"* || "$multi_out" != *"| Antigravity | 5 | 1K | 5 | 1K | 2 |"* || "$multi_out" != *"| **Total** | **15** | **3K** | **25** | **6K** | **5** |"* || "$multi_out" != *"Herdr"* ]]; then
			printf 'bad-multi-table:%s\n' "$multi_out"
			return 0
		fi
		# Preserved model usage sections retain AI Harness Usage too
		local preserved
		preserved=$(_render_preserved_model_usage_sections "$readme")
		[[ "$preserved" == *"## AI Harness Usage"* ]] || {
			printf 'harness-not-preserved:%s\n' "$preserved"
			return 0
		}
		# App bundle friendly names + multi-harness session footnote
		[[ "$(_friendly_app_name com.google.antigravity)" == "Antigravity" && "$(_friendly_app_name ai.opencode.desktop)" == "OpenCode" && "$(_friendly_app_name com.tddworks.claudebar)" == "ClaudeBar" ]] || {
			printf '%s\n' bad-app-names
			return 0
		}
		local note
		note=$(_format_session_harnesses_note '{"harnesses":["antigravity","opencode","opencode-v2"]}')
		[[ "$note" == *"Antigravity, OpenCode, OpenCode 2"* ]] || {
			printf 'bad-session-note:%s\n' "$note"
			return 0
		}
		printf '%s\n' ok
	)
	if [[ "$result" != "ok" ]]; then
		print_result "$test_name" 1 "unexpected result: ${result}"
		return 0
	fi
	print_result "$test_name" 0
	return 0
}

_render_fixture_profile_stats() {
	local fake_home="$1"
	local obs_dir="$2"
	(
		HOME="$fake_home"
		SCRIPT_DIR="${SOURCE_HELPER%/*}"
		OBS_DB_FILE="${obs_dir}/llm-requests.db"
		OPENCODE_DB_FILE="${fake_home}/.local/share/opencode/opencode.db"
		OPENCODE_ARCHIVE_DB_FILE="${fake_home}/.local/share/opencode/opencode-archive.db"
		METRICS_FILE="${obs_dir}/metrics.jsonl"
		unset _PROFILE_README_DATA_LIB_LOADED _PROFILE_README_RENDER_LIB_LOADED _PROFILE_README_USAGE_ROLLUP_LIB_LOADED PROFILE_HARNESS_USAGE_DISABLED
		# shellcheck source=../profile-readme-data-lib.sh
		source "$SOURCE_DATA_LIB"
		# shellcheck source=../profile-readme-render-lib.sh
		source "$SOURCE_RENDER_LIB"
		_get_screen_time() { printf '%s\n' '{"today_hours":1,"week_hours":2,"month_hours":3,"year_hours":4}'; }
		_get_input_activity() { printf '%s\n' ''; }
		_get_profile_session_times() { printf '%s\n' '{"day":{"status":"ok"},"week":{"status":"ok"},"28d":{"status":"ok"},"year":{"status":"ok"}}'; }
		_get_top_apps() { printf '%s\n' '[]'; }
		cmd_generate
	)
	return 0
}

test_profile_model_bundle_merges_multi_harness_fixtures() {
	local test_name="profile model bundle merges OpenCode, OpenCode 2, Antigravity and Codex without double-counting"
	TEST_DIR=$(make_canonical_temp_dir) || return 1
	local fake_home="${TEST_DIR}/home"
	local obs_dir="${fake_home}/.aidevops/.agent-workspace/observability"
	local v2_dir="${fake_home}/.aidevops/runtimes/opencode-v2/data/opencode"
	local ag_dir="${fake_home}/.gemini/antigravity/brain/conv-1/.system_generated/logs"
	mkdir -p "$obs_dir" "$v2_dir" "$ag_dir"
	local now_iso old_15d_iso now_ms
	now_iso=$(date -u +%Y-%m-%dT%H:%M:%SZ)
	old_15d_iso=$(date -u -v-15d +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d '15 days ago' +%Y-%m-%dT%H:%M:%SZ)
	now_ms=$(($(date +%s) * 1000))
	sqlite3 "${obs_dir}/llm-requests.db" "CREATE TABLE llm_requests (timestamp TEXT, model_id TEXT, session_id TEXT, tokens_input INTEGER, tokens_output INTEGER, tokens_cache_read INTEGER, tokens_cache_write INTEGER, cost REAL, duration_ms REAL);
		INSERT INTO llm_requests VALUES ('${now_iso}', 'claude-opus-4-6', 'v1-s1', 100, 20, 400, 0, 0.1, 2000);
		INSERT INTO llm_requests VALUES ('${old_15d_iso}', 'model-15d', 'v1-s-old', 100, 20, 400, 0, 0.1, 2000);
		INSERT INTO llm_requests VALUES ('${now_iso}', 'claude-opus-4-6', 'v2-logged', 100, 20, 400, 0, 0.1, 2000);
		INSERT INTO llm_requests VALUES ('${now_iso}', 'fake-model', 'bad-s1', 999, 999, 0, 0, 0.0, 1000);"
	sqlite3 "${v2_dir}/opencode.db" "CREATE TABLE session_message (id TEXT, session_id TEXT, type TEXT, time_created INTEGER, data TEXT);
		INSERT INTO session_message VALUES ('m1', 'v2-logged', 'assistant', ${now_ms}, '{\"model\":{\"id\":\"claude-opus-4-6\"},\"tokens\":{\"input\":100,\"output\":20,\"cache\":{\"read\":400,\"write\":0}},\"time\":{\"created\":${now_ms},\"completed\":$((now_ms + 2000))}}');
		INSERT INTO session_message VALUES ('m2', 'v2-unlogged', 'assistant', ${now_ms}, '{\"model\":{\"id\":\"gpt-5.4\"},\"tokens\":{\"input\":200,\"output\":40,\"cache\":{\"read\":600,\"write\":0}},\"time\":{\"created\":${now_ms},\"completed\":$((now_ms + 3000))}}');"
	printf '{"type":"PLANNER_RESPONSE","created_at":"%s","model":"gemini-4-neon-tiered-high","input_tokens":300,"output_tokens":50,"cache_read_tokens":1000}\n' "$now_iso" >"${ag_dir}/transcript.jsonl"

	local bundle rendered
	bundle=$(
		HOME="$fake_home"
		SCRIPT_DIR="${SOURCE_HELPER%/*}"
		OBS_DB_FILE="${obs_dir}/llm-requests.db"
		OPENCODE_DB_FILE="${fake_home}/.local/share/opencode/opencode.db"
		OPENCODE_ARCHIVE_DB_FILE="${fake_home}/.local/share/opencode/opencode-archive.db"
		METRICS_FILE="${obs_dir}/metrics.jsonl"
		unset _PROFILE_README_DATA_LIB_LOADED _PROFILE_README_USAGE_ROLLUP_LIB_LOADED PROFILE_HARNESS_USAGE_DISABLED
		# shellcheck source=../profile-readme-data-lib.sh
		source "$SOURCE_DATA_LIB"
		_get_profile_model_usage_bundle
	)
	local check
	check=$(printf '%s' "$bundle" | jq -r '
		(.harnesses | INDEX(.harness)) as $h
		| (.week | INDEX(.model)) as $w
		| (.recent | INDEX(.model)) as $r
		| (.all | INDEX(.model)) as $m
		| [
			.status,
			($h["opencode"].requests_all // 0),
			($h["opencode-v2"].requests_all // 0),
			($h["antigravity"].requests_all // 0),
			($w["gemini-4-neon"].requests // 0),
			($w["model-15d"].requests // 0),
			($r["model-15d"].requests // 0),
			($m["gemini-4-neon"].requests // 0),
			($m["fake-model"].requests // 0)
		] | @tsv' 2>/dev/null || true)
	if [[ "$check" != $'ok\t2\t2\t1\t1\t0\t1\t1\t0' ]]; then
		print_result "$test_name" 1 "unexpected multi-harness bundle: check=${check} bundle=${bundle}"
		return 0
	fi
	rendered=$(_render_fixture_profile_stats "$fake_home" "$obs_dir")
	if [[ "$rendered" != *"## AI Model Usage (last 7 days)"*"| gemini-4-neon | 1 |"*"## AI Model Usage (last 30 days)"*"| model-15d | 1 |"*"## AI Model Usage (all time)"* ]]; then
		print_result "$test_name" 1 "rendered section order missing 7d above 30d above all time: ${rendered}"
		return 0
	fi
	local week_section
	week_section=$(printf '%s\n' "$rendered" | awk '
		/^## AI Model Usage \(last 7 days\)$/ { in_7d = 1; next }
		/^## / { in_7d = 0 }
		in_7d { print }
	')
	if [[ "$week_section" == *"model-15d"* ]]; then
		print_result "$test_name" 1 "15-day-old model leaked into last 7 days table: ${week_section}"
		return 0
	fi
	print_result "$test_name" 0
	return 0
}

_assert_opencode_ub_timeout_skips_full_scan() {
	local test_name="$1"
	local oc_ub_db="${TEST_DIR}/opencode-ub-test.db"
	sqlite3 "$oc_ub_db" <<'SQL'
CREATE TABLE message (id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER, data TEXT);
INSERT INTO message VALUES ('m1', 's1', 1775000000000, '{"role":"assistant","modelID":"claude-sonnet-4-6","tokens":{"input":10,"output":5}}');
SQL
	local scan_marker="${TEST_DIR}/full-scan-after-ub-timeout"
	local ctrl_marker="${TEST_DIR}/full-scan-control"
	(
		unset _PROFILE_README_DATA_LIB_LOADED
		# shellcheck source=../profile-readme-data-lib.sh
		source "$SOURCE_DATA_LIB"
		OPENCODE_DB_FILE="$oc_ub_db"
		OPENCODE_ARCHIVE_DB_FILE="${TEST_DIR}/missing.db"
		_opencode_message_row_upper_bound() {
			printf '500\n'
			return 0
		}
		_profile_sqlite_read() {
			printf 'called\n' >>"$ctrl_marker"
			return 0
		}
		_get_model_usage_from_opencode 100 2>/dev/null
	) >/dev/null
	if [[ ! -e "$ctrl_marker" ]]; then
		print_result "$test_name" 1 "control OpenCode fixture did not reach full scan"
		return 1
	fi
	local ub_out=""
	ub_out=$(
		unset _PROFILE_README_DATA_LIB_LOADED
		# shellcheck source=../profile-readme-data-lib.sh
		source "$SOURCE_DATA_LIB"
		OPENCODE_DB_FILE="$oc_ub_db"
		OPENCODE_ARCHIVE_DB_FILE="${TEST_DIR}/missing.db"
		_opencode_message_row_upper_bound() { return 2; }
		_profile_sqlite_read() {
			printf 'called\n' >>"$scan_marker"
			return 0
		}
		_get_model_usage_from_opencode 100 2>/dev/null
	)
	if [[ -n "$ub_out" || -e "$scan_marker" ]]; then
		print_result "$test_name" 1 "upper-bound timeout still triggered full OpenCode scan"
		return 1
	fi
	return 0
}

test_multi_harness_failure_preserves_published_google_models() {
	local test_name="multi-harness failure keeps published Google models and AI Harness Usage instead of clobbering"
	TEST_DIR=$(make_canonical_temp_dir) || return 1
	local fake_home="${TEST_DIR}/home"
	local obs_dir="${fake_home}/.aidevops/.agent-workspace/observability"
	local readme="${TEST_DIR}/README.md"
	local err_file="${TEST_DIR}/harness-err.log"
	mkdir -p "$obs_dir"
	local now_iso
	now_iso=$(date -u +%Y-%m-%dT%H:%M:%SZ)
	sqlite3 "${obs_dir}/llm-requests.db" "CREATE TABLE llm_requests (timestamp TEXT, model_id TEXT, session_id TEXT, tokens_input INTEGER, tokens_output INTEGER, tokens_cache_read INTEGER, tokens_cache_write INTEGER, cost REAL, duration_ms REAL);
		INSERT INTO llm_requests VALUES ('${now_iso}', 'claude-opus-4-6', 'v1-s1', 100, 20, 400, 0, 0.1, 2000);"
	cat >"$readme" <<'EOF'
<!-- STATS-START -->
## Work with AI

| Metric | Yesterday |

## AI Model Usage (last 7 days)

| gemini-4-neon | 18,240 |

_8,565.9M total tokens processed. 97.4% cache hit rate._

## AI Harness Usage

| Antigravity | 49,815 | 14,039.4M | 49,815 | 14,039.4M | 277 |
<!-- STATS-END -->
EOF
	local rendered=""
	rendered=$(
		HOME="$fake_home"
		SCRIPT_DIR="${SOURCE_HELPER%/*}"
		OBS_DB_FILE="${obs_dir}/llm-requests.db"
		OPENCODE_DB_FILE="${fake_home}/.local/share/opencode/opencode.db"
		OPENCODE_ARCHIVE_DB_FILE="${fake_home}/.local/share/opencode/opencode-archive.db"
		METRICS_FILE="${obs_dir}/metrics.jsonl"
		PROFILE_PREVIOUS_README="$readme"
		unset _PROFILE_README_DATA_LIB_LOADED _PROFILE_README_RENDER_LIB_LOADED _PROFILE_README_USAGE_ROLLUP_LIB_LOADED PROFILE_HARNESS_USAGE_DISABLED
		# shellcheck source=../profile-readme-data-lib.sh
		source "$SOURCE_DATA_LIB"
		# shellcheck source=../profile-readme-render-lib.sh
		source "$SOURCE_RENDER_LIB"
		_get_screen_time() { printf '%s\n' '{"today_hours":1,"week_hours":2,"month_hours":3,"year_hours":4}'; }
		_get_input_activity() { printf '%s\n' ''; }
		_get_profile_session_times() { printf '%s\n' '{"day":{"status":"ok"},"week":{"status":"ok"},"28d":{"status":"ok"},"year":{"status":"ok"}}'; }
		_get_top_apps() { printf '%s\n' '[]'; }
		timeout_sec() {
			shift
			if [[ "$*" == *"profile-harness-usage.py"* ]]; then
				return 124
			fi
			"$@"
		}
		cmd_generate 2>"$err_file"
	)
	if [[ "$rendered" != *"| gemini-4-neon | 18,240 |"* ]] ||
		[[ "$rendered" != *"## AI Harness Usage"* ]] ||
		[[ "$rendered" != *"| Antigravity | 49,815 |"* ]]; then
		print_result "$test_name" 1 "timeout clobbered published multi-harness sections: ${rendered}"
		return 0
	fi
	if ! grep -Fq 'multi-harness usage collection failed (rc=124); keeping published model usage sections' "$err_file"; then
		print_result "$test_name" 1 "expected fail-closed warning missing: $(cat "$err_file")"
		return 0
	fi
	_assert_opencode_ub_timeout_skips_full_scan "$test_name" || return 0
	print_result "$test_name" 0
	return 0
}
