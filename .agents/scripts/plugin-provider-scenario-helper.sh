#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# Run scripted fake-provider scenarios against a real `opencode serve` that loads
# a worktree or the deployed aidevops plugin (GH#41012). Bash 3.2 entry point;
# lib/plugin-provider-scenario.mjs owns the fake provider, isolation, report and
# process-group cleanup. Requires node >= 20 and opencode. Run with --help.
set -euo pipefail

main() {
	local script_dir
	script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
	local runner="${script_dir}/lib/plugin-provider-scenario.mjs"
	if ! command -v node >/dev/null 2>&1; then
		printf 'plugin-provider-scenario-helper.sh: node is required\n' >&2
		return 2
	fi
	if [[ ! -f "$runner" ]]; then
		printf 'plugin-provider-scenario-helper.sh: runner not found: %s\n' "$runner" >&2
		return 2
	fi
	exec node "$runner" "$@"
	return 0
}

main "$@"
