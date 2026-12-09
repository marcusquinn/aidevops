#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# Fixed-depth inventory only: never walk arbitrary project trees or symlinks.

_opencode_db_inventory_parent_dir() {
	local path="$1"
	while [[ "$path" == */ && "$path" != "/" ]]; do
		path="${path%/}"
	done
	if [[ "$path" == "/" ]]; then
		printf '/'
	elif [[ "$path" == */* ]]; then
		printf '%s' "${path%/*}"
	else
		printf '.'
	fi
	return 0
}

_opencode_db_inventory_emit_unique() {
	local db="$1"
	local seen=""
	for seen in "${_OPENCODE_DB_INV_EMITTED[@]+"${_OPENCODE_DB_INV_EMITTED[@]}"}"; do
		[[ "$db" -ef "$seen" ]] && return 0
	done
	_OPENCODE_DB_INV_EMITTED+=("$db")
	printf '%s\0' "$db"
	return 0
}

_opencode_db_inventory_scan_root() {
	local root="$1"
	local db
	[[ -n "$root" && -d "$root" && ! -L "$root" ]] || return 0
	for db in "$root"/*/opencode/opencode.db; do
		[[ -f "$db" && ! -L "$db" && ! -L "${db%/*}" && ! -L "${db%/opencode/opencode.db}" ]] || continue
		_opencode_db_inventory_emit_unique "$db"
	done
	return 0
}

# Print the isolated OpenCode 2 database path when it exists as a regular file.
# Kept separate from opencode_db_inventory() until opencode-db-archive.sh handles
# the V2 session_v2/session_message schema (GH#35902).
opencode_db_v2_path() {
	local v2_root="${AIDEVOPS_OPENCODE_V2_ROOT:-}"
	local v2_data="${AIDEVOPS_OPENCODE_V2_DATA_HOME:-}"
	if [[ -z "$v2_data" ]]; then
		if [[ -z "$v2_root" && -n "${HOME:-}" ]]; then
			v2_root="${HOME}/.aidevops/runtimes/opencode-v2"
		fi
		[[ -n "$v2_root" ]] || return 0
		v2_data="${v2_root}/data"
	fi
	local v2_dir="${v2_data}/opencode"
	local v2_db="${v2_dir}/opencode.db"
	[[ -f "$v2_db" && ! -L "$v2_db" && ! -L "$v2_dir" && ! -L "$v2_data" ]] || return 0
	printf '%s' "$v2_db"
	return 0
}

opencode_db_inventory() {
	local selected_db="$1"
	local work_base="${AIDEVOPS_WORK_DIR:-}"
	local workspace_base="${AIDEVOPS_WORKSPACE:-}"
	local interactive_root="${OPENCODE_INTERACTIVE_ROOT:-}"
	local server_root="${OPENCODE_SERVER_ROOT:-}"
	if [[ -z "$work_base" ]]; then
		if [[ -z "$workspace_base" && -n "${HOME:-}" ]]; then
			workspace_base="${HOME}/.aidevops/.agent-workspace"
		fi
		[[ -n "$workspace_base" ]] && work_base="${workspace_base}/work"
	fi
	if [[ -z "$interactive_root" && -n "$work_base" ]]; then
		interactive_root="${work_base}/opencode-interactive"
	fi
	if [[ -z "$server_root" ]]; then
		if [[ -n "${OPENCODE_INTERACTIVE_ROOT:-}" ]]; then
			# Keep isolated interactive-root callers scoped to their sibling work dir
			# even when AIDEVOPS_WORKSPACE is exported, unless OPENCODE_SERVER_ROOT is set.
			local interactive_parent=""
			interactive_parent=$(_opencode_db_inventory_parent_dir "$OPENCODE_INTERACTIVE_ROOT")
			server_root="${interactive_parent%/}/opencode-server"
		elif [[ -n "$work_base" ]]; then
			server_root="${work_base}/opencode-server"
		fi
	fi
	local -a _OPENCODE_DB_INV_EMITTED=()
	if [[ -n "$selected_db" && -f "$selected_db" ]]; then
		_opencode_db_inventory_emit_unique "$selected_db"
	fi
	_opencode_db_inventory_scan_root "$interactive_root"
	_opencode_db_inventory_scan_root "$server_root"
	# Include isolated OpenCode 2 database once V2 archiving is supported,
	# while preserving test isolation when OPENCODE_INTERACTIVE_ROOT is set
	# without explicit V2 path overrides.
	if [[ -z "${OPENCODE_INTERACTIVE_ROOT:-}" || -n "${AIDEVOPS_OPENCODE_V2_ROOT:-}${AIDEVOPS_OPENCODE_V2_DATA_HOME:-}" ]]; then
		local v2_db=""
		v2_db=$(opencode_db_v2_path)
		[[ -z "$v2_db" ]] || _opencode_db_inventory_emit_unique "$v2_db"
	fi
	return 0
}
