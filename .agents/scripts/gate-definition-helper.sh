#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# gate-definition-helper.sh — reader for .agents/configs/gate-definitions.conf
# (t19516, GH#41328). One definition per gate, consumed by every enforcement
# point so PR CI, release preflight, pre-commit and monitoring cannot drift.
#
# Usage:
#   gate-definition-helper.sh get <gate> <field>   print one field value
#   gate-definition-helper.sh points <gate>        list enforcement-point paths
#   gate-definition-helper.sh require <gate>       fail naming a missing runtime tool
#   gate-definition-helper.sh list <record-type>   raw records: gate|point|exempt|deferred
#
# Override the definition file with AIDEVOPS_GATE_DEFINITIONS (tests only).
#
# Exit codes: 0 ok | 1 unknown gate/field or missing runtime | 2 usage/definition error

set -uo pipefail

_gdh_conf() {
	if [[ -n "${AIDEVOPS_GATE_DEFINITIONS:-}" ]]; then
		printf '%s' "$AIDEVOPS_GATE_DEFINITIONS"
		return 0
	fi
	local here=""
	here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || return 1
	printf '%s' "${here}/../configs/gate-definitions.conf"
	return 0
}

# Print records of one type as `field2|field3|...` (type column dropped).
_gdh_records() {
	local type="$1"
	local conf="$2"
	awk -F'|' -v type="$type" '
		/^[[:space:]]*#/ || /^[[:space:]]*$/ { next }
		$1 == type { sub(/^[^|]*\|/, ""); print }
	' "$conf"
	return 0
}

_gdh_usage() {
	printf 'Usage: %s get <gate> <field> | points <gate> | require <gate> | list <type>\n' "${0##*/}" >&2
	return 0
}

_gdh_get() {
	local conf="$1"
	local gate="$2"
	local field="$3"
	local value=""
	value=$(_gdh_records gate "$conf" | awk -F'|' -v g="$gate" -v f="$field" '
		$1 == g && $2 == f { sub(/^[^|]*\|[^|]*\|/, ""); print; exit }
	')
	if [[ -z "$value" ]]; then
		printf 'gate-definition-helper: ERROR: gate %s has no field %s in %s\n' "$gate" "$field" "$conf" >&2
		return 1
	fi
	printf '%s\n' "$value"
	return 0
}

_gdh_points() {
	local conf="$1"
	local gate="$2"
	local out=""
	out=$(_gdh_records point "$conf" | awk -F'|' -v g="$gate" '$1 == g { print $2 }')
	if [[ -z "$out" ]]; then
		printf 'gate-definition-helper: ERROR: gate %s has no enforcement points in %s\n' "$gate" "$conf" >&2
		return 1
	fi
	printf '%s\n' "$out"
	return 0
}

# A gate declares the host tools it needs; a missing tool fails loudly with the
# gate and tool named rather than silently skipping (GH#41287, GH#41261).
_gdh_require() {
	local conf="$1"
	local gate="$2"
	local runtime="" tool="" status=0
	runtime=$(_gdh_get "$conf" "$gate" runtime) || return 1
	for tool in $runtime; do
		if ! command -v "$tool" >/dev/null 2>&1; then
			printf 'gate-definition-helper: ERROR: gate %s requires %s on PATH (not found)\n' "$gate" "$tool" >&2
			status=1
		fi
	done
	return "$status"
}

main() {
	local argc=$#
	local cmd="${1:-}"
	local arg_a="${2:-}"
	local arg_b="${3:-}"
	local conf="" rc=0
	conf=$(_gdh_conf) || return 2
	if [[ ! -r "$conf" ]]; then
		printf 'gate-definition-helper: ERROR: gate definitions not readable: %s\n' "$conf" >&2
		return 2
	fi
	case "$cmd" in
	get)
		[[ "$argc" -eq 3 ]] || {
			_gdh_usage
			return 2
		}
		_gdh_get "$conf" "$arg_a" "$arg_b" || rc=$?
		;;
	points)
		[[ "$argc" -eq 2 ]] || {
			_gdh_usage
			return 2
		}
		_gdh_points "$conf" "$arg_a" || rc=$?
		;;
	require)
		[[ "$argc" -eq 2 ]] || {
			_gdh_usage
			return 2
		}
		_gdh_require "$conf" "$arg_a" || rc=$?
		;;
	list)
		[[ "$argc" -eq 2 ]] || {
			_gdh_usage
			return 2
		}
		_gdh_records "$arg_a" "$conf"
		;;
	*)
		_gdh_usage
		return 2
		;;
	esac
	return "$rc"
}

main "$@"
exit $?
