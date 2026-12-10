#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# =============================================================================
# capability-rederivation-check.sh — Host-fact re-derivation validator (GH#41327)
#
# Detects shell scripts under .agents/scripts/** that re-derive host facts owned
# by .agents/scripts/platform-detect.sh outside the documented allowlist
# (.agents/configs/capability-rederivation-allowlist.conf):
#   1. scheduler-uname-rederivation: uname mixed with scheduler backend checks
#   2. scheduler-systemctl-status-probe: unstable `systemctl --user status` probes
#   3. scheduler-command-v-systemctl: raw `command -v systemctl` backend selection
#      without the shared `aidevops_systemd_host` / `aidevops_use_systemd` gate
#   4. nix-store-rederivation: direct `/nix/store/` binary ownership checks
#      instead of `platform-detect.sh::aidevops_host_fact_is_nix_managed`
#
# Usage:
#   .agents/scripts/capability-rederivation-check.sh [OPTIONS] [FILES...]
#
# Options:
#   --base <ref>         Scan .sh files changed since git ref
#   --scan-files         Treat remaining args as an explicit file list
#   --allowlist <path>   Override allowlist file path
#   --dry-run            Report violations; always exit 0
#   --no-exit-code       Advisory mode (alias for --dry-run)
#   --summary            Print only the summary line
#   --help               Show this help
#
# Exit codes:
#   0 — no violations (or --dry-run / --no-exit-code)
#   1 — violations found
#   2 — invocation or environment error
# =============================================================================

set -euo pipefail

_CRC_SELF_DIR="${BASH_SOURCE[0]%/*}"
[[ "$_CRC_SELF_DIR" == "${BASH_SOURCE[0]}" ]] && _CRC_SELF_DIR="."
_CRC_DEFAULT_ALLOWLIST="${_CRC_SELF_DIR}/../configs/capability-rederivation-allowlist.conf"

if [[ -t 1 ]]; then
	_CRC_RED=$'\033[0;31m'
	_CRC_GREEN=$'\033[0;32m'
	_CRC_BLUE=$'\033[0;34m'
	_CRC_NC=$'\033[0m'
else
	_CRC_RED=''
	_CRC_GREEN=''
	_CRC_BLUE=''
	_CRC_NC=''
fi
readonly _CRC_RED _CRC_GREEN _CRC_BLUE _CRC_NC

_crc_info() {
	local msg="$1"
	printf '%b[capability-rederivation]%b %s\n' "${_CRC_BLUE}" "${_CRC_NC}" "${msg}"
	return 0
}

_crc_violation() {
	local file_line="$1"
	local rule="$2"
	local snippet="$3"
	printf '%b%s%b [%s]: %s\n' "${_CRC_RED}" "${file_line}" "${_CRC_NC}" "${rule}" "${snippet}"
	return 0
}

_crc_ok() {
	local msg="$1"
	printf '%b[capability-rederivation]%b %s\n' "${_CRC_GREEN}" "${_CRC_NC}" "${msg}"
	return 0
}

usage() {
	sed -n '5,31p' "$0" | sed 's/^# \{0,1\}//'
	return 0
}

BASE_REF=""
NO_EXIT_CODE=0
SUMMARY_ONLY=0
SCAN_FILES_MODE=0
ALLOWLIST_FILE="$_CRC_DEFAULT_ALLOWLIST"
TARGET_FILES=()
ALLOWLIST_ENTRIES=()

_parse_args() {
	while [[ $# -gt 0 ]]; do
		local arg="$1"
		shift
		case "$arg" in
		--base)
			[[ $# -gt 0 ]] || {
				printf 'Missing argument for --base\n' >&2
				exit 2
			}
			local base_val="$1"
			BASE_REF="$base_val"
			shift
			;;
		--allowlist)
			[[ $# -gt 0 ]] || {
				printf 'Missing argument for --allowlist\n' >&2
				exit 2
			}
			local allowlist_val="$1"
			ALLOWLIST_FILE="$allowlist_val"
			shift
			;;
		--dry-run | --no-exit-code)
			NO_EXIT_CODE=1
			;;
		--summary)
			SUMMARY_ONLY=1
			;;
		--scan-files)
			SCAN_FILES_MODE=1
			while [[ $# -gt 0 ]]; do
				local sf="$1"
				TARGET_FILES+=("$sf")
				shift
			done
			;;
		--help | -h)
			usage
			exit 0
			;;
		--)
			while [[ $# -gt 0 ]]; do
				local rest="$1"
				TARGET_FILES+=("$rest")
				shift
			done
			;;
		-*)
			printf 'Unknown option: %s\n' "$arg" >&2
			usage >&2
			exit 2
			;;
		*)
			TARGET_FILES+=("$arg")
			;;
		esac
	done
	return 0
}

_load_allowlist() {
	[[ -r "$ALLOWLIST_FILE" ]] || return 0
	local line entry
	while IFS= read -r line || [[ -n "$line" ]]; do
		[[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
		entry="${line%%|*}"
		entry="${entry#"${entry%%[![:space:]]*}"}"
		entry="${entry%"${entry##*[![:space:]]}"}"
		[[ -n "$entry" ]] && ALLOWLIST_ENTRIES+=("${entry#./}")
	done <"$ALLOWLIST_FILE"
	return 0
}

_is_allowlisted() {
	local file="$1"
	local normalised="${file#./}"
	case "$normalised" in
	*/tests/* | tests/*) return 0 ;;
	esac
	local entry
	if [[ ${#ALLOWLIST_ENTRIES[@]} -gt 0 ]]; then
		for entry in "${ALLOWLIST_ENTRIES[@]}"; do
			if [[ "$normalised" == "$entry" || "$normalised" == */"$entry" ]]; then
				return 0
			fi
		done
	fi
	return 1
}

_is_diagnostic_line() {
	local trimmed="$1"
	case "$trimmed" in
	\#* | \>* | -\ \`* | \*\ \`* | -\\\`* | -\ \\\`* | echo\ * | printf\ * | print_info\ * | print_warning\ * | print_error\ * | print_success\ * | log_info\ * | log_warn\ * | log_error\ *)
		return 0
		;;
	esac
	return 1
}

_scan_file() {
	local file="$1"
	[[ -r "$file" ]] || return 0
	if _is_allowlisted "$file"; then
		return 0
	fi
	local matches=""
	matches=$(grep -nE 'uname|systemctl|/nix/store' "$file" 2>/dev/null || true)
	[[ -n "$matches" ]] || return 0

	local re_uname='uname([[:space:]]+-s)?([^[:alnum:]_]|$)'
	local re_sched='AIDEVOPS_SCHEDULER|launchd|systemd|cron'
	local re_systemctl_status='systemctl[[:space:]]+--user[[:space:]]+status'
	local re_quoted_systemctl_status='["'\''`][^"'\''`]*systemctl[[:space:]]+--user[[:space:]]+status'
	local re_cmd_systemctl='command[[:space:]]+-v[[:space:]]+systemctl'
	local re_cmd_systemctl_ctx='AIDEVOPS_SCHEDULER|backend|launchd|cron'
	local re_systemd_gate='aidevops_systemd_host|aidevops_use_systemd|_systemd_host_available'
	local re_nix_store='/nix/store/'

	local match="" lineno="" line="" trimmed=""
	while IFS= read -r match || [[ -n "$match" ]]; do
		[[ -n "$match" ]] || continue
		lineno="${match%%:*}"
		line="${match#*:}"
		trimmed="${line#"${line%%[![:space:]]*}"}"
		[[ -n "$trimmed" ]] || continue
		_is_diagnostic_line "$trimmed" && continue

		# Rule 1: uname combined with scheduler backend/override decision
		if [[ "$trimmed" =~ $re_uname ]] && [[ "$trimmed" =~ $re_sched ]]; then
			violations_found=$((violations_found + 1))
			if [[ "$SUMMARY_ONLY" -eq 0 ]]; then
				_crc_violation "${file}:${lineno}" "scheduler-uname-rederivation" "$trimmed"
			fi
			continue
		fi

		# Rule 2: unstable `systemctl --user status` used as executable check
		if [[ "$trimmed" =~ $re_systemctl_status ]] && ! [[ "$trimmed" =~ $re_quoted_systemctl_status ]]; then
			violations_found=$((violations_found + 1))
			if [[ "$SUMMARY_ONLY" -eq 0 ]]; then
				_crc_violation "${file}:${lineno}" "scheduler-systemctl-status-probe" "$trimmed"
			fi
			continue
		fi

		# Rule 3: raw `command -v systemctl` used as a scheduler-backend selector
		# without the shared aidevops_systemd_host / aidevops_use_systemd gate.
		if [[ "$trimmed" =~ $re_cmd_systemctl ]] &&
			[[ "$trimmed" =~ $re_cmd_systemctl_ctx ]] &&
			! [[ "$trimmed" =~ $re_systemd_gate ]]; then
			violations_found=$((violations_found + 1))
			if [[ "$SUMMARY_ONLY" -eq 0 ]]; then
				_crc_violation "${file}:${lineno}" "scheduler-command-v-systemctl" "$trimmed"
			fi
			continue
		fi

		# Rule 4: direct /nix/store/ path check outside platform-detect.sh
		if [[ "$trimmed" =~ $re_nix_store ]]; then
			violations_found=$((violations_found + 1))
			if [[ "$SUMMARY_ONLY" -eq 0 ]]; then
				_crc_violation "${file}:${lineno}" "nix-store-rederivation" "$trimmed"
			fi
		fi
	done <<<"$matches"
	return 0
}

main() {
	_parse_args "$@"
	_load_allowlist

	if [[ ${#TARGET_FILES[@]} -eq 0 && -n "$BASE_REF" ]]; then
		local f=""
		while IFS= read -r f; do
			[[ -n "$f" ]] && TARGET_FILES+=("$f")
		done < <(git diff --name-only --diff-filter=ACMR "${BASE_REF}...HEAD" -- \
			'.agents/scripts/*.sh' 2>/dev/null || true)
	elif [[ ${#TARGET_FILES[@]} -eq 0 && "$SCAN_FILES_MODE" -eq 0 ]]; then
		local f=""
		while IFS= read -r f; do
			[[ -n "$f" ]] && TARGET_FILES+=("$f")
		done < <(git ls-files -- '.agents/scripts/*.sh' 2>/dev/null || true)
	fi

	if [[ ${#TARGET_FILES[@]} -eq 0 ]]; then
		[[ "$SUMMARY_ONLY" -eq 0 ]] && _crc_ok "no .agents/scripts/ shell files to scan"
		exit 0
	fi

	violations_found=0
	local target=""
	for target in "${TARGET_FILES[@]}"; do
		_scan_file "$target"
	done

	if [[ "$violations_found" -eq 0 ]]; then
		_crc_ok "0 host-fact re-derivation violations across ${#TARGET_FILES[@]} file(s)"
		exit 0
	fi

	_crc_info "found ${violations_found} host-fact re-derivation violation(s) — route scheduler/host decisions through .agents/scripts/platform-detect.sh (GH#41327)"
	if [[ "$NO_EXIT_CODE" -eq 1 ]]; then
		exit 0
	fi
	exit 1
}

main "$@"
