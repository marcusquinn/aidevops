#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# Check or repair command registrations only, even after an interrupted update.
set -euo pipefail

main() {
	local mode="${1:-verify}"
	case "$mode" in
	verify | reconcile) ;;
	*) printf 'Usage: command-registration-helper.sh [verify|reconcile]\n' >&2; return 1 ;;
	esac
	# Never use a caller's old process pin or checkout as registration source.
	local active="$HOME/.aidevops/agents" root="" runtime="" cmd_dir="" failed=0
	root=$(cd "$active" && pwd -P) || return 1
	local scripts="$root/scripts"
	# Load the registry belonging to the active bundle, not this script's bundle.
	# shellcheck source=runtime-registry.sh
	source "$scripts/runtime-registry.sh"
	# Share alias exclusions with the generator instead of duplicating its list.
	# shellcheck source=generate-runtime-config-commands.sh
	source "$scripts/generate-runtime-config-commands.sh"
	while IFS= read -r runtime; do
		[[ "$(rt_feature_commands "$runtime")" == "yes" ]] || continue
		case "$runtime" in
		opencode | claude-code | codex | antigravity) ;;
		*) continue ;;
		esac
		cmd_dir=$(rt_command_dir "$runtime") || return 1
		if python3 "$scripts/lib/command_registration.py" "$root" "$runtime" "$cmd_dir" "$_HARDCODED_COMMAND_NAMES"; then
			continue
		fi
		printf 'Command registrations incomplete for %s (active source: %s)\n' "$runtime" "$root"
		if [[ "$mode" == "verify" ]]; then
			failed=1
			continue
		fi
		# Only the command adapter runs: no setup, services, project sync or release.
		case "$runtime" in
		antigravity)
			python3 "$scripts/antigravity-setup.py" skills --agents "$root" || return 1
			;;
		*) AIDEVOPS_AGENTS_DIR="$root" bash "$scripts/generate-runtime-config.sh" commands --runtime "$runtime" --verify-parity || return 1 ;;
		esac
		python3 "$scripts/lib/command_registration.py" "$root" "$runtime" "$cmd_dir" "$_HARDCODED_COMMAND_NAMES" || return 1
	done < <(rt_detect_installed || true)
	# A concurrent activation must not receive a false success for the old source.
	[[ "$(cd "$active" && pwd -P)" == "$root" ]] || {
		printf 'Active runtime changed during command reconciliation; retry the command-only repair\n' >&2
		return 1
	}
	return "$failed"
}

main "$@"
