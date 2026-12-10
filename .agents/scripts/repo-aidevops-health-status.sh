#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# Repo AIDevOps Health -- Status
# =============================================================================
# The status command and its repo-sync drift/scheduler reporting.
# Sourced by repo-aidevops-health-helper.sh; function bodies moved verbatim.
#
# Usage: source "${SCRIPT_DIR}/repo-aidevops-health-status.sh"
#
# Dependencies:
#   - repo-aidevops-health-helper.sh (constants, log_*, state helpers)
#   - shared-constants.sh (print_error, print_info, etc.)
#
# Part of aidevops framework: https://aidevops.sh

# Include guard
[[ -n "${_REPO_AIDEVOPS_HEALTH_STATUS_LIB_LOADED:-}" ]] && return 0
_REPO_AIDEVOPS_HEALTH_STATUS_LIB_LOADED=1

#######################################
# Show status
#######################################
# Report persistent repo-sync drift without contacting remotes or rewriting state.
_status_repo_sync_drift() {
	local sync_state="$HOME/.aidevops/cache/repo-sync-state.json"
	[[ -f "$sync_state" ]] && command -v jq >/dev/null 2>&1 || return 0
	jq -r '
		(now - 86400 | strftime("%Y-%m-%dT%H:%M:%SZ")) as $cutoff |
		(.repo_observations // {} | to_entries | sort_by(.key)[]) |
		if .value.last_result == "FAIL" and (.value.fail_runs // 0) >= 3 then
			"  Repo sync: FAIL " + .key + " (" + (.value.fail_runs | tostring) + " consecutive runs)"
		elif .value.last_result == "STALE" and (.value.stale_since // "") < $cutoff then
			"  Repo sync: STALE " + .key + " (since " + .value.stale_since + ")"
		else empty end
	' "$sync_state" 2>/dev/null || true
	return 0
}

# A service/program path is missing, or an interpreter's first script is gone.
_scheduler_program_missing() {
	local program="$1"
	local script="$2"
	if [[ "$program" == /* && ! -e "$program" ]]; then
		return 0
	fi
	if [[ "$program" == */bash || "$program" == */sh || "$program" == */zsh || "$program" == */python3 ]] &&
		[[ "$script" == /* && ! -e "$script" ]]; then
		return 0
	fi
	return 1
}

# Check loaded aidevops jobs only; never unload or change a user scheduler.
_status_missing_scheduler_programs() {
	local backend="$1"
	local program script label plist unit unit_file line
	local launchctl_name='launchctl'
	local -a argv=()
	if [[ "$backend" == "launchd" ]] && command -v launchctl >/dev/null 2>&1; then
		while read -r _ _ label; do
			[[ "$label" == sh.aidevops.* ]] || continue
			plist="$HOME/Library/LaunchAgents/$label.plist"
			if [[ ! -f "$plist" ]]; then
				printf '  Scheduler: %s has no plist at expected path; remove: %s bootout gui/%s/%s\n' "$label" "$launchctl_name" "$(id -u)" "$label"
				continue
			fi
			command -v plutil >/dev/null 2>&1 || continue
			program=$(plutil -extract ProgramArguments.0 raw -o - "$plist" 2>/dev/null) || continue
			script=$(plutil -extract ProgramArguments.1 raw -o - "$plist" 2>/dev/null) || script=""
			if _scheduler_program_missing "$program" "$script"; then
				printf '  Scheduler: %s missing program/script; remove: %s bootout gui/%s/%s\n' "$label" "$launchctl_name" "$(id -u)" "$label"
			fi
		done < <(launchctl list 2>/dev/null)
	elif [[ "$backend" == "$HEALTH_SYSTEMD_BACKEND" ]] && aidevops_systemd_host && command -v systemctl >/dev/null 2>&1; then
		while read -r unit _; do
			[[ "$unit" == aidevops-*.service ]] || continue
			unit_file=$(systemctl --user show "$unit" --property=FragmentPath --value 2>/dev/null) || continue
			[[ -f "$unit_file" ]] || continue
			line=$(grep -m1 '^ExecStart=' "$unit_file" 2>/dev/null) || continue
			read -r -a argv <<<"${line#ExecStart=}"
			program="${argv[0]:-}"
			script="${argv[1]:-}"
			if _scheduler_program_missing "$program" "$script"; then
				printf '  Scheduler: %s missing program/script; remove: systemctl --user disable --now %s\n' "$unit" "$unit"
			fi
		done < <(systemctl --user list-unit-files --no-legend 'aidevops-*.service' 2>/dev/null)
	fi
	return 0
}

#######################################
# Report the systemd user timer (GH#41510); a stale cron marker on a systemd
# host is shown as residue rather than as the active scheduler.
#######################################
_status_systemd() {
	local timer_unit="${SYSTEMD_UNIT_NAME}.timer"
	local active_state="" enabled_state=""
	echo "  Scheduler: systemd user timer"
	echo "  Unit:      ${timer_unit}"
	if ! command -v systemctl >/dev/null 2>&1; then
		echo -e "  Status:    ${YELLOW}systemctl unavailable${NC}"
		return 0
	fi
	active_state=$(systemctl --user is-active "$timer_unit" 2>/dev/null) || true
	enabled_state=$(systemctl --user is-enabled "$timer_unit" 2>/dev/null) || true
	if [[ "$active_state" == "active" ]]; then
		echo -e "  Status:    ${GREEN}active${NC} (${enabled_state:-unknown})"
	elif [[ ! -f "${SYSTEMD_SERVICE_DIR}/${timer_unit}" ]]; then
		echo -e "  Status:    ${YELLOW}not installed${NC}"
	else
		echo -e "  Status:    ${YELLOW}${active_state:-inactive}${NC} (${enabled_state:-unknown})"
	fi
	if grep -qF -- "$CRON_MARKER" <<<"$(crontab -l 2>/dev/null)"; then
		echo -e "  Residue:   ${YELLOW}stale cron entry${NC} (remove: repo-aidevops-health-helper.sh disable, then enable)"
	fi
	return 0
}

#######################################
# Print scheduler state for the active backend
# Arguments:
#   $1 - backend (systemd|launchd|cron)
#######################################
_status_scheduler() {
	local backend="$1"
	if [[ "$backend" == "$HEALTH_SYSTEMD_BACKEND" ]]; then
		_status_systemd
	elif [[ "$backend" == "launchd" ]]; then
		if _launchd_is_loaded; then
			local launchctl_info pid exit_code
			launchctl_info=$(launchctl list 2>/dev/null | grep -F "$LAUNCHD_LABEL" || true)
			pid=$(echo "$launchctl_info" | awk '{print $1}')
			exit_code=$(echo "$launchctl_info" | awk '{print $2}')
			echo -e "  Scheduler: launchd (macOS LaunchAgent)"
			echo -e "  Status:    ${GREEN}loaded${NC}"
			echo "  Label:     $LAUNCHD_LABEL"
			echo "  PID:       ${pid:--}"
			echo "  Last exit: ${exit_code:--}"
			if [[ -f "$LAUNCHD_PLIST" ]]; then
				local interval
				interval=$(grep -A1 'StartInterval' "$LAUNCHD_PLIST" 2>/dev/null | grep integer | grep -oE '[0-9]+' || true)
				[[ -n "$interval" ]] && echo "  Interval:  every ${interval}s ($((interval / 60)) min)"
				echo "  Plist:     $LAUNCHD_PLIST"
			fi
		else
			echo -e "  Scheduler: launchd (macOS LaunchAgent)"
			echo -e "  Status:    ${YELLOW}not loaded${NC}"
		fi
	else
		if grep -q -- "$CRON_MARKER" <<<"$(crontab -l 2>/dev/null)"; then
			local cron_entry
			cron_entry=$(crontab -l 2>/dev/null | grep "$CRON_MARKER")
			echo -e "  Scheduler: cron"
			echo -e "  Status:    ${GREEN}enabled${NC}"
			echo "  Schedule:  $(echo "$cron_entry" | awk '{print $1, $2, $3, $4, $5}')"
		else
			echo -e "  Scheduler: cron"
			echo -e "  Status:    ${YELLOW}disabled${NC}"
		fi
	fi
	return 0
}

cmd_status() {
	ensure_dirs

	local backend
	backend="$(_get_scheduler_backend)"

	echo ""
	echo -e "${BOLD:-}${HEALTH_DISPLAY_NAME} status${NC}"
	echo "----------------------------"
	echo ""

	_status_scheduler "$backend"

	# Show configured parent directories
	echo ""
	echo "  Configured parent directories:"
	local dir
	local parent_dirs_raw
	parent_dirs_raw=$(get_parent_dirs)
	{
		while IFS= read -r dir; do
			[[ -z "$dir" ]] && continue
			dir="${dir/#\~/$HOME}"
			if [[ -d "$dir" ]]; then
				local count
				count=$(find "$dir" -maxdepth 1 -mindepth 1 -type d 2>/dev/null | wc -l | tr -d ' ')
				echo "    $dir ($count subdirs)"
			else
				echo -e "    ${YELLOW}$dir (not found)${NC}"
			fi
		done
	} <<<"$parent_dirs_raw"

	# Show state file info
	if [[ -f "$STATE_FILE" ]] && command -v jq &>/dev/null; then
		local last_sync last_bumped last_bump_skipped last_bump_failed
		local last_registered_config_missing last_missing_folder last_no_init total_bumped total_failed
		last_sync=$(jq -r '.last_sync // "never"' "$STATE_FILE" 2>/dev/null)
		last_bumped=$(jq -r '.last_bumped // .last_synced // 0' "$STATE_FILE" 2>/dev/null)
		last_bump_skipped=$(jq -r '.last_bump_skipped // .last_skipped // 0' "$STATE_FILE" 2>/dev/null)
		last_bump_failed=$(jq -r '.last_bump_failed // .last_failed // 0' "$STATE_FILE" 2>/dev/null)
		last_registered_config_missing=$(jq -r '.last_registered_config_missing // 0' "$STATE_FILE" 2>/dev/null)
		last_missing_folder=$(jq -r '.last_missing_folder // 0' "$STATE_FILE" 2>/dev/null)
		last_no_init=$(jq -r '.last_no_init // 0' "$STATE_FILE" 2>/dev/null)
		total_bumped=$(jq -r '.total_bumped // .total_synced // 0' "$STATE_FILE" 2>/dev/null)
		total_failed=$(jq -r '.total_failed // 0' "$STATE_FILE" 2>/dev/null)

		echo ""
		echo "  Last check:   $last_sync"
		echo "  Last result:  ${last_bumped} bumped, ${last_bump_skipped} bump-skipped, ${last_bump_failed} bump-failed"
		echo "                ${last_registered_config_missing} registered-config-missing, ${last_missing_folder} missing-folder, ${last_no_init} no-init"
		echo "  Lifetime:     ${total_bumped} total bumped, ${total_failed} total failed"
		local trust_counts
		trust_counts=$(jq -r '.last_trust_workflows // empty | "\(.installed_pr) installed-pr, \(.present) present, \(.skipped) skipped, \(.failed) failed"' "$STATE_FILE" 2>/dev/null || true)
		[[ -n "$trust_counts" ]] && echo "  Trust wf:     ${trust_counts}"
	fi
	_status_repo_sync_drift
	_status_missing_scheduler_programs "$backend"

	# Check env var overrides
	if [[ "${AIDEVOPS_REPO_HEALTH:-}" == "false" ]]; then
		echo ""
		echo -e "  ${YELLOW}Note: AIDEVOPS_REPO_HEALTH=false is set (overrides scheduler)${NC}"
	fi

	echo ""
	return 0
}
