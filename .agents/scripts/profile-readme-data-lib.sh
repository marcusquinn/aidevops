#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# Profile README Data Library — Formatting, Data Collection and Cost Helpers
# =============================================================================
# Functions for gathering and formatting raw data used to generate profile stats:
#   1. Format   — number/hours/cost/token formatting utilities
#   2. Gather   — screen time, AI session time, model usage from multiple sources
#   3. Tokens   — token totals from OpenCode DB, observability DB, and JSONL
#   4. Pricing  — model cost rates and savings calculations
#
# Usage: source "${SCRIPT_DIR}/profile-readme-data-lib.sh"
#        (Sourced automatically by profile-readme-helper.sh)
#
# Dependencies:
#   - shared-constants.sh (via orchestrator)
#   - SCRIPT_DIR — set by orchestrator; this file provides a fallback
#   - METRICS_FILE, OBS_DB_FILE, OPENCODE_DB_FILE, OPENCODE_ARCHIVE_DB_FILE
#     — global vars defined in profile-readme-helper.sh (orchestrator)
#   - sqlite3 (optional), jq, bc
#
# Part of aidevops framework: https://aidevops.sh

# Apply strict mode only when executed directly (not when sourced)
[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

# Include guard
[[ -n "${_PROFILE_README_DATA_LIB_LOADED:-}" ]] && return 0
_PROFILE_README_DATA_LIB_LOADED=1

# Defensive SCRIPT_DIR fallback — needed when sourced from test harnesses
if [[ -z "${SCRIPT_DIR:-}" ]]; then
	_lib_path="${BASH_SOURCE[0]%/*}"
	[[ "$_lib_path" == "${BASH_SOURCE[0]}" ]] && _lib_path="."
	SCRIPT_DIR="$(cd "$_lib_path" && pwd)"
	unset _lib_path
fi

_PROFILE_DATA_LIB_DIR="${BASH_SOURCE[0]%/*}"
[[ "$_PROFILE_DATA_LIB_DIR" != "${BASH_SOURCE[0]}" ]] || _PROFILE_DATA_LIB_DIR="."

# --- Load OpenCode archive segments into a temp table (GH#40419 phase 1) ---
# SQLite allows 10 attached databases by default, so segments are attached one
# at a time: ATTACH, copy the small projected rows into a TEMP table, DETACH.
# Every segment is read regardless of count, and the final grouping (models,
# distinct sessions, totals) runs once over the combined rows.
_opencode_db_has_table() {
	local db_file="$1"
	local table_name="$2"
	local found=""
	[[ -f "$db_file" ]] || return 1
	found=$(sqlite3 -readonly -cmd '.timeout 5000' "$db_file" \
		"SELECT 1 FROM sqlite_master WHERE type='table' AND name='${table_name}' LIMIT 1;" 2>/dev/null || true)
	[[ "$found" == "1" ]]
	return $?
}

_profile_v2_opencode_db() {
	local v2_data="${AIDEVOPS_OPENCODE_V2_DATA_HOME:-${AIDEVOPS_OPENCODE_V2_ROOT:+${AIDEVOPS_OPENCODE_V2_ROOT}/data}}"
	if [[ -z "$v2_data" ]]; then
		local default_v1="${HOME:-}/.local/share/opencode/opencode.db"
		[[ "${OPENCODE_DB_FILE:-}" == "$default_v1" ]] || return 0
		[[ -n "${HOME:-}" ]] || return 0
		v2_data="${HOME}/.aidevops/runtimes/opencode-v2/data"
	fi
	local candidate="${v2_data}/opencode/opencode.db"
	if [[ -f "$candidate" && ! -L "$candidate" ]]; then
		printf '%s\n' "$candidate"
	fi
	return 0
}

_profile_ensure_archive_segments_fn() {
	if ! declare -F opencode_archive_segments >/dev/null 2>&1; then
		if [[ -f "${_PROFILE_DATA_LIB_DIR}/opencode-db-archive-segments-lib.sh" ]]; then
			# shellcheck source=opencode-db-archive-segments-lib.sh
			source "${_PROFILE_DATA_LIB_DIR}/opencode-db-archive-segments-lib.sh"
		else
			opencode_archive_segments() {
				local legacy="$1"
				[[ -f "$legacy" ]] && printf '%s\n' "$legacy"
				return 0
			}
		fi
	fi
	return 0
}

_profile_extra_opencode_dbs() {
	local primary_db="$1"
	local seg="" v2_db=""
	_profile_ensure_archive_segments_fn
	while IFS= read -r seg; do
		[[ -n "$seg" && ! "$seg" -ef "$primary_db" ]] && printf '%s\n' "$seg"
	done < <(opencode_archive_segments "$OPENCODE_ARCHIVE_DB_FILE")
	v2_db=$(_profile_v2_opencode_db)
	if [[ -n "$v2_db" ]]; then
		if [[ ! "$v2_db" -ef "$primary_db" ]]; then
			printf '%s\n' "$v2_db"
		fi
		while IFS= read -r seg; do
			[[ -n "$seg" && ! "$seg" -ef "$primary_db" ]] && printf '%s\n' "$seg"
		done < <(opencode_archive_segments "${v2_db%/*}/opencode-archive.db")
	fi
	return 0
}

_opencode_v2_assistant_rows_sql() {
	local table="$1"
	cat <<EOF
SELECT
	session_id,
	COALESCE(json_extract(data, '\$.model.id'), json_extract(data, '\$.modelID')) AS model,
	COALESCE(json_extract(data, '\$.tokens.input'), 0) AS input_tokens,
	COALESCE(json_extract(data, '\$.tokens.output'), 0) AS output_tokens,
	COALESCE(json_extract(data, '\$.tokens.cache.read'), 0) AS cache_read_tokens,
	COALESCE(json_extract(data, '\$.tokens.cache.write'), 0) AS cache_write_tokens,
	CASE
		WHEN json_type(data, '\$.time.created') IN ('integer', 'real')
		  AND json_type(data, '\$.time.completed') IN ('integer', 'real')
		  AND json_extract(data, '\$.time.completed') >= json_extract(data, '\$.time.created')
		THEN json_extract(data, '\$.time.completed') - json_extract(data, '\$.time.created')
		ELSE NULL
	END AS duration_ms
FROM ${table}
WHERE type = 'assistant'
  AND COALESCE(json_extract(data, '\$.model.id'), json_extract(data, '\$.modelID')) IS NOT NULL
  AND COALESCE(json_extract(data, '\$.model.id'), json_extract(data, '\$.modelID')) != ''
EOF
	return 0
}

_PROFILE_KIND_TOKENS="tokens"

_opencode_table_projection_sql() {
	local db_file="$1"
	local prefix="$2"
	local kind="$3"
	local has_v1=false has_v2=false sql=""
	_opencode_db_has_table "$db_file" "message" && has_v1=true
	_opencode_db_has_table "$db_file" "session_message" && has_v2=true
	if [[ "$has_v2" == true ]]; then
		if [[ "$kind" == "$_PROFILE_KIND_TOKENS" ]]; then
			sql="SELECT json_extract(data, '\$.tokens.input') AS tokens_input,
	json_extract(data, '\$.tokens.output') AS tokens_output,
	json_extract(data, '\$.tokens.cache.read') AS cache_read,
	json_extract(data, '\$.tokens.cache.write') AS cache_write
FROM ${prefix}session_message
WHERE type = 'assistant'"
		else
			sql=$(_opencode_v2_assistant_rows_sql "${prefix}session_message")
		fi
	fi
	if [[ "$has_v1" == true ]]; then
		local v1_sql=""
		if [[ "$kind" == "$_PROFILE_KIND_TOKENS" ]]; then
			v1_sql="SELECT json_extract(data, '\$.tokens.input') AS tokens_input,
	json_extract(data, '\$.tokens.output') AS tokens_output,
	json_extract(data, '\$.tokens.cache.read') AS cache_read,
	json_extract(data, '\$.tokens.cache.write') AS cache_write
FROM ${prefix}message
WHERE json_extract(data, '\$.role') = 'assistant'"
		else
			v1_sql=$(_opencode_assistant_rows_sql "${prefix}message")
		fi
		if [[ "$has_v2" == true ]]; then
			v1_sql="${v1_sql}
  AND session_id NOT IN (SELECT DISTINCT session_id FROM ${prefix}session_message WHERE type = 'assistant')"
			sql="${sql}
UNION ALL
${v1_sql}"
		else
			sql="$v1_sql"
		fi
	fi
	printf '%s' "$sql"
	return 0
}

# Usage: _profile_archive_load_sql <rows|tokens> [primary_db]
# Prints SQL (empty when no extra segment/V2 DB exists). Creates temp table
# `archive_rows`; the caller UNIONs it with the active message rows.
_profile_archive_load_sql() {
	local kind="$1"
	local primary_db="${2:-$OPENCODE_DB_FILE}"
	local seg="" escaped="" projection="" out=""
	while IFS= read -r seg; do
		[[ -n "$seg" ]] || continue
		projection=$(_opencode_table_projection_sql "$seg" "archive_seg." "$kind")
		[[ -n "$projection" ]] || continue
		escaped="${seg//\'/\'\'}"
		if [[ "$kind" == "$_PROFILE_KIND_TOKENS" ]]; then
			[[ -n "$out" ]] || out="CREATE TEMP TABLE archive_rows(input_tokens, output_tokens, cache_read_tokens, cache_write_tokens);
"
		else
			[[ -n "$out" ]] || out="CREATE TEMP TABLE archive_rows(session_id, model, input_tokens, output_tokens, cache_read_tokens, cache_write_tokens, duration_ms);
"
		fi
		out="${out}ATTACH DATABASE '${escaped}' AS archive_seg;
INSERT INTO archive_rows ${projection};
DETACH DATABASE archive_seg;
"
	done < <(_profile_extra_opencode_dbs "$primary_db")
	printf '%s' "$out"
	return 0
}

PROFILE_EPOCH_DATE="1970-01-01"
PROFILE_RATE_OPUS="15.0|75.0|1.50"
PROFILE_RATE_SONNET="3.0|15.0|0.30"
PROFILE_RATE_GPT="2.50|10.0|0.625"
PROFILE_RATE_FREE="0.0|0.0|0.0"
PROFILE_WEEK_MODEL_PERIOD="7d"
PROFILE_RECENT_MODEL_PERIOD="30d"
# Status returned when the observability DB exists but its model usage could
# not be read completely. Callers must not substitute another population.
PROFILE_SOURCE_INCOMPLETE=3
PROFILE_STATUS_INCOMPLETE="incomplete"
PROFILE_JSON_ARRAY_TYPE="array"

# shellcheck source=profile-readme-usage-rollup-lib.sh
source "${_PROFILE_DATA_LIB_DIR}/profile-readme-usage-rollup-lib.sh"
PROFILE_EMPTY_TOKEN_TOTALS='{"total_all":0,"cache_hit_pct":0}'

# =============================================================================
# Format — Number / Hours / Cost / Token Utilities
# =============================================================================

# --- Format number with commas (bash 3.2 compatible) ---
_format_number() {
	local num="$1"
	if [[ -z "$num" || "$num" == "null" || ! "$num" =~ ^-?[0-9]+([.][0-9]+)?$ ]]; then
		num="0"
	fi

	# Handle decimals: split on dot
	local integer_part decimal_part
	integer_part="${num%%.*}"
	if [[ "$num" == *"."* ]]; then
		decimal_part=".${num#*.}"
	else
		decimal_part=""
	fi

	# Add commas to integer part using printf + sed
	local formatted
	formatted=$(echo "$integer_part" | sed -e :a -e 's/\(.*[0-9]\)\([0-9]\{3\}\)/\1,\2/;ta')
	echo "${formatted}${decimal_part}"
	return 0
}

# --- Format hours with 1 decimal place ---
_format_hours() {
	local val="$1"
	if [[ -z "$val" || "$val" == "null" || ! "$val" =~ ^-?[0-9]+([.][0-9]+)?$ ]]; then
		val="0"
	fi
	printf "%.1f" "$val"
	return 0
}

# --- Format dollar amount with commas and 2 decimal places ---
_format_cost() {
	local val="$1"
	local rounded
	rounded=$(printf "%.2f" "$val")
	_format_number "$rounded"
	return 0
}

# --- Format token count (K/M suffix, with comma thousands separators) ---
_format_tokens() {
	local tokens="$1"
	if [[ "$tokens" -ge 1000000 ]]; then
		local m
		m=$(echo "scale=1; $tokens / 1000000" | bc)
		local formatted
		formatted=$(_format_number "$m")
		echo "${formatted}M"
	elif [[ "$tokens" -ge 1000 ]]; then
		local k
		k=$(echo "scale=0; $tokens / 1000" | bc)
		local formatted
		formatted=$(_format_number "$k")
		echo "${formatted}K"
	else
		echo "$tokens"
	fi
	return 0
}

# =============================================================================
# Pricing — Model Cost Rates and Savings Calculations
# =============================================================================

# --- Get model pricing rates (input|output|cache_read per M tokens) ---
# Mirrors shared-constants.sh get_model_pricing() hardcoded fallback.
# Returns: input_price|output_price|cache_read_price
_model_cost_rates() {
	local model="$1"
	local ms="${model#*/}"
	ms="${ms%%-202*}"
	case "$ms" in
	*opus-4* | *claude-opus*) echo "$PROFILE_RATE_OPUS" ;;
	*sonnet-4* | *claude-sonnet*) echo "$PROFILE_RATE_SONNET" ;;
	*haiku-5-5*) echo "0.10|0.50|0.01" ;;
	*haiku-4* | *haiku-3* | *claude-haiku*) echo "0.80|4.0|0.08" ;;
	*gpt-5.4*) echo "$PROFILE_RATE_GPT" ;;
	*gpt-5.3-codex*) echo "$PROFILE_RATE_GPT" ;;
	*gpt-5.2-codex* | *gpt-5.2*) echo "$PROFILE_RATE_GPT" ;;
	*gpt-5.1-codex*) echo "$PROFILE_RATE_GPT" ;;
	*gpt-5.1-chat*) echo "$PROFILE_RATE_GPT" ;;
	*gpt-4.1-mini*) echo "0.40|1.60|0.10" ;;
	*gpt-4.1*) echo "2.0|8.0|0.50" ;;
	*o3-pro*) echo "20.0|80.0|0" ;;
	*o3-mini*) echo "1.10|4.40|0.55" ;;
	*o3*) echo "2.0|8.0|0.50" ;;
	*o4-mini*) echo "1.10|4.40|0.275" ;;
	*gemini-2.5-pro* | *gemini-3-pro*) echo "1.25|10.0|0.3125" ;;
	*gemini-2.5-flash* | *gemini-3-flash*) echo "0.15|0.60|0.0375" ;;
	*deepseek-r1*) echo "0.55|2.19|0.14" ;;
	*deepseek-v3*) echo "0.27|1.10|0.07" ;;
	*grok*) echo "$PROFILE_RATE_SONNET" ;;
	*kimi* | *minimax* | *big-pickle*) echo "$PROFILE_RATE_FREE" ;;
	*) echo "$PROFILE_RATE_SONNET" ;;
	esac
	return 0
}

# --- Clean model name for display ---
_clean_model_name() {
	local model="$1"
	# Remove date suffixes like -20251101, -20250929
	local cleaned
	cleaned=$(echo "$model" | sed -E 's/-[0-9]{8}$//')
	echo "$cleaned"
	return 0
}

# --- Compute per-row cache and model-routing savings ---
# Usage: _compute_model_row_savings <model> <input_tokens> <output_tokens> <cache_tokens>
# Prints: cache_savings|model_savings  (scale=6 for accumulation accuracy)
_compute_model_row_savings() {
	local model="$1"
	local input="$2"
	local output="$3"
	local cache="$4"

	# Opus rates used as baseline for model routing savings
	local opus_input_rate opus_output_rate opus_cache_rate
	IFS='|' read -r opus_input_rate opus_output_rate opus_cache_rate <<<"$PROFILE_RATE_OPUS"

	local rates m_input_rate m_output_rate m_cache_rate
	rates=$(_model_cost_rates "$model")
	m_input_rate=$(echo "$rates" | cut -d'|' -f1)
	m_output_rate=$(echo "$rates" | cut -d'|' -f2)
	m_cache_rate=$(echo "$rates" | cut -d'|' -f3)

	local row_cache_savings row_model_savings
	row_cache_savings=$(echo "scale=6; $cache / 1000000 * ($m_input_rate - $m_cache_rate)" | bc)
	row_model_savings=$(echo "scale=6; ($opus_input_rate - $m_input_rate) * $input / 1000000 + ($opus_output_rate - $m_output_rate) * $output / 1000000 + ($opus_cache_rate - $m_cache_rate) * $cache / 1000000" | bc)

	echo "${row_cache_savings}|${row_model_savings}"
	return 0
}

# =============================================================================
# Gather — Screen Time, Session Time, Model Usage
# =============================================================================

# --- Gather a screen-time helper payload; invalid output renders unavailable ---
_get_screen_time_payload() {
	local helper_command="$1"
	local screen_json
	screen_json=$("${SCRIPT_DIR}/screen-time-helper.sh" "$helper_command" 2>/dev/null) || screen_json=""
	if ! printf '%s' "$screen_json" | jq -e 'type == "object"' >/dev/null 2>&1; then
		printf '%s\n' '{"collection_status":"unavailable"}'
		return 0
	fi
	printf '%s\n' "$screen_json"
	return 0
}

# --- Gather screen time data (macOS display-on; Linux input activity) ---
_get_screen_time() {
	_get_screen_time_payload profile-stats
	return 0
}

# --- Gather input-activity data (macOS row matching the Linux input rule) ---
_get_input_activity() {
	_get_screen_time_payload input-stats
	return 0
}

# --- Gather AI session time for a period ---
_get_session_time() {
	local period="$1"
	local session_json
	# GH#17550: Use --all-dirs to aggregate sessions across all repos/directories.
	# The profile README is a user-level summary — not per-repo.
	# The DB is global; filtering by a single repo path missed 99%+ of sessions.
	session_json=$("${SCRIPT_DIR}/contributor-activity-helper.sh" session-time \
		--all-dirs --period "$period" --format json 2>/dev/null) || session_json="{}"
	echo "$session_json"
	return 0
}

# --- Gather all profile AI-session windows in one database aggregation pass ---
# t19433: the engine keeps an incremental watermark state file (rowid per source
# DB, per-session interval state, archive segments keyed by size+mtime) so a
# steady-state run reads only new rows. It stops after a time budget and reports
# status "incomplete"; the first build resumes on the next run. A step that
# exceeds the timeout also reports "incomplete" so the renderer keeps the
# previously published section instead of showing zeros or "unavailable".
_get_profile_session_times() {
	local session_json
	local timeout_s="${PROFILE_README_SESSION_TIME_TIMEOUT_S:-600}"
	[[ "$timeout_s" =~ ^[1-9][0-9]*$ ]] || timeout_s=600
	local state_file="${AIDEVOPS_SESSION_TIME_STATE_FILE:-${HOME}/.aidevops/.agent-workspace/observability/session-time-state.db}"
	local rc=0
	mkdir -p "${state_file%/*}" 2>/dev/null || true
	local -a cmd=("${SCRIPT_DIR}/contributor-activity-helper.sh" session-time
		--all-dirs --period profile --format json)
	if declare -F timeout_sec >/dev/null 2>&1; then
		session_json=$(AIDEVOPS_SESSION_TIME_STATE_FILE="$state_file" \
			AIDEVOPS_SESSION_TIME_BUDGET_S="${AIDEVOPS_SESSION_TIME_BUDGET_S:-$((timeout_s / 2))}" \
			timeout_sec "$timeout_s" "${cmd[@]}" 2>/dev/null) || rc=$?
	else
		session_json=$(AIDEVOPS_SESSION_TIME_STATE_FILE="$state_file" \
			AIDEVOPS_SESSION_TIME_BUDGET_S="${AIDEVOPS_SESSION_TIME_BUDGET_S:-$((timeout_s / 2))}" \
			"${cmd[@]}" 2>/dev/null) || rc=$?
	fi
	if [[ "$rc" -eq 124 ]]; then
		printf '[profile-readme] WARN: session-time step exceeded %ss; keeping published sections\n' "$timeout_s" >&2
		session_json=$(jq -nc --arg s "$PROFILE_STATUS_INCOMPLETE" '{day:{status:$s},week:{status:$s},"28d":{status:$s},year:{status:$s}}')
	elif [[ "$rc" -ne 0 ]]; then
		session_json='{"day":{"status":"unavailable"},"week":{"status":"unavailable"},"28d":{"status":"unavailable"},"year":{"status":"unavailable"}}'
	elif printf '%s' "$session_json" | jq -e --arg s "$PROFILE_STATUS_INCOMPLETE" 'any(.[]?; .status? == $s)' >/dev/null 2>&1; then
		local pending_sources=""
		pending_sources=$(printf '%s' "$session_json" | jq -r '[.[]? | .incomplete_sources? // [] | .[]] | unique | join(", ")' 2>/dev/null || true)
		if [[ -n "$pending_sources" ]]; then
			printf '[profile-readme] WARN: session-time collection incomplete (%s); keeping published Work with AI section\n' "$pending_sources" >&2
		else
			printf '[profile-readme] WARN: session-time collection incomplete; keeping published Work with AI section\n' >&2
		fi
	fi
	printf '%s\n' "$session_json"
	return 0
}

# --- Compute cost from token counts using _model_cost_rates ---
# Takes JSON array with model/input_tokens/output_tokens/cache_read_tokens,
# adds cost_total field computed from pricing table, sorts by request count.
_compute_costs_from_tokens() {
	local raw_json="$1"
	local result="[]"

	while IFS= read -r row; do
		local model input output cache
		model=$(echo "$row" | jq -r '.model')
		input=$(echo "$row" | jq -r '.input_tokens')
		output=$(echo "$row" | jq -r '.output_tokens')
		cache=$(echo "$row" | jq -r '.cache_read_tokens')

		local rates m_input_rate m_output_rate m_cache_rate
		rates=$(_model_cost_rates "$model")
		m_input_rate=$(echo "$rates" | cut -d'|' -f1)
		m_output_rate=$(echo "$rates" | cut -d'|' -f2)
		m_cache_rate=$(echo "$rates" | cut -d'|' -f3)

		local cost
		cost=$(echo "scale=2; $m_input_rate * $input / 1000000 + $m_output_rate * $output / 1000000 + $m_cache_rate * $cache / 1000000" | bc)

		result=$(echo "$result" | jq --argjson row "$row" --argjson cost "$cost" \
			'. + [$row + {cost_total: $cost}]')
	done < <(echo "$raw_json" | jq -c '.[]')

	echo "$result" | jq -c 'sort_by(-.requests)'
	return 0
}

# --- Count model-usage requests in a JSON array ---
_model_usage_request_count() {
	local model_json="$1"
	echo "$model_json" | jq -r --arg array_type "$PROFILE_JSON_ARRAY_TYPE" 'if type == $array_type then ([.[].requests // 0] | add // 0) else 0 end' 2>/dev/null || printf '0\n'
	return 0
}

# --- Detect whether a candidate all-time model set is lower than a reference ---
_model_usage_undercuts_reference() {
	local candidate_json="$1"
	local reference_json="$2"
	jq -e -n --argjson candidate "${candidate_json:-[]}" --argjson reference "${reference_json:-[]}" --arg array_type "$PROFILE_JSON_ARRAY_TYPE" '
		def rows($a): if ($a | type) == $array_type then $a else [] end;
		(rows($candidate) | INDEX(.model)) as $candidate_by_model
		| any(rows($reference)[];
			.model as $model | ($candidate_by_model[$model] // {}) as $candidate_row
			| (($candidate_row.requests // 0) < (.requests // 0))
			or (($candidate_row.input_tokens // 0) < (.input_tokens // 0))
			or (($candidate_row.output_tokens // 0) < (.output_tokens // 0))
			or (($candidate_row.cache_read_tokens // 0) < (.cache_read_tokens // 0))
		)
	' >/dev/null 2>&1
	return $?
}

# --- Bounded read-only SQLite query for profile statistics ---
# Usage: _profile_sqlite_read <db_file> <sql>
# The hourly routine runs as a launchd Background process, so its I/O is
# throttled on a busy host. The observability queries take about 25 s at
# normal priority, but one read of llm-requests.db ran for 7 h under
# contention. A reader keeps its WAL snapshot for the whole query, so no
# checkpoint could pass it and the WAL grew to 11 GB (t19374). Callers keep
# their fail-soft contract: on timeout or error this prints nothing useful and
# returns non-zero, and the caller falls back to its next source.
_profile_sqlite_read() {
	local db_file="$1"
	local sql="$2"
	local timeout_s="${PROFILE_README_SQLITE_TIMEOUT_S:-300}"
	[[ "$timeout_s" =~ ^[1-9][0-9]*$ ]] || timeout_s=300
	local rc=0
	if declare -F timeout_sec >/dev/null 2>&1; then
		timeout_sec "$timeout_s" sqlite3 -readonly -cmd '.timeout 5000' "$db_file" "$sql" 2>/dev/null || rc=$?
	else
		sqlite3 -readonly -cmd '.timeout 5000' "$db_file" "$sql" 2>/dev/null || rc=$?
	fi
	if [[ "$rc" -eq 124 ]]; then
		printf '[profile-readme] WARN: SQLite read of %s exceeded %ss; using the next stats source\n' \
			"${db_file##*/}" "$timeout_s" >&2
	fi
	return "$rc"
}

# --- Project one OpenCode message table to small assistant usage rows ---
# Usage: _opencode_assistant_rows_sql <table>
# The projection must happen inside each source branch. A CTE over raw
# `data` blobs that is referenced twice is materialized by SQLite, copying the
# whole message history into a temp B-tree before aggregation: about 9 GB on a
# 1.1M-message install, which turned an aggregation of under 30 s into a
# multi-hour run of the hourly profile routine.
_opencode_assistant_rows_sql() {
	local table="$1"
	cat <<EOF
SELECT
	session_id,
	json_extract(data, '\$.modelID') AS model,
	COALESCE(json_extract(data, '\$.tokens.input'), 0) AS input_tokens,
	COALESCE(json_extract(data, '\$.tokens.output'), 0) AS output_tokens,
	COALESCE(json_extract(data, '\$.tokens.cache.read'), 0) AS cache_read_tokens,
	COALESCE(json_extract(data, '\$.tokens.cache.write'), 0) AS cache_write_tokens,
	CASE
		WHEN json_type(data, '\$.time.created') IN ('integer', 'real')
		  AND json_type(data, '\$.time.completed') IN ('integer', 'real')
		  AND json_extract(data, '\$.time.completed') >= json_extract(data, '\$.time.created')
		THEN json_extract(data, '\$.time.completed') - json_extract(data, '\$.time.created')
		ELSE NULL
	END AS duration_ms
FROM ${table}
WHERE json_extract(data, '\$.role') = 'assistant'
  AND json_extract(data, '\$.modelID') IS NOT NULL
  AND json_extract(data, '\$.modelID') != ''
EOF
	return 0
}

# --- Fast upper bound on OpenCode assistant requests across active + archives ---
# Every assistant row counted by _get_model_usage_from_opencode is a row in the
# `message` table. When observability already meets or exceeds the total row
# count across active + archive DBs, scanning multi-GB JSON blobs cannot beat it.
_opencode_message_row_upper_bound() {
	local total=0 db_path="" count="" rc=0 seg="" primary_db=""
	local upper_timeout_s="${PROFILE_README_UPPER_BOUND_TIMEOUT_S:-60}"
	[[ "$upper_timeout_s" =~ ^[1-9][0-9]*$ ]] || upper_timeout_s=60
	if [[ -f "$OPENCODE_DB_FILE" ]]; then
		primary_db="$OPENCODE_DB_FILE"
	else
		primary_db=$(_profile_v2_opencode_db)
	fi
	local -a dbs=()
	[[ -n "$primary_db" ]] && dbs+=("$primary_db")
	while IFS= read -r seg; do
		[[ -n "$seg" ]] && dbs+=("$seg")
	done < <(_profile_extra_opencode_dbs "${primary_db:-$OPENCODE_DB_FILE}")
	for db_path in "${dbs[@]+"${dbs[@]}"}"; do
		[[ -f "$db_path" ]] || continue
		local table="" counted_any=false
		for table in message session_message; do
			_opencode_db_has_table "$db_path" "$table" || continue
			counted_any=true
			rc=0
			if declare -F timeout_sec >/dev/null 2>&1; then
				count=$(timeout_sec "$upper_timeout_s" sqlite3 -readonly -cmd '.timeout 15000' "$db_path" "SELECT COUNT(*) FROM ${table};" 2>/dev/null) || rc=$?
			else
				count=$(sqlite3 -readonly -cmd '.timeout 15000' "$db_path" "SELECT COUNT(*) FROM ${table};" 2>/dev/null) || rc=$?
			fi
			if [[ "$rc" -eq 124 ]]; then
				return 2
			fi
			if [[ "$rc" -ne 0 || ! "$count" =~ ^[0-9]+$ ]]; then
				return 1
			fi
			total=$((total + count))
		done
		if [[ "$counted_any" == false ]]; then
			return 1
		fi
	done
	printf '%s\n' "$total"
	return 0
}

# --- Skip OpenCode full scan when observability already dominates or COUNT(*) times out ---
_opencode_should_skip_full_scan() {
	local min_requests="${1:-0}"
	[[ "$min_requests" =~ ^[1-9][0-9]*$ ]] || return 1
	local max_possible="" ub_rc=0
	max_possible=$(_opencode_message_row_upper_bound) || ub_rc=$?
	if [[ "$ub_rc" -eq 0 && "$max_possible" -le "$min_requests" ]]; then
		return 0
	fi
	# If COUNT(*) already timed out under Background I/O, a full JSON scan
	# cannot finish within its timeout; keep the observability rollup.
	if [[ "$ub_rc" -eq 2 ]]; then
		printf '[profile-readme] WARN: OpenCode row-count check timed out; using observability rollup\n' >&2
		return 0
	fi
	return 1
}

# --- Gather model usage from OpenCode session DB (full history) ---
# Usage: _get_model_usage_from_opencode [min_requests]
# Returns JSON array with token, session, and generation-time totals, or empty
# string if unavailable (or provably <= min_requests via the row upper bound).
# Cost remains available for compatibility with older consumers but is not
# rendered in the profile README.
# GH#17549: query both the active and archive DBs because sessions older than
# 30 days move to the archive.
_get_model_usage_from_opencode() {
	local min_requests="${1:-0}"
	local primary_db="$OPENCODE_DB_FILE"
	if [[ ! -f "$primary_db" ]]; then
		primary_db=$(_profile_v2_opencode_db)
	fi
	if ! command -v sqlite3 &>/dev/null || [[ -z "$primary_db" || ! -f "$primary_db" ]]; then
		echo ""
		return 0
	fi
	if _opencode_should_skip_full_scan "$min_requests"; then
		echo ""
		return 0
	fi

	local raw_json
	local attach_clause=""
	local assistant_rows_sql=""
	assistant_rows_sql=$(_opencode_table_projection_sql "$primary_db" "" rows)
	attach_clause=$(_profile_archive_load_sql rows "$primary_db")
	if [[ -n "$attach_clause" && -n "$assistant_rows_sql" ]]; then
		assistant_rows_sql="${assistant_rows_sql}
UNION ALL
SELECT * FROM temp.archive_rows"
	elif [[ -n "$attach_clause" ]]; then
		assistant_rows_sql="SELECT * FROM temp.archive_rows"
	fi
	if [[ -z "$assistant_rows_sql" ]]; then
		echo ""
		return 0
	fi
	raw_json=$(_profile_sqlite_read "$primary_db" "
		${attach_clause}
		WITH assistant_messages_raw AS (
			${assistant_rows_sql}
		),
		assistant_messages AS (
			SELECT
				session_id,
				CASE
					WHEN LENGTH(model) > 9
					  AND SUBSTR(model, -9, 1) = '-'
					  AND SUBSTR(model, -8) NOT GLOB '*[^0-9]*'
					THEN SUBSTR(model, 1, LENGTH(model) - 9)
					ELSE model
				END AS model,
				input_tokens,
				output_tokens,
				cache_read_tokens,
				cache_write_tokens,
				duration_ms
			FROM assistant_messages_raw
		)
		SELECT COALESCE(
			json_group_array(
				json_object(
					'model', model,
					'requests', requests,
					'session_count', session_count,
					'total_session_count', total_session_count,
					'session_hours', session_hours,
					'input_tokens', input_tokens,
					'output_tokens', output_tokens,
					'cache_read_tokens', cache_read_tokens,
					'cache_write_tokens', cache_write_tokens
				)
			),
			'[]'
		)
		FROM (
			SELECT
				model,
				COUNT(*) AS requests,
				COUNT(DISTINCT session_id) AS session_count,
				(SELECT COUNT(DISTINCT session_id) FROM assistant_messages) AS total_session_count,
				CASE WHEN COUNT(duration_ms) = COUNT(*)
					THEN ROUND(SUM(duration_ms) / 3600000.0, 3)
					ELSE NULL
				END AS session_hours,
				COALESCE(SUM(input_tokens), 0) AS input_tokens,
				COALESCE(SUM(output_tokens), 0) AS output_tokens,
				COALESCE(SUM(cache_read_tokens), 0) AS cache_read_tokens,
				COALESCE(SUM(cache_write_tokens), 0) AS cache_write_tokens
			FROM assistant_messages
			GROUP BY model
			ORDER BY requests DESC
		);
	" || true)

	if [[ -z "$raw_json" ]] || [[ "$raw_json" == "[]" ]]; then
		echo ""
		return 0
	fi

	_compute_costs_from_tokens "$raw_json"
	return 0
}

# --- Map windowed profile period labels to day counts ---
_profile_period_days() {
	local period="${1:-30d}"
	case "$period" in
	7d) printf '7\n' ;;
	*) printf '30\n' ;;
	esac
	return 0
}

# --- Compute YYYY-MM-DD cutoff date for legacy JSONL windowed queries ---
_profile_jsonl_cutoff_date() {
	local period="${1:-30d}"
	local days
	days=$(_profile_period_days "$period")
	date "-v-${days}d" +%Y-%m-%d 2>/dev/null || date -d "${days} days ago" +%Y-%m-%d 2>/dev/null || echo "$PROFILE_EPOCH_DATE"
	return 0
}

# --- Gather model usage from observability DB (accurate activity data) ---
# Usage: _get_model_usage_from_obs_db [period]
#   period: empty or "all" for all time, "7d" for last 7 days, or "30d" for last 30 days (UTC-hour aligned)
# Served from the incremental usage rollup (t19429), so hourly runs no longer
# re-scan the whole DB. Prints a JSON array, or empty with status 0 when there
# is no observability DB. When the DB exists but the rollup has never reached
# its head (first build or failure), prints empty and returns
# PROFILE_SOURCE_INCOMPLETE: a different population must not replace it.
_get_model_usage_from_obs_db() {
	local period="${1:-}"

	if ! command -v sqlite3 &>/dev/null || [[ ! -f "$OBS_DB_FILE" ]]; then
		echo ""
		return 0
	fi

	local rollup_status sqlite_json=""
	rollup_status=$(_profile_usage_rollup_refresh)
	if [[ "$rollup_status" != "$PROFILE_USAGE_ROLLUP_COMPLETE" && "$rollup_status" != "$PROFILE_USAGE_ROLLUP_LAGGING" ]]; then
		echo ""
		return "$PROFILE_SOURCE_INCOMPLETE"
	fi
	if ! sqlite_json=$(_profile_usage_rollup_query "${period:-all}") || [[ -z "$sqlite_json" ]]; then
		printf '[profile-readme] WARN: usage rollup query failed; keeping the published model usage\n' >&2
		echo ""
		return "$PROFILE_SOURCE_INCOMPLETE"
	fi
	echo "$sqlite_json" | jq -c '.' 2>/dev/null || echo "[]"
	return 0
}

# --- Gather model usage from the legacy JSONL metrics fallback ---
# Usage: _get_model_usage_from_jsonl <7d|30d|all>
_get_model_usage_from_jsonl() {
	local period="$1"
	if [[ ! -f "$METRICS_FILE" ]]; then
		echo "[]"
		return 0
	fi
	local cutoff="$PROFILE_EPOCH_DATE"
	if [[ "$period" != "all" ]]; then
		cutoff=$(_profile_jsonl_cutoff_date "$period")
	fi
	jq -s --arg cutoff "$cutoff" --arg period "$period" '
		(if $period == "all" then . else [.[] | select(.recorded_at >= $cutoff)] end) as $rows
		| ($rows | [.[] | .session_id // empty | select(length > 0)] | unique | length) as $total_sessions
		| $rows
		| group_by(.model)
		| map({
			model: .[0].model,
			requests: length,
			session_count: ([.[] | .session_id // empty | select(length > 0)] | unique | length),
			total_session_count: $total_sessions,
			session_hours: (if all(.[]; ((.duration_ms | type) == "number") and .duration_ms >= 0) then ([.[].duration_ms] | add) / 3600000 else null end),
			input_tokens: ([.[].input_tokens // 0] | add),
			output_tokens: ([.[].output_tokens // 0] | add),
			cache_read_tokens: ([.[].cache_read_tokens // 0] | add),
			cache_write_tokens: ([.[].cache_write_tokens // 0] | add),
			cost_total: ([.[].cost_total // 0] | add | . * 100 | round / 100)
		})
		| sort_by(-.requests)
	' "$METRICS_FILE" 2>/dev/null || echo "[]"
	return 0
}

# --- Gather model usage stats ---
# Usage: _get_model_usage [period] [recent-observability-json] [reference-provided]
#   period: "30d" (default) or "all" (no date filter)
_get_model_usage() {
	local period="${1:-30d}"
	local supplied_recent="${2:-}"
	local reference_provided="${3:-false}"

	# For "all" period, compare complete local sources and use the one with the
	# larger request population. This avoids stale OpenCode message JSON causing
	# "all time" to be lower than the last-30-days observability totals after
	# runtime schema changes, while preserving OpenCode as fallback for installs
	# where observability started later.
	# An observability DB that exists but could not be read completely returns
	# PROFILE_SOURCE_INCOMPLETE; propagate it instead of substituting OpenCode
	# or JSONL populations (t19429).
	local obs_rc=0
	if [[ "$period" == "all" ]]; then
		local obs_all_result obs_recent_result oc_result obs_requests oc_requests
		obs_all_result=$(_get_model_usage_from_obs_db "") || obs_rc=$?
		[[ "$obs_rc" -ne "$PROFILE_SOURCE_INCOMPLETE" ]] || return "$PROFILE_SOURCE_INCOMPLETE"
		if [[ "$reference_provided" == "true" ]]; then
			obs_recent_result="$supplied_recent"
		else
			obs_recent_result=$(_get_model_usage_from_obs_db "$PROFILE_RECENT_MODEL_PERIOD") || obs_rc=$?
			[[ "$obs_rc" -ne "$PROFILE_SOURCE_INCOMPLETE" ]] || return "$PROFILE_SOURCE_INCOMPLETE"
		fi
		obs_requests=$(_model_usage_request_count "$obs_all_result")
		oc_result=$(_get_model_usage_from_opencode "$obs_requests")
		oc_requests=$(_model_usage_request_count "$oc_result")

		if [[ "$obs_requests" -gt 0 ]] && _model_usage_undercuts_reference "$oc_result" "$obs_recent_result"; then
			echo "$obs_all_result"
			return 0
		fi
		if [[ "$obs_requests" -gt 0 && "$obs_requests" -ge "$oc_requests" ]]; then
			echo "$obs_all_result"
			return 0
		fi
		if [[ "$oc_requests" -gt 0 ]]; then
			echo "$oc_result"
			return 0
		fi
		_get_model_usage_from_jsonl "all"
		return 0
	fi

	# For windowed periods (7d, 30d): use observability DB.
	local obs_result
	obs_result=$(_get_model_usage_from_obs_db "$period") || obs_rc=$?
	[[ "$obs_rc" -ne "$PROFILE_SOURCE_INCOMPLETE" ]] || return "$PROFILE_SOURCE_INCOMPLETE"
	if [[ -n "$obs_result" && "$(_model_usage_request_count "$obs_result")" -gt 0 ]]; then
		echo "$obs_result"
		return 0
	fi

	_get_model_usage_from_jsonl "$period"
	return 0
}

# --- Check whether multi-harness profile usage collection should run ---
# Skips when explicitly disabled, when Python or the collector is absent, when
# unit tests override _get_model_usage_from_obs_db, or when OBS_DB_FILE points
# outside the default home path (unless PROFILE_HARNESS_INCLUDE=1 is set).
_profile_harness_usage_eligible() {
	[[ "${PROFILE_HARNESS_USAGE_DISABLED:-0}" != "1" ]] || return 1
	command -v python3 &>/dev/null || return 1
	[[ -f "${SCRIPT_DIR}/profile-harness-usage.py" ]] || return 1
	if [[ "${PROFILE_HARNESS_INCLUDE:-0}" == "1" ]]; then
		return 0
	fi
	local obs_fn=""
	obs_fn=$(declare -f _get_model_usage_from_obs_db 2>/dev/null || true)
	[[ "$obs_fn" == *"_profile_usage_rollup_refresh"* ]] || return 1
	local default_obs="${HOME:-}/.aidevops/.agent-workspace/observability/llm-requests.db"
	[[ "${OBS_DB_FILE:-}" == "$default_obs" || -n "${PROFILE_HARNESS_ROLLUP_DB_FILE:-}" ]] || return 1
	return 0
}

# --- Invoke profile-harness-usage.py with a bounded timeout ---
# Usage: _get_harness_usage_bundle [obs_rollup_db] [exclude_v2_flag]
# Returns PROFILE_SOURCE_INCOMPLETE when collection fails or the cache is still
# bootstrapping, so callers keep published multi-harness sections instead of
# clobbering Google/external harness rows with primary-only usage.
_get_harness_usage_bundle() {
	local obs_rollup_db="${1:-}"
	local exclude_v2="${2:-}"
	local timeout_s="${PROFILE_HARNESS_USAGE_TIMEOUT_S:-180}"
	[[ "$timeout_s" =~ ^[1-9][0-9]*$ ]] || timeout_s=180
	local budget_s="${PROFILE_HARNESS_BUDGET_S:-}"
	if [[ ! "$budget_s" =~ ^[1-9][0-9]*$ ]]; then
		budget_s=$((timeout_s * 3 / 4))
		[[ "$budget_s" -ge 1 ]] || budget_s=1
		if [[ "$timeout_s" -gt 2 && "$budget_s" -ge "$timeout_s" ]]; then
			budget_s=$((timeout_s - 2))
		fi
	fi
	local -a cmd=(python3 "${SCRIPT_DIR}/profile-harness-usage.py" usage --budget-s "$budget_s")
	[[ -n "$obs_rollup_db" ]] && cmd+=(--obs-rollup-db "$obs_rollup_db")
	[[ "$exclude_v2" == "--exclude-opencode-v2" ]] && cmd+=(--exclude-opencode-v2)
	local payload="" rc=0
	if declare -F timeout_sec >/dev/null 2>&1; then
		payload=$(timeout_sec "$timeout_s" "${cmd[@]}" 2>/dev/null) || rc=$?
	else
		payload=$("${cmd[@]}" 2>/dev/null) || rc=$?
	fi
	if [[ "$rc" -ne 0 ]] || ! printf '%s' "$payload" | jq -e --arg array_type "$PROFILE_JSON_ARRAY_TYPE" '(.week | type) == $array_type and (.recent | type) == $array_type and (.all | type) == $array_type and (.harnesses | type) == $array_type' >/dev/null 2>&1; then
		printf '[profile-readme] WARN: multi-harness usage collection failed (rc=%s); keeping published model usage sections\n' "$rc" >&2
		return "$PROFILE_SOURCE_INCOMPLETE"
	fi
	local bundle_status="" cache_status=""
	IFS=$'\t' read -r bundle_status cache_status < <(
		printf '%s' "$payload" | jq -r '[(.status // "ok"), (.cache_status // "complete")] | @tsv' 2>/dev/null || printf 'ok\tcomplete\n'
	)
	if [[ "$bundle_status" == "$PROFILE_STATUS_INCOMPLETE" ]]; then
		printf '[profile-readme] WARN: multi-harness usage cache is still indexing (%s); keeping published model usage sections\n' "$cache_status" >&2
		return "$PROFILE_SOURCE_INCOMPLETE"
	fi
	if [[ "$cache_status" == "$PROFILE_USAGE_ROLLUP_LAGGING" ]]; then
		printf '[profile-readme] WARN: multi-harness usage cache reached budget (%ss); publishing cached history\n' "$budget_s" >&2
	fi
	printf '%s\n' "$payload"
	return 0
}

# --- Merge two disjoint model-usage JSON arrays by model ID ---
_merge_model_usage_arrays() {
	local base_json="$1"
	local extra_json="$2"
	jq -cn --argjson a "${base_json:-[]}" --argjson b "${extra_json:-[]}" --arg array_type "$PROFILE_JSON_ARRAY_TYPE" '
		(if ($a | type) == $array_type then $a else [] end) as $la
		| (if ($b | type) == $array_type then $b else [] end) as $lb
		| (([$la[] | .total_session_count // 0] | max // 0) + ([$lb[] | .total_session_count // 0] | max // 0)) as $total_sessions
		| ($la + $lb)
		| group_by(.model)
		| map(
			reduce .[] as $row ({
				model: .[0].model, requests: 0, input_tokens: 0, output_tokens: 0,
				cache_read_tokens: 0, cache_write_tokens: 0, session_count: 0,
				total_session_count: $total_sessions, session_hours: 0, cost_total: 0
			};
				.requests += ($row.requests // 0)
				| .input_tokens += ($row.input_tokens // 0)
				| .output_tokens += ($row.output_tokens // 0)
				| .cache_read_tokens += ($row.cache_read_tokens // 0)
				| .cache_write_tokens += ($row.cache_write_tokens // 0)
				| .session_count += ($row.session_count // 0)
				| .cost_total += ($row.cost_total // 0)
				| .session_hours = (if .session_hours == null or $row.session_hours == null
					then null else ((.session_hours + $row.session_hours) * 1000 | round / 1000) end)
			)
		)
		| sort_by(-(.requests // 0), .model)
	' 2>/dev/null || printf '%s\n' "${base_json:-[]}"
	return 0
}

# --- Synthesize an OpenCode harness row when falling back to opencode.db ---
_prepend_opencode_harness_row() {
	local recent_json="$1"
	local all_json="$2"
	local ext_harnesses="$3"
	jq -cn --argjson rec "${recent_json:-[]}" --argjson all "${all_json:-[]}" --argjson ext "${ext_harnesses:-[]}" '
		def sum_field($arr; $f): [$arr[] | .[$f] // 0] | add // 0;
		def tok_sum($arr):
			sum_field($arr; "input_tokens") + sum_field($arr; "output_tokens")
			+ sum_field($arr; "cache_read_tokens") + sum_field($arr; "cache_write_tokens");
		def sess_max($arr):
			([$arr[] | .total_session_count // 0] | max // 0) as $m
			| if $m > 0 then $m else ([$arr[] | .session_count // 0] | add // 0) end;
		(sum_field($all; "requests")) as $req_all
		| (if $req_all > 0 then [{
			harness: "opencode",
			label: "OpenCode",
			requests_30d: sum_field($rec; "requests"),
			tokens_30d: tok_sum($rec),
			sessions_30d: sess_max($rec),
			requests_all: $req_all,
			tokens_all: tok_sum($all),
			sessions_all: sess_max($all)
		}] else [] end) + $ext
		| sort_by(-(.requests_all // 0), .harness)
	' 2>/dev/null || printf '%s\n' "${ext_harnesses:-[]}"
	return 0
}

# --- Merge multi-harness usage into the primary model-usage bundle ---
# Returns 1 when multi-harness collection is not eligible, or
# PROFILE_SOURCE_INCOMPLETE when eligible collection fails/is still indexing.
_enrich_model_usage_bundle_with_harnesses() {
	local week_result="$1"
	local recent_result="$2"
	local all_result="$3"
	_profile_harness_usage_eligible || return 1

	local all_requests=0 rollup_db="" obs_rollup_reqs=0 harness_payload="" harness_rc=0
	all_requests=$(_model_usage_request_count "$all_result")
	if [[ -f "$OBS_DB_FILE" ]]; then
		rollup_db=$(_profile_usage_rollup_db_file)
		obs_rollup_reqs=$(_profile_usage_rollup_total_requests "$rollup_db")
	fi

	# Observability rollup won as primary: combine directly with external + unlogged V2 harnesses.
	if [[ -n "$rollup_db" && -f "$rollup_db" && "$obs_rollup_reqs" -gt 0 && "$obs_rollup_reqs" -eq "$all_requests" ]]; then
		harness_payload=$(_get_harness_usage_bundle "$rollup_db" "") || harness_rc=$?
		[[ "$harness_rc" -eq 0 ]] || return "$PROFILE_SOURCE_INCOMPLETE"
		printf '%s' "$harness_payload" | jq -c '{status:"ok",week:(.week // []),recent:(.recent // []),all:(.all // []),harnesses:(.harnesses // [])}'
		return 0
	fi

	# Fallback population (opencode.db, jsonl, or non-OpenCode host).
	local exclude_v2="" has_oc_fallback=false
	if [[ "$all_requests" -gt 0 ]] && { [[ -f "$OPENCODE_DB_FILE" ]] || [[ -n "$(_profile_v2_opencode_db)" ]]; }; then
		exclude_v2="--exclude-opencode-v2"
		has_oc_fallback=true
	fi
	harness_payload=$(_get_harness_usage_bundle "" "$exclude_v2") || harness_rc=$?
	[[ "$harness_rc" -eq 0 ]] || return "$PROFILE_SOURCE_INCOMPLETE"

	local ext_week ext_recent ext_all ext_harnesses merged_week merged_recent merged_all merged_harnesses
	ext_week=$(printf '%s' "$harness_payload" | jq -c '.week // []')
	ext_recent=$(printf '%s' "$harness_payload" | jq -c '.recent // []')
	ext_all=$(printf '%s' "$harness_payload" | jq -c '.all // []')
	ext_harnesses=$(printf '%s' "$harness_payload" | jq -c '.harnesses // []')
	merged_week=$(_merge_model_usage_arrays "$week_result" "$ext_week")
	merged_recent=$(_merge_model_usage_arrays "$recent_result" "$ext_recent")
	merged_all=$(_merge_model_usage_arrays "$all_result" "$ext_all")
	if [[ "$has_oc_fallback" == true ]]; then
		merged_harnesses=$(_prepend_opencode_harness_row "$recent_result" "$all_result" "$ext_harnesses")
	else
		merged_harnesses="$ext_harnesses"
	fi
	jq -cn --argjson week "$merged_week" --argjson recent "$merged_recent" --argjson all "$merged_all" --argjson harnesses "$merged_harnesses" \
		'{status:"ok",week:$week,recent:$recent,all:$all,harnesses:$harnesses}'
	return 0
}

# --- Select all profile model populations without duplicate source scans ---
# Output: {status:"ok"|"incomplete", week:[...], recent:[...], all:[...], harnesses:[...]}
# "incomplete" means observability or eligible multi-harness collection could
# not complete; the renderer keeps the previously published tables (t19429).
_get_profile_model_usage_bundle() {
	local obs_week obs_recent week_result recent_result all_result obs_rc=0 enrich_rc=0 enriched=""
	local incomplete_bundle='{"status":"incomplete","week":[],"recent":[],"all":[],"harnesses":[]}'
	obs_recent=$(_get_model_usage_from_obs_db "$PROFILE_RECENT_MODEL_PERIOD") || obs_rc=$?
	if [[ "$obs_rc" -eq "$PROFILE_SOURCE_INCOMPLETE" ]]; then
		printf '%s\n' "$incomplete_bundle"
		return 0
	fi
	if [[ -n "$obs_recent" && "$(_model_usage_request_count "$obs_recent")" -gt 0 ]]; then
		recent_result="$obs_recent"
		obs_week=$(_get_model_usage_from_obs_db "$PROFILE_WEEK_MODEL_PERIOD") || obs_rc=$?
		if [[ "$obs_rc" -eq "$PROFILE_SOURCE_INCOMPLETE" ]]; then
			printf '%s\n' "$incomplete_bundle"
			return 0
		fi
		week_result="${obs_week:-[]}"
	else
		recent_result=$(_get_model_usage_from_jsonl "$PROFILE_RECENT_MODEL_PERIOD")
		week_result=$(_get_model_usage_from_jsonl "$PROFILE_WEEK_MODEL_PERIOD")
	fi
	[[ -n "$week_result" ]] || week_result="[]"
	[[ -n "$recent_result" ]] || recent_result="[]"
	all_result=$(_get_model_usage "all" "$obs_recent" "true") || obs_rc=$?
	if [[ "$obs_rc" -eq "$PROFILE_SOURCE_INCOMPLETE" ]]; then
		printf '%s\n' "$incomplete_bundle"
		return 0
	fi
	[[ -n "$all_result" ]] || all_result="[]"
	enriched=$(_enrich_model_usage_bundle_with_harnesses "$week_result" "$recent_result" "$all_result") || enrich_rc=$?
	if [[ "$enrich_rc" -eq 0 && -n "$enriched" ]]; then
		printf '%s\n' "$enriched"
		return 0
	fi
	if [[ "$enrich_rc" -eq "$PROFILE_SOURCE_INCOMPLETE" ]]; then
		printf '%s\n' "$incomplete_bundle"
		return 0
	fi
	jq -cn --argjson week "$week_result" --argjson recent "$recent_result" --argjson all "$all_result" '{status:"ok",week:$week,recent:$recent,all:$all,harnesses:[]}'
	return 0
}

# =============================================================================
# Tokens — Token Totals from Multiple Sources
# =============================================================================

# --- Token totals: shared jq expression for computing total_all and cache_hit_pct ---
# Hit rate = cache reads / all prompt tokens (uncached input + cache writes +
# cache reads). Anthropic reports cache writes separately from input (GH#32744).
_token_totals_jq_expr() {
	echo '. + {total_all: (.total_input + .total_output + .total_cache_read + .total_cache_write)}
		| . + {prompt_tokens: (.total_input + (.total_cache_write // 0) + .total_cache_read)}
		| . + {cache_hit_pct: (if .prompt_tokens > 0 then ((.total_cache_read / .prompt_tokens * 1000 | round) / 10) else 0 end)}
		| del(.prompt_tokens)'
	return 0
}

# --- Token totals: apply jq enrichment and emit JSON, with fallback ---
# Usage: _token_totals_enrich <raw_json>
_token_totals_enrich() {
	local raw_json="$1"
	local jq_totals
	jq_totals=$(_token_totals_jq_expr)

	if [[ -n "$raw_json" ]]; then
		echo "$raw_json" | jq -c "$jq_totals" 2>/dev/null || echo "$PROFILE_EMPTY_TOKEN_TOTALS"
	else
		echo "$PROFILE_EMPTY_TOKEN_TOTALS"
	fi
	return 0
}

# --- Token totals: extract enriched total_all for source comparison ---
_token_totals_total_all() {
	local totals_json="$1"
	echo "$totals_json" | jq -r '.total_all // 0' 2>/dev/null || printf '0\n'
	return 0
}

# --- Derive token totals from an already-selected model usage population ---
# This keeps table request/cost rows and footer token totals source-consistent.
_token_totals_from_model_usage() {
	local model_json="$1"
	local raw_totals
	raw_totals=$(printf '%s' "$model_json" | jq -c --arg array_type "$PROFILE_JSON_ARRAY_TYPE" '
		if type != $array_type then
			{total_input:0,total_output:0,total_cache_read:0,total_cache_write:0}
		else
			{
				total_input: ([.[].input_tokens // 0] | add // 0),
				total_output: ([.[].output_tokens // 0] | add // 0),
				total_cache_read: ([.[].cache_read_tokens // 0] | add // 0),
				total_cache_write: ([.[].cache_write_tokens // 0] | add // 0)
			}
		end
	' 2>/dev/null || echo '{"total_input":0,"total_output":0,"total_cache_read":0,"total_cache_write":0}')
	_token_totals_enrich "$raw_totals"
	return 0
}

# --- Token totals: query OpenCode session DB (all-time only) ---
# GH#17549: Query both active and archive DBs for complete totals.
# Returns: JSON string on stdout, or empty string if unavailable.
_token_totals_from_opencode_db() {
	local primary_db="$OPENCODE_DB_FILE"
	if [[ ! -f "$primary_db" ]]; then
		primary_db=$(_profile_v2_opencode_db)
	fi
	if ! command -v sqlite3 &>/dev/null || [[ -z "$primary_db" || ! -f "$primary_db" ]]; then
		return 1
	fi

	local _totals_attach="" _totals_active="" _totals_body=""
	_totals_active=$(_opencode_table_projection_sql "$primary_db" "" tokens)
	_totals_attach=$(_profile_archive_load_sql tokens "$primary_db")
	if [[ -n "$_totals_active" && -n "$_totals_attach" ]]; then
		_totals_body="${_totals_active}
			UNION ALL
			SELECT input_tokens AS tokens_input, output_tokens AS tokens_output, cache_read_tokens AS cache_read, cache_write_tokens AS cache_write
			FROM temp.archive_rows"
	elif [[ -n "$_totals_active" ]]; then
		_totals_body="$_totals_active"
	elif [[ -n "$_totals_attach" ]]; then
		_totals_body="SELECT input_tokens AS tokens_input, output_tokens AS tokens_output, cache_read_tokens AS cache_read, cache_write_tokens AS cache_write
			FROM temp.archive_rows"
	else
		return 1
	fi

	local oc_stats total_input total_output total_cache_read total_cache_write
	oc_stats=$(_profile_sqlite_read "$primary_db" "
		${_totals_attach}
		SELECT
			COALESCE(SUM(tokens_input), 0) || '|' ||
			COALESCE(SUM(tokens_output), 0) || '|' ||
			COALESCE(SUM(cache_read), 0) || '|' ||
			COALESCE(SUM(cache_write), 0)
		FROM (
			${_totals_body}
		);
	" || true)

	if [[ -n "$oc_stats" ]]; then
		local IFS='|'
		read -r total_input total_output total_cache_read total_cache_write <<<"$oc_stats"
		total_input="${total_input:-0}"
		total_output="${total_output:-0}"
		total_cache_read="${total_cache_read:-0}"
		total_cache_write="${total_cache_write:-0}"
		printf '{"total_input":%s,"total_output":%s,"total_cache_read":%s,"total_cache_write":%s}\n' \
			"$total_input" "$total_output" "$total_cache_read" "$total_cache_write"
		return 0
	fi
	return 1
}

# --- Token totals: query observability DB ---
# Usage: _token_totals_from_obs_db [period]
#   period: "7d", "30d" (default), or "all" (no date filter)
# Returns: JSON string on stdout, or empty string if unavailable.
_token_totals_from_obs_db() {
	local period="${1:-30d}"

	if ! command -v sqlite3 &>/dev/null || [[ ! -f "$OBS_DB_FILE" ]]; then
		return 1
	fi

	local date_filter=""
	if [[ "$period" != "all" ]]; then
		local days
		days=$(_profile_period_days "$period")
		date_filter="WHERE timestamp >= strftime('%Y-%m-%dT%H:%M:%fZ', 'now', '-${days} days')"
	fi

	local sqlite_totals
	sqlite_totals=$(_profile_sqlite_read "$OBS_DB_FILE" "
		SELECT json_object(
			'total_input', COALESCE(SUM(tokens_input), 0),
			'total_output', COALESCE(SUM(tokens_output), 0),
			'total_cache_read', COALESCE(SUM(tokens_cache_read), 0),
			'total_cache_write', COALESCE(SUM(tokens_cache_write), 0)
		)
		FROM llm_requests
		${date_filter};
	" || true)

	if [[ -n "$sqlite_totals" ]]; then
		echo "$sqlite_totals"
		return 0
	fi
	return 1
}

# --- Token totals: legacy JSONL metrics fallback ---
# Usage: _token_totals_from_jsonl [period]
#   period: "7d", "30d" (default), or "all" (no date filter)
# Returns: JSON string on stdout, or empty string if unavailable.
_token_totals_from_jsonl() {
	local period="${1:-30d}"

	if [[ ! -f "$METRICS_FILE" ]]; then
		return 1
	fi

	if [[ "$period" == "all" ]]; then
		jq -s '
			{
				total_input: ([.[].input_tokens // 0] | add),
				total_output: ([.[].output_tokens // 0] | add),
				total_cache_read: ([.[].cache_read_tokens // 0] | add),
				total_cache_write: ([.[].cache_write_tokens // 0] | add)
			}
		' "$METRICS_FILE" 2>/dev/null || { return 1; }
	else
		local cutoff
		cutoff=$(_profile_jsonl_cutoff_date "$period")

		jq -s --arg cutoff "$cutoff" '
			[.[] | select(.recorded_at >= $cutoff)]
			| {
				total_input: ([.[].input_tokens // 0] | add),
				total_output: ([.[].output_tokens // 0] | add),
				total_cache_read: ([.[].cache_read_tokens // 0] | add),
				total_cache_write: ([.[].cache_write_tokens // 0] | add)
			}
		' "$METRICS_FILE" 2>/dev/null || { return 1; }
	fi
	return 0
}

# --- Get total token stats for footer ---
# Usage: _get_token_totals [period]
#   period: "30d" (default) or "all" (no date filter)
# Queries data sources in priority order: OpenCode DB → Observability DB → JSONL.
# Each source helper returns raw totals; enrichment (total_all, cache_hit_pct) is
# applied once by _token_totals_enrich.
_get_token_totals() {
	local period="${1:-30d}"
	local raw_totals=""

	# For all-time totals, compare all available complete-history sources and use
	# the largest token population. This keeps the footer consistent with the
	# model table when one local source is stale or was introduced later.
	if [[ "$period" == "all" ]]; then
		local best_totals="" best_total=0 candidate_totals candidate_total source
		for source in obs-db opencode-db jsonl; do
			case "$source" in
			obs-db)
				raw_totals=$(_token_totals_from_obs_db "$period") || continue
				;;
			opencode-db)
				raw_totals=$(_token_totals_from_opencode_db) || continue
				;;
			jsonl)
				raw_totals=$(_token_totals_from_jsonl "$period") || continue
				;;
			esac
			candidate_totals=$(_token_totals_enrich "$raw_totals")
			candidate_total=$(_token_totals_total_all "$candidate_totals")
			if [[ "$candidate_total" -gt "$best_total" ]]; then
				best_totals="$candidate_totals"
				best_total="$candidate_total"
			fi
		done
		if [[ -n "$best_totals" ]]; then
			echo "$best_totals"
			return 0
		fi
	fi

	# Source 1: Observability DB
	raw_totals=$(_token_totals_from_obs_db "$period") && {
		_token_totals_enrich "$raw_totals"
		return 0
	}

	# Source 2: Legacy JSONL metrics
	raw_totals=$(_token_totals_from_jsonl "$period") && {
		_token_totals_enrich "$raw_totals"
		return 0
	}

	# No data source available
	echo "$PROFILE_EMPTY_TOKEN_TOTALS"
	return 0
}
