#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# Fixed-depth inventory only: never walk arbitrary project trees or symlinks.

_opencode_db_inventory_scan_root() {
	local selected_db="$1"
	local root="$2"
	local db
	[[ -n "$root" && -d "$root" && ! -L "$root" ]] || return 0
	for db in "$root"/*/opencode/opencode.db; do
		[[ -f "$db" && ! -L "$db" && ! -L "${db%/*}" && ! -L "${db%/opencode/opencode.db}" ]] || continue
		[[ -n "$selected_db" && "$db" -ef "$selected_db" ]] && continue
		printf '%s\0' "$db"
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
	local workspace_base="${AIDEVOPS_WORKSPACE:-}"
	local interactive_root="${OPENCODE_INTERACTIVE_ROOT:-}"
	local server_root="${OPENCODE_SERVER_ROOT:-}"
	if [[ -z "$workspace_base" && -n "${HOME:-}" ]]; then
		workspace_base="${HOME}/.aidevops/.agent-workspace"
	fi
	if [[ -z "$interactive_root" && -n "$workspace_base" ]]; then
		interactive_root="${workspace_base}/work/opencode-interactive"
	fi
	if [[ -z "$server_root" ]]; then
		if [[ -n "${OPENCODE_INTERACTIVE_ROOT:-}" && -z "${AIDEVOPS_WORKSPACE:-}" ]]; then
			# Keep isolated interactive-root callers scoped to their sibling work dir
			# rather than leaking the host's live opencode-server shards.
			server_root="${OPENCODE_INTERACTIVE_ROOT%/*}/opencode-server"
		elif [[ -n "$workspace_base" ]]; then
			server_root="${workspace_base}/work/opencode-server"
		fi
	fi
	[[ ! -f "$selected_db" ]] || printf '%s\0' "$selected_db"
	_opencode_db_inventory_scan_root "$selected_db" "$interactive_root"
	_opencode_db_inventory_scan_root "$selected_db" "$server_root"
	return 0
}
