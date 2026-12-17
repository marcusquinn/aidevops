#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# opencode-v2-parity-report.sh — render the GH#35902 OpenCode 2.x (V2)
# runtime-parity view from read-only probes instead of a hand-maintained
# checklist (GH#42421, split from GH#41327).
#
# Usage:
#   opencode-v2-parity-report.sh [render] [--dry-run] [--probe-results FILE]
#                                [--checked-at YYYY-MM-DDTHH:MM:SSZ] [--output FILE]
#   opencode-v2-parity-report.sh list-probes
#   opencode-v2-parity-report.sh help
#
# Probes are read-only: they parse OPENCODE_V2_CAPABILITIES from the V2 plugin,
# read the runtime-profile registry, ask the V2 binary for `--version`, and read
# platform-detect.sh host facts. Nothing is installed, written or reconfigured.
#
# --probe-results FILE reads structured probe output instead of running live
# probes. Format: one tab-separated row per probe, `#` comments allowed:
#   <probe-name> <TAB> <status> <TAB> <evidence> [<TAB> <checked-at>]
# Status is one of: pass | gap | absent | info.
#
# Every required probe (see `list-probes`) must produce a row. A probe that
# cannot run, a missing/duplicate/invalid row, or an unparsable source refuses
# with a named diagnostic on stderr and exit 3 instead of rendering a table that
# silently passes. Exit 2 is a usage error.
#
# --dry-run renders to stdout only; --output is ignored so no file is written.
# Without --dry-run, --output FILE writes the table atomically.
#
# Overrides (tests, alternate deployments):
#   OPENCODE_V2_PARITY_PLUGIN_FILE      V2 plugin (default: <agents>/plugins/opencode-aidevops/v2.mjs)
#   OPENCODE_V2_PARITY_PROFILES_FILE    profile registry (default: <agents>/configs/opencode-runtime-profiles.json)
#   OPENCODE_V2_PARITY_PLATFORM_DETECT  platform-detect.sh (default: <agents>/scripts/platform-detect.sh)
#   OPENCODE_V2_PARITY_BINARY           V2 binary (default: profiles.v2.binary)
#   OPENCODE_V2_PARITY_CHECKED_AT       default last-checked timestamp (UTC, ISO-8601 Z)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AGENTS_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

readonly PARITY_LOG_PREFIX='[opencode-v2-parity-report]'
readonly PARITY_EXIT_USAGE=2
readonly PARITY_EXIT_REFUSED=3
readonly PARITY_MARKER='<!-- aidevops:opencode-v2-parity-report:v1 -->'
readonly PARITY_TIMESTAMP_RE='^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$'
readonly PARITY_PROBE_NAME_RE='^[A-Za-z0-9][A-Za-z0-9_.:-]*$'
readonly PARITY_CAPABILITY_START_RE='^export const OPENCODE_V2_CAPABILITIES = Object\.freeze\(\{[[:space:]]*$'
readonly PARITY_CAPABILITY_END_RE='^\}\);[[:space:]]*$'
readonly PARITY_CAPABILITY_ENTRY_RE='^[[:space:]]*([A-Za-z0-9_]+):[[:space:]]*(true|false),?[[:space:]]*$'
readonly PARITY_CAPABILITY_SKIP_RE='^[[:space:]]*(//.*)?$'
readonly ST_PASS='pass'
readonly ST_GAP='gap'
readonly ST_ABSENT='absent'
readonly ST_INFO='info'
readonly PROBE_BINARY='binary:opencode2'

# Required probes, in render order. Capability gaps tracked by GH#35902 are
# required so that renaming or removing a flag refuses instead of dropping the
# row from the tracker unnoticed.
readonly PARITY_REQUIRED_PROBES='runtime-profile:default
runtime-profile:v2-pin
binary:opencode2
host:platform
host:scheduler_backend
capability:textCompletionHook
capability:compactionAutocontinue
capability:tuiToast'

PARITY_ROWS=""
PARITY_SOURCE_LABEL=""

_parity_refuse() {
	local code="$1"
	local detail="$2"
	printf '%s refused: %s: %s\n' "$PARITY_LOG_PREFIX" "$code" "$detail" >&2
	return 0
}

_parity_usage() {
	printf 'Usage: opencode-v2-parity-report.sh [render] [--dry-run] [--probe-results FILE]\n'
	printf '                                    [--checked-at YYYY-MM-DDTHH:MM:SSZ] [--output FILE]\n'
	printf '       opencode-v2-parity-report.sh list-probes\n'
	printf '       opencode-v2-parity-report.sh help\n'
	return 0
}

_parity_display_path() {
	local path="$1"
	if [[ "$path" == "$AGENTS_DIR/"* ]]; then
		printf '.agents/%s' "${path#"$AGENTS_DIR"/}"
	else
		printf '%s' "${path##*/}"
	fi
	return 0
}

# Append one probe row: name, status, evidence, checked-at.
_parity_add_row() {
	local name="$1"
	local status="$2"
	local evidence="$3"
	local checked_at="$4"
	PARITY_ROWS="${PARITY_ROWS}${name}"$'\t'"${status}"$'\t'"${evidence}"$'\t'"${checked_at}"$'\n'
	return 0
}

_parity_probe_capabilities() {
	local plugin_file="$1"
	local checked_at="$2"
	local display line line_no=0 in_block=0 found_end=0 entries=0
	display=$(_parity_display_path "$plugin_file")
	if [[ ! -f "$plugin_file" ]]; then
		_parity_refuse "probe_unavailable=capability" "V2 plugin source not found: $display"
		return 1
	fi
	while IFS= read -r line || [[ -n "$line" ]]; do
		line_no=$((line_no + 1))
		if [[ "$in_block" -eq 0 ]]; then
			[[ "$line" =~ $PARITY_CAPABILITY_START_RE ]] && in_block=1
			continue
		fi
		if [[ "$line" =~ $PARITY_CAPABILITY_END_RE ]]; then
			found_end=1
			break
		fi
		if [[ "$line" =~ $PARITY_CAPABILITY_ENTRY_RE ]]; then
			local flag="${BASH_REMATCH[1]}"
			local value="${BASH_REMATCH[2]}"
			local status="$ST_GAP"
			[[ "$value" == "true" ]] && status="$ST_PASS"
			_parity_add_row "capability:${flag}" "$status" \
				"OPENCODE_V2_CAPABILITIES.${flag}=${value} (${display}:${line_no})" "$checked_at"
			entries=$((entries + 1))
			continue
		fi
		[[ "$line" =~ $PARITY_CAPABILITY_SKIP_RE ]] && continue
		_parity_refuse "probe_unparsable=capability" "non-boolean capability entry at ${display}:${line_no}"
		return 1
	done <"$plugin_file"
	if [[ "$in_block" -eq 0 || "$found_end" -eq 0 || "$entries" -eq 0 ]]; then
		_parity_refuse "probe_unparsable=capability" "OPENCODE_V2_CAPABILITIES block missing or unterminated in ${display}"
		return 1
	fi
	return 0
}

_parity_profiles_query() {
	local profiles_file="$1"
	local filter="$2"
	jq -er "$filter" "$profiles_file" 2>/dev/null
	return $?
}

_parity_probe_profiles() {
	local profiles_file="$1"
	local checked_at="$2"
	local display default_profile pin_fields headless_pin tested last_date last_result status
	display=$(_parity_display_path "$profiles_file")
	if ! command -v jq >/dev/null 2>&1; then
		_parity_refuse "probe_unavailable=runtime-profile:default" "jq is required to read $display"
		return 1
	fi
	if [[ ! -f "$profiles_file" ]]; then
		_parity_refuse "probe_unavailable=runtime-profile:default" "runtime-profile registry not found: $display"
		return 1
	fi
	if ! default_profile=$(_parity_profiles_query "$profiles_file" '.default | strings'); then
		_parity_refuse "probe_unparsable=runtime-profile:default" "no string .default in $display"
		return 1
	fi
	_parity_add_row "runtime-profile:default" "$ST_INFO" "default=${default_profile} (${display})" "$checked_at"

	if ! pin_fields=$(_parity_profiles_query "$profiles_file" \
		'.profiles.v2 | [.headlessPin, .testedVersion, .lastCanaryDate, .lastCanaryResult] | map(strings) | select(length == 4) | @tsv'); then
		_parity_refuse "probe_unparsable=runtime-profile:v2-pin" "profiles.v2 lacks headlessPin/testedVersion/lastCanaryDate/lastCanaryResult in $display"
		return 1
	fi
	IFS=$'\t' read -r headless_pin tested last_date last_result <<<"$pin_fields"
	status="$ST_GAP"
	if [[ "$last_result" == "pass:${tested}" && "$tested" =~ ^2\.[0-9]+\.[0-9]+$ &&
		("$headless_pin" == "latest" || "$tested" == "$headless_pin") ]]; then
		status="$ST_PASS"
	fi
	_parity_add_row "runtime-profile:v2-pin" "$status" \
		"headlessPin=${headless_pin} testedVersion=${tested} lastCanary=${last_result} on ${last_date}" "$checked_at"
	return 0
}

_parity_probe_binary() {
	local profiles_file="$1"
	local checked_at="$2"
	local binary="${OPENCODE_V2_PARITY_BINARY:-}"
	local pin version_output="" version_line=""
	if [[ -z "$binary" ]]; then
		binary=$(_parity_profiles_query "$profiles_file" '.profiles.v2.binary | strings') || binary=""
	fi
	if [[ -z "$binary" ]]; then
		_parity_refuse "probe_unavailable=binary:opencode2" "profiles.v2.binary is not set"
		return 1
	fi
	pin=$(_parity_profiles_query "$profiles_file" '.profiles.v2.headlessPin | strings') || pin=""
	if ! command -v "$binary" >/dev/null 2>&1; then
		_parity_add_row "$PROBE_BINARY" "$ST_ABSENT" "${binary##*/} not found on PATH" "$checked_at"
		return 0
	fi
	# `--version` is the only invocation: it is read-only and bounded when
	# coreutils timeout is available.
	if command -v timeout >/dev/null 2>&1; then
		version_output=$(timeout 15 "$binary" --version 2>/dev/null) || version_output=""
	else
		version_output=$("$binary" --version 2>/dev/null) || version_output=""
	fi
	version_line="${version_output%%$'\n'*}"
	version_line="${version_line//$'\t'/ }"
	if [[ -z "$version_line" ]]; then
		_parity_refuse "probe_failed=binary:opencode2" "${binary##*/} --version produced no output"
		return 1
	fi
	local installed=""
	[[ "$version_line" =~ ([0-9]+\.[0-9]+\.[0-9]+) ]] && installed="${BASH_REMATCH[1]}"
	if [[ "$pin" == "latest" && "$installed" == 2.* ]]; then
		# This report is offline: do not compare semver with a dist-tag or claim freshness.
		_parity_add_row "$PROBE_BINARY" "$ST_INFO" "${binary##*/} --version=${version_line} (managed stable channel)" "$checked_at"
	elif [[ -n "$pin" && "$installed" == "$pin" ]]; then
		_parity_add_row "$PROBE_BINARY" "$ST_PASS" "${binary##*/} --version=${version_line} matches headlessPin=${pin}" "$checked_at"
	else
		_parity_add_row "$PROBE_BINARY" "$ST_GAP" "${binary##*/} --version=${version_line} differs from headlessPin=${pin:-unset}" "$checked_at"
	fi
	return 0
}

_parity_probe_host_facts() {
	local detect_file="$1"
	local checked_at="$2"
	local display facts platform scheduler
	display=$(_parity_display_path "$detect_file")
	if [[ ! -f "$detect_file" ]]; then
		_parity_refuse "probe_unavailable=host:platform" "platform-detect source not found: $display"
		return 1
	fi
	# Subshell keeps the sourced AIDEVOPS_* detection out of this process.
	if ! facts=$(
		# shellcheck source=/dev/null
		source "$detect_file" >/dev/null 2>&1 || exit 1
		printf '%s\t%s' "${AIDEVOPS_PLATFORM:-}" "${AIDEVOPS_SCHEDULER:-}"
	); then
		_parity_refuse "probe_failed=host:platform" "sourcing $display failed"
		return 1
	fi
	IFS=$'\t' read -r platform scheduler <<<"$facts"
	if [[ -z "$platform" || -z "$scheduler" ]]; then
		_parity_refuse "probe_failed=host:platform" "$display reported an empty platform or scheduler"
		return 1
	fi
	_parity_add_row "host:platform" "$ST_INFO" "AIDEVOPS_PLATFORM=${platform} (${display})" "$checked_at"
	_parity_add_row "host:scheduler_backend" "$ST_INFO" "AIDEVOPS_SCHEDULER=${scheduler} (${display})" "$checked_at"
	return 0
}

_parity_collect_live() {
	local checked_at="$1"
	local plugin_file="${OPENCODE_V2_PARITY_PLUGIN_FILE:-$AGENTS_DIR/plugins/opencode-aidevops/v2.mjs}"
	local profiles_file="${OPENCODE_V2_PARITY_PROFILES_FILE:-$AGENTS_DIR/configs/opencode-runtime-profiles.json}"
	local detect_file="${OPENCODE_V2_PARITY_PLATFORM_DETECT:-$AGENTS_DIR/scripts/platform-detect.sh}"
	PARITY_SOURCE_LABEL="live read-only probes"
	_parity_probe_profiles "$profiles_file" "$checked_at" || return 1
	_parity_probe_binary "$profiles_file" "$checked_at" || return 1
	_parity_probe_host_facts "$detect_file" "$checked_at" || return 1
	_parity_probe_capabilities "$plugin_file" "$checked_at" || return 1
	return 0
}

_parity_collect_stub() {
	local results_file="$1"
	local checked_at="$2"
	local line line_no=0 name status evidence row_checked extra problem
	if [[ ! -f "$results_file" || ! -r "$results_file" ]]; then
		_parity_refuse "probe_results_unreadable" "cannot read $(_parity_display_path "$results_file")"
		return 1
	fi
	PARITY_SOURCE_LABEL="probe results file ${results_file##*/}"
	while IFS= read -r line || [[ -n "$line" ]]; do
		line_no=$((line_no + 1))
		line="${line%$'\r'}"
		[[ -z "${line//[[:space:]]/}" || "$line" == \#* ]] && continue
		name="" status="" evidence="" row_checked="" extra=""
		IFS=$'\t' read -r name status evidence row_checked extra <<<"$line"
		if [[ ! "$name" =~ $PARITY_PROBE_NAME_RE || -n "$extra" ]]; then
			_parity_refuse "invalid_probe_result=line:${line_no}" "expected <probe>\\t<status>\\t<evidence>[\\t<checked-at>]"
			return 1
		fi
		problem=""
		case "$status" in
		pass | gap | absent | info) ;;
		*) problem="unknown status '${status}' (allowed: pass, gap, absent, info)" ;;
		esac
		if [[ -z "$problem" && -z "$evidence" ]]; then
			problem="evidence is empty"
		fi
		if [[ -z "$problem" && -n "$row_checked" && ! "$row_checked" =~ $PARITY_TIMESTAMP_RE ]]; then
			problem="checked-at '${row_checked}' is not YYYY-MM-DDTHH:MM:SSZ"
		fi
		if [[ -n "$problem" ]]; then
			_parity_refuse "invalid_probe_result=${name}" "$problem"
			return 1
		fi
		if _parity_has_row "$name"; then
			_parity_refuse "duplicate_probe=${name}" "probe reported more than once"
			return 1
		fi
		_parity_add_row "$name" "$status" "$evidence" "${row_checked:-$checked_at}"
	done <"$results_file"
	return 0
}

_parity_has_row() {
	local name="$1"
	local row_name _rest
	while IFS=$'\t' read -r row_name _rest; do
		[[ "$row_name" == "$name" ]] && return 0
	done <<<"$PARITY_ROWS"
	return 1
}

_parity_row_for() {
	local name="$1"
	local row
	while IFS= read -r row; do
		[[ "${row%%$'\t'*}" == "$name" ]] && {
			printf '%s\n' "$row"
			return 0
		}
	done <<<"$PARITY_ROWS"
	return 1
}

_parity_require_probes() {
	local probe missing=""
	while IFS= read -r probe; do
		_parity_has_row "$probe" || missing="${missing:+$missing,}${probe}"
	done <<<"$PARITY_REQUIRED_PROBES"
	if [[ -n "$missing" ]]; then
		_parity_refuse "missing_probe=${missing}" "required probe produced no result; refusing to render a partial parity view"
		return 1
	fi
	return 0
}

_parity_md_cell() {
	local value="$1"
	value="${value//\\/\\\\}"
	value="${value//|/\\|}"
	printf '%s' "$value"
	return 0
}

_parity_render_row() {
	local row="$1"
	local name status evidence checked
	IFS=$'\t' read -r name status evidence checked <<<"$row"
	# shellcheck disable=SC2016 # literal markdown code span
	printf '| `%s` | %s | %s | %s |\n' "$name" "$status" "$(_parity_md_cell "$evidence")" "$checked"
	return 0
}

# Deterministic order: required probes first (fixed order), then any other
# probes sorted bytewise by name.
_parity_render() {
	local checked_at="$1"
	local probe row extra_rows required_names status
	local n_pass=0 n_gap=0 n_absent=0 n_info=0
	printf '%s\n' "$PARITY_MARKER"
	printf '### OpenCode 2.x runtime parity (generated)\n\n'
	# shellcheck disable=SC2016 # literal markdown code span
	printf 'Generated by `.agents/scripts/opencode-v2-parity-report.sh` from %s; last checked %s.\n' \
		"$(_parity_md_cell "$PARITY_SOURCE_LABEL")" "$checked_at"
	printf 'Do not edit rows by hand: rerun the generator and replace this section.\n\n'
	printf '| Probe | Status | Evidence | Last checked |\n'
	printf '|---|---|---|---|\n'
	while IFS= read -r probe; do
		row=$(_parity_row_for "$probe")
		_parity_render_row "$row"
	done <<<"$PARITY_REQUIRED_PROBES"
	required_names=$'\n'"$PARITY_REQUIRED_PROBES"$'\n'
	extra_rows=$(printf '%s' "$PARITY_ROWS" | LC_ALL=C sort -t $'\t' -k1,1)
	while IFS= read -r row; do
		[[ -n "$row" ]] || continue
		[[ "$required_names" == *$'\n'"${row%%$'\t'*}"$'\n'* ]] && continue
		_parity_render_row "$row"
	done <<<"$extra_rows"
	while IFS=$'\t' read -r _ status _; do
		case "$status" in
		pass) n_pass=$((n_pass + 1)) ;;
		gap) n_gap=$((n_gap + 1)) ;;
		absent) n_absent=$((n_absent + 1)) ;;
		info) n_info=$((n_info + 1)) ;;
		*) ;;
		esac
	done <<<"${PARITY_ROWS%$'\n'}"
	printf '\nSummary: pass=%d gap=%d absent=%d info=%d\n' "$n_pass" "$n_gap" "$n_absent" "$n_info"
	return 0
}

_parity_write_output() {
	local output="$1"
	local content="$2"
	local dir tmp
	dir=$(dirname "$output")
	if [[ ! -d "$dir" ]]; then
		_parity_refuse "output_unwritable" "directory does not exist for $(_parity_display_path "$output")"
		return 1
	fi
	tmp=$(mktemp "${dir}/.opencode-v2-parity.XXXXXX") || return 1
	printf '%s\n' "$content" >"$tmp"
	mv -f "$tmp" "$output"
	return 0
}

cmd_render() {
	local dry_run=0 results_file="" output="" checked_at="${OPENCODE_V2_PARITY_CHECKED_AT:-}"
	while [[ $# -gt 0 ]]; do
		local arg="$1"
		local value="${2:-}"
		case "$arg" in
		--dry-run)
			dry_run=1
			shift
			;;
		--probe-results | --checked-at | --output)
			if [[ -z "$value" ]]; then
				printf '%s %s requires a value\n' "$PARITY_LOG_PREFIX" "$arg" >&2
				return "$PARITY_EXIT_USAGE"
			fi
			case "$arg" in
			--probe-results) results_file="$value" ;;
			--checked-at) checked_at="$value" ;;
			--output) output="$value" ;;
			esac
			shift 2
			;;
		-h | --help)
			_parity_usage
			return 0
			;;
		*)
			printf '%s unknown argument: %s\n' "$PARITY_LOG_PREFIX" "$arg" >&2
			_parity_usage >&2
			return "$PARITY_EXIT_USAGE"
			;;
		esac
	done
	[[ -n "$checked_at" ]] || checked_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
	if [[ ! "$checked_at" =~ $PARITY_TIMESTAMP_RE ]]; then
		printf '%s --checked-at must be YYYY-MM-DDTHH:MM:SSZ, got: %s\n' "$PARITY_LOG_PREFIX" "$checked_at" >&2
		return "$PARITY_EXIT_USAGE"
	fi

	PARITY_ROWS=""
	if [[ -n "$results_file" ]]; then
		_parity_collect_stub "$results_file" "$checked_at" || return "$PARITY_EXIT_REFUSED"
	else
		_parity_collect_live "$checked_at" || return "$PARITY_EXIT_REFUSED"
	fi
	_parity_require_probes || return "$PARITY_EXIT_REFUSED"

	local report
	report=$(_parity_render "$checked_at")
	if [[ "$dry_run" -eq 1 || -z "$output" ]]; then
		[[ "$dry_run" -eq 1 && -n "$output" ]] &&
			printf '%s dry-run: not writing %s\n' "$PARITY_LOG_PREFIX" "$(_parity_display_path "$output")" >&2
		printf '%s\n' "$report"
		return 0
	fi
	_parity_write_output "$output" "$report" || return "$PARITY_EXIT_REFUSED"
	return 0
}

main() {
	local command="${1:-render}"
	case "$command" in
	render)
		shift || true
		cmd_render "$@"
		return $?
		;;
	--*)
		cmd_render "$@"
		return $?
		;;
	list-probes)
		printf '%s\n' "$PARITY_REQUIRED_PROBES"
		return 0
		;;
	help | -h)
		_parity_usage
		return 0
		;;
	*)
		printf '%s unknown command: %s\n' "$PARITY_LOG_PREFIX" "$command" >&2
		_parity_usage >&2
		return "$PARITY_EXIT_USAGE"
		;;
	esac
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
	main "$@"
	exit $?
fi
