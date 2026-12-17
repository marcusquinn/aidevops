#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# Runner-local source refusal evidence. No network requests or GitHub writes.
# record <repo> <issue> <hostname> <429|403> [retry-after-seconds, default 86400]
# check <repo> <issue>: for state results (exit 0 or 1) prints exactly one line, so callers that
# cannot read $? can tell the state. Invalid arguments exit 2 without a state line.
#   0 = active: "runner_capability_unmet reason=source_cooldown until=<epoch>" (private-host-free)
#   1 = absent/expired: "runner_source_cooldown state=absent"

runner_source_cooldown() {
	local action="${1:-}" repo="${2:-}" issue="${3:-}"
	local host="${4:-}" status="${5:-}" duration="${6:-86400}" runner=""
	local script_dir="${BASH_SOURCE[0]%/*}"
	local rc=0
	# shellcheck source=./shared-runner-identity.sh
	source "${script_dir}/shared-runner-identity.sh"
	runner=$(runner_identity_key) || return 2
	python3 "${script_dir}/runner-source-cooldown.py" \
		"$action" "$repo" "$issue" "$runner" "$host" "$status" "$duration" || rc=$?
	[[ "$rc" -eq 0 ]] && return 0
	return "$rc"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
	runner_source_cooldown "$@"
	exit $?
fi
