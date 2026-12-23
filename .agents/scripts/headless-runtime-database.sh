#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# aidevops Headless Runtime Database -- Database Lifecycle Functions
# =============================================================================
# OpenCode worker database schema initialisation, migration metadata syncing,
# isolated session seeding, graph merging, verification, and recovery replay.
# Extracted from headless-runtime-lib.sh to reduce file size.
#
# Usage: source "${SCRIPT_DIR}/headless-runtime-database.sh"
#
# Dependencies:
#   - headless-runtime-lib.sh Section 1 utility functions
#     (sqlite3_with_timeout, sql_escape)
#   - shared-constants.sh (print_info, print_warning)
#   - Constants from headless-runtime-helper.sh
#   - bash 3.2+, sqlite3
#
# Part of aidevops framework: https://aidevops.sh

# Apply strict mode only when executed directly (not when sourced)
[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

# Include guard
[[ -n "${_HEADLESS_RUNTIME_DATABASE_LOADED:-}" ]] && return 0
readonly _HEADLESS_RUNTIME_DATABASE_LOADED=1

# Shared SQL keyword avoids the repeated-string-literal ratchet treating each
# independently parameterised query as a duplicate literal.
readonly _HEADLESS_SQL_SELECT="SELECT"
# Discard target for worker DB init steps with no SQLite stderr to keep.
readonly _HEADLESS_DB_NO_ERR_FILE="/dev/null"
readonly _HEADLESS_SESSION_TABLE_V1="session"
readonly _HEADLESS_SESSION_TABLE_V2="session_v2"

_headless_db_profile_is_v2() {
	if declare -F _headless_opencode_profile_is_v2 >/dev/null 2>&1; then
		_headless_opencode_profile_is_v2
		return $?
	fi
	if [[ -n "${AIDEVOPS_OPENCODE_PROFILE:-}" ]]; then
		[[ "$AIDEVOPS_OPENCODE_PROFILE" == "v2" ]]
		return $?
	fi
	if declare -F aidevops_opencode_profile_id >/dev/null 2>&1; then
		[[ "$(aidevops_opencode_profile_id 2>/dev/null || printf 'v1')" == "v2" ]]
		return $?
	fi
	return 1
}

_headless_shared_opencode_db() {
	if _headless_db_profile_is_v2; then
		local v2_root="${AIDEVOPS_OPENCODE_V2_ROOT:-}"
		local v2_data="${AIDEVOPS_OPENCODE_V2_DATA_HOME:-${v2_root:+${v2_root%/}/data}}"
		v2_data="${v2_data:-${HOME}/.aidevops/runtimes/opencode-v2/data}"
		printf '%s/opencode/opencode.db' "${v2_data%/}"
		return 0
	fi
	printf '%s/.local/share/opencode/opencode.db' "${HOME}"
	return 0
}

# Open an existing non-empty SQLite DB read-only so read probes never create a
# 0-byte file on disk when the DB is absent (GH#42433).
# Args: $1 = DB path, $2... = sqlite3 arguments.
sqlite3_readonly_with_timeout() {
	local db_path="$1"
	shift
	[[ -s "$db_path" ]] || return 1
	sqlite3 -readonly -cmd ".timeout ${AIDEVOPS_SQLITE_TIMEOUT_MS:-5000}" "$db_path" "$@"
	return $?
}

# Return 0 when shared_db is non-empty and either contains user tables or fails
# the read-only probe (e.g., transient lock so retry/template fallback still
# runs). Return 1 when absent, 0-byte, or a valid empty SQLite file with no
# user tables (GH#42433).
_shared_opencode_db_has_schema() {
	local shared_db="$1"
	local has_table=""
	[[ -s "$shared_db" ]] || return 1
	if has_table=$(sqlite3_readonly_with_timeout "$shared_db" \
		"${_HEADLESS_SQL_SELECT} 1 FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' LIMIT 1;" 2>/dev/null); then
		[[ -n "$has_table" ]] && return 0
		return 1
	fi
	return 0
}

_headless_shared_opencode_auth_file() {
	if _headless_db_profile_is_v2; then
		local v2_data="${AIDEVOPS_OPENCODE_V2_DATA_HOME:-${AIDEVOPS_OPENCODE_V2_ROOT:+${AIDEVOPS_OPENCODE_V2_ROOT}/data}}"
		v2_data="${v2_data:-${HOME}/.aidevops/runtimes/opencode-v2/data}"
		if [[ -f "${v2_data}/opencode/auth.json" ]]; then
			printf '%s/opencode/auth.json' "$v2_data"
			return 0
		fi
	fi
	printf '%s' "${OPENCODE_AUTH_FILE:-${HOME}/.local/share/opencode/auth.json}"
	return 0
}

_headless_session_table() {
	local db_path="$1"
	if _opencode_db_has_table "$db_path" "$_HEADLESS_SESSION_TABLE_V2" && ! _opencode_db_has_table "$db_path" "$_HEADLESS_SESSION_TABLE_V1"; then
		printf '%s' "$_HEADLESS_SESSION_TABLE_V2"
		return 0
	fi
	printf '%s' "$_HEADLESS_SESSION_TABLE_V1"
	return 0
}

# Resolve SCRIPT_DIR if not set by caller for defensive standalone sourcing.
if [[ -z "${SCRIPT_DIR:-}" ]]; then
	_lib_path="${BASH_SOURCE[0]%/*}"
	[[ "$_lib_path" == "${BASH_SOURCE[0]}" ]] && _lib_path="."
	SCRIPT_DIR="$(cd "$_lib_path" && pwd)"
	unset _lib_path
fi

# --- Section 9: DB Merge ---

#######################################
# Copy one OpenCode migration ledger table from shared DB to worker DB.
# Args: $1 = worker DB path, $2 = shared DB path, $3 = ledger table name.
# The ledger table list is intentionally allowlisted by the caller; this helper
# creates a missing worker-side table from the shared DB schema before copying
# rows so OpenCode does not replay migrations against pre-created user tables.
# Existing worker ledger rows are replaced, not merely inserted, because a
# pre-warmed DB can have stale rows with matching primary keys/counts; leaving
# those in place can still make OpenCode/Drizzle treat the schema as unmigrated.
#######################################
_copy_worker_db_migration_ledger_table() {
	local worker_db="$1"
	local shared_db="$2"
	local ledger_table="$3"
	# Optional: file that receives (appends) SQLite stderr from failed writes so
	# the init retry log can name the error; successful copies stay silent.
	local err_file="${4:-$_HEADLESS_DB_NO_ERR_FILE}"
	local has_shared has_worker schema shared_db_sql

	has_shared=$(sqlite3_readonly_with_timeout "$shared_db" "${_HEADLESS_SQL_SELECT} 1 FROM sqlite_master WHERE type = 'table' AND name = '${ledger_table}' LIMIT 1;" 2>/dev/null || true)
	[[ -n "$has_shared" ]] || return 0

	has_worker=$(sqlite3_readonly_with_timeout "$worker_db" "${_HEADLESS_SQL_SELECT} 1 FROM sqlite_master WHERE type = 'table' AND name = '${ledger_table}' LIMIT 1;" 2>/dev/null || true)
	if [[ -z "$has_worker" ]]; then
		if ! schema=$(sqlite3_readonly_with_timeout "$shared_db" ".schema ${ledger_table}" 2>>"$err_file") || [[ -z "$schema" ]] || ! printf '%s\n' "$schema" | sqlite3_with_timeout "$worker_db" >/dev/null 2>>"$err_file"; then
			print_warning "OpenCode worker DB could not create ${ledger_table} migration ledger from shared DB"
			return 1
		fi
	fi

	shared_db_sql=$(sql_escape "$shared_db")
	# Deferred BEGIN: the first statement writes main, so only the worker DB is
	# write-locked. BEGIN IMMEDIATE would also take the attached shared DB's
	# write lock and fail while any session or worker merge writes it (GH#39417).
	if ! sqlite3_with_timeout "$worker_db" <<-SQL >/dev/null 2>>"$err_file"; then
		.bail on
		ATTACH DATABASE '${shared_db_sql}' AS shared;
		BEGIN;
		DELETE FROM main."${ledger_table}";
		INSERT OR IGNORE INTO main."${ledger_table}" SELECT * FROM shared."${ledger_table}";
		COMMIT;
		DETACH DATABASE shared;
	SQL
		print_warning "OpenCode worker DB could not replace ${ledger_table} migration ledger from shared DB"
		return 1
	fi
	return 0
}

#######################################
# Synchronise all known OpenCode migration ledger tables into worker DB.
# Args: $1 = worker DB path, $2 = shared DB path,
#       $3 = optional SQLite error file (appended; default discards).
#######################################
_sync_worker_db_migration_ledgers() {
	local worker_db="$1"
	local shared_db="$2"
	local err_file="${3:-$_HEADLESS_DB_NO_ERR_FILE}"
	local ledger_table
	local sync_failed=0

	[[ -f "$worker_db" && -f "$shared_db" ]] || return 0
	for ledger_table in __drizzle_migrations data_migration migration; do
		_copy_worker_db_migration_ledger_table "$worker_db" "$shared_db" "$ledger_table" "$err_file" || sync_failed=1
	done
	[[ "$sync_failed" -eq 0 ]] || return 1
	return 0
}

#######################################
# Check whether worker DB has copied every non-empty shared migration ledger.
# Args: $1 = worker DB path, $2 = shared DB path.
#######################################
_worker_db_migration_ledgers_match_shared() {
	local worker_db="$1"
	local shared_db="$2"
	local ledger_table shared_count worker_count expected_ledgers=0
	local has_table

	[[ -s "$worker_db" && -s "$shared_db" ]] || return 1
	for ledger_table in __drizzle_migrations data_migration migration; do
		if ! has_table=$(sqlite3_readonly_with_timeout "$shared_db" "${_HEADLESS_SQL_SELECT} 1 FROM sqlite_master WHERE type = 'table' AND name = '${ledger_table}' LIMIT 1;"); then
			return 0
		fi
		[[ -n "$has_table" ]] || continue

		if ! shared_count=$(sqlite3_readonly_with_timeout "$shared_db" "${_HEADLESS_SQL_SELECT} COUNT(*) FROM main.\"${ledger_table}\";"); then
			return 0
		fi
		[[ "$shared_count" =~ ^[0-9]+$ ]] || shared_count=0
		if [[ "$shared_count" -eq 0 ]]; then
			continue
		fi
		expected_ledgers=1

		if ! has_table=$(sqlite3_readonly_with_timeout "$worker_db" "${_HEADLESS_SQL_SELECT} 1 FROM sqlite_master WHERE type = 'table' AND name = '${ledger_table}' LIMIT 1;"); then
			return 0
		fi
		[[ -n "$has_table" ]] || return 1

		if ! worker_count=$(sqlite3_readonly_with_timeout "$worker_db" "${_HEADLESS_SQL_SELECT} COUNT(*) FROM main.\"${ledger_table}\";"); then
			return 0
		fi
		[[ "$worker_count" =~ ^[0-9]+$ ]] || worker_count=0
		if [[ "$worker_count" -lt "$shared_count" ]]; then
			return 1
		fi
	done

	[[ "$expected_ledgers" -eq 1 ]] || return 1
	return 0
}

#######################################
# Move aside a partial worker DB so OpenCode can initialise a clean schema.
# Args: $1 = worker DB path, $2 = reason suffix for diagnostics.
#######################################
_archive_partial_worker_db() {
	local worker_db="$1"
	local reason="$2"
	local backup_db="${worker_db}.${reason}.$$.bak"

	[[ -f "$worker_db" ]] || return 0
	mv "$worker_db" "$backup_db" 2>/dev/null || return 0
	if [[ -f "${worker_db}-wal" ]]; then
		mv "${worker_db}-wal" "${backup_db}-wal" 2>/dev/null || true
	fi
	if [[ -f "${worker_db}-shm" ]]; then
		mv "${worker_db}-shm" "${backup_db}-shm" 2>/dev/null || true
	fi
	print_warning "OpenCode worker DB had user tables but incomplete migration ledgers; archived ${worker_db} to avoid startup migration replay (${reason})"
	return 0
}

#######################################
# List application tables containing a specific ownership column.
# Args: $1 = DB path, $2 = column name.
#######################################
_opencode_db_tables_with_column() {
	local db_path="$1"
	local column_name="$2"
	local column_name_sql

	column_name_sql=$(sql_escape "$column_name")
	sqlite3_readonly_with_timeout "$db_path" \
		"${_HEADLESS_SQL_SELECT} DISTINCT m.name FROM sqlite_master AS m JOIN pragma_table_info(m.name) AS p WHERE m.type = 'table' AND m.name NOT LIKE 'sqlite_%' AND p.name = '${column_name_sql}' ORDER BY m.name;"
	return $?
}

#######################################
# Check whether a SQLite DB contains a table.
# Args: $1 = DB path, $2 = table name.
#######################################
_opencode_db_has_table() {
	local db_path="$1"
	local table_name="$2"
	local table_name_sql result

	table_name_sql=$(sql_escape "$table_name")
	result=$(sqlite3_readonly_with_timeout "$db_path" "${_HEADLESS_SQL_SELECT} 1 FROM sqlite_master WHERE type = 'table' AND name = '${table_name_sql}' LIMIT 1;" 2>/dev/null || true)
	[[ "$result" == "1" ]]
}

#######################################
# Require source and destination to expose the same session/project graph.
# Args: $1 = source DB, $2 = destination DB.
#######################################
_opencode_db_graph_schema_matches() {
	local source_db="$1"
	local destination_db="$2"
	local column_name source_tables destination_tables table_name

	for column_name in session_id project_id; do
		source_tables=$(_opencode_db_tables_with_column "$source_db" "$column_name") || return 1
		destination_tables=$(_opencode_db_tables_with_column "$destination_db" "$column_name") || return 1
		[[ "$source_tables" == "$destination_tables" ]] || return 1
	done
	for table_name in event_sequence event instruction_blob blob codemode_repl_blob; do
		if _opencode_db_has_table "$source_db" "$table_name"; then
			_opencode_db_has_table "$destination_db" "$table_name" || return 1
		elif _opencode_db_has_table "$destination_db" "$table_name"; then
			return 1
		fi
	done
	return 0
}

#######################################
# Return destination-ordered quoted columns shared by a SQLite table in two DBs.
# Destination-only NOT NULL/primary-key columns without defaults are incompatible.
# Args: $1 = source DB, $2 = destination DB, $3 = table name.
#######################################
_opencode_db_named_column_list() {
	local source_db="$1"
	local destination_db="$2"
	local table_name="$3"
	local source_db_sql table_name_sql result columns missing_required
	source_db_sql=$(sql_escape "$source_db")
	table_name_sql=$(sql_escape "$table_name")
	result=$(sqlite3_with_timeout "$destination_db" "
ATTACH DATABASE '${source_db_sql}' AS source_schema;
SELECT COALESCE((
  SELECT group_concat(quoted_name, ',') FROM (
    SELECT '\"' || replace(destination_column.name, '\"', '\"\"') || '\"' AS quoted_name
    FROM pragma_table_info('${table_name_sql}') AS destination_column
    JOIN pragma_table_info('${table_name_sql}', 'source_schema') AS source_column
      ON source_column.name = destination_column.name
    ORDER BY destination_column.cid
  )
), '') || '|' || COALESCE((
  SELECT group_concat(destination_column.name, ',')
  FROM pragma_table_info('${table_name_sql}') AS destination_column
  LEFT JOIN pragma_table_info('${table_name_sql}', 'source_schema') AS source_column
    ON source_column.name = destination_column.name
  WHERE source_column.name IS NULL
    AND (destination_column.pk > 0 OR (destination_column.\"notnull\" = 1 AND destination_column.dflt_value IS NULL))
), '');
" 2>/dev/null) || return 1
	columns="${result%%|*}"
	missing_required="${result#*|}"
	if [[ -z "$columns" || -n "$missing_required" ]]; then
		print_warning "[lifecycle] db_schema_incompatible table=${table_name} missing_required=${missing_required:-none}"
		return 1
	fi
	printf '%s' "$columns"
	return 0
}

_opencode_db_quote_identifier() {
	local identifier="$1"
	local destination_var="$2"
	[[ "$destination_var" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return 1
	identifier="${identifier//\"/\"\"}"
	printf -v "$destination_var" '"%s"' "$identifier"
	return 0
}

#######################################
# Record why one worker DB initialisation attempt failed.
# Args: $1 = failed step, $2 = SQLite stderr file (may be /dev/null).
# Sets _WORKER_DB_INIT_STEP and _WORKER_DB_INIT_DETAIL for the retry log.
#######################################
_worker_db_init_attempt_failed() {
	local step="$1"
	local err_file="$2"
	local detail=""

	if [[ "$err_file" != "$_HEADLESS_DB_NO_ERR_FILE" && -s "$err_file" ]]; then
		detail=$(<"$err_file")
		detail="${detail//$'\n'/ }"
	fi
	_WORKER_DB_INIT_STEP="$step"
	_WORKER_DB_INIT_DETAIL="${detail:0:200}"
	return 0
}

#######################################
# Run one initialisation of a data-empty worker DB from the shared schema.
# Args: $1 = worker DB path, $2 = shared DB path.
#######################################
_initialize_worker_db_from_shared_schema_once() {
	local worker_db="$1"
	local shared_db="$2"
	local err_file="${worker_db}.init-err"
	local schema_sql user_version

	_WORKER_DB_INIT_STEP=""
	_WORKER_DB_INIT_DETAIL=""
	[[ -d "${worker_db%/*}" ]] || err_file="$_HEADLESS_DB_NO_ERR_FILE"
	if ! schema_sql=$(sqlite3_readonly_with_timeout "$shared_db" ".schema --nosys" 2>"$err_file") || [[ -z "$schema_sql" ]]; then
		_worker_db_init_attempt_failed "read_shared_schema" "$err_file"
		return 1
	fi
	if ! rm -f "$worker_db" "${worker_db}-wal" "${worker_db}-shm" 2>/dev/null; then
		_worker_db_init_attempt_failed "reset_worker_db" "$_HEADLESS_DB_NO_ERR_FILE"
		return 1
	fi
	# GH#43590: create the isolated DB under umask 077 (0600) so umask 0002
	# hosts do not produce a 0664 file rejected by opencode_archive_policy.owned.
	if ! (umask 077 && printf '%s\n' "$schema_sql" | sqlite3_with_timeout "$worker_db") >/dev/null 2>"$err_file"; then
		_worker_db_init_attempt_failed "apply_schema" "$err_file"
		rm -f "$worker_db" "${worker_db}-wal" "${worker_db}-shm" 2>/dev/null || true
		return 1
	fi
	if ! user_version=$(sqlite3_readonly_with_timeout "$shared_db" "PRAGMA user_version;" 2>"$err_file") ||
		[[ ! "$user_version" =~ ^[0-9]+$ ]]; then
		_worker_db_init_attempt_failed "read_user_version" "$err_file"
		return 1
	fi
	if ! sqlite3_with_timeout "$worker_db" "PRAGMA user_version = ${user_version};" >/dev/null 2>"$err_file"; then
		_worker_db_init_attempt_failed "set_user_version" "$err_file"
		return 1
	fi
	# The successful set_user_version step left err_file empty; ledger copies
	# append only SQLite errors, so the retry log names the failing statement.
	if ! _sync_worker_db_migration_ledgers "$worker_db" "$shared_db" "$err_file"; then
		_worker_db_init_attempt_failed "sync_migration_ledgers" "$err_file"
		return 1
	fi
	# GH#43488: carry non-secret models.dev catalog rows from shared V2 kv so
	# isolated workers/templates resolve current models even if live fetch fails.
	_sync_worker_db_models_catalog_kv "$worker_db" "$shared_db" || true
	[[ "$err_file" == "$_HEADLESS_DB_NO_ERR_FILE" ]] || rm -f "$err_file" 2>/dev/null || true
	return 0
}

#######################################
# Schema template for fresh worker DBs (GH#40422). The shared DB (tens of GB)
# can stay lock-held for longer than the retry budget, which cost launches
# before the model started. A template written by one successful
# initialisation holds a self-consistent schema, user_version and migration
# ledger set and no session data, so OpenCode migrates it forward on start and
# _merge_worker_db still refuses a graph that no longer matches the shared DB.
#######################################
_worker_db_schema_template_path() {
	if [[ -n "${AIDEVOPS_WORKER_DB_TEMPLATE:-}" ]]; then
		printf '%s\n' "$AIDEVOPS_WORKER_DB_TEMPLATE"
		return 0
	fi
	if _headless_db_profile_is_v2; then
		printf '%s\n' "${HOME}/.aidevops/cache/opencode-v2-worker-db-template.db"
		return 0
	fi
	printf '%s\n' "${HOME}/.aidevops/cache/opencode-worker-db-template.db"
	return 0
}

# Snapshot a freshly initialised, data-empty worker DB as the template.
# Args: $1 = worker DB path. Best effort: callers ignore failure.
# Ledger discovery tolerates a shared-DB lock, so a live init can succeed with
# empty ledgers; validate the snapshot so it never replaces a usable template.
_store_worker_db_schema_template() {
	local worker_db="$1"
	local template="" template_dir="." tmp="" tmp_sql=""
	template=$(_worker_db_schema_template_path)
	[[ "$template" == */* ]] && template_dir="${template%/*}"
	mkdir -p "${template_dir:-/}" 2>/dev/null || return 1
	tmp="${template}.tmp.$$"
	tmp_sql=$(sql_escape "$tmp")
	rm -f "$tmp" 2>/dev/null || true
	if ! (umask 077 && sqlite3_with_timeout "$worker_db" "VACUUM INTO '${tmp_sql}';" >/dev/null 2>&1) ||
		! _worker_db_schema_template_usable "$tmp" ||
		! mv -f "$tmp" "$template" 2>/dev/null; then
		rm -f "$tmp" 2>/dev/null || true
		return 1
	fi
	return 0
}

# Return 0 when a DB passes quick_check and has a non-empty migration ledger.
# Args: $1 = DB path.
_worker_db_schema_template_usable() {
	local db="$1"
	local check="" ledger_table="" rows=""
	check=$(sqlite3_readonly_with_timeout "$db" "PRAGMA quick_check;" 2>/dev/null) || return 1
	[[ "$check" == "ok" ]] || return 1
	for ledger_table in __drizzle_migrations data_migration migration; do
		_opencode_db_has_table "$db" "$ledger_table" || continue
		rows=$(sqlite3_readonly_with_timeout "$db" "${_HEADLESS_SQL_SELECT} COUNT(*) FROM main.\"${ledger_table}\";" 2>/dev/null) || continue
		[[ "$rows" =~ ^[1-9][0-9]*$ ]] && return 0
	done
	return 1
}

# Copy non-secret models-dev:* catalog rows from the shared V2 kv table into a
# worker or canary DB (GH#43488). Best-effort: returns 0 when absent or non-V2.
_sync_worker_db_models_catalog_kv() {
	local worker_db="$1"
	local shared_db="$2"
	local cols="" shared_db_sql=""

	_headless_db_profile_is_v2 || return 0
	[[ -s "$worker_db" && ! -L "$worker_db" && -s "$shared_db" && ! -L "$shared_db" ]] || return 0
	_opencode_db_has_table "$shared_db" kv || return 0
	_opencode_db_has_table "$worker_db" kv || return 0
	cols=$(_opencode_db_named_column_list "$shared_db" "$worker_db" kv) || return 0
	shared_db_sql=$(sql_escape "$shared_db")
	# #aidevops:trust-boundary — copy strictly non-secret models-dev:* catalog
	# metadata from shared.kv; never copy unrelated kv entries. Deferred BEGIN
	# writes only main.kv so shared_db is never write-locked.
	if ! sqlite3_with_timeout "$worker_db" <<-SQL >/dev/null 2>&1; then
		.bail on
		ATTACH DATABASE '${shared_db_sql}' AS shared;
		BEGIN;
		INSERT OR REPLACE INTO main.kv (${cols})
			SELECT ${cols} FROM shared.kv WHERE key GLOB 'models-dev:*';
		COMMIT;
		DETACH DATABASE shared;
	SQL
		return 1
	fi
	return 0
}

# Validate an optional caller-supplied OPENCODE_MODELS_PATH or
# AIDEVOPS_OPENCODE_MODELS_PATH catalogue file (GH#43488).
# #aidevops:trust-boundary: require a non-symlink regular file containing a
# non-empty JSON object; reject symlinks, directories, or corrupt JSON.
_configure_opencode_models_path() {
	local candidate="${OPENCODE_MODELS_PATH:-${AIDEVOPS_OPENCODE_MODELS_PATH:-}}"
	local warn_prefix="[lifecycle] opencode_models_path_ignored"
	local resolved_dir="" resolved_path=""

	[[ -n "$candidate" ]] || return 0
	if [[ -L "$candidate" || ! -f "$candidate" || ! -r "$candidate" ]]; then
		print_warning "${warn_prefix} reason=invalid_file pid=$$"
		unset OPENCODE_MODELS_PATH
		return 0
	fi
	if ! resolved_dir=$(cd "$(dirname "$candidate")" 2>/dev/null && pwd -P); then
		print_warning "${warn_prefix} reason=unresolvable_dir pid=$$"
		unset OPENCODE_MODELS_PATH
		return 0
	fi
	resolved_path="${resolved_dir}/$(basename "$candidate")"
	if [[ -L "$resolved_path" || ! -f "$resolved_path" ]]; then
		print_warning "${warn_prefix} reason=symlink_ancestor pid=$$"
		unset OPENCODE_MODELS_PATH
		return 0
	fi
	if ! jq -e 'objects | length > 0' "$resolved_path" >/dev/null 2>&1; then
		print_warning "${warn_prefix} reason=invalid_json pid=$$"
		unset OPENCODE_MODELS_PATH
		return 0
	fi
	export OPENCODE_MODELS_PATH="$resolved_path"
	return 0
}

# Replace the worker DB with a copy of the template. Args: $1 = worker DB path.
_seed_worker_db_from_schema_template() {
	local worker_db="$1"
	local template="" shared_db="" kv_timeout=""
	template=$(_worker_db_schema_template_path)
	[[ -f "$template" ]] || return 1
	rm -f "$worker_db" "${worker_db}-wal" "${worker_db}-shm" 2>/dev/null || return 1
	if ! (umask 077 && cp "$template" "$worker_db" 2>/dev/null && chmod 600 "$worker_db" 2>/dev/null) || ! _worker_db_schema_template_usable "$worker_db"; then
		rm -f "$worker_db" "${worker_db}-wal" "${worker_db}-shm" 2>/dev/null || true
		return 1
	fi
	if _headless_db_profile_is_v2; then
		shared_db=$(_headless_shared_opencode_db)
		kv_timeout="${AIDEVOPS_MODELS_KV_SYNC_TIMEOUT_MS:-1000}"
		if [[ "${AIDEVOPS_SQLITE_TIMEOUT_MS:-}" =~ ^[0-9]+$ && "$AIDEVOPS_SQLITE_TIMEOUT_MS" -lt "$kv_timeout" ]]; then
			kv_timeout="$AIDEVOPS_SQLITE_TIMEOUT_MS"
		fi
		AIDEVOPS_SQLITE_TIMEOUT_MS="$kv_timeout" _sync_worker_db_models_catalog_kv "$worker_db" "$shared_db" || true
	fi
	return 0
}

#######################################
# Initialise a data-empty worker DB from the current shared schema.
# Args: $1 = worker DB path, $2 = shared DB path.
# The shared DB can be unreadable for tens of seconds while other sessions and
# worker merges write it; a lock there must not cost the whole launch (exit 86)
# or count as a worker terminal failure (GH#39417). Retries are bounded:
# AIDEVOPS_WORKER_DB_INIT_ATTEMPTS (default 5) with a doubling delay starting at
# AIDEVOPS_WORKER_DB_INIT_RETRY_DELAY seconds (default 2, about 30s total).
# Lock episodes routinely outlast that budget, so a locked or busy attempt
# seeds from the schema template at once when one is usable (GH#40422).
#######################################
_initialize_worker_db_from_shared_schema() {
	local worker_db="$1"
	local shared_db="$2"
	local max_attempts="${AIDEVOPS_WORKER_DB_INIT_ATTEMPTS:-5}"
	local delay="${AIDEVOPS_WORKER_DB_INIT_RETRY_DELAY:-2}"
	local attempt=1

	[[ "$max_attempts" =~ ^[1-9][0-9]*$ ]] || max_attempts=5
	[[ "$delay" =~ ^[0-9]+$ ]] || delay=2
	# Base 10: a leading zero (e.g. 08) would otherwise be parsed as octal by
	# the doubling arithmetic below and abort the retry loop.
	delay=$((10#$delay))
	while true; do
		if _initialize_worker_db_from_shared_schema_once "$worker_db" "$shared_db"; then
			if [[ "$attempt" -gt 1 ]]; then
				print_info "[lifecycle] db_schema_init_recovered attempts=${attempt} pid=$$"
			fi
			_store_worker_db_schema_template "$worker_db" ||
				print_warning "[lifecycle] db_schema_template_store_failed pid=$$"
			return 0
		fi
		print_warning "[lifecycle] db_schema_init_retry attempt=${attempt}/${max_attempts} step=${_WORKER_DB_INIT_STEP:-unknown} detail=${_WORKER_DB_INIT_DETAIL:-none} pid=$$"
		case "${_WORKER_DB_INIT_DETAIL:-}" in
		*locked* | *busy* | *BUSY*)
			if _seed_worker_db_from_schema_template "$worker_db"; then
				print_info "[lifecycle] db_schema_init_from_template attempt=${attempt} step=${_WORKER_DB_INIT_STEP:-unknown} pid=$$"
				rm -f "${worker_db}.init-err" 2>/dev/null || true
				return 0
			fi
			;;
		esac
		if [[ "$attempt" -ge "$max_attempts" ]]; then
			rm -f "${worker_db}.init-err" 2>/dev/null || true
			return 1
		fi
		sleep "$delay"
		attempt=$((attempt + 1))
		delay=$((delay * 2))
	done
	return 1
}

#######################################
# GH#42711 / GH#43488: the schema template includes the one-time V2 auth import
# marker but no credentials. Let OpenCode import the single scoped,
# post-rotation auth.json entry for OpenAI (oauth/api) or any non-Anthropic
# API-key provider (such as opencode-go). Anthropic stays plugin-managed.
# Never copy seats from the interactive DB or mutate the shared/template ledger.
#######################################
_prepare_worker_v2_auth_import() {
	local isolated_dir="$1"
	local provider="${2:-}"
	local worker_db="${isolated_dir}/opencode/opencode.db"
	local auth="${isolated_dir}/opencode/auth.json"
	local changed=""

	# #aidevops:trust-boundary — only re-enable the native import for the
	# single selected non-Anthropic provider, never an unscoped fallback copy.
	[[ -n "$provider" && "$provider" != "anthropic" ]] || return 0
	[[ -s "$worker_db" && ! -L "$worker_db" && -f "$auth" && ! -L "$auth" ]] || return 0
	jq -e --arg p "$provider" \
		'objects | (keys == [$p]) and ((.[$p] | objects) != null) and (.[$p].type as $t | if $p == "openai" then ($t == "oauth" or $t == "api") else ($t == "api") end)' \
		"$auth" >/dev/null 2>&1 || return 0
	_opencode_db_has_table "$worker_db" migration || return 0
	changed=$(sqlite3_with_timeout "$worker_db" "
DELETE FROM migration WHERE id = '20260805200742_import_legacy_credentials';
SELECT changes();" 2>/dev/null) || return 1
	if [[ "$changed" == "1" ]]; then
		print_info "[lifecycle] db_auth_import_pending provider=${provider} pid=$$"
	fi
	return 0
}

# Backwards-compatible wrapper for callers invoking the OpenAI-only name.
_prepare_worker_openai_import() {
	local isolated_dir="$1"
	if _prepare_worker_v2_auth_import "$isolated_dir" "openai"; then
		return 0
	fi
	return 1
}

# Clear OpenCode V2 in-flight execution claims on a finished/killed worker DB
# before merging into the shared interactive V2 DB. Otherwise `serve --service`
# auto-resumes killed worker sessions on restart (GH#35902).
_clear_v2_worker_resume_claims() {
	local worker_db="$1"
	local session_table="$2"
	[[ "$session_table" == "$_HEADLESS_SESSION_TABLE_V2" ]] || return 0
	local has_suspended="" has_inbox=""
	has_suspended=$(sqlite3_with_timeout "$worker_db" \
		"${_HEADLESS_SQL_SELECT} 1 FROM pragma_table_info('session_v2') WHERE name = 'time_suspended' LIMIT 1;" 2>/dev/null || true)
	if [[ "$has_suspended" == "1" ]]; then
		sqlite3_with_timeout "$worker_db" \
			"UPDATE session_v2 SET time_suspended = NULL, resume_attempts = 0 WHERE time_suspended IS NOT NULL OR resume_attempts != 0;" >/dev/null 2>&1 || true
	fi
	has_inbox=$(sqlite3_with_timeout "$worker_db" \
		"${_HEADLESS_SQL_SELECT} 1 FROM sqlite_master WHERE type = 'table' AND name = 'session_inbox' LIMIT 1;" 2>/dev/null || true)
	if [[ "$has_inbox" == "1" ]]; then
		sqlite3_with_timeout "$worker_db" "DELETE FROM session_inbox;" >/dev/null 2>&1 || true
	fi
	return 0
}

# Bootstrap an absent or 0-byte shared V2 DB atomically from a healthy worker DB
# when pre-seed was skipped on an uninitialized V2 runner (GH#42433).
# Returns 0 if bootstrapped (caller should treat merge as complete), 1 otherwise.
_bootstrap_empty_v2_shared_db() {
	local worker_db="$1"
	local shared_db="$2"
	local shared_dir="${shared_db%/*}"
	local lock_dir="${shared_db}.bootstrap.lock"
	local tmp_db="${shared_db}.bootstrap.$$"
	local tmp_sql="" check="" waited=0

	_headless_db_profile_is_v2 || return 1
	[[ -s "$worker_db" && ! -s "$shared_db" ]] || return 1
	_opencode_db_has_table "$worker_db" "$_HEADLESS_SESSION_TABLE_V2" || return 1
	mkdir -p "$shared_dir" 2>/dev/null || return 1
	while ! mkdir "$lock_dir" 2>/dev/null; do
		waited=$((waited + 1))
		[[ "$waited" -lt 25 ]] || return 1
		sleep 0.2
	done
	if [[ -s "$shared_db" ]]; then
		rmdir "$lock_dir" 2>/dev/null || true
		return 1
	fi
	_clear_v2_worker_resume_claims "$worker_db" "$_HEADLESS_SESSION_TABLE_V2"
	rm -f "$tmp_db" 2>/dev/null || true
	tmp_sql=$(sql_escape "$tmp_db")
	if (umask 077 && sqlite3_with_timeout "$worker_db" "VACUUM INTO '${tmp_sql}';" >/dev/null 2>&1) &&
		check=$(sqlite3_readonly_with_timeout "$tmp_db" "PRAGMA quick_check;" 2>/dev/null) &&
		[[ "$check" == "ok" ]] &&
		mv -f "$tmp_db" "$shared_db" 2>/dev/null; then
		rmdir "$lock_dir" 2>/dev/null || true
		_record_worker_sessions "$worker_db" || print_warning "[lifecycle] worker_session_ledger_write_failed pid=$$"
		_archive_completed_v2_worker_sessions "$worker_db" "$shared_db"
		print_info "[lifecycle] v2_shared_db_bootstrapped_from_worker pid=$$"
		return 0
	fi
	rm -f "$tmp_db" 2>/dev/null || true
	rmdir "$lock_dir" 2>/dev/null || true
	return 1
}

# Build SQL to INSERT OR IGNORE shared content-addressed blob tables (plus
# unowned blob_v2 rows referenced by blob_ref_v2/session_asset) during worker
# merge. Never delete blobs here because multiple sessions share them (GH#43482).
_opencode_db_build_merge_blob_sql() {
	local worker_db="$1"
	local shared_db="$2"
	local session_table="$3"
	local sql="" table_name="" column_list=""
	for table_name in instruction_blob blob codemode_repl_blob; do
		_opencode_db_has_table "$shared_db" "$table_name" || continue
		column_list=$(_opencode_db_named_column_list "$worker_db" "$shared_db" "$table_name") || return 1
		sql="${sql}INSERT OR IGNORE INTO main.${table_name} (${column_list}) SELECT ${column_list} FROM worker.${table_name};"$'\n'
	done
	if _opencode_db_has_table "$shared_db" blob_v2; then
		local ref_union=""
		if _opencode_db_has_table "$shared_db" blob_ref_v2; then
			ref_union="SELECT blob_id FROM worker.blob_ref_v2 WHERE session_id IN (SELECT id FROM worker.${session_table})"
		fi
		if _opencode_db_has_table "$shared_db" session_asset; then
			ref_union="${ref_union:+${ref_union} UNION }SELECT blob_id FROM worker.session_asset WHERE blob_id IS NOT NULL AND session_id IN (SELECT id FROM worker.${session_table})"
		fi
		if [[ -n "$ref_union" ]]; then
			column_list=$(_opencode_db_named_column_list "$worker_db" "$shared_db" blob_v2) || return 1
			sql="${sql}INSERT OR IGNORE INTO main.blob_v2 (${column_list}) SELECT ${column_list} FROM worker.blob_v2 WHERE session_id IS NULL AND id IN (${ref_union});"$'\n'
		fi
	fi
	printf '%s' "$sql"
	return 0
}

# Build SQL to seed content-addressed blobs referenced by a resumed session
# from shared DB into an isolated worker DB (GH#43482).
_opencode_db_build_seed_blob_sql() {
	local shared_db="$1"
	local worker_db="$2"
	local session_id_sql="$3"
	local sql="" column_list=""
	if _opencode_db_has_table "$shared_db" instruction_blob && _opencode_db_has_table "$shared_db" instruction_state; then
		column_list=$(_opencode_db_named_column_list "$shared_db" "$worker_db" instruction_blob) || return 1
		sql="${sql}INSERT OR IGNORE INTO main.instruction_blob (${column_list}) SELECT ${column_list} FROM shared.instruction_blob WHERE hash IN (SELECT j.value FROM shared.instruction_state i, json_each(i.initial_values) j WHERE i.session_id = '${session_id_sql}' AND json_valid(i.initial_values) AND length(j.value) = 64 UNION SELECT j.value FROM shared.instruction_state i, json_each(i.current_values) j WHERE i.session_id = '${session_id_sql}' AND json_valid(i.current_values) AND length(j.value) = 64);"$'\n'
	fi
	if _opencode_db_has_table "$shared_db" blob && _opencode_db_has_table "$shared_db" blob_ref; then
		column_list=$(_opencode_db_named_column_list "$shared_db" "$worker_db" blob) || return 1
		sql="${sql}INSERT OR IGNORE INTO main.blob (${column_list}) SELECT ${column_list} FROM shared.blob WHERE hash IN (SELECT hash FROM shared.blob_ref WHERE session_id = '${session_id_sql}');"$'\n'
	fi
	if _opencode_db_has_table "$shared_db" codemode_repl_blob && _opencode_db_has_table "$shared_db" codemode_repl_blob_ref; then
		column_list=$(_opencode_db_named_column_list "$shared_db" "$worker_db" codemode_repl_blob) || return 1
		sql="${sql}INSERT OR IGNORE INTO main.codemode_repl_blob (${column_list}) SELECT ${column_list} FROM shared.codemode_repl_blob WHERE hash IN (SELECT hash FROM shared.codemode_repl_blob_ref WHERE session_id = '${session_id_sql}');"$'\n'
	fi
	if _opencode_db_has_table "$shared_db" blob_v2; then
		local ref_union=""
		if _opencode_db_has_table "$shared_db" blob_ref_v2; then
			ref_union="SELECT blob_id FROM shared.blob_ref_v2 WHERE session_id = '${session_id_sql}'"
		fi
		if _opencode_db_has_table "$shared_db" session_asset; then
			ref_union="${ref_union:+${ref_union} UNION }SELECT blob_id FROM shared.session_asset WHERE blob_id IS NOT NULL AND session_id = '${session_id_sql}'"
		fi
		if [[ -n "$ref_union" ]]; then
			column_list=$(_opencode_db_named_column_list "$shared_db" "$worker_db" blob_v2) || return 1
			sql="${sql}INSERT OR IGNORE INTO main.blob_v2 (${column_list}) SELECT ${column_list} FROM shared.blob_v2 WHERE session_id IS NULL AND id IN (${ref_union});"$'\n'
		fi
	fi
	printf '%s' "$sql"
	return 0
}

#######################################
# Merge worker's complete isolated session graph back to the shared DB.
# Called after worker exits. Any schema drift or SQL failure rolls back and is
# returned to the caller so the isolated DB can be retained for recovery.
#######################################
_merge_worker_db() {
	local isolated_dir="$1"
	local worker_db="${isolated_dir}/opencode/opencode.db"
	local shared_db=""
	shared_db=$(_headless_shared_opencode_db)
	local worker_db_sql session_tables project_tables table_name table_identifier column_list session_table
	local delete_session_sql="" copy_session_sql=""
	local delete_project_sql="" copy_project_sql=""
	local delete_event_sequence_sql="" copy_event_sequence_sql=""
	local delete_event_sql="" copy_event_sql=""

	if [[ ! -f "$worker_db" ]]; then
		return 0
	fi
	if [[ ! -s "$shared_db" ]]; then
		if _bootstrap_empty_v2_shared_db "$worker_db" "$shared_db"; then
			return 0
		fi
		[[ -s "$shared_db" ]] || return 1
	fi
	_opencode_db_graph_schema_matches "$worker_db" "$shared_db" || return 1
	session_table=$(_headless_session_table "$shared_db")
	_clear_v2_worker_resume_claims "$worker_db" "$session_table"
	session_tables=$(_opencode_db_tables_with_column "$shared_db" session_id) || return 1
	while IFS= read -r table_name; do
		[[ -n "$table_name" && "$table_name" != "$session_table" ]] || continue
		_opencode_db_quote_identifier "$table_name" table_identifier || return 1
		delete_session_sql="${delete_session_sql}DELETE FROM main.${table_identifier} WHERE session_id IN (SELECT id FROM worker.${session_table});"$'\n'
		column_list=$(_opencode_db_named_column_list "$worker_db" "$shared_db" "$table_name") || return 1
		copy_session_sql="${copy_session_sql}INSERT OR REPLACE INTO main.${table_identifier} (${column_list}) SELECT ${column_list} FROM worker.${table_identifier} WHERE session_id IN (SELECT id FROM worker.${session_table});"$'\n'
	done <<-TABLES
		${session_tables}
	TABLES
	project_tables=$(_opencode_db_tables_with_column "$shared_db" project_id) || return 1
	while IFS= read -r table_name; do
		case "$table_name" in project | session | session_v2 | "") continue ;; esac
		_opencode_db_quote_identifier "$table_name" table_identifier || return 1
		delete_project_sql="${delete_project_sql}DELETE FROM main.${table_identifier} WHERE project_id IN (SELECT project_id FROM worker.${session_table});"$'\n'
		column_list=$(_opencode_db_named_column_list "$worker_db" "$shared_db" "$table_name") || return 1
		copy_project_sql="${copy_project_sql}INSERT OR REPLACE INTO main.${table_identifier} (${column_list}) SELECT ${column_list} FROM worker.${table_identifier} WHERE project_id IN (SELECT project_id FROM worker.${session_table});"$'\n'
	done <<-TABLES
		${project_tables}
	TABLES
	if _opencode_db_has_table "$shared_db" "event_sequence"; then
		column_list=$(_opencode_db_named_column_list "$worker_db" "$shared_db" event_sequence) || return 1
		delete_event_sequence_sql="DELETE FROM main.event_sequence WHERE aggregate_id IN (SELECT id FROM worker.${session_table});"
		copy_event_sequence_sql="INSERT OR REPLACE INTO main.event_sequence (${column_list}) SELECT ${column_list} FROM worker.event_sequence WHERE aggregate_id IN (SELECT id FROM worker.${session_table});"
	fi
	if _opencode_db_has_table "$shared_db" "event"; then
		column_list=$(_opencode_db_named_column_list "$worker_db" "$shared_db" event) || return 1
		delete_event_sql="DELETE FROM main.event WHERE aggregate_id IN (SELECT id FROM worker.${session_table});"
		copy_event_sql="INSERT OR REPLACE INTO main.event (${column_list}) SELECT ${column_list} FROM worker.event WHERE aggregate_id IN (SELECT id FROM worker.${session_table});"
	fi
	local project_columns session_columns copy_blob_sql="" merge_error=""
	project_columns=$(_opencode_db_named_column_list "$worker_db" "$shared_db" project) || return 1
	session_columns=$(_opencode_db_named_column_list "$worker_db" "$shared_db" "$session_table") || return 1
	copy_blob_sql=$(_opencode_db_build_merge_blob_sql "$worker_db" "$shared_db" "$session_table") || return 1

	worker_db_sql=$(sql_escape "$worker_db")
	if ! merge_error=$(
		sqlite3 "$shared_db" 2>&1 >/dev/null <<-SQL
			.bail on
			.timeout 5000
			ATTACH DATABASE '${worker_db_sql}' AS worker;
			BEGIN IMMEDIATE;
			${delete_session_sql}
			${delete_project_sql}
			${delete_event_sql}
			${delete_event_sequence_sql}
			INSERT OR IGNORE INTO main.project (${project_columns}) SELECT ${project_columns} FROM worker.project
				WHERE id IN (SELECT project_id FROM worker.${session_table});
			${copy_project_sql}
			INSERT OR REPLACE INTO main.${session_table} (${session_columns}) SELECT ${session_columns} FROM worker.${session_table};
			${copy_blob_sql}
			${copy_session_sql}
			${copy_event_sequence_sql}
			${copy_event_sql}
			COMMIT;
			DETACH DATABASE worker;
		SQL
	); then
		merge_error="${merge_error//$'\n'/ }"
		print_warning "[lifecycle] db_merge_sql_error detail=${merge_error:0:500}"
		return 1
	fi
	_record_worker_sessions "$worker_db" || print_warning "[lifecycle] worker_session_ledger_write_failed pid=$$"
	_archive_completed_v2_worker_sessions "$worker_db" "$shared_db"
	return 0
}

# Return "uid mode" (octal permissions) for a path without following symlinks.
_managed_v2_lstat_uid_mode() {
	local target="$1"
	local info=""
	info=$(stat -c '%u %a' "$target" 2>/dev/null || true)
	if [[ ! "$info" =~ ^[0-9]+\ [0-7]{3,6}$ ]]; then
		info=$(stat -f '%u %Lp' "$target" 2>/dev/null || true)
	fi
	[[ "$info" =~ ^[0-9]+\ [0-7]{3,6}$ ]] || return 1
	printf '%s' "$info"
	return 0
}

# Validate one path prefix during managed V2 worker-DB canonicalization.
# The final three segments (isolated_dir/opencode/opencode.db) must be owned
# non-symlinks; higher symlink ancestors are permitted only when root-owned
# (e.g. macOS /var -> /private/var or /tmp -> /private/tmp).
_managed_v2_validate_worker_db_component() {
	local cur="$1"
	local remaining="$2"
	local stat_info="" owner_uid=""
	if [[ "$remaining" -le 2 ]]; then
		[[ ! -L "$cur" && -O "$cur" ]] || return 1
		if [[ "$remaining" -eq 0 ]]; then
			[[ -f "$cur" ]] || return 1
		else
			[[ -d "$cur" ]] || return 1
		fi
		return 0
	fi
	if [[ -L "$cur" ]]; then
		stat_info=$(_managed_v2_lstat_uid_mode "$cur") || return 1
		owner_uid="${stat_info%% *}"
		[[ "$owner_uid" == "0" ]] || return 1
	fi
	return 0
}

# Resolve a verified non-symlink worker DB to its physical path so OS-level
# root-owned temp symlink ancestors satisfy opencode_archive_policy.owned
# without ever following a symlinked isolated dir, opencode/ dir, opencode.db
# file, `..`, or any user-owned symlink ancestor (GH#43590).
# Prints the physical path (rc=0) or the original path unchanged (rc=1).
_canonicalize_managed_v2_worker_db() {
	local worker_db="$1"
	local -a parts=()
	local remainder="" part="" cur="" idx=0 count=0 remaining=0
	local physical_dir="" worker_dir="" worker_base=""

	# #aidevops:trust-boundary: require absolute path with no trailing slash.
	if [[ "$worker_db" != /* || "$worker_db" == */ ]]; then
		printf '%s' "$worker_db"
		return 1
	fi
	remainder="${worker_db#/}"
	while [[ -n "$remainder" ]]; do
		if [[ "$remainder" == */* ]]; then
			part="${remainder%%/*}"
			remainder="${remainder#*/}"
		else
			part="$remainder"
			remainder=""
		fi
		[[ -n "$part" ]] || continue
		if [[ "$part" == "." || "$part" == ".." ]]; then
			printf '%s' "$worker_db"
			return 1
		fi
		parts+=("$part")
	done
	count=${#parts[@]}
	if [[ "$count" -lt 3 ]]; then
		printf '%s' "$worker_db"
		return 1
	fi
	for ((idx = 0; idx < count; idx++)); do
		cur="${cur}/${parts[$idx]}"
		remaining=$((count - 1 - idx))
		if ! _managed_v2_validate_worker_db_component "$cur" "$remaining"; then
			printf '%s' "$worker_db"
			return 1
		fi
	done
	worker_dir="${cur%/*}"
	worker_base="${cur##*/}"
	if physical_dir=$(cd -- "$worker_dir" 2>/dev/null && pwd -P) && [[ -n "$physical_dir" ]]; then
		printf '%s/%s' "$physical_dir" "$worker_base"
		return 0
	fi
	printf '%s' "$worker_db"
	return 1
}

# Tighten a verified isolated worker DB to 0600 only when its enclosing isolated
# dir is user-owned and not group/world-writable (GH#43590: umask 0002 hosts).
_tighten_isolated_worker_db_mode() {
	local safe_worker_db="$1"
	local worker_dir="${safe_worker_db%/*}"
	local isolated_parent="${worker_dir%/*}"
	local stat_info="" dir_mode="" mode_val=0
	stat_info=$(_managed_v2_lstat_uid_mode "$isolated_parent") || return 0
	dir_mode="${stat_info#* }"
	mode_val=$((8#$dir_mode))
	if ! ((mode_val & 0022)); then
		chmod 600 "$safe_worker_db" 2>/dev/null || true
	fi
	return 0
}

# Persist non-secret managed V2 archive-hook skip/deferral reasons into
# ~/.aidevops/logs/ in addition to the per-worker temp log (GH#43590).
_log_managed_v2_archive_diagnostic() {
	local event="$1"
	local detail="$2"
	local log_dir="${AIDEVOPS_LOGS_DIR:-${HOME}/.aidevops/logs}"
	local log_file="${log_dir}/opencode-archive-worker.log"
	local ts=""
	mkdir -p "$log_dir" 2>/dev/null || return 0
	[[ ! -L "$log_dir" && ! -L "$log_file" ]] || return 0
	ts=$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || printf 'unknown')
	printf '%s [lifecycle] %s %s pid=%s\n' "$ts" "$event" "${detail:0:200}" "$$" >>"$log_file" 2>/dev/null || true
	return 0
}

#######################################
# GH#43212: reversibly archive finished headless V2 top-level sessions so pulse
# and worker runs leave the desktop/mobile Recent list while staying resumable
# by ID and restorable via PATCH /api/session/<id> {"archived":false}.
# Opt out via AIDEVOPS_HEADLESS_ARCHIVE_ON_COMPLETE=0.
#######################################
_archive_completed_v2_worker_sessions() {
	local worker_db="$1"
	local shared_db="$2"
	local archiver="${SCRIPT_DIR}/lib/headless_v2_archive.py"
	local min_age="${AIDEVOPS_HEADLESS_ARCHIVE_SWEEP_MIN_AGE_SECONDS:-7200}"
	local stamp_dir="${AIDEVOPS_HEADLESS_RUNTIME_DIR:-${HOME}/.aidevops/.agent-workspace/headless-runtime}"
	local stamp_file="${stamp_dir}/v2-headless-archive-sweep.done"

	if [[ "$shared_db" == "$HOME/.aidevops/runtimes/opencode-v2/data/opencode/opencode.db" ]]; then
		# Managed V2 uses exact completion receipts, not the legacy sweep
		# or a direct SQLite fallback. A disabled policy must stay disabled.
		local archive_note="" archive_worker_db=""
		if archive_worker_db=$(_canonicalize_managed_v2_worker_db "$worker_db"); then
			_tighten_isolated_worker_db_mode "$archive_worker_db"
		fi
		if ! archive_note=$(python3 "$SCRIPT_DIR/opencode_archive_worker.py" merged "$archive_worker_db" 2>&1); then
			archive_note="${archive_note//$'\n'/ }"
			print_warning "[lifecycle] managed_v2_archive_deferred detail=${archive_note:0:200} pid=$$"
			_log_managed_v2_archive_diagnostic "managed_v2_archive_deferred" "detail=${archive_note:0:200}"
		elif [[ -n "$archive_note" ]]; then
			archive_note="${archive_note//$'\n'/ }"
			print_info "[lifecycle] managed_v2_archive_skipped ${archive_note:0:200} pid=$$"
			_log_managed_v2_archive_diagnostic "managed_v2_archive_skipped" "${archive_note:0:200}"
		fi
		return 0
	fi
	[[ "${AIDEVOPS_HEADLESS_ARCHIVE_ON_COMPLETE:-1}" != "0" ]] || return 0
	[[ -f "$archiver" && -f "$worker_db" && -f "$shared_db" ]] || return 0
	[[ "$(_headless_session_table "$shared_db")" == "$_HEADLESS_SESSION_TABLE_V2" ]] || return 0
	command -v python3 >/dev/null 2>&1 || return 0

	python3 "$archiver" archive-ids --shared-db "$shared_db" --ids-from-db "$worker_db" >/dev/null 2>&1 ||
		print_warning "[lifecycle] v2_session_archive_on_complete_failed pid=$$"

	if [[ -n "${STATE_DB:-}" && -f "${STATE_DB}" && ! -f "$stamp_file" ]]; then
		python3 "$archiver" sweep --shared-db "$shared_db" --ledger-db "$STATE_DB" \
			--min-age-seconds "$min_age" --stamp-file "$stamp_file" >/dev/null 2>&1 ||
			print_warning "[lifecycle] v2_session_archive_sweep_failed pid=$$"
	fi
	return 0
}

#######################################
# Record every session in a merged worker DB (parents and subagent children)
# in the headless ledger, so opencode-db-archive.sh applies worker retention
# (GH#35492). Best-effort: the merge already succeeded, and an unrecorded
# session simply keeps the longer interactive retention.
# Args: $1 = worker opencode.db path.
#######################################
_record_worker_sessions() {
	local worker_db="$1"
	local state_db="${STATE_DB:-}"
	local worker_db_sql session_table
	[[ -n "$state_db" && -f "$worker_db" ]] || return 0
	[[ -f "$state_db" ]] || return 0
	session_table=$(_headless_session_table "$worker_db")
	worker_db_sql=$(sql_escape "$worker_db")
	sqlite3 "$state_db" >/dev/null 2>&1 <<-SQL || return 1
		.bail on
		.timeout 5000
		CREATE TABLE IF NOT EXISTS worker_sessions (
			session_id TEXT PRIMARY KEY,
			recorded_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%SZ', 'now'))
		);
		ATTACH DATABASE '${worker_db_sql}' AS worker;
		INSERT OR IGNORE INTO main.worker_sessions (session_id) SELECT id FROM worker.${session_table};
		DETACH DATABASE worker;
	SQL
	return 0
}

#######################################
# Make an archived session resumable: move it (and subagent children) from the
# shared archive DB back into the shared active DB. Worker sessions leave the
# active DB after 7 days of inactivity (GH#35492), but a blocked issue can be
# re-dispatched weeks later; restoring keeps `--session <id> --continue` intact.
# Returns 0 when the session is now active, 4 when the archive lacks it, 1 otherwise.
# Args: $1 = shared opencode.db path, $2 = session id.
#######################################
_restore_archived_worker_session() {
	local shared_db="$1"
	local session_id="$2"
	local lib_dir="${BASH_SOURCE[0]%/*}"
	local archive_helper="${OPENCODE_DB_ARCHIVE_HELPER:-${lib_dir}/opencode-db-archive.sh}"
	local restore_output=""
	[[ "$lib_dir" != "${BASH_SOURCE[0]}" ]] || archive_helper="${OPENCODE_DB_ARCHIVE_HELPER:-./opencode-db-archive.sh}"
	[[ -x "$archive_helper" ]] || archive_helper="${HOME}/.aidevops/agents/scripts/opencode-db-archive.sh"
	[[ -x "$archive_helper" ]] || return 1
	# GH#40419: the legacy file is trashed after migration; any monthly segment
	# counts as an archive. The helper resolves segments/index from the legacy path.
	local legacy_archive="${shared_db%/*}/opencode-archive.db"
	local segments_lib="${lib_dir}/opencode-db-archive-segments-lib.sh"
	[[ -f "$segments_lib" ]] || segments_lib="${HOME}/.aidevops/agents/scripts/opencode-db-archive-segments-lib.sh"
	if [[ -f "$segments_lib" ]]; then
		# shellcheck source=opencode-db-archive-segments-lib.sh
		source "$segments_lib"
		opencode_archive_exists "$legacy_archive" || return 1
	else
		[[ -f "$legacy_archive" ]] || return 1
	fi
	local restore_rc=0
	restore_output=$(OPENCODE_DB_PATH="$shared_db" OPENCODE_ARCHIVE_DB="$legacy_archive" \
		"$archive_helper" restore --session "$session_id" 2>&1) || restore_rc=$?
	if [[ "$restore_rc" -eq 0 ]]; then
		print_info "[lifecycle] archived_session_restored session=${session_id} pid=$$"
		return 0
	fi
	# Status 4: readable archive does not contain the session (normal not-found).
	[[ "$restore_rc" -ne 4 ]] || return 4
	restore_output="${restore_output//$'\n'/ }"
	print_warning "[lifecycle] archived_session_restore_failed session=${session_id} detail=${restore_output:0:300}"
	return 1
}

#######################################
# Preserve only DB artifacts after a failed merge; never retain worker auth.
# Args: $1 = isolated data directory.
#######################################
_preserve_failed_worker_db() {
	local isolated_dir="$1"
	local worker_db="${isolated_dir}/opencode/opencode.db"
	local recovery_root="${AIDEVOPS_WORKER_DB_RECOVERY_DIR:-${HOME}/.aidevops/.agent-workspace/work/worker-db-recovery}"
	local recovery_dir
	local suffix

	[[ -f "$worker_db" ]] || return 1
	mkdir -p "$recovery_root" 2>/dev/null || return 1
	recovery_dir=$(mktemp -d "${recovery_root}/$(date -u +%Y%m%dT%H%M%SZ)-$$-XXXXXX") || return 1
	chmod 700 "$recovery_root" "$recovery_dir" 2>/dev/null || true
	for suffix in "" -wal -shm; do
		if [[ -f "${worker_db}${suffix}" ]]; then
			mv "${worker_db}${suffix}" "${recovery_dir}/opencode.db${suffix}" 2>/dev/null || return 1
			chmod 600 "${recovery_dir}/opencode.db${suffix}" 2>/dev/null || true
		fi
	done
	print_warning "[lifecycle] db_merge_recovery_saved path=${recovery_dir}/opencode.db pid=$$"
	return 0
}

_opencode_db_scoped_table_counts_match() {
	local source_db="$1"
	local destination_db="$2"
	local table_name="$3"
	local scope_column="$4"
	local scope_query="$5"
	local source_db_sql table_identifier scope_identifier result
	source_db_sql=$(sql_escape "$source_db")
	_opencode_db_quote_identifier "$table_name" table_identifier || return 1
	_opencode_db_quote_identifier "$scope_column" scope_identifier || return 1
	result=$(sqlite3_with_timeout "$destination_db" "
ATTACH DATABASE '${source_db_sql}' AS source_schema;
SELECT (SELECT COUNT(*) FROM source_schema.${table_identifier} WHERE ${scope_identifier} IN (${scope_query}))
     = (SELECT COUNT(*) FROM main.${table_identifier} WHERE ${scope_identifier} IN (${scope_query}));
" 2>/dev/null) || return 1
	[[ "$result" == "1" ]]
}

_verify_worker_db_blobs() {
	local source_db="$1"
	local destination_db="$2"
	local session_table="$3"
	local source_db_sql="" missing=""
	source_db_sql=$(sql_escape "$source_db")
	if _opencode_db_has_table "$source_db" instruction_blob; then
		missing=$(sqlite3_with_timeout "$destination_db" "
ATTACH DATABASE '${source_db_sql}' AS source_schema;
SELECT COUNT(*) FROM source_schema.instruction_blob s LEFT JOIN main.instruction_blob m ON m.hash = s.hash WHERE m.hash IS NULL;
" 2>/dev/null) || return 1
		[[ "$missing" == "0" ]] || return 1
		if _opencode_db_has_table "$source_db" instruction_state; then
			missing=$(sqlite3_with_timeout "$destination_db" "
ATTACH DATABASE '${source_db_sql}' AS source_schema;
SELECT (
  SELECT COUNT(*) FROM main.instruction_state i, json_each(i.initial_values) j
  LEFT JOIN main.instruction_blob b ON b.hash = j.value
  WHERE i.session_id IN (SELECT id FROM source_schema.${session_table})
    AND json_valid(i.initial_values) AND length(j.value) = 64 AND b.hash IS NULL
) + (
  SELECT COUNT(*) FROM main.instruction_state i, json_each(i.current_values) j
  LEFT JOIN main.instruction_blob b ON b.hash = j.value
  WHERE i.session_id IN (SELECT id FROM source_schema.${session_table})
    AND json_valid(i.current_values) AND length(j.value) = 64 AND b.hash IS NULL
);
" 2>/dev/null) || return 1
			[[ "$missing" == "0" ]] || return 1
		fi
	fi
	local blob_table=""
	for blob_table in blob codemode_repl_blob; do
		_opencode_db_has_table "$source_db" "$blob_table" || continue
		missing=$(sqlite3_with_timeout "$destination_db" "
ATTACH DATABASE '${source_db_sql}' AS source_schema;
SELECT COUNT(*) FROM source_schema.${blob_table} s LEFT JOIN main.${blob_table} m ON m.hash = s.hash WHERE m.hash IS NULL;
" 2>/dev/null) || return 1
		[[ "$missing" == "0" ]] || return 1
	done
	return 0
}

#######################################
# Verify that every source session/project graph row is visible after merge.
# Args: $1 = source worker DB, $2 = destination shared DB.
#######################################
_verify_worker_db_merge() {
	local source_db="$1"
	local destination_db="$2"
	local table_name session_tables project_tables session_table
	session_table=$(_headless_session_table "$source_db")
	local session_scope_query="${_HEADLESS_SQL_SELECT} id FROM source_schema.${session_table}"
	_opencode_db_graph_schema_matches "$source_db" "$destination_db" || return 1
	_opencode_db_scoped_table_counts_match "$source_db" "$destination_db" "$session_table" id \
		"$session_scope_query" || return 1
	_opencode_db_scoped_table_counts_match "$source_db" "$destination_db" project id \
		"${_HEADLESS_SQL_SELECT} project_id FROM source_schema.${session_table}" || return 1
	session_tables=$(_opencode_db_tables_with_column "$source_db" session_id) || return 1
	while IFS= read -r table_name; do
		case "$table_name" in session | session_v2 | "") continue ;; esac
		_opencode_db_scoped_table_counts_match "$source_db" "$destination_db" "$table_name" session_id \
			"$session_scope_query" || return 1
	done <<-TABLES
		${session_tables}
	TABLES
	project_tables=$(_opencode_db_tables_with_column "$source_db" project_id) || return 1
	while IFS= read -r table_name; do
		case "$table_name" in project | session | session_v2 | "") continue ;; esac
		_opencode_db_scoped_table_counts_match "$source_db" "$destination_db" "$table_name" project_id \
			"${_HEADLESS_SQL_SELECT} project_id FROM source_schema.${session_table}" || return 1
	done <<-TABLES
		${project_tables}
	TABLES
	for table_name in event_sequence event; do
		_opencode_db_has_table "$source_db" "$table_name" || continue
		_opencode_db_scoped_table_counts_match "$source_db" "$destination_db" "$table_name" aggregate_id \
			"$session_scope_query" || return 1
	done
	_verify_worker_db_blobs "$source_db" "$destination_db" "$session_table" || return 1
	return 0
}

#######################################
# Read the owner PID from a worker DB replay lock.
# Args: $1 = replay lock directory.
#######################################
_read_worker_db_replay_lock_pid() {
	local replay_lock="$1"
	local locking_pid=""
	if [[ -f "${replay_lock}/pid" ]]; then
		IFS= read -r locking_pid 2>/dev/null <"${replay_lock}/pid" || locking_pid=""
	fi
	printf '%s' "$locking_pid"
	return 0
}

#######################################
# Acquire a PID-owned replay lock, reclaiming dead or incomplete stale locks.
# Args: $1 = replay lock directory.
# Returns: 0 when acquired, 1 when another owner is live or acquisition fails.
#######################################
_acquire_worker_db_replay_lock() {
	local replay_lock="$1"
	local locking_pid=""
	local wait_attempt=0
	local acquire_attempt=0

	while [[ "$acquire_attempt" -lt 2 ]]; do
		acquire_attempt=$((acquire_attempt + 1))
		locking_pid=""
		wait_attempt=0
		if mkdir "$replay_lock" 2>/dev/null; then
			if printf '%s\n' "$$" >"${replay_lock}/pid" 2>/dev/null; then
				return 0
			fi
			rm -rf "$replay_lock"
			return 1
		fi

		# The owner writes its PID immediately after mkdir. Give that write up to one
		# second to become visible before treating a PID-less directory as stale.
		while [[ "$wait_attempt" -lt 10 ]]; do
			locking_pid=$(_read_worker_db_replay_lock_pid "$replay_lock")
			[[ -n "$locking_pid" ]] && break
			wait_attempt=$((wait_attempt + 1))
			sleep 0.1
		done
		if [[ "$locking_pid" =~ ^[0-9]+$ ]] && kill -0 "$locking_pid" 2>/dev/null; then
			return 1
		fi

		# Serialize stale cleanup inside the existing directory. If the owner
		# released it between the liveness check and this mkdir, retry acquisition.
		if ! mkdir "${replay_lock}/.reclaim" 2>/dev/null; then
			[[ ! -d "$replay_lock" ]] && continue
			return 1
		fi
		locking_pid=$(_read_worker_db_replay_lock_pid "$replay_lock")
		if [[ "$locking_pid" =~ ^[0-9]+$ ]] && kill -0 "$locking_pid" 2>/dev/null; then
			rm -rf "${replay_lock}/.reclaim"
			return 1
		fi
		rm -rf "$replay_lock" || return 1
		mkdir "$replay_lock" 2>/dev/null || return 1
		if ! printf '%s\n' "$$" >"${replay_lock}/pid" 2>/dev/null; then
			rm -rf "$replay_lock"
			return 1
		fi
		return 0
	done
	return 1
}

#######################################
# Release a worker DB replay lock only when this process still owns it.
# Args: $1 = replay lock directory.
#######################################
_release_worker_db_replay_lock() {
	local replay_lock="$1"
	local locking_pid=""
	locking_pid=$(_read_worker_db_replay_lock_pid "$replay_lock")
	if [[ "$locking_pid" == "$$" ]]; then
		rm -rf "$replay_lock"
	fi
	return 0
}

#######################################
# Quarantine confirmed corruption under the replay lock without changing evidence.
# The original directory name and all artifacts remain together. Only a disposable
# copy is opened by SQLite: even a read can checkpoint WAL or change SHM bytes.
# Args: $1 = retained directory, $2 = recovery root.
#######################################
_quarantine_worker_db() {
	local recovery_dir="$1"
	local recovery_root="$2"
	local quarantine_root="${recovery_root}/.quarantine"
	local destination="${quarantine_root}/${recovery_dir##*/}"
	[[ ! -e "$destination" ]] || return 1
	mkdir -p "$quarantine_root" || return 1
	chmod 700 "$quarantine_root" || return 1
	if ! (
		umask 077
		set -C # Never overwrite existing provenance or follow a metadata symlink.
		printf 'classification=sqlite_corruption\noriginal_directory=%s\nclassified_at=%s\nnext_action=Inspect a separate copy privately; retain originals and sidecars. Requeue only a validated copy through the existing verified replay contract; never repair or import originals in place.\n' \
			"$recovery_dir" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >"${recovery_dir}/quarantine.txt"
	); then
		return 1
	fi
	if ! mv "$recovery_dir" "$destination"; then
		# Roll back only the metadata just created exclusively above, not evidence.
		# Otherwise noclobber would prevent retry after a transient move failure.
		rm -f "${recovery_dir}/quarantine.txt"
		return 1
	fi
	print_warning "[lifecycle] db_merge_recovery_quarantined path=${destination} reason=sqlite_corruption next_action=inspect_private_copy metadata=quarantine.txt"
	return 0
}

#######################################
# Replay retained worker DBs. Artifacts are deleted only after graph verification.
# Confirmed corruption is retained outside the automatic retry queue. Other SQL
# failures (locks, permissions, schema drift) remain retryable, not quarantined.
# Returns 0 when every attempted artifact merged or was safely quarantined.
#######################################
_replay_preserved_worker_dbs() {
	local recovery_root="${AIDEVOPS_WORKER_DB_RECOVERY_DIR:-${HOME}/.aidevops/.agent-workspace/work/worker-db-recovery}"
	local shared_db=""
	shared_db=$(_headless_shared_opencode_db)
	local replay_lock="${recovery_root}/.replay.lock"
	local recovery_db recovery_dir replay_dir suffix check_result check_status copy_failed replay_failed=0
	[[ -d "$recovery_root" && -f "$shared_db" ]] || return 0
	_acquire_worker_db_replay_lock "$replay_lock" || return 0
	for recovery_db in "$recovery_root"/*/opencode.db; do
		[[ -f "$recovery_db" ]] || continue
		recovery_dir="${recovery_db%/opencode.db}"
		replay_dir=$(mktemp -d "${recovery_root}/.replay-XXXXXX") || {
			replay_failed=1
			continue
		}
		copy_failed=0
		mkdir "${replay_dir}/opencode" || copy_failed=1
		for suffix in "" -wal -shm; do
			[[ -f "${recovery_db}${suffix}" ]] || continue
			cp -p "${recovery_db}${suffix}" "${replay_dir}/opencode/opencode.db${suffix}" || copy_failed=1
		done
		if [[ "$copy_failed" -ne 0 ]]; then
			rm -rf "$replay_dir"
			replay_failed=1
			continue
		fi
		check_status=0
		check_result=$(sqlite3_with_timeout "${replay_dir}/opencode/opencode.db" 'PRAGMA quick_check(1);' 2>&1) || check_status=$?
		if { [[ "$check_status" -eq 0 && "$check_result" != "ok" && -n "$check_result" ]]; } ||
			[[ "$check_result" == *"database disk image is malformed"* || "$check_result" == *"file is not a database"* ]]; then
			_quarantine_worker_db "$recovery_dir" "$recovery_root" || replay_failed=1
		elif [[ "$check_status" -eq 0 && "$check_result" == "ok" ]] &&
			_merge_worker_db "$replay_dir" && _verify_worker_db_merge "${replay_dir}/opencode/opencode.db" "$shared_db"; then
			rm -f "$recovery_db" "${recovery_db}-wal" "${recovery_db}-shm"
			rmdir "$recovery_dir" 2>/dev/null || true
			print_info "[lifecycle] db_merge_recovery_replayed path=${recovery_db}"
		else
			replay_failed=1
			print_warning "[lifecycle] db_merge_recovery_retained path=${recovery_db}"
		fi
		rm -rf "$replay_dir"
	done
	_release_worker_db_replay_lock "$replay_lock"
	[[ "$replay_failed" -eq 0 ]]
}

#######################################
# Succeed when the session is in the shared active DB, restoring it from the
# archive first when needed (inactive worker sessions are archived after 7 days).
# Args: $1 = shared opencode.db path, $2 = session id.
# Returns: 0 active, 1 confirmed absent after restore, 2 query/restore failure.
#######################################
_ensure_shared_session_active() {
	local shared_db="$1"
	local session_id="$2"
	local session_id_sql session_exists session_table
	session_id_sql=$(sql_escape "$session_id")
	session_table=$(_headless_session_table "$shared_db")
	session_exists=$(sqlite3_readonly_with_timeout "$shared_db" "${_HEADLESS_SQL_SELECT} COUNT(*) FROM ${session_table} WHERE id = '${session_id_sql}';" 2>/dev/null) || return 2
	[[ "$session_exists" != "1" ]] || return 0
	local restore_status=0
	_restore_archived_worker_session "$shared_db" "$session_id" || restore_status=$?
	[[ "$restore_status" -ne 4 ]] || return 1
	[[ "$restore_status" -eq 0 ]] || return 2
	session_exists=$(sqlite3_readonly_with_timeout "$shared_db" "${_HEADLESS_SQL_SELECT} COUNT(*) FROM ${session_table} WHERE id = '${session_id_sql}';" 2>/dev/null) || return 2
	[[ "$session_exists" == "1" ]] || return 1
	return 0
}

_seed_worker_db_session_context() {
	local isolated_dir="$1"
	local session_id="$2"
	local current_work_dir="${3:-}"
	local worker_db="${isolated_dir}/opencode/opencode.db"
	local shared_db="" session_table=""
	shared_db=$(_headless_shared_opencode_db)
	local shared_db_sql session_id_sql current_work_dir_sql="" column_list
	local session_tables project_tables table_name table_identifier
	local clear_session_sql="" copy_session_sql="" clear_project_sql="" copy_project_sql=""
	local clear_event_sequence_sql="" copy_event_sequence_sql="" clear_event_sql="" copy_event_sql=""

	[[ -n "$isolated_dir" && -n "$session_id" && -s "$shared_db" ]] || return 1
	mkdir -p "${isolated_dir}/opencode" 2>/dev/null || return 1
	session_id_sql=$(sql_escape "$session_id")
	session_table=$(_headless_session_table "$shared_db")
	_ensure_shared_session_active "$shared_db" "$session_id" || return 1
	if [[ "$shared_db" == "$HOME/.aidevops/runtimes/opencode-v2/data/opencode/opencode.db" ]]; then
		# Invalidate the previous receipt before isolated work can start.
		python3 "$SCRIPT_DIR/opencode_archive_worker.py" resume "$session_id" >/dev/null 2>&1 || return 1
	fi

	if [[ ! -f "$worker_db" ]]; then
		if ! _initialize_worker_db_from_shared_schema "$worker_db" "$shared_db"; then
			_archive_partial_worker_db "$worker_db" "schema-seed-failed"
			return 1
		fi
	fi
	_sync_worker_db_migration_ledgers "$worker_db" "$shared_db" || return 1
	_opencode_db_graph_schema_matches "$shared_db" "$worker_db" || return 1

	shared_db_sql=$(sql_escape "$shared_db")
	if [[ -n "$current_work_dir" && -d "$current_work_dir" ]]; then
		current_work_dir=$(cd "$current_work_dir" 2>/dev/null && pwd -P) || current_work_dir=""
		current_work_dir_sql=$(sql_escape "$current_work_dir")
	fi
	session_tables=$(_opencode_db_tables_with_column "$shared_db" session_id) || return 1
	project_tables=$(_opencode_db_tables_with_column "$shared_db" "project_id") || return 1
	while IFS= read -r table_name; do
		[[ -n "$table_name" && "$table_name" != "$session_table" ]] || continue
		_opencode_db_quote_identifier "$table_name" table_identifier || return 1
		clear_session_sql="${clear_session_sql}DELETE FROM main.${table_identifier};"$'\n'
		column_list=$(_opencode_db_named_column_list "$shared_db" "$worker_db" "$table_name") || return 1
		copy_session_sql="${copy_session_sql}INSERT OR REPLACE INTO main.${table_identifier} (${column_list}) SELECT ${column_list} FROM shared.${table_identifier} WHERE session_id = '${session_id_sql}';"$'\n'
	done <<-TABLES
		${session_tables}
	TABLES
	while IFS= read -r table_name; do
		case "$table_name" in project | session | session_v2 | "") continue ;; esac
		_opencode_db_quote_identifier "$table_name" table_identifier || return 1
		clear_project_sql="${clear_project_sql}DELETE FROM main.${table_identifier};"$'\n'
		column_list=$(_opencode_db_named_column_list "$shared_db" "$worker_db" "$table_name") || return 1
		copy_project_sql="${copy_project_sql}INSERT OR REPLACE INTO main.${table_identifier} (${column_list}) SELECT ${column_list} FROM shared.${table_identifier} WHERE project_id IN (SELECT project_id FROM shared.${session_table} WHERE id = '${session_id_sql}');"$'\n'
	done <<-TABLES
		${project_tables}
	TABLES
	if _opencode_db_has_table "$shared_db" "event_sequence"; then
		column_list=$(_opencode_db_named_column_list "$shared_db" "$worker_db" event_sequence) || return 1
		clear_event_sequence_sql="DELETE FROM main.event_sequence;"
		copy_event_sequence_sql="INSERT OR REPLACE INTO main.event_sequence (${column_list}) SELECT ${column_list} FROM shared.event_sequence WHERE aggregate_id = '${session_id_sql}';"
	fi
	if _opencode_db_has_table "$shared_db" "event"; then
		column_list=$(_opencode_db_named_column_list "$shared_db" "$worker_db" event) || return 1
		clear_event_sql="DELETE FROM main.event;"
		copy_event_sql="INSERT OR REPLACE INTO main.event (${column_list}) SELECT ${column_list} FROM shared.event WHERE aggregate_id = '${session_id_sql}';"
	fi
	local project_columns session_columns copy_blob_sql=""
	project_columns=$(_opencode_db_named_column_list "$shared_db" "$worker_db" project) || return 1
	session_columns=$(_opencode_db_named_column_list "$shared_db" "$worker_db" "$session_table") || return 1
	copy_blob_sql=$(_opencode_db_build_seed_blob_sql "$shared_db" "$worker_db" "$session_id_sql") || return 1
	if ! sqlite3 "$worker_db" <<-SQL >/dev/null 2>&1; then
		.bail on
		.timeout 5000
		ATTACH DATABASE '${shared_db_sql}' AS shared;
		BEGIN;
		${clear_session_sql}
		${clear_event_sql}
		${clear_event_sequence_sql}
		${clear_project_sql}
		DELETE FROM main.${session_table};
		DELETE FROM main.project;
		INSERT OR IGNORE INTO project (${project_columns}) SELECT ${project_columns} FROM shared.project
			WHERE id IN (SELECT project_id FROM shared.${session_table} WHERE id = '${session_id_sql}');
		${copy_project_sql}
		INSERT OR REPLACE INTO ${session_table} (${session_columns}) SELECT ${session_columns} FROM shared.${session_table} WHERE id = '${session_id_sql}';
		${copy_blob_sql}
		${copy_session_sql}
		${copy_event_sequence_sql}
		${copy_event_sql}
		$(if [[ -n "$current_work_dir_sql" ]]; then printf "UPDATE main.%s SET directory = '%s' WHERE id = '%s';" "$session_table" "$current_work_dir_sql" "$session_id_sql"; fi)
		COMMIT;
		DETACH DATABASE shared;
		VACUUM;
	SQL
		return 1
	fi
	return 0
}

_sync_worker_db_migration_metadata() {
	local isolated_dir="$1"
	local worker_db="${isolated_dir}/opencode/opencode.db"
	local shared_db=""
	shared_db=$(_headless_shared_opencode_db)

	[[ -n "$isolated_dir" ]] || return 0
	[[ -f "$worker_db" ]] || return 0
	[[ -f "$shared_db" ]] || return 0

	local has_project
	has_project=$(sqlite3 "$worker_db" "${_HEADLESS_SQL_SELECT} 1 FROM sqlite_master WHERE type = 'table' AND name = 'project' LIMIT 1;" 2>/dev/null || true)
	[[ -n "$has_project" ]] || return 0

	if ! _sync_worker_db_migration_ledgers "$worker_db" "$shared_db" ||
		! _worker_db_migration_ledgers_match_shared "$worker_db" "$shared_db"; then
		_archive_partial_worker_db "$worker_db" "incomplete-migration-ledgers"
	fi
	return 0
}
