#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# Check or repair command registrations only, even after an interrupted update.
set -euo pipefail

readonly _CMD_REG_VERIFY="verify"

_registration_matches() (
	local root="$1" runtime="$2" cmd_dir="$3"
	python3 "$root/scripts/lib/command_registration.py" "$root" "$runtime" "$cmd_dir" "$_HARDCODED_COMMAND_NAMES" || return 1
	[[ "$runtime" != "antigravity" ]] || return 0
	# Inline commands have no markdown source; compare their actual renderer too.
	local expected="" file=""
	expected=$(mktemp -d) || return 1
	trap 'rm -rf "$expected"' EXIT
	_generate_hardcoded_commands "$runtime" "$expected" || return 1
	for file in "$expected"/*.md; do
		[[ -f "$file" ]] || continue
		if ! cmp -s "$file" "$cmd_dir/${file##*/}"; then
			printf 'Incomplete %s inline command: %s\n' "$runtime" "${file##*/}"
			return 1
		fi
	done
	return 0
)

_check_standalone_codex_orphans() {
	local root="$1" scripts="$2" mode="$3"
	[[ -d "$HOME/.agents/skills" && "$(rt_feature_commands codex)" == "yes" ]] || return 0
	if python3 "$root/scripts/lib/command_registration.py" "$root" "codex-orphans" "" "$_HARDCODED_COMMAND_NAMES"; then
		return 0
	fi
	printf 'Orphaned workflow skills found in %s (active source: %s)\n' "$HOME/.agents/skills" "$root"
	if [[ "$mode" == "$_CMD_REG_VERIFY" ]]; then
		return 1
	fi
	python3 "$scripts/codex-setup.py" prune-orphans --agents "$root" || return 1
	python3 "$root/scripts/lib/command_registration.py" "$root" "codex-orphans" "" "$_HARDCODED_COMMAND_NAMES" || return 1
	return 0
}

main() {
	local mode="${1:-$_CMD_REG_VERIFY}"
	case "$mode" in
	verify | reconcile) ;;
	*)
		printf 'Usage: command-registration-helper.sh [verify|reconcile]\n' >&2
		return 1
		;;
	esac
	# Never use a caller's old process pin or checkout as registration source.
	local active="$HOME/.aidevops/agents" root="" runtime="" cmd_dir="" failed=0 codex_checked=0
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
		[[ "$runtime" != "codex" ]] || codex_checked=1
		cmd_dir=$(rt_command_dir "$runtime") || return 1
		if _registration_matches "$root" "$runtime" "$cmd_dir"; then
			continue
		fi
		printf 'Command registrations incomplete for %s (active source: %s)\n' "$runtime" "$root"
		if [[ "$mode" == "$_CMD_REG_VERIFY" ]]; then
			failed=1
			continue
		fi
		# Only the command adapter runs: no setup, services, project sync or release.
		case "$runtime" in
		antigravity)
			python3 "$scripts/antigravity-setup.py" skills --agents "$root" || return 1
			;;
		*) AIDEVOPS_AGENTS_DIR="$root" bash "$scripts/generate-runtime-config.sh" commands --runtime "$runtime" --force || return 1 ;;
		esac
		_registration_matches "$root" "$runtime" "$cmd_dir" || return 1
	done < <(rt_detect_installed || true)
	if [[ "$codex_checked" -eq 0 ]]; then
		if ! _check_standalone_codex_orphans "$root" "$scripts" "$mode"; then
			if [[ "$mode" == "$_CMD_REG_VERIFY" ]]; then
				failed=1
			else
				return 1
			fi
		fi
	fi
	# A concurrent activation must not receive a false success for the old source.
	[[ "$(cd "$active" && pwd -P)" == "$root" ]] || {
		printf 'Active runtime changed during command reconciliation; retry the command-only repair\n' >&2
		return 1
	}
	return "$failed"
}

main "$@"
