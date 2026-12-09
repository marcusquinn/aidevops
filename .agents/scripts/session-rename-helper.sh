#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# session-rename-helper.sh - Rename OpenCode sessions via SQLite database
# Part of aidevops framework: https://aidevops.sh
#
# Replaces .opencode/tool/session-rename.ts.disabled — the TypeScript tool
# used Bun's SQLite binding; this script uses the sqlite3 CLI directly.
#
# Usage:
#   session-rename-helper.sh rename <session-id> <new-title>
#   session-rename-helper.sh sync-branch [session-id]
#   session-rename-helper.sh effective-title [session-id]
#   session-rename-helper.sh list [--limit N]
#   session-rename-helper.sh current
#   session-rename-helper.sh help
#
# Commands:
#   rename <session-id> <title>   Rename a specific session by ID
#   sync-branch [session-id]      Rename session to match current git branch
#   effective-title [session-id]  Print the authoritative current session title
#   list [--limit N]              List recent sessions (default: 10)
#   current                       Show the most recent session ID and title
#   help                          Show this help
#
# Environment:
#   OPENCODE_DB   Override default DB path (~/.local/share/opencode/opencode.db)
#
# Exit codes:
#   0  Success
#   1  Error (session not found, DB unavailable, missing args)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
# shellcheck source=/dev/null
source "${SCRIPT_DIR}/shared-constants.sh"

# =============================================================================
# Constants
# =============================================================================

readonly DEFAULT_DB_PATH="${HOME:-}/.local/share/opencode/opencode.db"
readonly DEFAULT_LIST_LIMIT=10
readonly AIDEVOPS_TITLE_SUFFIX_ERE='[[:space:]]+· AIDevOps [0-9]+\.[0-9]+\.[0-9]+$'
# GH#37630: session-bus address token `· @<last 6 of the session ID>`.
readonly SESSION_ADDRESS_TOKEN_ERE='[[:space:]]+· @[a-z0-9]{6}([^a-z0-9]|$)'

# =============================================================================
# Helpers
# =============================================================================

# Resolve the OpenCode SQLite database path.
# Respects OPENCODE_DB, XDG_DATA_HOME, and AIDEVOPS_OPENCODE_PROFILE=v2.
# Output: absolute path on stdout
# Returns: 1 if DB file does not exist
_get_db_path() {
	local db_path="${OPENCODE_DB:-}"
	if [[ -z "$db_path" && -n "${XDG_DATA_HOME:-}" && -f "${XDG_DATA_HOME}/opencode/opencode.db" ]]; then
		db_path="${XDG_DATA_HOME}/opencode/opencode.db"
	fi
	if [[ -z "$db_path" && "${AIDEVOPS_OPENCODE_PROFILE:-}" == "v2" ]]; then
		local v2_data="${AIDEVOPS_OPENCODE_V2_DATA_HOME:-${AIDEVOPS_OPENCODE_V2_ROOT:+${AIDEVOPS_OPENCODE_V2_ROOT}/data}}"
		v2_data="${v2_data:-${HOME:-}/.aidevops/runtimes/opencode-v2/data}"
		if [[ -f "${v2_data}/opencode/opencode.db" ]]; then
			db_path="${v2_data}/opencode/opencode.db"
		fi
	fi
	db_path="${db_path:-$DEFAULT_DB_PATH}"
	if [[ ! -f "$db_path" ]]; then
		print_error "OpenCode database not found: ${db_path}"
		print_info "Set OPENCODE_DB to override the default path"
		return 1
	fi
	echo "$db_path"
	return 0
}

_db_has_table() {
	local db_path="$1"
	local table_name="$2"
	local found=""
	found="$(sqlite3 "$db_path" "SELECT 1 FROM sqlite_master WHERE type='table' AND name='${table_name}' LIMIT 1;" 2>/dev/null || true)"
	[[ "$found" == "1" ]]
	return $?
}

# Print session table name holding $2 (session_v2 preferred over session).
_session_table_for_id() {
	local db_path="$1"
	local escaped_session_id="$2"
	local table="" exists=""
	for table in session_v2 session; do
		_db_has_table "$db_path" "$table" || continue
		exists="$(sqlite3 "$db_path" "SELECT 1 FROM ${table} WHERE id = '${escaped_session_id}' LIMIT 1;" 2>/dev/null || true)"
		if [[ "$exists" == "1" ]]; then
			printf '%s' "$table"
			return 0
		fi
	done
	return 1
}

# Print a UNION SQL subquery across present session tables (V2 preferred on tie).
_all_sessions_subquery() {
	local db_path="$1"
	local has_v2=false has_v1=false
	_db_has_table "$db_path" "session_v2" && has_v2=true
	_db_has_table "$db_path" "session" && has_v1=true
	if [[ "$has_v2" == true && "$has_v1" == true ]]; then
		printf "(SELECT id, title, directory, time_updated, 1 AS _gen FROM session_v2 UNION ALL SELECT id, title, directory, time_updated, 2 AS _gen FROM session WHERE id NOT IN (SELECT id FROM session_v2))"
	elif [[ "$has_v2" == true ]]; then
		printf "session_v2"
	else
		printf "session"
	fi
	return 0
}

# Verify sqlite3 is available.
# Returns: 1 if not found
_require_sqlite3() {
	if ! command -v sqlite3 >/dev/null 2>&1; then
		print_error "sqlite3 is required but not installed"
		print_info "Install via: brew install sqlite (macOS) or apt-get install sqlite3 (Linux)"
		return 1
	fi
	return 0
}

# Escape a string for SQL single-quoted literals.
# Arguments:
#   $1 - raw string
# Output: escaped string on stdout
_sql_escape() {
	local raw_value="$1"
	printf '%s' "$raw_value" | sed "s/'/''/g"
	return 0
}

# Read the currently deployed aidevops version.
# Output: version on stdout, or empty string if unavailable.
_get_aidevops_version() {
	local active_agents_dir="${AIDEVOPS_ACTIVE_AGENTS_DIR:-${HOME:-}/.aidevops/agents}"
	local version_file="${active_agents_dir}/VERSION"
	if [[ -f "$version_file" ]]; then
		tr -d '[:space:]' <"$version_file"
		return 0
	fi

	if [[ -n "${AIDEVOPS_VERSION:-}" ]]; then
		printf '%s' "$AIDEVOPS_VERSION"
		return 0
	fi

	version_file="${SCRIPT_DIR}/../../VERSION"
	if [[ -f "$version_file" ]]; then
		tr -d '[:space:]' <"$version_file"
		return 0
	fi

	version_file="${SCRIPT_DIR}/../VERSION"
	if [[ -f "$version_file" ]]; then
		tr -d '[:space:]' <"$version_file"
		return 0
	fi

	return 0
}

# Strip the session-bus address token and the version suffix from a title.
# Arguments:
#   $1 - raw title
# Output: base title
_strip_title_decorations() {
	local raw_title="$1"
	printf '%s' "$raw_title" |
		sed -E -e "s/${SESSION_ADDRESS_TOKEN_ERE}/\\1/g" -e "s/${AIDEVOPS_TITLE_SUFFIX_ERE}//"
	return 0
}

# Print the session-bus address token (`@` + last 6 session-ID characters,
# lowercased) for interactive root sessions; nothing otherwise (GH#37630).
# Mirrors .opencode/lib/session-title-suffix.ts.
# Arguments:
#   $1 - sqlite database path
#   $2 - session ID
_session_address_token() {
	local db_path="$1"
	local session_id="$2"
	case "${AIDEVOPS_SESSION_TITLE_ID:-}" in
	false | FALSE | False | 0) return 0 ;;
	esac
	if [[ -n "${FULL_LOOP_HEADLESS:-}${AIDEVOPS_HEADLESS:-}${OPENCODE_HEADLESS:-}${GITHUB_ACTIONS:-}" ]]; then
		return 0
	fi
	[[ "$session_id" =~ ^ses_[A-Za-z0-9]{6,}$ ]] || return 0

	local escaped_session_id parent_id table_name
	escaped_session_id="$(_sql_escape "$session_id")"
	table_name="$(_session_table_for_id "$db_path" "$escaped_session_id" || echo "session")"
	parent_id="$(sqlite3 "$db_path" \
		"SELECT COALESCE(parent_id, '') FROM ${table_name} WHERE id = '${escaped_session_id}';" 2>/dev/null || true)"
	[[ -z "$parent_id" ]] || return 0

	printf '@%s' "$(printf '%s' "${session_id: -6}" | tr '[:upper:]' '[:lower:]')"
	return 0
}

# Append the session-bus address token and the aidevops version to titles,
# replacing older decorations. Order: `<title> · @xxxxxx[ · AIDevOps <v>]`.
# Version paused (t18612): the OpenCode 1.x sidebar footer shows the version
# instead, as OpenCode 2 does; AIDEVOPS_SESSION_TITLE_VERSION_SUFFIX=true restores it.
# Arguments:
#   $1 - raw title
#   $2 - address token (optional, from _session_address_token)
# Output: title with idempotent decorations
_with_aidevops_title_suffix() {
	local raw_title="$1"
	local token="${2:-}"
	local version=""
	case "${AIDEVOPS_SESSION_TITLE_VERSION_SUFFIX:-}" in
	true | TRUE | True | 1) version="$(_get_aidevops_version)" ;;
	esac

	local title
	title="$(_strip_title_decorations "$raw_title")"
	[[ -n "$title" ]] || return 0

	[[ -z "$token" ]] || title="${title} · ${token}"
	[[ -z "$version" ]] || title="${title} · AIDevOps ${version}"
	printf '%s' "$title"
	return 0
}

# Resolve sync target session ID.
# Priority:
#   1) explicit session ID argument
#   2) most recent session whose directory matches $PWD
#   3) most recent session globally
# Arguments:
#   $1 - sqlite database path
#   $2 - optional explicit session ID
# Output: session ID on stdout
# Returns: 0 on success, 1 when no session found
_resolve_sync_session_id() {
	local db_path="$1"
	local explicit_session_id="${2:-}"

	if [[ -n "$explicit_session_id" ]]; then
		printf '%s' "$explicit_session_id"
		return 0
	fi

	local cwd_escaped source_sql
	cwd_escaped="$(_sql_escape "$PWD")"
	source_sql="$(_all_sessions_subquery "$db_path")"

	local session_id
	session_id="$(sqlite3 "$db_path" \
		"SELECT id FROM ${source_sql} WHERE directory = '${cwd_escaped}' ORDER BY time_updated DESC LIMIT 1;" 2>/dev/null || echo "")"

	if [[ -z "$session_id" ]]; then
		session_id="$(sqlite3 "$db_path" \
			"SELECT id FROM ${source_sql} ORDER BY time_updated DESC LIMIT 1;" 2>/dev/null || echo "")"
	fi

	if [[ -z "$session_id" ]]; then
		print_error "No sessions found in database"
		return 1
	fi

	printf '%s' "$session_id"
	return 0
}

# =============================================================================
# Commands
# =============================================================================

# Rename a session by updating its title in the SQLite database.
# Arguments:
#   $1 - session ID
#   $2 - new title
# Returns: 0 on success, 1 on failure
cmd_rename() {
	local session_id="${1:-}"
	local new_title="${2:-}"

	if [[ -z "$session_id" ]]; then
		print_error "session-id is required"
		cmd_help
		return 1
	fi

	if [[ -z "$new_title" ]]; then
		print_error "title is required"
		cmd_help
		return 1
	fi

	_require_sqlite3 || return 1

	local db_path
	db_path="$(_get_db_path)" || return 1

	local now_ms
	now_ms="$(date +%s)000"

	local display_title
	display_title="$(_with_aidevops_title_suffix "$new_title" "$(_session_address_token "$db_path" "$session_id")")"

	local escaped_title escaped_session_id
	escaped_title="$(_sql_escape "$display_title")"
	escaped_session_id="$(_sql_escape "$session_id")"

	local changes=0 table_changes=0 table=""
	for table in session_v2 session; do
		_db_has_table "$db_path" "$table" || continue
		table_changes="$(sqlite3 "$db_path" \
			"UPDATE ${table} SET title = '${escaped_title}', time_updated = ${now_ms} WHERE id = '${escaped_session_id}'; SELECT changes();")"
		[[ "$table_changes" =~ ^[0-9]+$ ]] && changes=$((changes + table_changes))
	done

	if [[ "$changes" -eq 0 ]]; then
		print_error "Session not found: ${session_id}"
		print_info "Run 'session-rename-helper.sh list' to see available sessions"
		return 1
	fi

	print_success "Session renamed to: ${display_title}"
	return 0
}

# Check whether a branch name is a meaningful session title.
# Default branches (main/master/HEAD) are NOT meaningful — they represent the
# absence of a feature branch and should never clobber a session title. This
# matters because pre-edit-check.sh triggers sync-branch on every edit, and
# interactive sessions in canonical repo directories stay on main (t1990).
# Without this guard, planning-only sessions end up titled "main" forever.
# Arguments:
#   $1 - branch name
# Returns: 0 if branch is meaningful (rename allowed), 1 otherwise
_is_meaningful_branch_title() {
	local branch="$1"
	case "$branch" in
	"" | HEAD | main | master) return 1 ;;
	*) return 0 ;;
	esac
}

# Check whether the current session title is safe to overwrite.
# A title is overwritable when it is empty, the default "New Session", or
# itself one of the default branch names (main/master/HEAD). A meaningful
# custom title — anything else, including feature branch names or
# LLM-generated summaries — is preserved.
# Arguments:
#   $1 - sqlite database path
#   $2 - session ID
# Returns: 0 if safe to overwrite, 1 if a meaningful title already exists
_is_title_overwritable() {
	local db_path="$1"
	local session_id="$2"

	local escaped_session_id table_name
	escaped_session_id="$(_sql_escape "$session_id")"
	table_name="$(_session_table_for_id "$db_path" "$escaped_session_id" || echo "session")"

	local current_title
	current_title="$(sqlite3 "$db_path" \
		"SELECT COALESCE(title, '') FROM ${table_name} WHERE id = '${escaped_session_id}';" 2>/dev/null || echo "")"

	case "$(_strip_title_decorations "$current_title")" in
	"" | "New Session" | HEAD | main | master) return 0 ;;
	*) return 1 ;;
	esac
}

# Rename the most relevant (or specified) session to match the current git branch.
# Skips default branch names (main/master/HEAD) and preserves meaningful
# existing titles to avoid the "session title stuck as main" bug (t2039).
# Arguments:
#   $1 - session ID (optional; defaults to current-directory session)
# Returns: 0 on success or skip, 1 on failure
cmd_sync_branch() {
	local session_id="${1:-}"

	_require_sqlite3 || return 1

	local db_path
	db_path="$(_get_db_path)" || return 1

	# Resolve session ID (explicit argument, then cwd match, then global fallback)
	session_id="$(_resolve_sync_session_id "$db_path" "$session_id")" || return 1

	# Get current git branch
	local branch
	if ! branch="$(git rev-parse --abbrev-ref HEAD 2>/dev/null)"; then
		print_error "Not in a git repository or git command failed"
		return 1
	fi

	if [[ -z "$branch" || "$branch" == "HEAD" ]]; then
		print_error "No branch checked out (detached HEAD state)"
		return 1
	fi

	# Guard 1: never write default branch names as session titles.
	# Returns 0 (success) so pre-edit-check.sh's best-effort trigger stays quiet.
	if ! _is_meaningful_branch_title "$branch"; then
		print_info "Skipping session rename: '${branch}' is not a meaningful title"
		return 0
	fi

	# Guard 2: do not clobber a meaningful existing title.
	# A user-set title or a feature-branch title should survive later syncs
	# that happen from the canonical main directory.
	if ! _is_title_overwritable "$db_path" "$session_id"; then
		print_info "Skipping session rename: session already has a meaningful title"
		return 0
	fi

	cmd_rename "$session_id" "$branch"
	return $?
}

# Print the authoritative title for the relevant OpenCode session.
# Arguments:
#   $1 - session ID (optional; defaults to current-directory session)
# Returns: 0 on success, 1 on failure
cmd_effective_title() {
	local session_id="${1:-}"
	_require_sqlite3 || return 1

	local db_path
	db_path="$(_get_db_path)" || return 1
	session_id="$(_resolve_sync_session_id "$db_path" "$session_id")" || return 1

	local escaped_session_id table_name
	escaped_session_id="$(_sql_escape "$session_id")"
	table_name="$(_session_table_for_id "$db_path" "$escaped_session_id" || echo "session")"
	local title
	title="$(sqlite3 "$db_path" \
		"SELECT COALESCE(title, '') FROM ${table_name} WHERE id = '${escaped_session_id}';" 2>/dev/null || echo "")"
	[[ -n "$title" ]] || return 1
	printf '%s' "$title"
	return 0
}

# List recent sessions from the database.
# Arguments:
#   --limit N   Number of sessions to show (default: 10)
# Returns: 0 always
cmd_list() {
	local limit="$DEFAULT_LIST_LIMIT"

	while [[ $# -gt 0 ]]; do
		case "$1" in
		--limit)
			[[ $# -lt 2 ]] && {
				print_error "--limit requires a value"
				return 1
			}
			limit="$2"
			shift 2
			;;
		*)
			print_error "Unknown option: $1"
			return 1
			;;
		esac
	done

	_require_sqlite3 || return 1

	local db_path
	db_path="$(_get_db_path)" || return 1

	printf "%-36s  %-50s  %s\n" "ID" "Title" "Updated"
	printf "%-36s  %-50s  %s\n" "$(printf '%0.s-' {1..36})" "$(printf '%0.s-' {1..50})" "----------"

	local source_sql
	source_sql="$(_all_sessions_subquery "$db_path")"
	sqlite3 -separator $'\t' "$db_path" \
		"SELECT id, title, datetime(time_updated/1000, 'unixepoch', 'localtime') FROM ${source_sql} ORDER BY time_updated DESC LIMIT ${limit};" \
		2>/dev/null | while IFS=$'\t' read -r sid title updated; do
		printf "%-36s  %-50s  %s\n" "$sid" "${title:0:50}" "$updated"
	done

	return 0
}

# Show the most recent session ID and title.
# Returns: 0 on success, 1 if no sessions found
cmd_current() {
	_require_sqlite3 || return 1

	local db_path
	db_path="$(_get_db_path)" || return 1

	local result source_sql
	source_sql="$(_all_sessions_subquery "$db_path")"
	result="$(sqlite3 -separator $'\t' "$db_path" \
		"SELECT id, title FROM ${source_sql} ORDER BY time_updated DESC LIMIT 1;" 2>/dev/null || echo "")"

	if [[ -z "$result" ]]; then
		print_warning "No sessions found in database"
		return 1
	fi

	local sid title
	IFS=$'\t' read -r sid title <<<"$result"

	printf "ID:    %s\n" "$sid"
	printf "Title: %s\n" "$title"
	return 0
}

cmd_help() {
	sed -n '2,/^$/p' "$0" | sed 's/^# \?//'
	return 0
}

# =============================================================================
# Main dispatch
# =============================================================================

main() {
	local command="${1:-help}"
	shift 2>/dev/null || true

	case "$command" in
	rename) cmd_rename "$@" ;;
	sync-branch) cmd_sync_branch "$@" ;;
	effective-title) cmd_effective_title "$@" ;;
	list) cmd_list "$@" ;;
	current) cmd_current ;;
	help | -h | --help) cmd_help ;;
	*)
		print_error "Unknown command: ${command}"
		cmd_help
		return 1
		;;
	esac
}

main "$@"
