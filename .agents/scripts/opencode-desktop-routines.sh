#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# Read only: use Pulse's Markdown boundaries, not a second TODO parser.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
# shellcheck source=./pulse-routines.sh
source "${SCRIPT_DIR}/pulse-routines.sh"

desktop_list_routines() {
	local todo="$1" section="" line="" rc=0
	section=$(_routine_extract_section "$todo") || rc=$?
	[[ "$rc" -ne 2 ]] || return 0
	[[ "$rc" -eq 0 ]] || return 1
	while IFS= read -r line; do
		_routine_parse_line "$line" || continue
		_routine_targets_supervisor "$_RPL_RUN" && continue
		_routine_platform_owned "$_RPL_ID" "$_RPL_RUN" && continue
		[[ "$_RPL_REPEAT" != *$'\t'* && "$_RPL_TIMEZONE" != *$'\t'* ]] || continue
		printf '%s\t%s\t%s\n' "$_RPL_ID" "$_RPL_REPEAT" "$_RPL_TIMEZONE"
	done <<<"$section"
	return 0
}

desktop_list_routines "$@"
