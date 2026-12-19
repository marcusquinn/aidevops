#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# gh-signature-helper-session.sh -- Session Discovery & Token/Time Metrics
# =============================================================================
# Provides OpenCode session identification, token counting (session, issue-scoped,
# child subagent), model and session-type detection, time/duration tracking,
# issue token aggregation, and number/duration formatting utilities.
#
# Usage: source "${SCRIPT_DIR}/gh-signature-helper-session.sh"
#
# Dependencies:
#   - gh-signature-helper-detect.sh (_is_opencode_runtime, _detect_claude_code_model)
#   - shared-constants.sh (print_error, print_info, etc.) -- optional
#
# Part of aidevops framework: https://aidevops.sh

# Apply strict mode only when executed directly (not when sourced)
[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

# Include guard
[[ -n "${_GH_SIG_SESSION_LIB_LOADED:-}" ]] && return 0
_GH_SIG_SESSION_LIB_LOADED=1

# Module-level constant: ISO 8601 date format for BSD date -j parsing
_GH_SIG_ISO_FMT="%Y-%m-%dT%H:%M:%SZ"
_GH_SIG_MSG_TABLE_V1="message"
_GH_SIG_MSG_TABLE_V2="session_message"

# Defensive SCRIPT_DIR fallback (test harnesses / direct sourcing)
if [[ -z "${SCRIPT_DIR:-}" ]]; then
	_lib_path="${BASH_SOURCE[0]%/*}"
	[[ "$_lib_path" == "${BASH_SOURCE[0]}" ]] && _lib_path="."
	SCRIPT_DIR="$(cd "$_lib_path" && pwd)"
	unset _lib_path
fi

# =============================================================================
# Resolve OpenCode DB path (XDG_DATA_HOME-aware)
# =============================================================================
# Headless workers run with XDG_DATA_HOME redirected to an isolated temp dir
# (headless-runtime-helper.sh auth isolation). The session DB is created there,
# not at the default ~/.local/share/opencode/opencode.db. Without this, the
# signature helper can't find the worker's session data and footers show time
# but no tokens (GH#15486).

_opencode_db_path() {
	if [[ -n "${XDG_DATA_HOME:-}" ]]; then
		printf '%s' "${XDG_DATA_HOME}/opencode/opencode.db"
		return 0
	fi
	if [[ "${AIDEVOPS_OPENCODE_PROFILE:-}" == "v2" ]]; then
		local v2_data="${AIDEVOPS_OPENCODE_V2_DATA_HOME:-${AIDEVOPS_OPENCODE_V2_ROOT:+${AIDEVOPS_OPENCODE_V2_ROOT}/data}}"
		v2_data="${v2_data:-${HOME}/.aidevops/runtimes/opencode-v2/data}"
		printf '%s' "${v2_data}/opencode/opencode.db"
		return 0
	fi
	printf '%s' "${HOME}/.local/share/opencode/opencode.db"
	return 0
}

_gh_sig_db_has_table() {
	local db_path="$1"
	local table_name="$2"
	local found=""
	found=$(sqlite3 "$db_path" "SELECT 1 FROM sqlite_master WHERE type='table' AND name='${table_name}' LIMIT 1;" 2>/dev/null || true)
	[[ "$found" == "1" ]]
	return $?
}

_gh_sig_sessions_source() {
	local db_path="$1"
	local has_v2=false has_v1=false
	_gh_sig_db_has_table "$db_path" "session_v2" && has_v2=true
	_gh_sig_db_has_table "$db_path" "session" && has_v1=true
	if [[ "$has_v2" == true && "$has_v1" == true ]]; then
		printf "(SELECT id, directory, time_created FROM session_v2 UNION ALL SELECT id, directory, time_created FROM session WHERE id NOT IN (SELECT id FROM session_v2))"
	elif [[ "$has_v2" == true ]]; then
		printf "session_v2"
	else
		printf "session"
	fi
	return 0
}

_gh_sig_max_msg_time() {
	local db_path="$1"
	local quoted_session="$2"
	local best=0 val="" table=""
	for table in session_message message; do
		_gh_sig_db_has_table "$db_path" "$table" || continue
		val=$(sqlite3 "$db_path" "SELECT COALESCE(MAX(time_created), 0) FROM ${table} WHERE session_id=${quoted_session};" 2>/dev/null || echo "0")
		if [[ "$val" =~ ^[0-9]+$ ]] && [[ "$val" -gt "$best" ]]; then
			best="$val"
		fi
	done
	printf '%s' "$best"
	return 0
}

# =============================================================================
# Auto-detect session token count from runtime DB
# =============================================================================
# Queries the runtime's session database for cumulative token usage.
# Currently supports OpenCode (SQLite DB, path resolved via _opencode_db_path).
# Returns full usage (including cache/reasoning) for the current session in the
# working directory, or empty string if unavailable.

# =============================================================================
# _build_session_dir_list -- resolve project directories for session matching
# =============================================================================
# Builds a SQL-safe comma-separated list of quoted directory paths for use in
# SQLite IN() clauses. Excludes root and temp paths that would match stale
# sessions from unrelated contexts (GH#13046 -- pulse runs from / via launchd).
# Output: SQL fragment like "'path1', 'path2'" or empty string.

_build_session_dir_list() {
	local cwd repo_root canonical_dir main_worktree
	cwd=$(pwd 2>/dev/null || echo "")
	if [[ -z "$cwd" ]]; then
		echo ""
		return 0
	fi

	repo_root=$(git rev-parse --show-toplevel 2>/dev/null || echo "$cwd")
	canonical_dir="${repo_root%%.*}"

	# Resolve the main worktree path (first entry in git worktree list).
	# In linked worktrees, cwd/repo_root differ from the canonical repo path
	# where sessions are typically stored (GH#12965).
	main_worktree=$(git worktree list --porcelain 2>/dev/null | head -1 | sed 's/^worktree //' || echo "")

	local dir_list="" d
	for d in "$cwd" "$repo_root" "$canonical_dir" "$main_worktree"; do
		case "$d" in
		"" | "/" | "/tmp" | "/private/tmp" | "/var/tmp") continue ;;
		esac
		if [[ -n "$dir_list" ]]; then
			dir_list="${dir_list}, '${d}'"
		else
			dir_list="'${d}'"
		fi
	done

	echo "$dir_list"
	return 0
}

# =============================================================================
# _find_opencode_pid -- locate the OpenCode process PID
# =============================================================================
# Returns the PID of the running OpenCode process, or empty string.
# Strategy 1: OPENCODE_PID env var (set in interactive TUI sessions).
# Strategy 2: Walk PPID chain up to 10 levels, matching "opencode" in comm or
#   args. Checks both because on Linux ps -o comm= truncates to 15 chars and
#   may show "node" instead of "opencode" when run via Node.js (GH#13012).

_find_opencode_pid() {
	if [[ -n "${OPENCODE_PID:-}" ]]; then
		echo "$OPENCODE_PID"
		return 0
	fi

	local walk_pid="${PPID:-0}"
	local walk_depth=0
	while [[ "$walk_pid" -gt 1 ]] && [[ "$walk_depth" -lt 10 ]] 2>/dev/null; do
		local walk_comm walk_args walk_lower
		walk_comm=$(ps -o comm= -p "$walk_pid" 2>/dev/null || echo "")
		walk_args=$(ps -o args= -p "$walk_pid" 2>/dev/null || echo "")
		walk_lower=$(printf '%s %s' "$walk_comm" "$walk_args" | tr '[:upper:]' '[:lower:]')
		if [[ "$walk_lower" == *opencode* ]]; then
			echo "$walk_pid"
			return 0
		fi
		walk_pid=$(ps -o ppid= -p "$walk_pid" 2>/dev/null | tr -d ' ' || echo "0")
		walk_depth=$((walk_depth + 1))
	done

	echo ""
	return 0
}

# =============================================================================
# _pid_start_epoch -- convert a PID's start time to Unix epoch seconds
# =============================================================================
# Uses GNU date -d (Linux) with BSD date -j fallback (macOS).
# Returns epoch integer, or empty string if conversion fails.

_pid_start_epoch() {
	local pid="$1"
	local lstart
	lstart=$(ps -o lstart= -p "$pid" 2>/dev/null || echo "")
	if [[ -z "$lstart" ]]; then
		echo ""
		return 0
	fi
	# Try GNU date first (Linux), then BSD date (macOS)
	date -d "$lstart" "+%s" 2>/dev/null ||
		date -j -f "%a %b %d %H:%M:%S %Y" "$lstart" "+%s" 2>/dev/null ||
		echo ""
	return 0
}

_sql_quote() {
	local value="$1"
	value=${value//\'/\'\'}
	printf "'%s'" "$value"
	return 0
}

_find_explicit_session_id() {
	local db_path="$1"
	local explicit_session_id="${AIDEVOPS_SIG_SESSION_ID:-${OPENCODE_SESSION_ID:-${AIDEVOPS_OPENCODE_SESSION_ID:-}}}"

	if [[ -z "$explicit_session_id" ]]; then
		echo ""
		return 0
	fi

	local quoted_id source_sql
	quoted_id=$(_sql_quote "$explicit_session_id")
	source_sql=$(_gh_sig_sessions_source "$db_path")
	sqlite3 "$db_path" "
		SELECT id FROM ${source_sql}
		WHERE id=${quoted_id}
		LIMIT 1
	" 2>/dev/null || echo ""
	return 0
}

_allow_pid_session_match() {
	if [[ "${AIDEVOPS_SIG_ALLOW_PID_SESSION_MATCH:-}" == "1" ]]; then
		return 0
	fi

	# OpenCode processes can outlive many chat sessions. PID-start matching is
	# available only as an explicit compatibility escape hatch, never by default.
	return 1
}

# =============================================================================
# _find_session_id -- shared session identification for all detectors
# =============================================================================
# Finds the current OpenCode session ID using multiple heuristics:
# 1. Explicit session env (AIDEVOPS_SIG_SESSION_ID / OPENCODE_SESSION_ID)
# 2. Most recently created session in this directory
# 3. Most recently created session globally (within 10 minutes)
# 4. Optional PID-start fallback for explicit opt-in compatibility contexts
#
# Delegates directory resolution to _build_session_dir_list,
# PID detection to _find_opencode_pid, and epoch conversion to _pid_start_epoch.

_find_session_id() {
	local db_path="$1"

	local dir_list source_sql
	dir_list=$(_build_session_dir_list)
	source_sql=$(_gh_sig_sessions_source "$db_path")

	local session_id=""

	# Strategy 1: explicit current session metadata from the runtime/plugin.
	session_id=$(_find_explicit_session_id "$db_path")

	# Strategy 2: most recently created session matching directory
	# (not updated -- avoids picking long-running supervisor sessions)
	if [[ -z "$session_id" ]] && [[ -n "$dir_list" ]]; then
		session_id=$(sqlite3 "$db_path" "
			SELECT id FROM ${source_sql}
			WHERE directory IN (${dir_list})
			ORDER BY time_created DESC LIMIT 1
		" 2>/dev/null || echo "")
	fi

	# Strategy 3: most recently created session globally (within 10 minutes).
	# Fallback when directory matching fails -- e.g., workers in worktrees
	# not yet in the DB, or scripts running from non-project directories.
	# 10-minute window (tightened from 1h) limits false matches to concurrent
	# sessions on the same machine (GH#13012, GH#13046).
	if [[ -z "$session_id" ]]; then
		session_id=$(sqlite3 "$db_path" "
			SELECT id FROM ${source_sql}
			WHERE time_created > (strftime('%s','now') - 600) * 1000
			ORDER BY time_created DESC LIMIT 1
		" 2>/dev/null || echo "")
	fi

	# Strategy 4: legacy PID-start fallback, demoted because OpenCode's
	# interactive app process can outlive many sessions (GH#22003).
	local target_pid
	target_pid=""
	if [[ -z "$session_id" ]] && _allow_pid_session_match && [[ -n "$dir_list" ]]; then
		target_pid=$(_find_opencode_pid)
	fi
	if [[ -z "$session_id" ]] && [[ -n "$target_pid" ]] && [[ -n "$dir_list" ]]; then
		local epoch
		epoch=$(_pid_start_epoch "$target_pid")
		if [[ -n "$epoch" ]]; then
			local pid_start_ms=$((epoch * 1000))
			session_id=$(sqlite3 "$db_path" "
				SELECT id FROM ${source_sql}
				WHERE directory IN (${dir_list})
				ORDER BY ABS(time_created - ${pid_start_ms}) ASC LIMIT 1
			" 2>/dev/null || echo "")
		fi
	fi

	echo "$session_id"
	return 0
}

# Sum full usage and prompt-cache breakdown for a session.
# Prefer the runtime total when supplied: provider-inclusive input/output must
# not have their cached/reasoning subsets added twice. Older normalized rows
# lack total and expose disjoint input/output/reasoning/cache buckets instead.
# Args:
#   $1 - sqlite db path
#   $2 - session ID
#   $3 - since milliseconds epoch (optional; include messages >= this time)
# Output: pipe-separated total_tokens|cache_read|cache_write|prompt_tokens|has_cache
_sum_session_usage_for_session() {
	local db_path="$1"
	local session_id="$2"
	local since_ms="${3:-}"

	local quoted_session
	quoted_session=$(_sql_quote "$session_id")
	local since_filter=""
	if [[ -n "$since_ms" ]] && [[ "$since_ms" =~ ^[0-9]+$ ]] && [[ "$since_ms" -gt 0 ]]; then
		since_filter="AND time_created >= ${since_ms}"
	fi

	local msg_table="$_GH_SIG_MSG_TABLE_V1"
	if _gh_sig_db_has_table "$db_path" "$_GH_SIG_MSG_TABLE_V2"; then
		local v2_has_rows=""
		v2_has_rows=$(sqlite3 "$db_path" "SELECT 1 FROM ${_GH_SIG_MSG_TABLE_V2} WHERE session_id=${quoted_session} AND json_type(data, '\$.tokens') = 'object' LIMIT 1;" 2>/dev/null || true)
		if [[ "$v2_has_rows" == "1" ]] || ! _gh_sig_db_has_table "$db_path" "$_GH_SIG_MSG_TABLE_V1"; then
			msg_table="$_GH_SIG_MSG_TABLE_V2"
		fi
	fi

	sqlite3 "$db_path" "
		SELECT
			COALESCE(SUM(COALESCE(
				NULLIF(json_extract(data, '\$.tokens.total'), 0),
				COALESCE(json_extract(data, '\$.tokens.input'), 0)
				+ COALESCE(json_extract(data, '\$.tokens.output'), 0)
				+ COALESCE(json_extract(data, '\$.tokens.reasoning'), 0)
				+ COALESCE(json_extract(data, '\$.tokens.cache.read'), 0)
				+ COALESCE(json_extract(data, '\$.tokens.cache.write'), 0)
			)), 0) || '|' ||
			COALESCE(SUM(COALESCE(json_extract(data, '\$.tokens.cache.read'), 0)), 0) || '|' ||
			COALESCE(SUM(COALESCE(json_extract(data, '\$.tokens.cache.write'), 0)), 0) || '|' ||
			COALESCE(SUM(CASE
				WHEN COALESCE(json_extract(data, '\$.tokens.total'), 0) > 0
				 AND (COALESCE(json_extract(data, '\$.tokens.input'), 0)
					+ COALESCE(json_extract(data, '\$.tokens.output'), 0)
					+ COALESCE(json_extract(data, '\$.tokens.cache.read'), 0)
					+ COALESCE(json_extract(data, '\$.tokens.cache.write'), 0))
					> COALESCE(json_extract(data, '\$.tokens.total'), 0)
				 AND COALESCE(json_extract(data, '\$.tokens.input'), 0)
					>= (COALESCE(json_extract(data, '\$.tokens.cache.read'), 0)
						+ COALESCE(json_extract(data, '\$.tokens.cache.write'), 0))
				THEN COALESCE(json_extract(data, '\$.tokens.input'), 0)
				ELSE COALESCE(json_extract(data, '\$.tokens.input'), 0)
					+ COALESCE(json_extract(data, '\$.tokens.cache.read'), 0)
					+ COALESCE(json_extract(data, '\$.tokens.cache.write'), 0)
			END), 0) || '|' ||
			CASE WHEN MAX(CASE
				WHEN json_type(data, '\$.tokens.cache') = 'object'
				  OR COALESCE(json_extract(data, '\$.tokens.cache.read'), 0) > 0
				  OR COALESCE(json_extract(data, '\$.tokens.cache.write'), 0) > 0
				THEN 1 ELSE 0 END) = 1 THEN 1 ELSE 0 END
		FROM ${msg_table}
		WHERE session_id=${quoted_session}
		  AND json_type(data, '\$.tokens') = 'object'
		  ${since_filter}
	" 2>/dev/null || echo ""
	return 0
}

# Output: integer token count (may be 0)
_sum_session_tokens_for_session() {
	local db_path="$1"
	local session_id="$2"
	local since_ms="${3:-}"
	local usage=""
	usage=$(_sum_session_usage_for_session "$db_path" "$session_id" "$since_ms")
	if [[ -n "$usage" ]]; then
		echo "${usage%%|*}"
	else
		echo ""
	fi
	return 0
}

# Workers can resume a historical session. Bound metrics to this attempt, not
# the session's creation time (GH#35100). Observability emits epoch nanoseconds;
# accept seconds/milliseconds/microseconds too, without overflowing arithmetic.
# Interactive sessions deliberately retain their existing cumulative metrics.
_worker_attempt_start_ms() {
	local marker="${AIDEVOPS_ATTEMPT_STARTED_AT:-}"
	if [[ "$(_detect_explicit_session_type)" != "worker" ]] ||
		[[ ! "$marker" =~ ^[1-9][0-9]+$ ]]; then
		return 0
	fi
	case "${#marker}" in
	10) marker="${marker}000" ;;
	13) ;;
	16 | 19) marker="${marker:0:13}" ;;
	*) return 0 ;;
	esac
	if [[ $((marker / 1000)) -le "$(date +%s)" ]]; then
		printf '%s' "$marker"
	fi
	return 0
}

# Combine optional epoch-second floor, optional epoch-ms override, and worker
# attempt start into the narrowest (latest) millisecond lower bound (GH#42168).
_gh_sig_effective_since_ms() {
	local since_epoch="${1:-}"
	local since_ms_override="${2:-}"
	local since_ms=""
	if [[ -n "$since_epoch" ]] && [[ "$since_epoch" =~ ^[0-9]+$ ]] && [[ "$since_epoch" -gt 0 ]]; then
		since_ms=$((since_epoch * 1000))
	fi
	if [[ -n "$since_ms_override" ]] && [[ "$since_ms_override" =~ ^[1-9][0-9]*$ ]]; then
		if [[ -z "$since_ms" ]] || [[ "$since_ms_override" -gt "$since_ms" ]]; then
			since_ms="$since_ms_override"
		fi
	fi
	local attempt_ms
	attempt_ms=$(_worker_attempt_start_ms)
	if [[ -n "$attempt_ms" ]] && { [[ -z "$since_ms" ]] || [[ "$attempt_ms" -gt "$since_ms" ]]; }; then
		since_ms="$attempt_ms"
	fi
	printf '%s' "$since_ms"
	return 0
}

# Interactive new-artifact boundary tracking (GH#42168).
# Prevents consecutive new issues/PRs created in one long interactive session
# from repeating the full session's cumulative tokens and elapsed time.
_interactive_sig_boundary_dir() {
	printf '%s/sig-boundary' "${AIDEVOPS_TEMP_DIR:-${HOME}/.aidevops/.agent-workspace/tmp}"
	return 0
}

_interactive_sig_boundary_file() {
	local session_id="$1"
	local safe_id
	safe_id=$(printf '%s' "$session_id" | tr -cs 'A-Za-z0-9._-' '_')
	safe_id="${safe_id#_}"
	safe_id="${safe_id%_}"
	if [[ -z "$safe_id" || "$safe_id" == "." || "$safe_id" == ".." ]]; then
		return 1
	fi
	printf '%s/%s.ms' "$(_interactive_sig_boundary_dir)" "$safe_id"
	return 0
}

_harness_supports_session_metrics() {
	local harness_id="${1:-}"
	case "$harness_id" in
	antigravity | antigravity-cli | antigravity-ide | claude-code | codex | gemini-cli) return 0 ;;
	*) return 1 ;;
	esac
}

_harness_metrics_python_call() {
	local harness_id="$1"
	shift
	local py_helper="${SCRIPT_DIR}/gh_signature_harness_metrics.py"
	[[ -r "$py_helper" ]] && command -v python3 &>/dev/null || return 0
	local cwd repo_root wt_out main_worktree
	cwd=$(pwd 2>/dev/null || echo "")
	repo_root=$(git rev-parse --show-toplevel 2>/dev/null || echo "$cwd")
	wt_out=$(git worktree list --porcelain 2>/dev/null || echo "")
	main_worktree="${wt_out%%$'\n'*}"
	main_worktree="${main_worktree#worktree }"
	python3 "$py_helper" \
		--harness "$harness_id" \
		--cwd "$cwd" \
		--repo-root "$repo_root" \
		--main-worktree "$main_worktree" \
		"$@" 2>/dev/null || true
	return 0
}

_resolve_active_session_id() {
	local active_harness="${1:-}"
	if [[ -z "$active_harness" ]]; then
		if _is_opencode_runtime; then
			active_harness="opencode"
		elif declare -F _detect_harness_id >/dev/null 2>&1; then
			active_harness=$(_detect_harness_id)
		fi
	fi

	if [[ "$active_harness" == "opencode" ]]; then
		local db_path
		db_path=$(_opencode_db_path)
		if [[ -r "$db_path" ]] && command -v sqlite3 &>/dev/null; then
			_find_session_id "$db_path"
			return 0
		fi
		printf '%s' "${AIDEVOPS_SIG_SESSION_ID:-${OPENCODE_SESSION_ID:-${AIDEVOPS_OPENCODE_SESSION_ID:-}}}"
		return 0
	fi

	if [[ -n "${AIDEVOPS_SIG_SESSION_ID:-}" ]]; then
		printf '%s' "$AIDEVOPS_SIG_SESSION_ID"
		return 0
	fi

	case "$active_harness" in
	antigravity | antigravity-cli | antigravity-ide)
		local raw_agy="${ANTIGRAVITY_CONVERSATION_ID:-${AGY_SESSION_ID:-}}"
		if [[ -n "$raw_agy" ]]; then
			raw_agy="${raw_agy#agy_}"
			printf 'agy_%s' "$raw_agy"
			return 0
		fi
		;;
	claude-code)
		if [[ -n "${CLAUDE_SESSION_ID:-}" ]]; then
			printf 'claude_%s' "${CLAUDE_SESSION_ID#claude_}"
			return 0
		fi
		;;
	codex)
		if [[ -n "${CODEX_THREAD_ID:-}" ]]; then
			printf 'codex_%s' "${CODEX_THREAD_ID#codex_}"
			return 0
		fi
		;;
	gemini-cli)
		if [[ -n "${GEMINI_SESSION_ID:-}" ]]; then
			printf 'gemini_%s' "${GEMINI_SESSION_ID#gemini_}"
			return 0
		fi
		;;
	esac

	if _harness_supports_session_metrics "$active_harness"; then
		_harness_metrics_python_call "$active_harness" --resolve-session-id
		return 0
	fi
	printf '%s' ""
	return 0
}

_interactive_sig_boundary_read_ms() {
	local session_id="$1"
	local boundary_file
	boundary_file=$(_interactive_sig_boundary_file "$session_id") || return 0
	[[ -f "$boundary_file" && ! -L "$boundary_file" && -r "$boundary_file" ]] || return 0
	local stored_ms=""
	IFS= read -r stored_ms <"$boundary_file" || return 0
	if [[ ! "$stored_ms" =~ ^[1-9][0-9]{12}$ ]]; then
		return 0
	fi
	local max_allowed_ms=$((($(date +%s) + 5) * 1000))
	if [[ "$stored_ms" -le "$max_allowed_ms" ]]; then
		printf '%s' "$stored_ms"
	fi
	return 0
}

# Consumed ledger-only child rows are tracked as a line cursor next to the
# boundary: record-child stores epoch seconds, so an epoch compare against a
# millisecond boundary cannot tell same-second rows apart (GH#42215).
_interactive_sig_cursor_file() {
	local session_id="$1"
	local boundary_file
	boundary_file=$(_interactive_sig_boundary_file "$session_id") || return 1
	printf '%s' "${boundary_file%.ms}.children.cursor"
	return 0
}

_interactive_sig_cursor_read() {
	local session_id="$1"
	local cursor_file stored=""
	cursor_file=$(_interactive_sig_cursor_file "$session_id") || return 0
	[[ -f "$cursor_file" && ! -L "$cursor_file" && -r "$cursor_file" ]] || return 0
	IFS= read -r stored <"$cursor_file" || true
	[[ "$stored" =~ ^[0-9]+$ ]] && printf '%s' "$stored"
	return 0
}

# Number of complete ledger lines for a parent session (0 when absent).
_child_ledger_line_count() {
	local parent_session_id="$1"
	local ledger_path count
	ledger_path=$(_child_token_ledger_path "$parent_session_id")
	if [[ ! -r "$ledger_path" ]]; then
		printf '0'
		return 0
	fi
	count=$(awk 'END { print NR }' "$ledger_path" 2>/dev/null || echo 0)
	[[ "$count" =~ ^[0-9]+$ ]] || count=0
	printf '%s' "$count"
	return 0
}

# Per-session lock (mkdir) held across boundary read -> collect -> advance.
# Stale locks (dead owner or older than 60s) are reclaimed. Failure to lock
# degrades to unlocked operation rather than blocking footer generation.
_interactive_sig_lock_acquire() {
	local session_id="$1"
	local boundary_file lock_dir pid attempts=0
	boundary_file=$(_interactive_sig_boundary_file "$session_id") || return 1
	lock_dir="${boundary_file%.ms}.lock"
	mkdir -p "$(_interactive_sig_boundary_dir)" 2>/dev/null || return 1
	while ! mkdir "$lock_dir" 2>/dev/null; do
		pid=""
		if [[ -r "$lock_dir/pid" ]]; then
			IFS= read -r pid <"$lock_dir/pid" || true
		fi
		if [[ "$pid" =~ ^[0-9]+$ ]] && ! kill -0 "$pid" 2>/dev/null; then
			rm -rf "$lock_dir" 2>/dev/null || true
			continue
		fi
		if [[ -n "$(find "$lock_dir" -maxdepth 0 -mmin +1 2>/dev/null)" ]]; then
			rm -rf "$lock_dir" 2>/dev/null || true
			continue
		fi
		attempts=$((attempts + 1))
		[[ "$attempts" -le 100 ]] || return 1
		sleep 0.1
	done
	printf '%s\n' "$$" >"$lock_dir/pid" 2>/dev/null || true
	return 0
}

_interactive_sig_lock_release() {
	local session_id="$1"
	local boundary_file
	boundary_file=$(_interactive_sig_boundary_file "$session_id") || return 0
	rm -rf "${boundary_file%.ms}.lock" 2>/dev/null || true
	return 0
}

# Args: $1 session id, $2 ledger lines consumed by this footer (optional), $3 latest event ms (optional)
_interactive_sig_boundary_advance() {
	local session_id="$1"
	local consumed_lines="${2:-}"
	local external_latest_ms="${3:-}"
	local boundary_file boundary_dir
	boundary_file=$(_interactive_sig_boundary_file "$session_id") || return 0
	boundary_dir=$(_interactive_sig_boundary_dir)
	mkdir -p "$boundary_dir" 2>/dev/null || return 0
	chmod 700 "$boundary_dir" 2>/dev/null || true
	[[ ! -L "$boundary_file" ]] || return 0

	local next_ms=$(($(date +%s) * 1000))
	if [[ "$external_latest_ms" =~ ^[1-9][0-9]{12}$ ]] && [[ $((external_latest_ms + 1)) -gt "$next_ms" ]]; then
		next_ms=$((external_latest_ms + 1))
	fi
	if _is_opencode_runtime && command -v sqlite3 &>/dev/null; then
		local db_path
		db_path=$(_opencode_db_path)
		if [[ -r "$db_path" ]]; then
			local quoted_session latest_ms
			quoted_session=$(_sql_quote "$session_id")
			latest_ms=$(_gh_sig_max_msg_time "$db_path" "$quoted_session")
			if [[ "$latest_ms" =~ ^[1-9][0-9]{12}$ ]] && [[ $((latest_ms + 1)) -gt "$next_ms" ]]; then
				next_ms=$((latest_ms + 1))
			fi
			# Counted child sessions can also have messages in the current second.
			local ledger_path child_id child_ms
			ledger_path=$(_child_token_ledger_path "$session_id")
			if [[ -r "$ledger_path" ]]; then
				while IFS=$'\t' read -r child_id _; do
					[[ -n "$child_id" ]] || continue
					child_ms=$(_gh_sig_max_msg_time "$db_path" "$(_sql_quote "$child_id")")
					if [[ "$child_ms" =~ ^[1-9][0-9]{12}$ ]] && [[ $((child_ms + 1)) -gt "$next_ms" ]]; then
						next_ms=$((child_ms + 1))
					fi
				done <"$ledger_path"
			fi
		fi
	fi

	local tmp_file
	tmp_file=$(mktemp "${boundary_dir}/.boundary.XXXXXX" 2>/dev/null) || return 0
	chmod 600 "$tmp_file" 2>/dev/null || true
	printf '%s\n' "$next_ms" >"$tmp_file" && mv -f "$tmp_file" "$boundary_file" || rm -f "$tmp_file"

	if [[ "$consumed_lines" =~ ^[0-9]+$ ]]; then
		local cursor_file cursor_tmp
		cursor_file=$(_interactive_sig_cursor_file "$session_id") || return 0
		[[ ! -L "$cursor_file" ]] || return 0
		cursor_tmp=$(mktemp "${boundary_dir}/.cursor.XXXXXX" 2>/dev/null) || return 0
		chmod 600 "$cursor_tmp" 2>/dev/null || true
		printf '%s\n' "$consumed_lines" >"$cursor_tmp" && mv -f "$cursor_tmp" "$cursor_file" || rm -f "$cursor_tmp"
	fi
	return 0
}

_detect_session_usage_with_since() {
	local since_epoch="${1:-}"
	local since_ms_override="${2:-}"

	# Guard: only query OpenCode DB in OpenCode runtime (GH#17689)
	if ! _is_opencode_runtime; then
		echo ""
		return 0
	fi

	local db_path
	db_path=$(_opencode_db_path)

	if [[ ! -r "$db_path" ]] || ! command -v sqlite3 &>/dev/null; then
		echo ""
		return 0
	fi

	local session_id
	session_id=$(_find_session_id "$db_path")

	if [[ -z "$session_id" ]]; then
		echo ""
		return 0
	fi

	local since_ms
	since_ms=$(_gh_sig_effective_since_ms "$since_epoch" "$since_ms_override")

	local usage
	usage=$(_sum_session_usage_for_session "$db_path" "$session_id" "$since_ms")

	if [[ "$usage" =~ ^[0-9]+\|[0-9]+\|[0-9]+\|[0-9]+\|[01]$ ]]; then
		echo "$usage"
	else
		echo ""
	fi
	return 0
}

_detect_session_tokens_with_since() {
	local since_epoch="${1:-}"
	local since_ms_override="${2:-}"
	local usage=""
	usage=$(_detect_session_usage_with_since "$since_epoch" "$since_ms_override")
	if [[ -n "$usage" ]]; then
		echo "${usage%%|*}"
	else
		echo ""
	fi
	return 0
}

_detect_session_tokens() {
	_detect_session_tokens_with_since ""
	return 0
}

# Resolve issue creation time to epoch seconds.
# Args: issue_ref (OWNER/REPO#NUM), issue_created ISO timestamp
# Output: epoch seconds, or empty string if unavailable
_resolve_issue_created_epoch() {
	local issue_ref="$1"
	local issue_created="$2"

	if [[ -n "$issue_created" ]]; then
		local normalized_iso="$issue_created"
		if [[ "$normalized_iso" =~ ^([0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2})\.[0-9]+Z$ ]]; then
			normalized_iso="${BASH_REMATCH[1]}Z"
		fi
		local parsed_epoch=""
		if date -j -u -f "$_GH_SIG_ISO_FMT" "$normalized_iso" "+%s" &>/dev/null 2>&1; then
			parsed_epoch=$(date -j -u -f "$_GH_SIG_ISO_FMT" "$normalized_iso" "+%s" 2>/dev/null || echo "")
		elif date -d "$normalized_iso" "+%s" &>/dev/null 2>&1; then
			parsed_epoch=$(date -d "$normalized_iso" "+%s" 2>/dev/null || echo "")
		fi

		if [[ -n "$parsed_epoch" ]]; then
			echo "$parsed_epoch"
			return 0
		fi
	fi

	if [[ -n "$issue_ref" ]] && command -v gh &>/dev/null; then
		local repo_slug issue_number created_at
		repo_slug="${issue_ref%%#*}"
		issue_number="${issue_ref##*#}"
		if [[ -n "$repo_slug" ]] && [[ -n "$issue_number" ]] && [[ "$issue_number" =~ ^[0-9]+$ ]]; then
			created_at=$(gh api "repos/${repo_slug}/issues/${issue_number}" --jq '.created_at' 2>/dev/null || echo "")
			if [[ -n "$created_at" ]]; then
				_resolve_issue_created_epoch "" "$created_at"
				return 0
			fi
		fi
	fi

	echo ""
	return 0
}

# Detect session usage (tokens + cache stats) scoped to issue creation time.
# Args: issue_ref (OWNER/REPO#NUM), issue_created ISO timestamp
# Output: total|cache_read|cache_write|prompt|has_cache, or empty when unavailable.
_detect_issue_scoped_usage() {
	local issue_ref="$1"
	local issue_created="$2"

	local issue_created_epoch
	issue_created_epoch=$(_resolve_issue_created_epoch "$issue_ref" "$issue_created")
	if [[ -z "$issue_created_epoch" ]] || ! [[ "$issue_created_epoch" =~ ^[0-9]+$ ]] || [[ "$issue_created_epoch" -le 0 ]]; then
		echo ""
		return 0
	fi

	_detect_session_usage_with_since "$issue_created_epoch"
	return 0
}

# Detect session tokens scoped to issue creation time when issue context is known.
# Args: issue_ref (OWNER/REPO#NUM), issue_created ISO timestamp
# Output: scoped token count, or empty when issue timestamp/session unavailable.
_detect_issue_scoped_tokens() {
	local issue_ref="$1"
	local issue_created="$2"
	local usage=""
	usage=$(_detect_issue_scoped_usage "$issue_ref" "$issue_created")
	if [[ -n "$usage" ]]; then
		echo "${usage%%|*}"
	else
		echo ""
	fi
	return 0
}

# =============================================================================
# Detect model from runtime DB or environment (GH#17689)
# =============================================================================
# Queries the OpenCode session DB for the model used in the current session,
# but ONLY when running in OpenCode. For Claude Code and other runtimes, falls
# back to environment variables (ANTHROPIC_MODEL, CLAUDE_MODEL).
# Returns "provider/model" (e.g., "anthropic/claude-sonnet-5-5") or empty.
# This eliminates the need for callers to pass --model explicitly (GH#12965).

_detect_session_model() {
	# Guard: only query OpenCode DB in OpenCode runtime (GH#17689)
	if ! _is_opencode_runtime; then
		_detect_claude_code_model
		return 0
	fi

	local db_path
	db_path=$(_opencode_db_path)

	if [[ ! -r "$db_path" ]] || ! command -v sqlite3 &>/dev/null; then
		echo ""
		return 0
	fi

	local session_id
	session_id=$(_find_session_id "$db_path")

	if [[ -z "$session_id" ]]; then
		echo ""
		return 0
	fi

	# Prefer the current session model when supported by the installed schema (V2 then V1).
	local provider="" model_id="" s_table="" m_table=""
	for s_table in session_v2 session; do
		[[ -z "$model_id" ]] || break
		if [[ "$(sqlite3 "$db_path" "SELECT count(*) FROM pragma_table_info('${s_table}') WHERE name='model';" 2>/dev/null)" == "1" ]]; then
			provider=$(sqlite3 "$db_path" "SELECT json_extract(model, '\$.providerID') FROM ${s_table} WHERE id='${session_id}' AND json_valid(model);" 2>/dev/null || true)
			model_id=$(sqlite3 "$db_path" "SELECT json_extract(model, '\$.id') FROM ${s_table} WHERE id='${session_id}' AND json_valid(model);" 2>/dev/null || true)
		fi
	done
	for m_table in session_message message; do
		[[ -z "$model_id" ]] || break
		_gh_sig_db_has_table "$db_path" "$m_table" || continue
		provider=$(sqlite3 "$db_path" "
		SELECT COALESCE(json_extract(data, '\$.providerID'),
		                json_extract(data, '\$.model.providerID'))
		FROM ${m_table}
		WHERE session_id='${session_id}'
		  AND COALESCE(json_extract(data, '\$.modelID'),
		               json_extract(data, '\$.model.id'),
		               json_extract(data, '\$.model.modelID')) IS NOT NULL
		ORDER BY time_created DESC, id DESC LIMIT 1
	" 2>/dev/null || echo "")

		model_id=$(sqlite3 "$db_path" "
		SELECT COALESCE(json_extract(data, '\$.modelID'),
		                json_extract(data, '\$.model.id'),
		                json_extract(data, '\$.model.modelID'))
		FROM ${m_table}
		WHERE session_id='${session_id}'
		  AND COALESCE(json_extract(data, '\$.modelID'),
		               json_extract(data, '\$.model.id'),
		               json_extract(data, '\$.model.modelID')) IS NOT NULL
		ORDER BY time_created DESC, id DESC LIMIT 1
	" 2>/dev/null || echo "")
	done

	if [[ -n "$provider" ]] && [[ -n "$model_id" ]]; then
		echo "${provider}/${model_id}"
	elif [[ -n "$model_id" ]]; then
		echo "$model_id"
	else
		echo ""
	fi
	return 0
}

# =============================================================================
# Detect session type: explicit headless markers, then interactive runtime,
# then legacy DB heuristic ("interactive" >1 user messages, "worker" 0-1).
# =============================================================================

_gh_sig_env_truthy() {
	local value="$1"
	case "$value" in
	"" | "0" | "false" | "FALSE" | "no" | "NO") return 1 ;;
	*) return 0 ;;
	esac
}

_detect_explicit_session_type() {
	local active_harness="${1:-}"
	case "${AIDEVOPS_SESSION_ORIGIN:-}" in
	worker)
		echo "worker"
		return 0
		;;
	interactive)
		echo "interactive"
		return 0
		;;
	esac

	if _gh_sig_env_truthy "${FULL_LOOP_HEADLESS:-}" ||
		_gh_sig_env_truthy "${AIDEVOPS_HEADLESS:-}" ||
		_gh_sig_env_truthy "${OPENCODE_HEADLESS:-}" ||
		_gh_sig_env_truthy "${CLAUDE_HEADLESS:-}" ||
		_gh_sig_env_truthy "${GITHUB_ACTIONS:-}"; then
		echo "worker"
		return 0
	fi
	if [[ -z "$active_harness" || "$active_harness" == "codex" ]] && _gh_sig_env_truthy "${CODEX_CI:-}"; then
		echo "worker"
		return 0
	fi
	if [[ "$active_harness" == "none" ]]; then
		echo ""
		return 0
	fi
	if [[ -n "$active_harness" ]]; then
		echo "interactive"
		return 0
	fi

	if _gh_sig_env_truthy "${OPENCODE:-}" || [[ -n "${OPENCODE_SESSION_ID:-}${AIDEVOPS_OPENCODE_SESSION_ID:-}" ]] ||
		_gh_sig_env_truthy "${CLAUDE_CODE:-}" || _gh_sig_env_truthy "${CLAUDECODE:-}" || [[ -n "${CLAUDE_SESSION_ID:-}${CLAUDE_CODE_ENTRYPOINT:-}${CLAUDE_CODE_SSE_PORT:-}" ]] ||
		_gh_sig_env_truthy "${ANTIGRAVITY_AGENT:-}" || [[ -n "${ANTIGRAVITY_CONVERSATION_ID:-}${ANTIGRAVITY_AGENTAPI_EXE:-}${ANTIGRAVITY_LS_ADDRESS:-}${AGY_SESSION_ID:-}" ]] ||
		[[ -n "${CODEX_THREAD_ID:-}${CODEX_SANDBOX:-}" ]] || _gh_sig_env_truthy "${GEMINI_CLI:-}"; then
		echo "interactive"
		return 0
	fi

	echo ""
	return 0
}

_detect_session_type() {
	local active_harness="${1:-}"
	local explicit_type
	explicit_type=$(_detect_explicit_session_type "$active_harness")
	if [[ -n "$explicit_type" ]]; then
		echo "$explicit_type"
		return 0
	fi

	# Guard: only query OpenCode DB in OpenCode runtime (GH#17689)
	if [[ "$active_harness" == "none" ]] || ! _is_opencode_runtime; then
		echo ""
		return 0
	fi

	local db_path
	db_path=$(_opencode_db_path)

	if [[ ! -r "$db_path" ]] || ! command -v sqlite3 &>/dev/null; then
		echo ""
		return 0
	fi

	local session_id
	session_id=$(_find_session_id "$db_path")

	if [[ -z "$session_id" ]]; then
		echo ""
		return 0
	fi

	local user_msg_count="0"
	if _gh_sig_db_has_table "$db_path" "$_GH_SIG_MSG_TABLE_V2"; then
		user_msg_count=$(sqlite3 "$db_path" "
			SELECT COUNT(*) FROM ${_GH_SIG_MSG_TABLE_V2}
			WHERE session_id='${session_id}'
			  AND type = 'user'
		" 2>/dev/null || echo "0")
	fi
	if [[ "${user_msg_count:-0}" -eq 0 ]] && _gh_sig_db_has_table "$db_path" "$_GH_SIG_MSG_TABLE_V1"; then
		user_msg_count=$(sqlite3 "$db_path" "
			SELECT COUNT(*) FROM ${_GH_SIG_MSG_TABLE_V1}
			WHERE session_id='${session_id}'
			  AND json_extract(data, '\$.role') = 'user'
		" 2>/dev/null || echo "0")
	fi

	if [[ "$user_msg_count" -gt 1 ]] 2>/dev/null; then
		echo "interactive"
	else
		echo "worker"
	fi
	return 0
}

# =============================================================================
# Child-token ledger -- runtime-agnostic subagent token tracking (t1897)
# =============================================================================
# When a parent session spawns subagents via the Task tool, each subagent runs
# as a separate session whose tokens are NOT included in the parent's count.
# The ledger bridges this gap: after each Task call completes, `record-child`
# writes the child's token count to a TSV file keyed by parent session ID.
# At signature-generation time, `_sum_child_tokens` reads the ledger and adds
# child tokens to the parent total.
#
# Ledger format (TSV): child_session_id \t tokens \t epoch
# File path: ~/.aidevops/.agent-workspace/tmp/{parent_session_id}.children.tsv
#
# Runtime adapters:
#   OpenCode: task_id from Task tool IS the session ID in SQLite -- query directly
#   Claude Code: task_id may map to JSONL transcripts -- pass --tokens explicitly
#   Other: pass --tokens explicitly; graceful degradation (0 tokens recorded)

_child_token_ledger_dir() {
	printf '%s' "${HOME}/.aidevops/.agent-workspace/tmp"
	return 0
}

_child_token_ledger_path() {
	local parent_session_id="$1"
	printf '%s/%s.children.tsv' "$(_child_token_ledger_dir)" "$parent_session_id"
	return 0
}

# Sum child subagent tokens and DB-backed cache usage from the ledger.
# Args: $1 - parent session ID (optional; auto-detected if empty)
#       $2 - optional epoch-ms lower bound override (GH#42168)
#       $3 - ledger lines already consumed (interactive cursor, GH#42215)
#       $4 - read at most this many ledger lines (snapshot taken under lock)
# Output: pipe-separated total|cache_read|cache_write|prompt|has_cache, or empty
_sum_child_usage() {
	local parent_session_id="${1:-}"
	local since_ms_override="${2:-}"
	local cursor_lines="${3:-}" max_lines="${4:-}"

	# Auto-detect parent session if not provided (OpenCode only -- GH#17689)
	if [[ -z "$parent_session_id" ]] && _is_opencode_runtime; then
		local db_path
		db_path=$(_opencode_db_path)
		if [[ -r "$db_path" ]] && command -v sqlite3 &>/dev/null; then
			parent_session_id=$(_find_session_id "$db_path")
		fi
	fi

	if [[ -z "$parent_session_id" ]]; then
		echo ""
		return 0
	fi

	local ledger_path
	ledger_path=$(_child_token_ledger_path "$parent_session_id")

	if [[ ! -r "$ledger_path" ]]; then
		echo ""
		return 0
	fi

	local window_ms db_path="" child_src=""
	window_ms=$(_gh_sig_effective_since_ms "" "$since_ms_override")
	if _is_opencode_runtime && command -v sqlite3 &>/dev/null; then
		db_path=$(_opencode_db_path)
		if [[ -r "$db_path" ]]; then
			child_src=$(_gh_sig_sessions_source "$db_path")
		else
			db_path=""
		fi
	fi

	local total=0 cr_total=0 cw_total=0 prompt_total=0 has_cache=0
	local child_id child_tokens epoch line_no=0
	while IFS=$'\t' read -r child_id child_tokens epoch; do
		line_no=$((line_no + 1))
		if [[ "$max_lines" =~ ^[0-9]+$ ]] && [[ "$line_no" -gt "$max_lines" ]]; then
			break
		fi
		local child_exists="" child_usage=""
		if [[ -n "$db_path" && -n "$child_id" ]]; then
			local quoted_child
			quoted_child=$(_sql_quote "$child_id")
			child_exists=$(sqlite3 "$db_path" "SELECT id FROM ${child_src} WHERE id=${quoted_child} LIMIT 1;" 2>/dev/null || true)
		fi
		if [[ -n "$child_exists" ]]; then
			child_usage=$(_sum_session_usage_for_session "$db_path" "$child_id" "$window_ms")
			local c_tok="" c_cr="" c_cw="" c_pt="" c_hc=""
			IFS='|' read -r c_tok c_cr c_cw c_pt c_hc <<<"$child_usage"
			if [[ -n "$window_ms" ]]; then
				child_tokens="$c_tok"
			elif [[ ! "$child_tokens" =~ ^[0-9]+$ ]]; then
				child_tokens="$c_tok"
			fi
			[[ "$c_cr" =~ ^[0-9]+$ ]] && cr_total=$((cr_total + c_cr))
			[[ "$c_cw" =~ ^[0-9]+$ ]] && cw_total=$((cw_total + c_cw))
			[[ "$c_pt" =~ ^[0-9]+$ ]] && prompt_total=$((prompt_total + c_pt))
			[[ "$c_hc" == "1" ]] && has_cache=1
		elif [[ -n "$window_ms" ]]; then
			if [[ "$cursor_lines" =~ ^[0-9]+$ ]]; then
				# Ledger-only row: consumed rows are tracked by line cursor, so
				# same-second rows appended after the boundary stay eligible.
				[[ "$line_no" -gt "$cursor_lines" ]] || continue
			elif [[ ! "$epoch" =~ ^[0-9]+$ ]] || [[ "$epoch" -lt $((window_ms / 1000)) ]]; then
				continue
			fi
		fi
		# Skip empty lines and malformed entries
		if [[ -n "$child_tokens" ]] && [[ "$child_tokens" =~ ^[0-9]+$ ]]; then
			total=$((total + child_tokens))
		fi
	done <"$ledger_path"

	if [[ "$total" -gt 0 || "$prompt_total" -gt 0 ]]; then
		printf '%s|%s|%s|%s|%s\n' "$total" "$cr_total" "$cw_total" "$prompt_total" "$has_cache"
	else
		echo ""
	fi
	return 0
}

# Sum all child subagent tokens from the ledger for a given parent session.
# Output: integer token count, or empty string if no ledger/no children
_sum_child_tokens() {
	local usage=""
	usage=$(_sum_child_usage "$@")
	local total="${usage%%|*}"
	if [[ -n "$total" && "$total" =~ ^[1-9][0-9]*$ ]]; then
		echo "$total"
	else
		echo ""
	fi
	return 0
}

# =============================================================================
# Detect session time from runtime DB
# =============================================================================
# Returns session duration in seconds (now - session.time_created), or empty.

_detect_session_time() {
	local since_ms_override="${1:-}"

	# Guard: only query OpenCode DB in OpenCode runtime (GH#17689)
	if ! _is_opencode_runtime; then
		echo ""
		return 0
	fi

	local db_path
	db_path=$(_opencode_db_path)

	if [[ ! -r "$db_path" ]] || ! command -v sqlite3 &>/dev/null; then
		echo ""
		return 0
	fi

	local session_id
	session_id=$(_find_session_id "$db_path")

	if [[ -z "$session_id" ]]; then
		echo ""
		return 0
	fi

	local session_seconds window_ms start_expr="time_created" source_sql
	window_ms=$(_gh_sig_effective_since_ms "" "$since_ms_override")
	if [[ -n "$window_ms" ]]; then
		start_expr="MAX(time_created, ${window_ms})"
	fi
	source_sql=$(_gh_sig_sessions_source "$db_path")
	session_seconds=$(sqlite3 "$db_path" "
		SELECT (strftime('%s','now') * 1000 - ${start_expr}) / 1000
		FROM ${source_sql} WHERE id='${session_id}' LIMIT 1
	" 2>/dev/null || echo "")

	if [[ -n "$session_seconds" ]] && [[ "$session_seconds" -gt 0 ]] 2>/dev/null; then
		echo "$session_seconds"
	else
		echo ""
	fi
	return 0
}

# =============================================================================
# Sum token counts from all signature footers on an issue's comments
# =============================================================================
# Fetches issue comments, filters to the authenticated GitHub user, extracts
# token counts from signature footers ("spent N tokens" or "has used N tokens"),
# and returns the sum. This is a lower bound -- workers killed before commenting
# are not counted.
#
# Args: $1 - issue_ref (OWNER/REPO#NUMBER)
# Output: total token count (integer), or empty string if unavailable

_sum_issue_tokens() {
	local issue_ref="$1"

	if [[ -z "$issue_ref" ]] || ! command -v gh &>/dev/null; then
		echo ""
		return 0
	fi

	local repo_slug issue_number
	repo_slug="${issue_ref%%#*}"
	issue_number="${issue_ref##*#}"

	if [[ -z "$repo_slug" ]] || [[ -z "$issue_number" ]] || ! [[ "$issue_number" =~ ^[0-9]+$ ]]; then
		echo ""
		return 0
	fi

	# Get the authenticated user's login
	local gh_user
	gh_user=$(gh api user --jq '.login' 2>/dev/null || echo "")
	if [[ -z "$gh_user" ]]; then
		echo ""
		return 0
	fi

	# Fetch comments by this user, excluding interactive-session footers, and
	# extract token counts from remaining signature footers.
	# Patterns: "spent 1,234 tokens" (current) and "has used 1,234 tokens" (older).
	# The interactive-session filter prevents the cumulative-tokens display in
	# new footers from counting the same user's maintainer triage/review
	# activity toward per-issue spend (t2425 / GH#20047). Mirrors the filter
	# applied in dispatch-dedup-cost.sh::_sum_issue_token_spend.
	local token_values
	token_values=$(gh api "repos/${repo_slug}/issues/${issue_number}/comments" \
		--paginate --jq ".[]
			| select(.user.login == \"${gh_user}\")
			| select((.body // \"\") | contains(\"with the user in an interactive session\") | not)
			| .body" 2>/dev/null |
		grep -oE '(spent|has used) [0-9,]+ tokens' |
		grep -oE '[0-9,]+' |
		tr -d ',' || echo "")

	if [[ -z "$token_values" ]]; then
		echo ""
		return 0
	fi

	# Sum all extracted values
	local total=0
	local val
	while IFS= read -r val; do
		if [[ -n "$val" ]] && [[ "$val" =~ ^[0-9]+$ ]]; then
			total=$((total + val))
		fi
	done <<<"$token_values"

	if [[ "$total" -gt 0 ]]; then
		echo "$total"
	else
		echo ""
	fi
	return 0
}

# =============================================================================
# Detect prior OpenCode version context from issue signature footers
# =============================================================================
# Used by automation (for example GitHub Actions close comments) that is not
# itself running inside OpenCode but is summarising work that was done by an
# OpenCode worker. Returns "OpenCode|VERSION" or an empty string.

_detect_issue_cli_context() {
	local issue_ref="$1"

	if [[ -z "$issue_ref" ]] || ! command -v gh &>/dev/null; then
		echo ""
		return 0
	fi

	local repo_slug issue_number
	repo_slug="${issue_ref%%#*}"
	issue_number="${issue_ref##*#}"

	if [[ -z "$repo_slug" ]] || [[ -z "$issue_number" ]] || ! [[ "$issue_number" =~ ^[0-9]+$ ]]; then
		echo ""
		return 0
	fi

	local match_line cli_name version
	match_line=$(gh api "repos/${repo_slug}/issues/${issue_number}/comments" \
		--paginate --jq '.[].body // ""' 2>/dev/null |
		grep -oE 'plugin for \[[^]]+\]\([^)]*\) v[0-9]+\.[0-9]+\.[0-9]+' |
		tail -1 || echo "")

	if [[ -n "$match_line" ]]; then
		cli_name=$(printf '%s' "$match_line" | sed -nE 's/^plugin for \[([^]]+)\].*/\1/p')
		version=$(printf '%s' "$match_line" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | tail -1 || echo "")
		if [[ -n "$cli_name" && -n "$version" ]]; then
			printf '%s|%s\n' "$cli_name" "$version"
			return 0
		fi
	fi
	echo ""
	return 0
}

# =============================================================================
# Detect total time from issue creation to now
# =============================================================================
# Accepts --issue OWNER/REPO#NUMBER or --issue-created ISO-TIMESTAMP.

_detect_total_time() {
	local issue_ref="$1"
	local issue_created="$2"

	if [[ -n "$issue_created" ]]; then
		local normalized_iso="$issue_created"
		if [[ "$normalized_iso" =~ ^([0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2})\.[0-9]+Z$ ]]; then
			normalized_iso="${BASH_REMATCH[1]}Z"
		fi
		local created_epoch now_epoch
		if date -j -u -f "$_GH_SIG_ISO_FMT" "$normalized_iso" "+%s" &>/dev/null 2>&1; then
			created_epoch=$(date -j -u -f "$_GH_SIG_ISO_FMT" "$normalized_iso" "+%s" 2>/dev/null || echo "")
		else
			created_epoch=$(date -d "$normalized_iso" "+%s" 2>/dev/null || echo "")
		fi
		if [[ -n "$created_epoch" ]]; then
			now_epoch=$(date "+%s")
			echo $((now_epoch - created_epoch))
			return 0
		fi
	fi

	if [[ -n "$issue_ref" ]] && command -v gh &>/dev/null; then
		local repo_slug issue_number created_at
		repo_slug="${issue_ref%%#*}"
		issue_number="${issue_ref##*#}"
		if [[ -n "$repo_slug" ]] && [[ -n "$issue_number" ]] && [[ "$issue_number" =~ ^[0-9]+$ ]]; then
			created_at=$(gh api "repos/${repo_slug}/issues/${issue_number}" --jq '.created_at' 2>/dev/null || echo "")
			if [[ -n "$created_at" ]]; then
				_detect_total_time "" "$created_at"
				return $?
			fi
		fi
	fi

	echo ""
	return 0
}

# =============================================================================
# Format duration in seconds to human-readable
# =============================================================================
# Examples: 45 -> "45s", 120 -> "2m", 3700 -> "1h 1m", 90061 -> "1d 1h"

_format_duration() {
	local seconds="$1"
	if [[ -z "$seconds" ]] || [[ "$seconds" -le 0 ]] 2>/dev/null; then
		echo ""
		return 0
	fi

	local days hours minutes
	days=$((seconds / 86400))
	hours=$(((seconds % 86400) / 3600))
	minutes=$(((seconds % 3600) / 60))

	if [[ $days -gt 0 ]]; then
		if [[ $hours -gt 0 ]]; then
			echo "${days}d ${hours}h"
		else
			echo "${days}d"
		fi
	elif [[ $hours -gt 0 ]]; then
		if [[ $minutes -gt 0 ]]; then
			echo "${hours}h ${minutes}m"
		else
			echo "${hours}h"
		fi
	elif [[ $minutes -gt 0 ]]; then
		echo "${minutes}m"
	else
		echo "${seconds}s"
	fi
	return 0
}

# =============================================================================
# Format number with commas (Bash 3.2 compatible)
# =============================================================================

_format_number() {
	local num="$1"
	# Strip non-digits
	num=$(printf '%s' "$num" | tr -cd '0-9')
	if [[ -z "$num" ]]; then
		echo "0"
		return 0
	fi
	# Pure bash comma insertion (macOS BSD sed lacks label loops)
	local formatted=""
	local len=${#num}
	local i=0
	while [[ $i -lt $len ]]; do
		local remaining=$((len - i))
		if [[ $i -gt 0 ]] && [[ $((remaining % 3)) -eq 0 ]]; then
			formatted="${formatted},"
		fi
		formatted="${formatted}${num:$i:1}"
		i=$((i + 1))
	done
	echo "$formatted"
	return 0
}

# =============================================================================
# Prompt cache hit rate formatting
# =============================================================================
# Hit rate = cache_read / (uncached_input + cache_read + cache_write) * 100,
# rounded to 1 decimal place (matches profile-readme-data-lib.sh / GH#32744).

_format_cache_hit_pct() {
	local cache_read="${1:-}"
	local prompt_tokens="${2:-}"
	if [[ ! "$cache_read" =~ ^[0-9]+$ ]] || [[ ! "$prompt_tokens" =~ ^[1-9][0-9]*$ ]]; then
		return 0
	fi
	awk -v cr="$cache_read" -v pt="$prompt_tokens" 'BEGIN {
		pct = (cr / pt) * 100.0;
		if (pct < 0) pct = 0;
		if (pct > 100) pct = 100;
		printf "%.1f", pct;
	}'
	return 0
}

_normalize_cache_hit_rate() {
	local raw="${1:-}"
	raw="${raw%\%}"
	raw=$(printf '%s' "$raw" | tr -d '[:space:]')
	if [[ ! "$raw" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
		return 0
	fi
	awk -v val="$raw" 'BEGIN {
		if (val < 0) val = 0;
		if (val > 100) val = 100;
		printf "%.1f", val;
	}'
	return 0
}

# Build the human-readable cache hit rate sentence for _build_signature.
# Args: explicit_rate cache_read cache_write prompt_tokens has_cache_data
_format_cache_hit_clause() {
	local explicit_rate="${1:-}"
	local cache_read="${2:-}"
	local cache_write="${3:-}"
	local prompt_tokens="${4:-}"
	local has_cache_data="${5:-}"

	if [[ -n "$explicit_rate" ]]; then
		local normalized_pct
		normalized_pct=$(_normalize_cache_hit_rate "$explicit_rate")
		if [[ -n "$normalized_pct" ]]; then
			printf '%s%% cache hit rate.' "$normalized_pct"
		fi
		return 0
	fi

	if [[ "$has_cache_data" != "1" ]] || [[ ! "$prompt_tokens" =~ ^[1-9][0-9]*$ ]]; then
		return 0
	fi
	[[ "$cache_read" =~ ^[0-9]+$ ]] || cache_read=0
	[[ "$cache_write" =~ ^[0-9]+$ ]] || cache_write=0

	local pct f_read f_prompt
	pct=$(_format_cache_hit_pct "$cache_read" "$prompt_tokens")
	[[ -n "$pct" ]] || return 0
	f_read=$(_format_number "$cache_read")
	f_prompt=$(_format_number "$prompt_tokens")

	if [[ "$cache_write" -gt 0 ]]; then
		local f_write
		f_write=$(_format_number "$cache_write")
		printf '%s%% cache hit rate (%s/%s prompt, %s write).' "$pct" "$f_read" "$f_prompt" "$f_write"
	else
		printf '%s%% cache hit rate (%s/%s prompt).' "$pct" "$f_read" "$f_prompt"
	fi
	return 0
}
