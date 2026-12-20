#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# Sourced by the Hostinger SSH callers after shared-constants.sh.
# Send the fixed gate as PHP stdin, never interpolate the caller's WP arguments.
wp_db_start_command() {
	local remote_command="$1"
	local source_file="${SCRIPT_DIR}/wp-db-pace.php"
	local payload
	payload=$(<"$source_file") || return 1
	[[ "$payload" == '<?php'* ]] || return 1
	printf "php <<'AIDEVOPS_DB_GATE' || exit 1\n%s\naidevops_db_start();\nAIDEVOPS_DB_GATE\n%s" "$payload" "$remote_command"
	return 0
}
