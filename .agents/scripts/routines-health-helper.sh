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
readonly REPOS_JSON_DEFAULT="${HOME}/.config/aidevops/repos.json"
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
readonly STATE_VALID="valid"
readonly STATE_ABSENT="absent"
readonly STATE_MISSING="missing"
readonly STATE_REJECTED="rejected"
readonly STATE_UNKNOWN="unknown"
# Matches pulse-routines.sh _routine_parse_line() ID syntax (numeric r040 and
# descriptive r-gh-audit-scan) with a non-empty repeat: schedule value so
# completed tasks starting with "r" or bare "repeat:" are never miscounted (GH#41974).
readonly ROUTINE_ENABLED_LINE_RE='^[ ]{0,3}-[[:space:]]*\[x\][[:space:]]+r([[:alnum:]][[:alnum:]_-]*|-[[:alnum:]][[:alnum:]_-]*)[[:space:]].*repeat:[^[:space:]]'
readonly ROUTINE_ID_EXTRACT_RE='^[ ]{0,3}-[[:space:]]*\[x\][[:space:]]+(r([[:alnum:]][[:alnum:]_-]*|-[[:alnum:]][[:alnum:]_-]*))([[:space:]]|$)'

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

_extract_enabled_routine_ids_from_stream() {
	local line=""
	while IFS= read -r line || [[ -n "$line" ]]; do
		if [[ "$line" =~ $ROUTINE_ENABLED_LINE_RE && "$line" =~ $ROUTINE_ID_EXTRACT_RE ]]; then
			printf '%s\n' "${BASH_REMATCH[1]}"
		fi
	done
	return 0
}

_count_routine_lines_in_stream() {
	local line="" count=0
	while IFS= read -r line || [[ -n "$line" ]]; do
		if [[ "$line" =~ $ROUTINE_ENABLED_LINE_RE ]]; then
			count=$((count + 1))
		fi
	done
	printf '%s' "$count"
	return 0
}

routine_enabled_in_file() {
	local routine_id="$1"
	local todo_file="$2"
	local id=""
	if [[ ! -r "$todo_file" ]]; then
		return 1
	fi
	while IFS= read -r id; do
		if [[ "$id" == "$routine_id" ]]; then
			return 0
		fi
	done < <(_extract_enabled_routine_ids_from_stream <"$todo_file")
	return 1
}

routine_enabled_validated() {
	local routine_id="$1"
	local id=""
	if [[ -z "${VALIDATED_ENABLED_IDS:-}" ]]; then
		return 1
	fi
	while IFS= read -r id; do
		if [[ "$id" == "$routine_id" ]]; then
			return 0
		fi
	done <<<"$VALIDATED_ENABLED_IDS"
	return 1
}

routine_enabled() {
	local routine_id="$1"
	if [[ "${VALIDATED_IDS_READY:-0}" -eq 1 ]]; then
		routine_enabled_validated "$routine_id"
		return $?
	fi
	local todo_file="${ROUTINES_TODO:-$ROUTINES_TODO_DEFAULT}"
	routine_enabled_in_file "$routine_id" "$todo_file"
	return $?
}

count_enabled_routines() {
	local todo_file="${1:-${ROUTINES_TODO:-$ROUTINES_TODO_DEFAULT}}"
	if [[ ! -r "$todo_file" ]]; then
		printf '0'
		return 0
	fi
	_count_routine_lines_in_stream <"$todo_file"
	return 0
}

_canonical_todo_path() {
	local cur="$1"
	local dir="" base="" target="" hops=0
	while [[ -L "$cur" && "$hops" -lt 16 ]]; do
		target="$(readlink "$cur" 2>/dev/null)" || break
		if [[ "$target" == /* ]]; then
			cur="$target"
		else
			cur="$(dirname "$cur")/${target}"
		fi
		hops=$((hops + 1))
	done
	dir="$(dirname "$cur")"
	base="$(basename "$cur")"
	if [[ -d "$dir" ]]; then
		dir="$(cd "$dir" 2>/dev/null && pwd -P)" || true
		printf '%s/%s' "$dir" "$base"
	else
		printf '%s' "$cur"
	fi
	return 0
}

#######################################
# Validate the routines registry with the scheduler's own validator
# (_routine_extract_section in pulse-routines.sh) so health never reports
# routines the scheduler will refuse to dispatch (GH#41467, GH#41974).
# Sets REGISTRY_STATE: valid | absent | rejected | missing | unknown,
# REGISTRY_REASON, DECLARED_ROUTINES, ENABLED_ROUTINES, VALIDATED_ENABLED_IDS,
# VALIDATED_IDS_READY, REPO_REPORT_LINES, and REPO_REPORT_JSON.
#######################################
REGISTRY_STATE="$STATE_UNKNOWN"
REGISTRY_REASON=""
DECLARED_ROUTINES=0
ENABLED_ROUTINES=0
VALIDATED_ENABLED_IDS=""
VALIDATED_IDS_READY=0
REPO_REPORT_LINES=""
REPO_REPORT_JSON=""
MULTI_REPO_EVALUATED=0
DISCOVERY_ERROR=""
TARGET_LABELS=()
TARGET_TODOS=()
TARGET_EXPECT_READABLE=()

EVAL_STATE="$STATE_UNKNOWN"
EVAL_REASON=""
EVAL_DECLARED=0
EVAL_ENABLED=0
EVAL_ENABLED_IDS=""

_evaluate_single_registry() {
	local todo_file="$1"
	local expect_readable="${2:-0}"
	local pulse_routines="${SCRIPT_DIR}/pulse-routines.sh"
	local reason_file="" section_file="" rc=0 tokens=""
	local temp_root="${AIDEVOPS_TEMP_DIR:-${HOME}/.aidevops/.agent-workspace/tmp}"
	EVAL_STATE="$STATE_UNKNOWN"
	EVAL_REASON=""
	EVAL_DECLARED=0
	EVAL_ENABLED=0
	EVAL_ENABLED_IDS=""
	if [[ ! -r "$todo_file" ]]; then
		if [[ "$expect_readable" -eq 1 ]]; then
			EVAL_STATE="$STATE_UNKNOWN"
			EVAL_REASON="registry file became unreadable: ${todo_file}"
		else
			EVAL_STATE="$STATE_MISSING"
		fi
		return 0
	fi
	if [[ ! -r "$pulse_routines" ]]; then
		EVAL_REASON="registry validation unavailable: scheduler validator is unreadable"
		EVAL_DECLARED="$(count_enabled_routines "$todo_file")"
		return 0
	fi
	mkdir -p "$temp_root" 2>/dev/null || true
	reason_file="$(mktemp "${temp_root}/routines-health-reason.XXXXXX" 2>/dev/null)" || reason_file=""
	section_file="$(mktemp "${temp_root}/routines-health-section.XXXXXX" 2>/dev/null)" || section_file=""
	if [[ -z "$reason_file" || -z "$section_file" ]]; then
		rm -f "${reason_file:-}" "${section_file:-}"
		EVAL_REASON="registry validation unavailable: cannot create temporary reasons file"
		EVAL_DECLARED="$(count_enabled_routines "$todo_file")"
		return 0
	fi
	# shellcheck disable=SC2016 # Single-quoted bash -c script expands its own positional args
	tokens="$(bash -c 'source "$1" >/dev/null 2>&1 || exit 64; _routine_extract_section "$2" "$3" >"$4"; r=$?; if [[ "$r" -eq 1 ]]; then _routine_registry_describe_reasons "$(cat "$3")"; fi; exit "$r"' \
		_ "$pulse_routines" "$todo_file" "$reason_file" "$section_file" 2>/dev/null)" || rc=$?
	case "$rc" in
	0)
		EVAL_STATE="$STATE_VALID"
		EVAL_ENABLED="$(_count_routine_lines_in_stream <"$section_file")"
		EVAL_DECLARED="$EVAL_ENABLED"
		EVAL_ENABLED_IDS="$(_extract_enabled_routine_ids_from_stream <"$section_file")"
		;;
	2)
		EVAL_STATE="$STATE_ABSENT"
		;;
	1)
		EVAL_STATE="$STATE_REJECTED"
		EVAL_REASON="${tokens:-malformed routines registry}"
		EVAL_DECLARED="$(count_enabled_routines "$todo_file")"
		;;
	*)
		EVAL_STATE="$STATE_UNKNOWN"
		EVAL_REASON="registry validation unavailable: validator exited with status ${rc}"
		EVAL_DECLARED="$(count_enabled_routines "$todo_file")"
		;;
	esac
	rm -f "$reason_file" "$section_file"
	return 0
}

_collect_registry_targets() {
	TARGET_LABELS=()
	TARGET_TODOS=()
	TARGET_EXPECT_READABLE=()
	DISCOVERY_ERROR=""
	if [[ -n "${ROUTINES_TODO:-}" ]]; then
		TARGET_LABELS+=("routines")
		TARGET_TODOS+=("$ROUTINES_TODO")
		TARGET_EXPECT_READABLE+=(0)
		return 0
	fi
	local seen_paths="" canonical="" default_included=0
	local repos_json="${REPOS_JSON:-$REPOS_JSON_DEFAULT}"
	local slug="" repo_path="" todo_path="" jq_out="" jq_rc=0
	if [[ -e "$repos_json" ]]; then
		if [[ ! -r "$repos_json" ]]; then
			DISCOVERY_ERROR="repos config is unreadable: ${repos_json}"
		elif ! command -v jq >/dev/null 2>&1; then
			DISCOVERY_ERROR="jq is required to parse repos config: ${repos_json}"
		else
			jq_out="$(jq -r '.initialized_repos[]? | select(.maintenance != false and .pulse == true) | "\(.slug // .path)|\(.path // "")"' "$repos_json" 2>/dev/null)" || jq_rc=$?
			if [[ "$jq_rc" -ne 0 ]]; then
				DISCOVERY_ERROR="failed to parse repos config: ${repos_json}"
			else
				while IFS='|' read -r slug repo_path; do
					[[ -n "$repo_path" ]] || continue
					case "$repo_path" in
					\~) repo_path="$HOME" ;;
					\~/*) repo_path="${HOME}/${repo_path:2}" ;;
					esac
					todo_path="${repo_path}/TODO.md"
					[[ -r "$todo_path" ]] || continue
					canonical="$(_canonical_todo_path "$todo_path")"
					case "$seen_paths" in
					*"|${canonical}|"*) continue ;;
					esac
					seen_paths="${seen_paths}|${canonical}|"
					TARGET_LABELS+=("${slug:-$repo_path}")
					TARGET_TODOS+=("$todo_path")
					TARGET_EXPECT_READABLE+=(1)
				done <<<"$jq_out"
			fi
		fi
	fi
	if [[ -r "$ROUTINES_TODO_DEFAULT" ]]; then
		canonical="$(_canonical_todo_path "$ROUTINES_TODO_DEFAULT")"
		case "$seen_paths" in
		*"|${canonical}|"*) default_included=1 ;;
		esac
		if [[ "$default_included" -eq 0 ]]; then
			TARGET_LABELS+=("aidevops-routines")
			TARGET_TODOS+=("$ROUTINES_TODO_DEFAULT")
			TARGET_EXPECT_READABLE+=(1)
		fi
	elif [[ -z "$seen_paths" ]]; then
		TARGET_LABELS+=("aidevops-routines")
		TARGET_TODOS+=("$ROUTINES_TODO_DEFAULT")
		TARGET_EXPECT_READABLE+=(0)
	fi
	return 0
}

_append_repo_report() {
	local target_label="$1"
	local target_todo="$2"
	local default_canonical="$3"
	local target_canonical="" item_json=""
	if [[ "$EVAL_STATE" != "$STATE_VALID" && "$EVAL_STATE" != "$STATE_REJECTED" && "$EVAL_STATE" != "$STATE_UNKNOWN" ]]; then
		return 0
	fi
	target_canonical="$(_canonical_todo_path "$target_todo")"
	if [[ -z "${ROUTINES_TODO:-}" && "$target_canonical" != "$default_canonical" ]]; then
		MULTI_REPO_EVALUATED=1
	fi
	item_json=$(printf '{"repo":"%s","registry":"%s","declared_routines":%s,"enabled_routines":%s}' \
		"$(json_escape "$target_label")" \
		"$(json_escape "$EVAL_STATE")" \
		"$EVAL_DECLARED" \
		"$EVAL_ENABLED")
	REPO_REPORT_JSON="${REPO_REPORT_JSON:+${REPO_REPORT_JSON},}${item_json}"
	if [[ "$EVAL_STATE" == "$STATE_VALID" ]]; then
		REPO_REPORT_LINES="${REPO_REPORT_LINES:+${REPO_REPORT_LINES}$'\n'}${target_label}: ${EVAL_ENABLED} enabled"
	else
		REPO_REPORT_LINES="${REPO_REPORT_LINES:+${REPO_REPORT_LINES}$'\n'}${target_label}: ${EVAL_STATE} (${EVAL_DECLARED} declared)"
	fi
	return 0
}

evaluate_registry() {
	local target_label="" target_todo="" expect_readable=0
	local target_count=0 valid_count=0 absent_count=0 rejected_count=0 unknown_count=0
	local reason_list="" default_canonical="" idx=0
	REGISTRY_STATE="$STATE_MISSING"
	REGISTRY_REASON=""
	DECLARED_ROUTINES=0
	ENABLED_ROUTINES=0
	VALIDATED_ENABLED_IDS=""
	VALIDATED_IDS_READY=0
	REPO_REPORT_LINES=""
	REPO_REPORT_JSON=""
	MULTI_REPO_EVALUATED=0
	default_canonical="$(_canonical_todo_path "$ROUTINES_TODO_DEFAULT")"

	_collect_registry_targets
	if [[ -n "$DISCOVERY_ERROR" ]]; then
		unknown_count=$((unknown_count + 1))
		reason_list="$DISCOVERY_ERROR"
	fi

	target_count="${#TARGET_TODOS[@]}"
	while [[ "$idx" -lt "$target_count" ]]; do
		target_label="${TARGET_LABELS[$idx]}"
		target_todo="${TARGET_TODOS[$idx]}"
		expect_readable="${TARGET_EXPECT_READABLE[$idx]}"
		idx=$((idx + 1))

		_evaluate_single_registry "$target_todo" "$expect_readable"
		DECLARED_ROUTINES=$((DECLARED_ROUTINES + EVAL_DECLARED))
		ENABLED_ROUTINES=$((ENABLED_ROUTINES + EVAL_ENABLED))
		if [[ -n "$EVAL_ENABLED_IDS" ]]; then
			VALIDATED_ENABLED_IDS="${VALIDATED_ENABLED_IDS:+${VALIDATED_ENABLED_IDS}$'\n'}${EVAL_ENABLED_IDS}"
		fi

		case "$EVAL_STATE" in
		"$STATE_VALID") valid_count=$((valid_count + 1)) ;;
		"$STATE_ABSENT") absent_count=$((absent_count + 1)) ;;
		"$STATE_REJECTED")
			rejected_count=$((rejected_count + 1))
			if [[ "$target_count" -gt 1 ]]; then
				reason_list="${reason_list:+${reason_list}; }${target_label}: ${EVAL_REASON}"
			else
				reason_list="${reason_list:+${reason_list}; }${EVAL_REASON}"
			fi
			;;
		"$STATE_UNKNOWN")
			unknown_count=$((unknown_count + 1))
			if [[ "$target_count" -gt 1 ]]; then
				reason_list="${reason_list:+${reason_list}; }${target_label}: ${EVAL_REASON}"
			else
				reason_list="${reason_list:+${reason_list}; }${EVAL_REASON}"
			fi
			;;
		esac
		_append_repo_report "$target_label" "$target_todo" "$default_canonical"
	done

	if [[ "$rejected_count" -gt 0 ]]; then
		REGISTRY_STATE="$STATE_REJECTED"
		REGISTRY_REASON="$reason_list"
	elif [[ "$unknown_count" -gt 0 ]]; then
		REGISTRY_STATE="$STATE_UNKNOWN"
		REGISTRY_REASON="$reason_list"
	elif [[ "$valid_count" -gt 0 ]]; then
		REGISTRY_STATE="$STATE_VALID"
	elif [[ "$absent_count" -gt 0 ]]; then
		REGISTRY_STATE="$STATE_ABSENT"
	else
		REGISTRY_STATE="$STATE_MISSING"
	fi
	VALIDATED_IDS_READY=1
	REPO_REPORT_JSON="[${REPO_REPORT_JSON}]"
	if [[ "$MULTI_REPO_EVALUATED" -eq 0 ]]; then
		REPO_REPORT_LINES=""
	fi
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
		if [[ "$enabled_count" -gt 0 ]]; then
			printf -- '- FAILURE: routines registry REJECTED by the scheduler - routines in rejected registries will not be dispatched: %s\n' "$REGISTRY_REASON"
		else
			printf -- '- FAILURE: routines registry REJECTED by the scheduler - no routine will be dispatched: %s\n' "$REGISTRY_REASON"
		fi
	elif [[ "$REGISTRY_STATE" == "$STATE_UNKNOWN" ]]; then
		printf -- '- FAILURE: routines registry validation unavailable: %s\n' "$REGISTRY_REASON"
	fi
	printf -- '- Platform: %s\n' "$platform"
	if [[ "$REGISTRY_STATE" == "$STATE_REJECTED" ]]; then
		if [[ "$enabled_count" -gt 0 ]]; then
			printf -- '- Enabled routines: %s (%s declared; one or more registries rejected)\n' "$enabled_count" "$DECLARED_ROUTINES"
		else
			printf -- '- Enabled routines: %s (%s declared but not dispatchable)\n' "$enabled_count" "$DECLARED_ROUTINES"
		fi
	elif [[ "$REGISTRY_STATE" == "$STATE_UNKNOWN" ]]; then
		if [[ "$enabled_count" -gt 0 ]]; then
			printf -- '- Enabled routines: %s (%s declared; one or more registries unvalidated)\n' "$enabled_count" "$DECLARED_ROUTINES"
		else
			printf -- '- Enabled routines: %s (%s declared but not validated)\n' "$enabled_count" "$DECLARED_ROUTINES"
		fi
	else
		printf -- '- Enabled routines: %s\n' "$enabled_count"
	fi
	if [[ -n "$REPO_REPORT_LINES" ]]; then
		local repo_line=""
		while IFS= read -r repo_line; do
			[[ -n "$repo_line" ]] || continue
			printf -- '  - %s\n' "$repo_line"
		done <<<"$REPO_REPORT_LINES"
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
	printf '{"platform":"%s","registry":"%s","registry_reason":"%s","declared_routines":%s,"enabled_routines":%s,"deployed_version":"%s","source_version":"%s","r912":"%s","r920":"%s","memory_audit":"%s","scheduler":"%s","repos":%s}\n' \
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
		"$(json_escape "$scheduler_note")" \
		"${REPO_REPORT_JSON:-[]}"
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
	enabled_count="$ENABLED_ROUTINES"
	deployed="$(deployed_version)"
	source_version="$(script_version)"
	scheduler_note="$(scheduler_summary "$platform")"
	memory_audit_freshness="$(memory_audit_freshness)"
	if routine_enabled "$DASHBOARD_ROUTINE_ID"; then
		dashboard_enabled="enabled"
	elif [[ "$REGISTRY_STATE" == "$STATE_REJECTED" ]]; then
		dashboard_enabled="not-dispatchable (registry rejected)"
	elif [[ "$REGISTRY_STATE" == "$STATE_UNKNOWN" ]]; then
		dashboard_enabled="unvalidated (registry unknown)"
	fi
	if routine_enabled "$MEMORY_AUDIT_ROUTINE_ID"; then
		memory_audit_enabled="enabled"
	elif [[ "$REGISTRY_STATE" == "$STATE_REJECTED" ]]; then
		memory_audit_enabled="not-dispatchable (registry rejected)"
	elif [[ "$REGISTRY_STATE" == "$STATE_UNKNOWN" ]]; then
		memory_audit_enabled="unvalidated (registry unknown)"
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
