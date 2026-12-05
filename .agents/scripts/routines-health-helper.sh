#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# routines-health-helper.sh - Diagnose and safely repair aidevops routine schedulers

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)" || exit 1
# shellcheck source=shared-constants.sh
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/shared-constants.sh"

readonly ROUTINES_TODO_DEFAULT="${HOME}/Git/aidevops-routines/TODO.md"
readonly DEPLOYED_AGENTS_DIR_DEFAULT="${HOME}/.aidevops/agents"
readonly LEGACY_DASHBOARD_LABEL="com.aidevops.dashboard"
readonly DASHBOARD_SYSTEMD_UNIT="sh.aidevops.dashboard"
readonly LEGACY_DASHBOARD_SYSTEMD_UNIT="aidevops-dashboard"
# Installed by setup (schedulers-pulse.sh); same name pulse-lifecycle-helper.sh probes (GH#41500).
readonly PULSE_SYSTEMD_UNIT="aidevops-supervisor-pulse"
readonly DASHBOARD_ROUTINE_ID="r912"
readonly MEMORY_AUDIT_ROUTINE_ID="r920"
readonly MEMORY_AUDIT_INTERVAL_SECONDS=86400
readonly FORMAT_JSON="json"
readonly PRINT_LINE_FORMAT="%s\n"
readonly STATE_REJECTED="rejected"
readonly STATE_UNKNOWN="unknown"

MODE="check"
OUTPUT_FORMAT="text"
ROUTINE_FILTER=""

print_usage() {
	cat <<'EOF'
routines-health-helper.sh - Check aidevops routine scheduler health

Usage:
  routines-health-helper.sh check [--json] [--routine rNNN]
  routines-health-helper.sh explain [--routine rNNN]
  routines-health-helper.sh repair-safe [--routine rNNN]

Commands:
  check         Read-only routine scheduler health report (default)
  explain       Read-only report plus repair guidance
  repair-safe   Apply safe self-healing for stale unmanaged scheduler units

Options:
  --json        Emit machine-readable JSON summary
  --routine ID  Focus routine-specific stale-unit checks (for example r912)
EOF
	return 0
}

die() {
	local message="$1"
	printf '[ERROR] %s\n' "$message" >&2
	return 1
}

json_escape() {
	local value="$1"
	value="${value//\\/\\\\}"
	value="${value//\"/\\\"}"
	value="${value//$'\n'/\\n}"
	printf '%s' "$value"
	return 0
}

platform_name() {
	uname -s 2>/dev/null || printf 'unknown'
	return 0
}

routine_enabled() {
	local routine_id="$1"
	local todo_file="${ROUTINES_TODO:-$ROUTINES_TODO_DEFAULT}"
	if [[ ! -r "$todo_file" ]]; then
		return 1
	fi
	grep -Eq "^[[:space:]]*-[[:space:]]*\\[x\\][[:space:]]+${routine_id}([[:space:]]|$)" "$todo_file"
	return $?
}

count_enabled_routines() {
	local todo_file="${ROUTINES_TODO:-$ROUTINES_TODO_DEFAULT}"
	if [[ ! -r "$todo_file" ]]; then
		printf '0'
		return 0
	fi
	grep -Ec '^[[:space:]]*-[[:space:]]*\[x\][[:space:]]+r[0-9]+' "$todo_file" 2>/dev/null || printf '0'
	return 0
}

#######################################
# Validate the routines registry with the scheduler's own validator
# (_routine_extract_section in pulse-routines.sh) so health never reports
# routines the scheduler will refuse to dispatch (GH#41467).
# Sets REGISTRY_STATE: valid | absent | rejected | missing | unknown
# and REGISTRY_REASON (human-readable cause with line numbers when rejected).
#######################################
REGISTRY_STATE="$STATE_UNKNOWN"
REGISTRY_REASON=""
DECLARED_ROUTINES=0

evaluate_registry() {
	local todo_file="${ROUTINES_TODO:-$ROUTINES_TODO_DEFAULT}"
	local pulse_routines="${SCRIPT_DIR}/pulse-routines.sh"
	local reason_file="" rc=0 tokens=""
	REGISTRY_STATE="$STATE_UNKNOWN"
	REGISTRY_REASON=""
	if [[ ! -r "$todo_file" ]]; then
		REGISTRY_STATE="missing"
		return 0
	fi
	if [[ ! -r "$pulse_routines" ]]; then
		REGISTRY_REASON="registry validation unavailable: scheduler validator is unreadable"
		return 0
	fi
	mkdir -p "${AIDEVOPS_TEMP_DIR:-${HOME}/.aidevops/.agent-workspace/tmp}" 2>/dev/null || true
	reason_file="$(mktemp "${AIDEVOPS_TEMP_DIR:-${HOME}/.aidevops/.agent-workspace/tmp}/routines-health-reason.XXXXXX" 2>/dev/null)" || reason_file=""
	if [[ -z "$reason_file" ]]; then
		REGISTRY_REASON="registry validation unavailable: cannot create temporary reasons file"
		return 0
	fi
	tokens="$(bash -c 'source "$1" >/dev/null 2>&1 || exit 64; _routine_extract_section "$2" "$3" >/dev/null; r=$?; if [[ "$r" -eq 1 ]]; then _routine_registry_describe_reasons "$(cat "$3")"; fi; exit "$r"' \
		_ "$pulse_routines" "$todo_file" "$reason_file" 2>/dev/null)" || rc=$?
	rm -f "$reason_file"
	case "$rc" in
	0) REGISTRY_STATE="valid" ;;
	2) REGISTRY_STATE="absent" ;;
	1)
		REGISTRY_STATE="$STATE_REJECTED"
		REGISTRY_REASON="${tokens:-malformed routines registry}"
		;;
	*)
		REGISTRY_STATE="$STATE_UNKNOWN"
		REGISTRY_REASON="registry validation unavailable: validator exited with status ${rc}"
		;;
	esac
	return 0
}

deployed_version() {
	local version_file="${DEPLOYED_AGENTS_DIR:-$DEPLOYED_AGENTS_DIR_DEFAULT}/VERSION"
	if [[ -r "$version_file" ]]; then
		tr -d '[:space:]' <"$version_file"
		return 0
	fi
	printf 'missing'
	return 0
}

script_version() {
	local deployed_version_file="${SCRIPT_DIR}/../VERSION"
	local source_version_file="${SCRIPT_DIR}/../../VERSION"
	if [[ -r "$deployed_version_file" ]]; then
		tr -d '[:space:]' <"$deployed_version_file"
		return 0
	fi
	if [[ -r "$source_version_file" ]]; then
		tr -d '[:space:]' <"$source_version_file"
		return 0
	fi
	printf 'unknown'
	return 0
}

launchd_label_loaded() {
	local label="$1"
	grep -qF -- "$label" <<<"$(launchctl list 2>/dev/null)"
	return $?
}

systemd_unit_active() {
	local unit="$1"
	if ! command -v systemctl >/dev/null 2>&1; then
		return 1
	fi
	systemctl --user is-active --quiet "${unit}.timer" 2>/dev/null || systemctl --user is-active --quiet "${unit}.service" 2>/dev/null
	return $?
}

memory_audit_freshness() {
	local marker="${AIDEVOPS_MEMORY_DIR:-$HOME/.aidevops/.agent-workspace/memory}/.last_audit_pulse"
	if [[ ! -f "$marker" ]]; then
		printf 'never'
		return 0
	fi

	local modified now elapsed
	modified=$(_file_mtime_epoch "$marker" 2>/dev/null || printf '0')
	now=$(date +%s)
	if [[ ! "$modified" =~ ^[0-9]+$ ]] || [[ "$modified" -le 0 ]]; then
		printf 'unreadable'
		return 0
	fi
	elapsed=$((now - modified))
	if [[ "$elapsed" -le "$MEMORY_AUDIT_INTERVAL_SECONDS" ]]; then
		printf 'fresh (%dh ago)' "$((elapsed / 3600))"
	else
		printf 'stale (%dh ago)' "$((elapsed / 3600))"
	fi
	return 0
}

safe_move_or_remove() {
	local path="$1"
	local stamp
	stamp=$(date -u +%Y%m%d%H%M%S)
	if [[ ! -e "$path" ]]; then
		return 0
	fi
	mv "$path" "${path}.disabled-${stamp}" 2>/dev/null || rm -f "$path"
	return 0
}

repair_legacy_dashboard_launchd() {
	local plist="$HOME/Library/LaunchAgents/${LEGACY_DASHBOARD_LABEL}.plist"
	local domain
	if routine_enabled "$DASHBOARD_ROUTINE_ID" || [[ ! -e "$plist" ]]; then
		return 0
	fi
	domain=$(launchd_domain)
	launchctl bootout "${domain}/${LEGACY_DASHBOARD_LABEL}" >/dev/null 2>&1 || true
	launchctl unload "$plist" >/dev/null 2>&1 || true
	safe_move_or_remove "$plist"
	print_info "Removed stale dashboard LaunchAgent; r912 is disabled or unmanaged"
	return 0
}

repair_legacy_dashboard_systemd() {
	local user_systemd_dir="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
	local removed=0
	local unit
	if routine_enabled "$DASHBOARD_ROUTINE_ID"; then
		return 0
	fi
	for unit in "$DASHBOARD_SYSTEMD_UNIT" "$LEGACY_DASHBOARD_SYSTEMD_UNIT"; do
		if command -v systemctl >/dev/null 2>&1; then
			systemctl --user disable --now "${unit}.service" >/dev/null 2>&1 || true
			systemctl --user disable --now "${unit}.timer" >/dev/null 2>&1 || true
		fi
		if [[ -e "${user_systemd_dir}/${unit}.service" ]]; then
			safe_move_or_remove "${user_systemd_dir}/${unit}.service"
			removed=$((removed + 1))
		fi
		if [[ -e "${user_systemd_dir}/${unit}.timer" ]]; then
			safe_move_or_remove "${user_systemd_dir}/${unit}.timer"
			removed=$((removed + 1))
		fi
	done
	if [[ "$removed" -gt 0 ]] && command -v systemctl >/dev/null 2>&1; then
		systemctl --user daemon-reload >/dev/null 2>&1 || true
		print_info "Removed stale dashboard systemd unit(s); r912 is disabled or unmanaged"
	fi
	return 0
}

repair_safe() {
	case "$(platform_name)" in
	Darwin) repair_legacy_dashboard_launchd ;;
	Linux) repair_legacy_dashboard_systemd ;;
	*) print_info "No scheduler repair available for platform: $(platform_name)" ;;
	esac
	return 0
}

emit_text_report() {
	local platform="$1"
	local enabled_count="$2"
	local deployed="$3"
	local source_version="$4"
	local dashboard_enabled="$5"
	local memory_audit_enabled="$6"
	local memory_audit_freshness="$7"
	local scheduler_note="$8"
	printf 'Routine scheduler health\n'
	if [[ "$REGISTRY_STATE" == "$STATE_REJECTED" ]]; then
		printf -- '- FAILURE: routines registry REJECTED by the scheduler - no routine will be dispatched: %s\n' "$REGISTRY_REASON"
	elif [[ "$REGISTRY_STATE" == "$STATE_UNKNOWN" ]]; then
		printf -- '- FAILURE: routines registry validation unavailable: %s\n' "$REGISTRY_REASON"
	fi
	printf -- '- Platform: %s\n' "$platform"
	if [[ "$REGISTRY_STATE" == "$STATE_REJECTED" ]]; then
		printf -- '- Enabled routines: %s (%s declared but not dispatchable)\n' "$enabled_count" "$DECLARED_ROUTINES"
	elif [[ "$REGISTRY_STATE" == "$STATE_UNKNOWN" ]]; then
		printf -- '- Enabled routines: %s (%s declared but not validated)\n' "$enabled_count" "$DECLARED_ROUTINES"
	else
		printf -- '- Enabled routines: %s\n' "$enabled_count"
	fi
	printf -- '- Deployed agents version: %s\n' "$deployed"
	printf -- '- Source version: %s\n' "$source_version"
	printf -- '- r912 dashboard routine: %s\n' "$dashboard_enabled"
	printf -- '- r920 memory audit routine: %s\n' "$memory_audit_enabled"
	printf -- '- r920 memory audit: %s\n' "$memory_audit_freshness"
	printf -- '- Scheduler: %s\n' "$scheduler_note"
	return 0
}

emit_json_report() {
	local platform="$1"
	local enabled_count="$2"
	local deployed="$3"
	local source_version="$4"
	local dashboard_enabled="$5"
	local memory_audit_enabled="$6"
	local memory_audit_freshness="$7"
	local scheduler_note="$8"
	printf '{"platform":"%s","registry":"%s","registry_reason":"%s","declared_routines":%s,"enabled_routines":%s,"deployed_version":"%s","source_version":"%s","r912":"%s","r920":"%s","memory_audit":"%s","scheduler":"%s"}\n' \
		"$(json_escape "$platform")" \
		"$(json_escape "$REGISTRY_STATE")" \
		"$(json_escape "$REGISTRY_REASON")" \
		"$DECLARED_ROUTINES" \
		"$enabled_count" \
		"$(json_escape "$deployed")" \
		"$(json_escape "$source_version")" \
		"$(json_escape "$dashboard_enabled")" \
		"$(json_escape "$memory_audit_enabled")" \
		"$(json_escape "$memory_audit_freshness")" \
		"$(json_escape "$scheduler_note")"
	return 0
}

scheduler_summary() {
	local platform="$1"
	case "$platform" in
	Darwin)
		if launchd_label_loaded "com.aidevops.aidevops-supervisor-pulse"; then
			printf 'launchd pulse loaded'
		else
			printf 'launchd pulse not loaded'
		fi
		;;
	Linux)
		if systemd_unit_active "$PULSE_SYSTEMD_UNIT"; then
			printf 'systemd pulse active'
		else
			printf 'systemd pulse not active or unavailable'
		fi
		;;
	*) printf 'unknown platform scheduler' ;;
	esac
	return 0
}

explain_findings() {
	printf '\nRepair guidance\n'
	if [[ "$REGISTRY_STATE" == "$STATE_REJECTED" ]]; then
		printf -- "$PRINT_LINE_FORMAT" "- Fix the routines registry in TODO.md first (cause above); restore it from git history if it was truncated. repair-safe never rewrites a registry."
	fi
	printf -- "$PRINT_LINE_FORMAT" "- Run \`routines-health-helper.sh repair-safe\` to remove stale unmanaged dashboard scheduler units."
	printf -- "$PRINT_LINE_FORMAT" "- Run \`./setup.sh --non-interactive\` from the canonical aidevops repo to redeploy routine schedulers."
	printf -- "$PRINT_LINE_FORMAT" "- Inspect recent routine logs under \`~/.aidevops/logs/\` when scheduler state and TODO.md disagree."
	return 0
}

run_report() {
	local platform
	local enabled_count
	local deployed
	local source_version
	local dashboard_enabled="disabled-or-unmanaged"
	local memory_audit_enabled="disabled-or-unmanaged"
	local memory_audit_freshness
	local scheduler_note
	platform="$(platform_name)"
	evaluate_registry
	DECLARED_ROUTINES="$(count_enabled_routines)"
	enabled_count="$DECLARED_ROUTINES"
	if [[ "$REGISTRY_STATE" == "$STATE_REJECTED" || "$REGISTRY_STATE" == "$STATE_UNKNOWN" ]]; then
		enabled_count=0
	fi
	deployed="$(deployed_version)"
	source_version="$(script_version)"
	scheduler_note="$(scheduler_summary "$platform")"
	memory_audit_freshness="$(memory_audit_freshness)"
	if [[ "$REGISTRY_STATE" == "$STATE_REJECTED" ]]; then
		dashboard_enabled="not-dispatchable (registry rejected)"
		memory_audit_enabled="not-dispatchable (registry rejected)"
	elif [[ "$REGISTRY_STATE" == "$STATE_UNKNOWN" ]]; then
		dashboard_enabled="unvalidated (registry unknown)"
		memory_audit_enabled="unvalidated (registry unknown)"
	else
		if routine_enabled "$DASHBOARD_ROUTINE_ID"; then
			dashboard_enabled="enabled"
		fi
		if routine_enabled "$MEMORY_AUDIT_ROUTINE_ID"; then
			memory_audit_enabled="enabled"
		fi
	fi
	if [[ "$OUTPUT_FORMAT" == "$FORMAT_JSON" ]]; then
		emit_json_report "$platform" "$enabled_count" "$deployed" "$source_version" "$dashboard_enabled" "$memory_audit_enabled" "$memory_audit_freshness" "$scheduler_note"
	else
		emit_text_report "$platform" "$enabled_count" "$deployed" "$source_version" "$dashboard_enabled" "$memory_audit_enabled" "$memory_audit_freshness" "$scheduler_note"
	fi
	if [[ "$MODE" == "explain" && "$OUTPUT_FORMAT" != "$FORMAT_JSON" ]]; then
		explain_findings
	fi
	# Rejected or unvalidated registries fail check/explain (GH#41467).
	if [[ ( "$REGISTRY_STATE" == "$STATE_REJECTED" || "$REGISTRY_STATE" == "$STATE_UNKNOWN" ) && "$MODE" != "repair-safe" ]]; then
		return 1
	fi
	return 0
}

parse_args() {
	if [[ "$#" -gt 0 ]]; then
		case "$1" in
		check|explain|repair-safe)
			MODE="$1"
			shift
			;;
		-h|--help)
			print_usage
			exit 0
			;;
		esac
	fi
	while [[ "$#" -gt 0 ]]; do
		case "$1" in
		--json)
			OUTPUT_FORMAT="$FORMAT_JSON"
			shift
			;;
		--routine)
			if [[ "$#" -lt 2 ]]; then
				die "--routine requires a value"
				return 1
			fi
			ROUTINE_FILTER="$2"
			shift 2
			;;
		-h|--help)
			print_usage
			exit 0
			;;
		*)
			die "Unknown argument: $1"
			return 1
			;;
		esac
	done
	return 0
}

main() {
	parse_args "$@" || return 1
	if [[ -n "$ROUTINE_FILTER" && "$ROUTINE_FILTER" != "$DASHBOARD_ROUTINE_ID" ]]; then
		print_info "Focused checks currently include generic health plus r912 stale dashboard cleanup patterns"
	fi
	if [[ "$MODE" == "repair-safe" ]]; then
		repair_safe
	fi
	run_report
	return 0
}

main "$@"
