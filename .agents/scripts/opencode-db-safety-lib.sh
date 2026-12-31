#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

# Shared, read-only evidence probes for OpenCode SQLite maintenance and storage
# reporting. Callers own policy decisions; this library never mutates a DB.

OPENCODE_DB_STATE_UNKNOWN="${OPENCODE_DB_STATE_UNKNOWN:-unknown}"
OPENCODE_DB_STATE_MISSING="${OPENCODE_DB_STATE_MISSING:-missing}"
OPENCODE_ARCHIVE_SCHEMA_MODE_OPTIONAL="optional"
OPENCODE_ARCHIVE_SCHEMA_MODE_REQUIRED="required"
# Session-scoped tables (all carry session_id) added by the OpenCode session-inbox
# schema generation (migrations 20260812181746_session_inbox through
# 20260910120000_clear_v1_session_permission). instruction_blob, kv, worktree and
# session_v2 have no session_id column and are never session-scoped.
OPENCODE_ARCHIVE_INBOX_SESSION_TABLES="session_inbox session_pending instruction_entry instruction_state"
# Session-scoped tables added in OpenCode 2.4.x–2.7.x V2.
# Ordered after session_message / blob / blob_v2 / codemode_repl_blob for
# FK-safe copies (blob_ref_v2 references blob_v2(id)).
# artifact and automation carry nullable session_id with project_id NOT NULL and
# no FK to session_v2; they are project-owned and never archived with a session.
OPENCODE_ARCHIVE_V2_SESSION_TABLES="session_part blob_ref blob_v2 blob_ref_v2 session_asset codemode_repl_session codemode_repl_blob_ref job tool_state"
OPENCODE_ARCHIVE_V2_BLOB_TABLES="blob codemode_repl_blob"

opencode_db_file_signature() {
	local file_path="$1"
	local file_bytes=""
	local file_mtime=""

	if [[ ! -e "$file_path" && ! -L "$file_path" ]]; then
		printf '%s' "$OPENCODE_DB_STATE_MISSING"
		return 0
	fi
	if [[ ! -f "$file_path" ]] || ! declare -F _file_size_bytes >/dev/null 2>&1 || ! declare -F _file_mtime_epoch >/dev/null 2>&1; then
		printf '%s' "$OPENCODE_DB_STATE_UNKNOWN"
		return 0
	fi

	file_bytes=$(_file_size_bytes "$file_path" 2>/dev/null || true)
	file_mtime=$(_file_mtime_epoch "$file_path" 2>/dev/null || true)
	if [[ ! "$file_bytes" =~ ^[0-9]+$ || ! "$file_mtime" =~ ^[0-9]+$ ]]; then
		printf '%s' "$OPENCODE_DB_STATE_UNKNOWN"
		return 0
	fi
	printf '%s:%s' "$file_bytes" "$file_mtime"
	return 0
}

# Emit stable, changing, or unknown for a WAL observed twice. The optional
# third argument supports isolated fixtures without changing the active DB path.
opencode_db_wal_state() {
	local db_path="$1"
	local sample_delay="${2:-1}"
	local wal_path="${3:-${db_path}-wal}"
	local before=""
	local after=""

	if [[ ! "$sample_delay" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
		printf '%s' "$OPENCODE_DB_STATE_UNKNOWN"
		return 0
	fi
	before=$(opencode_db_file_signature "$wal_path")
	if [[ "$before" == "$OPENCODE_DB_STATE_UNKNOWN" ]]; then
		printf '%s' "$OPENCODE_DB_STATE_UNKNOWN"
		return 0
	fi
	sleep "$sample_delay"
	after=$(opencode_db_file_signature "$wal_path")
	if [[ "$after" == "$OPENCODE_DB_STATE_UNKNOWN" ]]; then
		printf '%s' "$OPENCODE_DB_STATE_UNKNOWN"
	elif [[ "$before" != "$after" ]]; then
		printf '%s' "changing"
	else
		printf '%s' "stable"
	fi
	return 0
}

# Emit a holder count, or unknown when lsof-compatible evidence is unavailable.
opencode_db_holder_count() {
	local db_path="$1"
	local holder_command="${2:-lsof}"
	local holder_pids=""
	local holder_count="0"

	if ! command -v "$holder_command" >/dev/null 2>&1; then
		printf '%s' "$OPENCODE_DB_STATE_UNKNOWN"
		return 0
	fi
	holder_pids=$("$holder_command" -t "$db_path" 2>/dev/null || true)
	if [[ -n "$holder_pids" ]]; then
		holder_count=$(printf '%s\n' "$holder_pids" | awk 'NF' | sort -u | wc -l | tr -d ' ')
	fi
	printf '%s' "${holder_count:-0}"
	return 0
}

# Disambiguate a mixed DB where both session_v2 and session exist with 0 rows
# (e.g., a mixed V2 DB after archiving its last session vs an empty V1 DB with
# empty V2 residue). Prefer v2 when V2 message/part/asset tables exist without
# V1 message/part tables; otherwise preserve v1 classification.
_opencode_db_classify_empty_mixed_schema() {
	local db_path="$1"
	local pair="" v2_aux="" v1_aux=""
	pair=$(sqlite3 -readonly "$db_path" \
		"SELECT (SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name IN ('session_message','session_part','session_asset')) || ':' || (SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name IN ('message','part'));" 2>/dev/null || true)
	v2_aux="${pair%%:*}"
	v1_aux="${pair#*:}"
	if [[ "$v2_aux" =~ ^[1-9][0-9]*$ && "${v1_aux:-0}" == "0" ]]; then
		printf 'v2'
		return 0
	fi
	printf 'v1'
	return 0
}

# Classify a DB's authoritative session schema: v2, v1, mixed-populated, or unknown.
# A mixed DB with both session and session_v2 is supported only when one side is empty;
# when both hold rows, callers fail closed rather than silently archiving half the DB.
_opencode_db_session_schema_kind() {
	local db_path="$1"
	[[ -f "$db_path" && -r "$db_path" ]] || {
		printf 'unknown'
		return 0
	}
	command -v sqlite3 >/dev/null 2>&1 || {
		printf 'unknown'
		return 0
	}
	local counts=""
	counts=$(sqlite3 -readonly "$db_path" \
		"SELECT (SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='session_v2') || ':' || (SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='session');" 2>/dev/null || true)
	case "$counts" in
	1:0) printf 'v2' ;;
	0:1) printf 'v1' ;;
	1:1)
		local row_counts="" v2_rows="" v1_rows=""
		row_counts=$(sqlite3 -readonly "$db_path" \
			"SELECT (SELECT COUNT(*) FROM session_v2) || ':' || (SELECT COUNT(*) FROM session);" 2>/dev/null || true)
		v2_rows="${row_counts%%:*}"
		v1_rows="${row_counts#*:}"
		if [[ ! "$v2_rows" =~ ^[0-9]+$ || ! "$v1_rows" =~ ^[0-9]+$ ]]; then
			printf 'unknown'
		elif ((v2_rows > 0 && v1_rows > 0)); then
			printf 'mixed-populated'
		elif ((v2_rows > 0)); then
			printf 'v2'
		elif ((v1_rows > 0)); then
			printf 'v1'
		else
			_opencode_db_classify_empty_mixed_schema "$db_path"
		fi
		;;
	*) printf 'unknown' ;;
	esac
	return 0
}

opencode_db_is_v2_schema() {
	local db_path="$1"
	[[ "$(_opencode_db_session_schema_kind "$db_path")" == "v2" ]]
	return $?
}

# Emit readable, missing, or unknown without selecting session content.
opencode_db_schema_state() {
	local db_path="$1"
	local table_count=""
	local v2_count=""

	if [[ ! -e "$db_path" && ! -L "$db_path" ]]; then
		printf '%s' "$OPENCODE_DB_STATE_MISSING"
		return 0
	fi
	if [[ ! -f "$db_path" || ! -r "$db_path" ]] || ! command -v sqlite3 >/dev/null 2>&1; then
		printf '%s' "$OPENCODE_DB_STATE_UNKNOWN"
		return 0
	fi
	table_count=$(sqlite3 -readonly "$db_path" \
		"SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name IN ('project','session','message','part');" 2>/dev/null || true)
	if [[ "$table_count" == "4" ]]; then
		printf '%s' "readable"
		return 0
	fi
	v2_count=$(sqlite3 -readonly "$db_path" \
		"SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name IN ('project','session_v2','session_message');" 2>/dev/null || true)
	if [[ "$v2_count" == "3" ]]; then
		printf '%s' "readable"
	else
		printf '%s' "$OPENCODE_DB_STATE_UNKNOWN"
	fi
	return 0
}

opencode_db_table_columns() {
	local db_path="$1"
	local table_name="$2"
	sqlite3 "$db_path" "SELECT COALESCE(group_concat(name, ','), '') FROM (SELECT name FROM pragma_table_info('${table_name}') ORDER BY cid);" 2>/dev/null
	return $?
}

opencode_db_table_exists() {
	local db_path="$1"
	local table_name="$2"
	local table_count=""

	table_count=$(sqlite3 "$db_path" \
		"SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='${table_name}';" 2>/dev/null) || return 1
	[[ "$table_count" == "1" ]]
	return $?
}

OPENCODE_ARCHIVE_SCHEMA_ERROR_TABLE=""
OPENCODE_ARCHIVE_SCHEMA_ERROR_ACTUAL=""
OPENCODE_ARCHIVE_SCHEMA_ERROR_SUPPORTED=""
OPENCODE_ARCHIVE_SCHEMA_ERROR_REASON=""

_opencode_archive_schema_set_error() {
	local table_name="$1"
	local actual_columns="$2"
	local supported_columns="$3"
	local reason="$4"

	OPENCODE_ARCHIVE_SCHEMA_ERROR_TABLE="$table_name"
	OPENCODE_ARCHIVE_SCHEMA_ERROR_ACTUAL="$actual_columns"
	OPENCODE_ARCHIVE_SCHEMA_ERROR_SUPPORTED="$supported_columns"
	OPENCODE_ARCHIVE_SCHEMA_ERROR_REASON="$reason"
	return 0
}

opencode_archive_schema_diagnostic() {
	printf 'table=%s actual_columns=[%s] supported_columns=[%s] reason=%s' \
		"${OPENCODE_ARCHIVE_SCHEMA_ERROR_TABLE:-unknown}" \
		"${OPENCODE_ARCHIVE_SCHEMA_ERROR_ACTUAL:-unavailable}" \
		"${OPENCODE_ARCHIVE_SCHEMA_ERROR_SUPPORTED:-unavailable}" \
		"${OPENCODE_ARCHIVE_SCHEMA_ERROR_REASON:-unavailable}"
	return 0
}

_opencode_archive_columns_match() {
	local actual_columns="$1"
	local supported_columns="$2"
	local actual_set=""
	local candidate=""
	local candidate_set=""
	local generations=()

	[[ -n "$actual_columns" ]] || return 1
	actual_set=$(printf '%s' "$actual_columns" | tr ',' '\n' | LC_ALL=C sort)
	IFS='|' read -r -a generations <<<"$supported_columns"
	for candidate in "${generations[@]}"; do
		candidate_set=$(printf '%s' "$candidate" | tr ',' '\n' | LC_ALL=C sort)
		if [[ "$actual_set" == "$candidate_set" ]]; then
			return 0
		fi
	done
	return 1
}

opencode_archive_table_schema_supported() {
	local db_path="$1"
	local table_name="$2"
	local schema_mode="${3:-$OPENCODE_ARCHIVE_SCHEMA_MODE_OPTIONAL}"
	local actual=""
	local supported=""
	local legacy=""
	local compatible=""
	local current=""

	case "$table_name" in
	project)
		legacy="id,worktree,vcs,name,icon_url,icon_color,time_created,time_updated,time_initialized,sandboxes,commands"
		compatible="${legacy},icon_url_override"
		current="${compatible},time_active,time_archived"
		if [[ "$schema_mode" == "$OPENCODE_ARCHIVE_SCHEMA_MODE_REQUIRED" ]]; then
			# GH#43207: OpenCode 2.4.6+ adds project.time_active and project.time_archived
			# on both V1 and V2 DBs; archives migrate additively from compatible to current.
			supported="${compatible}|${current}"
		else
			supported="${legacy}|${compatible}|${current}"
		fi
		;;
	session)
		legacy="id,project_id,parent_id,slug,directory,title,version,share_url,summary_additions,summary_deletions,summary_files,summary_diffs,revert,permission,time_created,time_updated,time_compacting,time_archived,workspace_id"
		compatible="${legacy},path"
		current="${compatible},agent,model,cost,tokens_input,tokens_output,tokens_reasoning,tokens_cache_read,tokens_cache_write,metadata"
		if [[ "$schema_mode" == "$OPENCODE_ARCHIVE_SCHEMA_MODE_REQUIRED" ]]; then
			supported="$current"
		else
			supported="${legacy}|${compatible}|${current}"
		fi
		;;
	session_v2)
		# OpenCode 2.4.6 added session_v2.time_busy and 2.6.6 added doorbell.
		# V2 archives migrate additively, so pre-2.4.6, 2.4.6, and 2.6.6 shapes
		# are valid in either mode.
		legacy="id,project_id,workspace_id,parent_id,fork_session_id,fork_boundary,slug,directory,path,title,version,share_url,summary_additions,summary_deletions,summary_files,summary_diffs,metadata,cost,tokens_input,tokens_output,tokens_reasoning,tokens_cache_read,tokens_cache_write,revert,permission,agent,model,time_created,time_updated,time_idle,time_viewed,idle_outcome,time_compacting,time_archived,time_suspended,resume_attempts"
		supported="${legacy}|${legacy},time_busy|${legacy},time_busy,doorbell"
		;;
	message) supported="id,session_id,time_created,time_updated,data" ;;
	part) supported="id,message_id,session_id,time_created,time_updated,data" ;;
	todo) supported="session_id,content,status,priority,position,time_created,time_updated" ;;
	session_share) supported="session_id,id,secret,url,time_created,time_updated" ;;
	session_message) supported="id,session_id,type,time_created,time_updated,data,seq" ;;
	session_part) supported="message_id,session_id,ordinal,type,call_id,time_created,time_updated,data" ;;
	session_input) supported="id,session_id,prompt,delivery,admitted_seq,promoted_seq,time_created" ;;
	session_context_epoch)
		legacy="session_id,baseline,snapshot,baseline_seq"
		supported="${legacy}|${legacy},replacement_seq,revision,agent"
		;;
	event_sequence) supported="aggregate_id,seq,owner_id" ;;
	session_inbox)
		# OpenCode 2.4.6 added session_inbox.wake_on_restart. Archives migrate
		# additively, so both shapes are valid in either mode.
		legacy="id,session_id,type,payload,delivery,enqueued_seq,time_created"
		supported="${legacy}|${legacy},wake_on_restart"
		;;
	session_pending) supported="id,session_id,type,data,delivery,admitted_seq,time_created" ;;
	instruction_entry) supported="session_id,key,value,removed,time_created,time_updated" ;;
	instruction_state) supported="session_id,epoch_start,through_seq,initial_values,current_values" ;;
	tool_state) supported="session_id,model,epoch_start,baseline,changes" ;;
	blob) supported="hash,mime,bytes,width,height,data,time_created" ;;
	blob_ref) supported="session_id,message_id,hash,seq" ;;
	blob_v2) supported="id,session_id,hash,mime,bytes,name,width,height,duration_ms,metadata,time_created,time_updated" ;;
	blob_ref_v2) supported="session_id,message_id,blob_id,seq" ;;
	session_asset) supported="id,session_id,message_id,seq,position,call_id,source,type,mime,name,key,blob_id,path,environment_id,bytes,width,height,duration_ms,text,time_created,time_updated" ;;
	codemode_repl_blob) supported="hash,bytes,data" ;;
	codemode_repl_blob_ref) supported="session_id,hash" ;;
	codemode_repl_session)
		legacy="session_id,visible_seq,root_blob,bytes,time_updated"
		supported="${legacy}|${legacy},metadata"
		;;
	job) supported="notification_id,id,session_id,child_session_id,kind,title,status,output,error,recovery,time_created,time_updated" ;;
	event)
		# The session-inbox generation added event.created. Archives migrate
		# additively, so both shapes are valid in either mode.
		legacy="id,aggregate_id,seq,type,data"
		supported="${legacy}|${legacy},created"
		;;
	*)
		_opencode_archive_schema_set_error "$table_name" "unavailable" "no-supported-schema" "unknown-table"
		return 1
		;;
	esac

	if ! actual=$(opencode_db_table_columns "$db_path" "$table_name"); then
		_opencode_archive_schema_set_error "$table_name" "unavailable" "$supported" "column-query-failed"
		return 1
	fi
	if _opencode_archive_columns_match "$actual" "$supported"; then
		return 0
	fi
	[[ -n "$actual" ]] || actual="$OPENCODE_DB_STATE_MISSING"
	_opencode_archive_schema_set_error "$table_name" "$actual" "$supported" "column-mismatch"
	return 1
}

# Validate empty V2 residue tables present in an authoritative-V1 mixed DB.
# Accepts either known V2 session_v2 schemas or the V1 session-inbox placeholder
# (id,project_id,data), and fails closed if any V2-only session table holds rows.
_opencode_archive_validate_empty_v2_residue() {
	local db_path="$1"
	local schema_mode="$2"
	local table_name="" row_count="" actual_v2=""
	actual_v2=$(opencode_db_table_columns "$db_path" session_v2 2>/dev/null || true)
	if ! _opencode_archive_columns_match "$actual_v2" "id,project_id,data"; then
		opencode_archive_table_schema_supported "$db_path" session_v2 "$schema_mode" || return 1
	fi
	for table_name in $OPENCODE_ARCHIVE_V2_SESSION_TABLES $OPENCODE_ARCHIVE_V2_BLOB_TABLES; do
		opencode_db_table_exists "$db_path" "$table_name" || continue
		opencode_archive_table_schema_supported "$db_path" "$table_name" "$schema_mode" || return 1
	done
	for table_name in session_v2 $OPENCODE_ARCHIVE_V2_SESSION_TABLES; do
		opencode_db_table_exists "$db_path" "$table_name" || continue
		row_count=$(sqlite3 -readonly "$db_path" "SELECT COUNT(*) FROM \"${table_name}\";" 2>/dev/null || true)
		if [[ ! "$row_count" =~ ^[0-9]+$ || "$row_count" -gt 0 ]]; then
			_opencode_archive_schema_set_error "$table_name" "rows=${row_count:-unknown}" "0-rows-in-v1-mixed-db" "mixed-v1-v2-populated"
			return 1
		fi
	done
	return 0
}

_opencode_archive_check_unknown_tables() {
	local db_path="$1"
	local known_session_tables_sql="$2"
	local unknown_table="" unknown_columns=""

	unknown_table=$(sqlite3 "$db_path" \
		"SELECT DISTINCT m.name FROM sqlite_master m JOIN pragma_table_info(m.name) p WHERE m.type='table' AND p.name='session_id' AND m.name NOT IN (${known_session_tables_sql}) ORDER BY m.name LIMIT 1;" 2>/dev/null) || return 1
	if [[ -n "$unknown_table" ]]; then
		unknown_columns=$(opencode_db_table_columns "$db_path" "$unknown_table" 2>/dev/null || printf 'unavailable')
		_opencode_archive_schema_set_error "$unknown_table" "$unknown_columns" "no-additional-session-id-table" "unknown-session-table"
		return 1
	fi

	unknown_table=$(sqlite3 "$db_path" \
		"SELECT DISTINCT m.name FROM sqlite_master m JOIN pragma_table_info(m.name) p WHERE m.type='table' AND p.name='aggregate_id' AND m.name NOT IN ('event','event_sequence') ORDER BY m.name LIMIT 1;" 2>/dev/null) || return 1
	if [[ -n "$unknown_table" ]]; then
		unknown_columns=$(opencode_db_table_columns "$db_path" "$unknown_table" 2>/dev/null || printf 'unavailable')
		_opencode_archive_schema_set_error "$unknown_table" "$unknown_columns" "no-additional-aggregate-id-table" "unknown-aggregate-table"
		return 1
	fi
	return 0
}

# Validate only complete logical-session schemas supported by the archive
# contract. Optional mode accepts known active-DB generations; required mode
# enforces the current aidevops-owned archive schema.
opencode_archive_schema_supported() {
	local db_path="$1"
	local schema_mode="${2:-$OPENCODE_ARCHIVE_SCHEMA_MODE_OPTIONAL}"
	local table_name=""
	local session_columns=""
	local current_session_columns="id,project_id,parent_id,slug,directory,title,version,share_url,summary_additions,summary_deletions,summary_files,summary_diffs,revert,permission,time_created,time_updated,time_compacting,time_archived,workspace_id,path,agent,model,cost,tokens_input,tokens_output,tokens_reasoning,tokens_cache_read,tokens_cache_write,metadata"
	local inbox_generation=0
	local schema_kind=""
	local known_session_tables_sql="'message','part','todo','session_share','session_message','session_input','session_context_epoch','session_inbox','session_pending','instruction_entry','instruction_state'"
	local v2_known_session_tables_sql="'session_part','blob_ref','blob_v2','blob_ref_v2','session_asset','codemode_repl_session','codemode_repl_blob_ref','job','tool_state','artifact','automation'"

	OPENCODE_ARCHIVE_SCHEMA_ERROR_TABLE=""
	OPENCODE_ARCHIVE_SCHEMA_ERROR_ACTUAL=""
	OPENCODE_ARCHIVE_SCHEMA_ERROR_SUPPORTED=""
	OPENCODE_ARCHIVE_SCHEMA_ERROR_REASON=""
	if [[ "$schema_mode" != "$OPENCODE_ARCHIVE_SCHEMA_MODE_OPTIONAL" && "$schema_mode" != "$OPENCODE_ARCHIVE_SCHEMA_MODE_REQUIRED" ]]; then
		_opencode_archive_schema_set_error "schema" "$schema_mode" "optional|required" "invalid-validation-mode"
		return 1
	fi

	schema_kind=$(_opencode_db_session_schema_kind "$db_path")
	if [[ "$schema_kind" == "mixed-populated" ]]; then
		_opencode_archive_schema_set_error "session_v2" "session+session_v2" "single-authoritative-session-table" "mixed-v1-v2-populated"
		return 1
	fi

	if [[ "$schema_kind" == "v2" ]]; then
		for table_name in project session_v2 session_message; do
			opencode_archive_table_schema_supported "$db_path" "$table_name" "$schema_mode" || return 1
		done
		for table_name in event_sequence event $OPENCODE_ARCHIVE_INBOX_SESSION_TABLES $OPENCODE_ARCHIVE_V2_SESSION_TABLES $OPENCODE_ARCHIVE_V2_BLOB_TABLES; do
			if opencode_db_table_exists "$db_path" "$table_name"; then
				opencode_archive_table_schema_supported "$db_path" "$table_name" "$schema_mode" || return 1
			fi
		done
		# artifact and automation carry nullable session_id with project_id NOT NULL
		# and no FK to session_v2; exempt them as project-scoped tables while
		# validating every V2 session-owned table above.
		known_session_tables_sql="${known_session_tables_sql},${v2_known_session_tables_sql}"
	else
		for table_name in project session message part todo session_share; do
			opencode_archive_table_schema_supported "$db_path" "$table_name" "$schema_mode" || return 1
		done

		session_columns=$(opencode_db_table_columns "$db_path" session) || return 1
		# The session-inbox generation of an active DB dropped session_input and
		# session_context_epoch. The aidevops-owned archive (required mode) keeps
		# both, so only optional mode relaxes them.
		if [[ "$schema_mode" == "$OPENCODE_ARCHIVE_SCHEMA_MODE_OPTIONAL" ]] && opencode_db_table_exists "$db_path" session_inbox; then
			inbox_generation=1
		fi
		if [[ "$schema_mode" == "$OPENCODE_ARCHIVE_SCHEMA_MODE_REQUIRED" ]] || _opencode_archive_columns_match "$session_columns" "$current_session_columns"; then
			for table_name in session_message session_input session_context_epoch event_sequence event; do
				if ((inbox_generation)) && [[ "$table_name" == "session_input" || "$table_name" == "session_context_epoch" ]] && ! opencode_db_table_exists "$db_path" "$table_name"; then
					continue
				fi
				opencode_archive_table_schema_supported "$db_path" "$table_name" "$OPENCODE_ARCHIVE_SCHEMA_MODE_REQUIRED" || return 1
			done
		else
			for table_name in session_message session_input session_context_epoch event_sequence event; do
				if opencode_db_table_exists "$db_path" "$table_name"; then
					opencode_archive_table_schema_supported "$db_path" "$table_name" optional || return 1
				fi
			done
		fi

		# Session-inbox generation tables are validated whenever present, never
		# required, so archives created before this generation stay readable.
		for table_name in $OPENCODE_ARCHIVE_INBOX_SESSION_TABLES; do
			if opencode_db_table_exists "$db_path" "$table_name"; then
				opencode_archive_table_schema_supported "$db_path" "$table_name" "$schema_mode" || return 1
			fi
		done

		# Mixed V1+V2 DB where session_v2 is empty (e.g., V1 DB briefly opened by V2):
		# verify every V2 residue table matches a known schema and holds no V2 session rows.
		if [[ "$schema_mode" == "$OPENCODE_ARCHIVE_SCHEMA_MODE_OPTIONAL" ]] && opencode_db_table_exists "$db_path" session_v2; then
			_opencode_archive_validate_empty_v2_residue "$db_path" "$schema_mode" || return 1
			known_session_tables_sql="${known_session_tables_sql},${v2_known_session_tables_sql}"
		fi
	fi

	_opencode_archive_check_unknown_tables "$db_path" "$known_session_tables_sql" || return 1
	return 0
}
