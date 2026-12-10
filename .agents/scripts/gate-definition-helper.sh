#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# =============================================================================
# gate-definition-helper.sh — Shared gate-definition loader and runner (GH#41328)
#
# Reads .agents/configs/gate-definitions.conf so PR CI, release preflight,
# pre-commit, and monitoring consume one severity, minimum version, and scope
# contract per check.
#
# Library usage:
#   source .agents/scripts/gate-definition-helper.sh
#   gate_def_load
#   severity=$(gate_def_shellcheck_severity release-preflight)
#   gate_def_check_tool_version shellcheck
#
# CLI usage:
#   gate-definition-helper.sh get <KEY>
#   gate-definition-helper.sh shellcheck-severity <release-preflight|pr-warning|pr-error|pre-commit|monitoring>
#   gate-definition-helper.sh check-version <shellcheck|node|python3> [--strict]
# =============================================================================

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
	set -euo pipefail
fi

_GDH_SELF_DIR="${BASH_SOURCE[0]%/*}"
[[ "$_GDH_SELF_DIR" == "${BASH_SOURCE[0]}" ]] && _GDH_SELF_DIR="."
_GDH_DEFAULT_CONF="${_GDH_SELF_DIR}/../configs/gate-definitions.conf"

gate_def_load() {
	local conf_path="${1:-${AIDEVOPS_GATE_DEFINITIONS_CONF:-$_GDH_DEFAULT_CONF}}"
	if [[ ! -r "$conf_path" ]]; then
		printf '[gate-definition] ERROR: gate definitions file not readable: %s\n' "$conf_path" >&2
		return 1
	fi
	# shellcheck source=../configs/gate-definitions.conf
	# shellcheck disable=SC1090
	source "$conf_path"
	return 0
}

# Compare dotted numeric versions (returns 0 when actual >= minimum).
# Portable across Bash 3.2, macOS BSD tools, and Linux GNU tools.
gate_def_version_ge() {
	local actual="$1"
	local minimum="$2"
	local a_maj=0 a_min=0 a_pat=0 m_maj=0 m_min=0 m_pat=0
	IFS='.' read -r a_maj a_min a_pat _ <<<"${actual#v}"
	IFS='.' read -r m_maj m_min m_pat _ <<<"${minimum#v}"
	a_maj="${a_maj%%[!0-9]*}"
	a_min="${a_min%%[!0-9]*}"
	a_pat="${a_pat%%[!0-9]*}"
	m_maj="${m_maj%%[!0-9]*}"
	m_min="${m_min%%[!0-9]*}"
	m_pat="${m_pat%%[!0-9]*}"
	a_maj="${a_maj:-0}"
	a_min="${a_min:-0}"
	a_pat="${a_pat:-0}"
	m_maj="${m_maj:-0}"
	m_min="${m_min:-0}"
	m_pat="${m_pat:-0}"
	if ((a_maj != m_maj)); then
		((a_maj > m_maj))
		return $?
	fi
	if ((a_min != m_min)); then
		((a_min > m_min))
		return $?
	fi
	((a_pat >= m_pat))
	return $?
}

gate_def_shellcheck_severity() {
	local profile="${1:-release-preflight}"
	if [[ -z "${GATE_SHELLCHECK_RELEASE_SEVERITY:-}" ]]; then
		gate_def_load || return 1
	fi
	case "$profile" in
	release-preflight | pr-warning | pre-commit)
		printf '%s\n' "${GATE_SHELLCHECK_RELEASE_SEVERITY}"
		;;
	pr-error | monitoring)
		printf '%s\n' "${GATE_SHELLCHECK_FULL_SEVERITY}"
		;;
	*)
		printf '[gate-definition] ERROR: unknown ShellCheck profile: %s\n' "$profile" >&2
		return 1
		;;
	esac
	return 0
}

gate_def_tool_version() {
	local tool="$1"
	local raw=""
	case "$tool" in
	shellcheck)
		raw=$(shellcheck --version 2>&1 || true)
		printf '%s\n' "$raw" | sed -n 's/^version: //p' | awk 'NR==1 {print}'
		;;
	node)
		raw=$(node --version 2>/dev/null || true)
		printf '%s\n' "$raw" | awk 'NR==1 {sub(/^v/, ""); print}'
		;;
	python3)
		raw=$(python3 --version 2>&1 || true)
		printf '%s\n' "$raw" | awk 'NR==1 {print $2}'
		;;
	*)
		printf '[gate-definition] ERROR: unknown tool: %s\n' "$tool" >&2
		return 1
		;;
	esac
	return 0
}

gate_def_min_version() {
	local tool="$1"
	if [[ -z "${GATE_SHELLCHECK_MIN_VERSION:-}" ]]; then
		gate_def_load || return 1
	fi
	case "$tool" in
	shellcheck) printf '%s\n' "${GATE_SHELLCHECK_MIN_VERSION}" ;;
	node) printf '%s\n' "${GATE_NODE_MIN_VERSION}" ;;
	python3) printf '%s\n' "${GATE_PYTHON_MIN_VERSION}" ;;
	*)
		printf '[gate-definition] ERROR: no minimum version declared for tool: %s\n' "$tool" >&2
		return 1
		;;
	esac
	return 0
}

# Verify a declared toolchain requirement (prints diagnostic on missing/older).
# Default mode is advisory (returns 0 unless --strict is passed); missing tool
# always returns 1 when --strict is passed and prints a named requirement notice.
gate_def_check_tool_version() {
	local tool="$1"
	local mode="${2:-advisory}"
	local strict_flag="--strict"
	local min_ver="" actual=""
	min_ver=$(gate_def_min_version "$tool") || return 1
	if ! command -v "$tool" >/dev/null 2>&1; then
		printf '[gate-definition] %s not installed (declared requirement: %s>=%s)\n' "$tool" "$tool" "$min_ver" >&2
		[[ "$mode" == "$strict_flag" ]] && return 1
		return 0
	fi
	actual=$(gate_def_tool_version "$tool" || true)
	if [[ -z "$actual" ]]; then
		printf '[gate-definition] unable to parse %s version (declared requirement: %s>=%s)\n' "$tool" "$tool" "$min_ver" >&2
		[[ "$mode" == "$strict_flag" ]] && return 1
		return 0
	fi
	if ! gate_def_version_ge "$actual" "$min_ver"; then
		printf '[gate-definition] version drift: local %s %s < declared minimum %s\n' "$tool" "$actual" "$min_ver" >&2
		[[ "$mode" == "$strict_flag" ]] && return 1
		return 0
	fi
	return 0
}

# Auto-load defaults when sourced so callers have GATE_* variables immediately.
gate_def_load || true

_gdh_main() {
	local cmd="${1:-}"
	shift || true
	case "$cmd" in
	get)
		local key="${1:-}"
		if [[ -z "$key" ]]; then
			printf '[gate-definition] ERROR: key required for get\n' >&2
			return 2
		fi
		gate_def_load || return 1
		case "$key" in
		GATE_SHELLCHECK_CHECK) printf '%s\n' "$GATE_SHELLCHECK_CHECK" ;;
		GATE_SHELLCHECK_RELEASE_SEVERITY) printf '%s\n' "$GATE_SHELLCHECK_RELEASE_SEVERITY" ;;
		GATE_SHELLCHECK_FULL_SEVERITY) printf '%s\n' "$GATE_SHELLCHECK_FULL_SEVERITY" ;;
		GATE_SHELLCHECK_MIN_VERSION) printf '%s\n' "$GATE_SHELLCHECK_MIN_VERSION" ;;
		GATE_SHELLCHECK_PINNED_VERSION) printf '%s\n' "$GATE_SHELLCHECK_PINNED_VERSION" ;;
		GATE_SHELLCHECK_LINUX_X64_SHA256) printf '%s\n' "$GATE_SHELLCHECK_LINUX_X64_SHA256" ;;
		GATE_SHELLCHECK_RELEASE_SCOPE) printf '%s\n' "$GATE_SHELLCHECK_RELEASE_SCOPE" ;;
		GATE_SHELLCHECK_PR_SCOPE) printf '%s\n' "$GATE_SHELLCHECK_PR_SCOPE" ;;
		GATE_NODE_MIN_VERSION) printf '%s\n' "$GATE_NODE_MIN_VERSION" ;;
		GATE_PYTHON_MIN_VERSION) printf '%s\n' "$GATE_PYTHON_MIN_VERSION" ;;
		*)
			printf '[gate-definition] ERROR: unknown key: %s\n' "$key" >&2
			return 1
			;;
		esac
		;;
	shellcheck-severity)
		local profile="${1:-release-preflight}"
		gate_def_shellcheck_severity "$profile"
		return $?
		;;
	check-version)
		local tool="${1:-}"
		local flag="${2:-advisory}"
		if [[ -z "$tool" ]]; then
			printf '[gate-definition] ERROR: tool required for check-version\n' >&2
			return 2
		fi
		gate_def_check_tool_version "$tool" "$flag"
		return $?
		;;
	--help | -h | "")
		sed -n '5,22p' "$0" | sed -E 's/^# ?//'
		;;
	*)
		printf '[gate-definition] ERROR: unknown command: %s\n' "$cmd" >&2
		return 2
		;;
	esac
	return 0
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
	_gdh_main "$@" || exit $?
fi
