#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# Auto-Update Scheduler Sub-Library -- Platform-aware enable/disable for
# launchd (macOS), systemd (Linux), and cron (fallback).
# =============================================================================
# Extracted from auto-update-helper.sh to keep the orchestrator under the
# 1500-line file-size-debt threshold.
#
# Usage: source "${SCRIPT_DIR}/auto-update-helper-scheduler.sh"
#
# Dependencies:
#   - shared-constants.sh (print_error, print_info, print_success, GREEN,
#     YELLOW, NC, get_feature_toggle, is_feature_enabled)
#   - auto-update-helper-check.sh (get_local_version, update_state)
#   - Orchestrator helpers: ensure_dirs, log_info, log_warn, log_error,
#     _resolve_status_backend, _remove_auto_update_cron_duplicate
#   - Orchestrator constants: LAUNCHD_LABEL, LAUNCHD_DIR, LAUNCHD_PLIST,
#     SYSTEMD_SERVICE_DIR, SYSTEMD_UNIT_NAME, CRON_MARKER, LOG_FILE,
#     DEFAULT_INTERVAL, INSTALL_DIR, SCRIPT_DIR
#
# Part of aidevops framework: https://aidevops.sh

# Apply strict mode only when executed directly (not when sourced)
[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

# Include guard
[[ -n "${_AUTO_UPDATE_SCHEDULER_LIB_LOADED:-}" ]] && return 0
_AUTO_UPDATE_SCHEDULER_LIB_LOADED=1

# Defensive SCRIPT_DIR fallback
if [[ -z "${SCRIPT_DIR:-}" ]]; then
    _lib_path="${BASH_SOURCE[0]%/*}"
    [[ "$_lib_path" == "${BASH_SOURCE[0]}" ]] && _lib_path="."
    SCRIPT_DIR="$(cd "$_lib_path" && pwd)"
    unset _lib_path
fi

_auto_update_scheduler_dir="${BASH_SOURCE[0]%/*}"
[[ "$_auto_update_scheduler_dir" == "${BASH_SOURCE[0]}" ]] && _auto_update_scheduler_dir="."
# shellcheck source=plist-env-overrides-lib.sh
source "${_auto_update_scheduler_dir}/plist-env-overrides-lib.sh"
# Shared scheduler helpers only; keeps the caller's AIDEVOPS_SCHEDULER override intact
# shellcheck source=platform-detect.sh
AIDEVOPS_PLATFORM_LIBRARY_ONLY=1 source "${_auto_update_scheduler_dir}/platform-detect.sh"
unset _auto_update_scheduler_dir

# --- Functions ---

#######################################
# Detect scheduler backend for current platform
# Sources platform-detect.sh for accurate detection (GH#17695 Finding C).
# An explicit AIDEVOPS_SCHEDULER wins and is used as-is here (GH#41262); the
# shared resolver (aidevops_scheduler_backend) validates it for install decisions.
# Returns: "launchd" on macOS, "systemd" or "cron" on Linux
#######################################
_get_scheduler_backend() {
	# Source platform-detect.sh if AIDEVOPS_SCHEDULER is not already set
	if [[ -z "${AIDEVOPS_SCHEDULER:-}" ]]; then
		local _pd_path
		_pd_path="$(dirname "${BASH_SOURCE[0]}")/platform-detect.sh"
		if [[ -f "$_pd_path" ]]; then
			# shellcheck source=platform-detect.sh
			source "$_pd_path"
		fi
	fi
	# Fall back to simple uname check if platform-detect.sh unavailable
	if [[ -n "${AIDEVOPS_SCHEDULER:-}" ]]; then
		echo "$AIDEVOPS_SCHEDULER"
	elif [[ "$(uname)" == "Darwin" ]]; then
		echo "launchd"
	else
		echo "cron"
	fi
	return 0
}

#######################################
# Check if the auto-update LaunchAgent is loaded
# Returns: 0 if loaded, 1 if not
#######################################
_launchd_is_loaded() {
	# Use a variable to avoid SIGPIPE (141) when grep -q exits early
	# under set -o pipefail (t1265)
	local output
	output=$(launchctl list 2>/dev/null) || true
	[[ "$output" == *"$LAUNCHD_LABEL"* ]]
	return $?
}

#######################################
# GH#41204: is the auto-update job registered in the live GUI domain?
# `launchctl list` (above) is fine for cleanup decisions, but on a headless
# Mac it can match a job that no domain will ever run, so health/status use
# this stricter check.
# Returns: 0 if registered, 1 otherwise
#######################################
_launchd_is_running_in_domain() {
	# GH#41252: a registered system LaunchDaemon twin counts as running
	launchd_label_active "$LAUNCHD_LABEL"
	return $?
}

#######################################
# GH#41204: print the headless-domain advisory and an error.
#######################################
_launchd_print_domain_unavailable() {
	local line
	while IFS= read -r line; do
		print_warning "$line"
	done < <(launchd_domain_advisory)
	print_error "Auto-update LaunchAgent not loaded: $(launchd_domain_unavailable_reason)"
	return 0
}

#######################################
# Check if the user crontab holds the auto-update marker
# Returns: 0 if present, 1 otherwise
#######################################
_crontab_has_marker() {
	local crontab_text=""
	crontab_text=$(crontab -l 2>/dev/null) || crontab_text=""
	[[ "$crontab_text" == *"$CRON_MARKER"* ]]
	return $?
}

#######################################
# Query whether the auto-update LaunchAgent job has a running process
# Returns: 0 running (PID present), 1 loaded and idle, 2 query failed
#######################################
_launchd_is_running() {
	local output=""
	output=$(launchctl list "$LAUNCHD_LABEL" 2>/dev/null) || return 2
	[[ "$output" =~ \"PID\"[[:space:]]*= ]] && return 0
	return 1
}

#######################################
# Replace the loaded plist with a validated staged copy and reload it,
# restoring and reloading the previous plist if the new one fails to load.
# Arguments:
#   $1 - staged plist path (already validated)
#   $2 - backup path holding the previous plist
# Returns: 0 on success, 1 on failure (previous job restored when possible)
#######################################
_launchd_swap_plist() {
	local staged="$1"
	local backup="$2"
	launchctl unload "$LAUNCHD_PLIST" 2>/dev/null || true
	if cp "$staged" "$LAUNCHD_PLIST" && launchctl load -w "$LAUNCHD_PLIST" 2>/dev/null; then
		return 0
	fi
	print_error "Failed to reload LaunchAgent with refreshed config: $LAUNCHD_LABEL"
	if cp "$backup" "$LAUNCHD_PLIST" && launchctl load -w "$LAUNCHD_PLIST" 2>/dev/null; then
		print_info "Restored previous LaunchAgent config ($LAUNCHD_LABEL)"
	else
		print_error "Rollback failed: previous LaunchAgent not reloaded; run: aidevops auto-update enable"
	fi
	return 1
}

#######################################
# Handle an already-loaded LaunchAgent: no-op when identical, defer while
# running or when the job state is unknown, otherwise rewrite and reload so
# service-PATH fixes reach existing installs (GH#40815)
# Arguments:
#   $1 - desired plist content
# Returns: 0 on success/deferred, 1 on reload failure
#######################################
_launchd_refresh_loaded() {
	local new_content="$1"
	local existing_content="" run_rc=0
	existing_content=$(cat "$LAUNCHD_PLIST" 2>/dev/null) || existing_content=""
	if [[ "$existing_content" == "$new_content" ]]; then
		print_info "Auto-update LaunchAgent already installed with identical config ($LAUNCHD_LABEL)"
		update_state "enable" "$(get_local_version)" "enabled"
		return 0
	fi
	_launchd_is_running || run_rc=$?
	if [[ "$run_rc" -ne 1 ]]; then
		local why="state unknown"
		[[ "$run_rc" -ne 0 ]] || why="running"
		print_info "Auto-update LaunchAgent ${why} ($LAUNCHD_LABEL); config refresh deferred"
		update_state "enable" "$(get_local_version)" "enabled"
		return 0
	fi
	local staged="" backup="" rc=0
	staged=$(mktemp) || return 1
	backup=$(mktemp) || {
		rm -f "$staged"
		return 1
	}
	printf '%s\n' "$new_content" >"$staged"
	if ! cp "$LAUNCHD_PLIST" "$backup"; then
		rc=1
	elif command -v plutil >/dev/null 2>&1 && ! plutil -lint -s "$staged" >/dev/null 2>&1; then
		print_error "Refreshed LaunchAgent plist failed validation; keeping current job ($LAUNCHD_LABEL)"
		rc=1
	elif _launchd_swap_plist "$staged" "$backup"; then
		print_info "Auto-update LaunchAgent config refreshed ($LAUNCHD_LABEL)"
		update_state "enable" "$(get_local_version)" "enabled"
	else
		rc=1
	fi
	rm -f "$staged" "$backup"
	return "$rc"
}

#######################################
# Generate auto-update LaunchAgent plist content
# Arguments:
#   $1 - script_path
#   $2 - interval_seconds
#   $3 - env_path
#######################################
_generate_auto_update_plist() {
	local script_path="$1"
	local interval_seconds="$2"
	local env_path="$3"
	env_path=$(aidevops_launchd_sanitized_path "$env_path")
	local env_overrides_xml
	env_overrides_xml=$(_build_plist_env_overrides_xml "$LAUNCHD_LABEL")

	cat <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>${LAUNCHD_LABEL}</string>
	<key>ProgramArguments</key>
	<array>
		<string>${script_path}</string>
		<string>check</string>
	</array>
	<key>StartInterval</key>
	<integer>${interval_seconds}</integer>
	<key>StandardOutPath</key>
	<string>${LOG_FILE}</string>
	<key>StandardErrorPath</key>
	<string>${LOG_FILE}</string>
	<key>EnvironmentVariables</key>
	<dict>
		<key>PATH</key>
		<string>${env_path}</string>
${env_overrides_xml}	</dict>
	<key>RunAtLoad</key>
	<false/>
	<key>KeepAlive</key>
	<false/>
</dict>
</plist>
EOF
	return 0
}

#######################################
# Migrate existing cron entry to launchd (macOS only)
# Called automatically when cmd_enable runs on macOS
# Arguments:
#   $1 - script_path
#   $2 - interval_seconds
#######################################
_migrate_cron_to_launchd() {
	local script_path="$1"
	local interval_seconds="$2"

	# Check if cron entry exists
	if ! _crontab_has_marker; then
		return 0
	fi

	# Skip migration if launchd agent already loaded (t1265)
	if _launchd_is_loaded; then
		log_info "LaunchAgent already loaded — removing stale cron entry only"
	else
		log_info "Migrating auto-update from cron to launchd..."

		# Generate and write plist
		mkdir -p "$LAUNCHD_DIR"
		_generate_auto_update_plist "$script_path" "$interval_seconds" "${PATH}" >"$LAUNCHD_PLIST"

		# Load into launchd
		if launchctl load -w "$LAUNCHD_PLIST" 2>/dev/null; then
			log_info "LaunchAgent loaded: $LAUNCHD_LABEL"
		else
			log_error "Failed to load LaunchAgent during migration"
			return 1
		fi
	fi

	_remove_cron_marker_entry

	log_info "Migration complete: auto-update now managed by launchd"
	return 0
}

#######################################
# Remove the auto-update cron entry (migration cleanup)
#######################################
_remove_cron_marker_entry() {
	local temp_cron
	temp_cron=$(mktemp)
	if crontab -l 2>/dev/null | grep -vF "$CRON_MARKER" >"$temp_cron"; then
		crontab "$temp_cron"
	else
		crontab -r 2>/dev/null || true
	fi
	rm -f "$temp_cron"
	return 0
}

#######################################
# GH#41252: install auto-update as a system LaunchDaemon twin (headless Mac,
# no gui/<uid> domain). Same label, runs as the current user; the LaunchAgent
# copy is retired so the job never runs twice.
# Arguments:
#   $1 - desired plist content
#   $2 - interval (minutes)
#   $3 - script_path
# Returns: 0 on success, 1 on failure
#######################################
_cmd_enable_launchd_daemon() {
	local new_content="$1"
	local interval="$2"
	local script_path="$3"

	local daemon_label
	daemon_label=$(launchd_daemon_label "$LAUNCHD_LABEL") || daemon_label="$LAUNCHD_LABEL"
	if ! launchd_daemon_install_content "$LAUNCHD_LABEL" "$new_content" "$LAUNCHD_PLIST"; then
		print_error "Failed to install LaunchDaemon: $daemon_label (${LAUNCHD_DAEMON_LAST_ERROR:-unknown error})"
		return 1
	fi
	# A leftover cron entry would run the job a second time
	if _crontab_has_marker; then
		_remove_cron_marker_entry
	fi
	update_state "enable" "$(get_local_version)" "enabled"
	print_success "Auto-update enabled (every ${interval} minutes)"
	echo ""
	echo "  Scheduler: launchd (system LaunchDaemon as $(launchd_daemon_user))"
	echo "  Label:     $daemon_label"
	echo "  Plist:     $(launchd_daemon_plist_path "$LAUNCHD_LABEL")"
	echo "  Script:    $script_path"
	echo "  Logs:      $LOG_FILE"
	echo ""
	echo "  Disable with: aidevops auto-update disable"
	echo "  Check now:    aidevops auto-update check"
	return 0
}

#######################################
# Install auto-update as a macOS LaunchAgent
# Args: $1 = script_path, $2 = interval (minutes)
# Returns: 0 on success, 1 on failure
#######################################
_cmd_enable_launchd() {
	local script_path="$1"
	local interval="$2"
	local interval_seconds=$((interval * 60))

	# GH#41252: headless Mac with a daemon twin (installed, or opted in) runs
	# as a system LaunchDaemon instead of a LaunchAgent.
	local daemon_mode=0
	if launchd_daemon_mode "$LAUNCHD_LABEL"; then
		daemon_mode=1
	elif ! launchd_domain_available; then
		# GH#41204: without a GUI domain a legacy load "succeeds" but never runs.
		_launchd_print_domain_unavailable
		return 1
	fi

	# Migrate from old label if present (t1260)
	local old_label="com.aidevops.auto-update"
	local old_plist="${LAUNCHD_DIR}/${old_label}.plist"
	local launchctl_listing=""
	launchctl_listing=$(launchctl list 2>/dev/null) || launchctl_listing=""
	if [[ "$launchctl_listing" == *"$old_label"* ]]; then
		launchctl unload -w "$old_plist" 2>/dev/null || true
		log_info "Unloaded old LaunchAgent: $old_label"
	fi
	rm -f "$old_plist"

	# Auto-migrate existing cron entry if present (daemon mode removes it itself)
	if [[ "$daemon_mode" -eq 0 ]]; then
		_migrate_cron_to_launchd "$script_path" "$interval_seconds"
	fi

	mkdir -p "$LAUNCHD_DIR"

	# Create named symlink so macOS System Settings shows "aidevops-auto-update"
	# instead of the raw script name (t1260). Preserve an already-correct link
	# so recurring enable checks do not register a new background item.
	local bin_dir="$HOME/.aidevops/bin"
	mkdir -p "$bin_dir"
	local display_link="$bin_dir/aidevops-auto-update"
	aidevops_ensure_symlink_target "$script_path" "$display_link" || return 1

	# Generate plist content and compare to existing (t1265)
	local new_content
	new_content=$(_generate_auto_update_plist "$display_link" "$interval_seconds" "${PATH}")

	if [[ "$daemon_mode" -eq 1 ]]; then
		_cmd_enable_launchd_daemon "$new_content" "$interval" "$script_path"
		return $?
	fi

	# Skip if already loaded with identical config (avoids macOS notification)
	if _launchd_is_loaded && [[ -f "$LAUNCHD_PLIST" ]]; then
		_launchd_refresh_loaded "$new_content"
		return $?
	fi

	echo "$new_content" >"$LAUNCHD_PLIST"

	if launchd_run_capture load -w "$LAUNCHD_PLIST" && _launchd_is_running_in_domain; then
		update_state "enable" "$(get_local_version)" "enabled"
		print_success "Auto-update enabled (every ${interval} minutes)"
		echo ""
		echo "  Scheduler: launchd (macOS LaunchAgent)"
		echo "  Label:     $LAUNCHD_LABEL"
		echo "  Plist:     $LAUNCHD_PLIST"
		echo "  Script:    $script_path"
		echo "  Logs:      $LOG_FILE"
		echo ""
		echo "  Disable with: aidevops auto-update disable"
		echo "  Check now:    aidevops auto-update check"
	else
		print_error "Failed to load LaunchAgent: $LAUNCHD_LABEL (not registered in $(launchd_domain))"
		[[ -n "$LAUNCHD_LAST_STDERR" ]] && print_error "launchctl: $LAUNCHD_LAST_STDERR"
		return 1
	fi
	return 0
}

#######################################
# Install auto-update as a Linux systemd user timer
# Args: $1 = script_path, $2 = interval (minutes)
# Returns: 0 on success, falls back to cron on failure
# Modelled on worker-watchdog.sh:_install_systemd() (GH#17691)
#######################################
_render_auto_update_systemd_units() {
	local script_path="$1"
	local interval="$2"
	local interval_sec
	interval_sec=$((interval * 60))
	# Floor matches SYSTEMD_MIN_TIMEOUT_SEC in auto-update-helper.sh (GH#37991).
	local timeout_sec="$interval_sec"
	if [[ "$timeout_sec" -lt "${SYSTEMD_MIN_TIMEOUT_SEC:-600}" ]]; then
		timeout_sec="${SYSTEMD_MIN_TIMEOUT_SEC:-600}"
	fi

	# TimeoutStartSec = one interval, floored: a version update (setup.sh ~80-110s)
	# or the daily skill re-import routinely exceeded the former 120s and was killed.
	# shellcheck disable=SC1078,SC1079  # Quote the script path inside bash -lc for paths containing spaces
	AUTO_UPDATE_SERVICE_CONTENT="[Unit]
Description=aidevops auto-update
After=network.target

[Service]
Type=oneshot
KillMode=control-group
ExecStart=/usr/bin/env bash -lc $(aidevops_systemd_login_exec "\"${script_path}\" check")
$(aidevops_systemd_path_env)
TimeoutStartSec=${timeout_sec}
Nice=10
IOSchedulingClass=idle
StandardOutput=append:${LOG_FILE}
StandardError=append:${LOG_FILE}
"

	# OnActiveSec gives a restarted timer a base; OnBootSec alone is already
	# past and OnUnitActiveSec has none until the service runs (GH#41903).
	AUTO_UPDATE_TIMER_CONTENT="[Unit]
Description=aidevops auto-update Timer

[Timer]
OnActiveSec=${interval_sec}
OnBootSec=${interval_sec}
OnUnitActiveSec=${interval_sec}
Persistent=true

[Install]
WantedBy=timers.target
"
	return 0
}

_refresh_auto_update_systemd_units() {
	local script_path="$1" interval="$2"
	local force_reload="${3:-0}"
	local AUTO_UPDATE_SERVICE_CONTENT="" AUTO_UPDATE_TIMER_CONTENT=""
	local pending_reload="${SYSTEMD_SERVICE_DIR}/${SYSTEMD_UNIT_NAME}.reload-pending"
	local unit content target temp changed=0
	_render_auto_update_systemd_units "$script_path" "$interval"
	mkdir -p "$SYSTEMD_SERVICE_DIR" || return 1
	for unit in service timer; do
		target="${SYSTEMD_SERVICE_DIR}/${SYSTEMD_UNIT_NAME}.${unit}"
		if [[ "$unit" == service ]]; then
			content="$AUTO_UPDATE_SERVICE_CONTENT"
		else
			content="$AUTO_UPDATE_TIMER_CONTENT"
		fi
		if [[ -f "$target" ]] && printf '%s' "$content" | cmp -s - "$target"; then
			continue
		fi
		# Persist before replacement so partial writes also trigger a later reload.
		touch "$pending_reload" || return 1
		temp=$(mktemp "${target}.tmp.XXXXXX") || return 1
		if ! printf '%s' "$content" >"$temp" || ! chmod 644 "$temp" || ! mv -f "$temp" "$target"; then
			rm -f "$temp"
			return 1
		fi
		log_info "Updated systemd unit ${SYSTEMD_UNIT_NAME}.${unit}"
		changed=1
	done
	if [[ "$changed" -eq 1 || "$force_reload" -eq 1 || -f "$pending_reload" ]]; then
		touch "$pending_reload" || return 1
		# Status 2 distinguishes manager failure from unit-file errors for fallback.
		systemctl --user daemon-reload || return 2
		rm -f "$pending_reload" || return 1
		# Changed units only reach an elapsed timer after a restart (GH#41903).
		aidevops_systemd_rearm_timer "${SYSTEMD_UNIT_NAME}.timer" ||
			log_warn "Could not re-arm elapsed ${SYSTEMD_UNIT_NAME}.timer; run: systemctl --user restart ${SYSTEMD_UNIT_NAME}.timer"
	fi
	return 0
}

_cmd_enable_systemd() {
	local script_path="$1"
	local interval="$2"
	local service_file="${SYSTEMD_SERVICE_DIR}/${SYSTEMD_UNIT_NAME}.service"
	local timer_file="${SYSTEMD_SERVICE_DIR}/${SYSTEMD_UNIT_NAME}.timer"
	local refresh_status=0
	_refresh_auto_update_systemd_units "$script_path" "$interval" 1 || refresh_status=$?
	if [[ "$refresh_status" -eq 2 ]]; then
		print_error "Failed to reload systemd user manager; not falling back to cron on a systemd host" >&2
		return 1
	elif [[ "$refresh_status" -ne 0 ]]; then
		return 1
	fi

	if ! systemctl --user enable --now "${SYSTEMD_UNIT_NAME}.timer"; then
		print_error "Failed to enable systemd timer (systemctl error above); not falling back to cron on a systemd host" >&2
		return 1
	fi

	_remove_auto_update_cron_duplicate
	update_state "enable" "$(get_local_version)" "enabled"

	print_success "Auto-update enabled (every ${interval} minutes)"
	echo ""
	echo "  Scheduler: systemd user timer"
	echo "  Unit:      ${SYSTEMD_UNIT_NAME}.timer"
	echo "  Service:   ${service_file}"
	echo "  Timer:     ${timer_file}"
	echo "  Logs:      ${LOG_FILE}"
	echo ""
	echo "  Disable with: aidevops auto-update disable"
	echo "  Check now:    aidevops auto-update check"
	echo ""
	# Check linger state so the timer survives logout on headless/server Linux hosts.
	_print_linger_status
	return 0
}

#######################################
# Disable auto-update systemd user timer
# Returns: 0 on success
#######################################
_cmd_disable_systemd() {
	local had_entry=false

	if systemctl --user is-enabled "${SYSTEMD_UNIT_NAME}.timer" >/dev/null 2>&1; then
		had_entry=true
		systemctl --user disable --now "${SYSTEMD_UNIT_NAME}.timer" 2>/dev/null || true
	fi

	local service_file="${SYSTEMD_SERVICE_DIR}/${SYSTEMD_UNIT_NAME}.service"
	local timer_file="${SYSTEMD_SERVICE_DIR}/${SYSTEMD_UNIT_NAME}.timer"
	if [[ -f "$timer_file" ]]; then
		had_entry=true
		rm -f "$timer_file"
	fi
	if [[ -f "$service_file" ]]; then
		rm -f "$service_file"
	fi
	systemctl --user daemon-reload 2>/dev/null || true

	# Also remove any lingering cron entry
	if _crontab_has_marker; then
		local temp_cron
		temp_cron=$(mktemp)
		crontab -l 2>/dev/null | grep -vF "$CRON_MARKER" >"$temp_cron" || true
		crontab "$temp_cron"
		rm -f "$temp_cron"
		had_entry=true
	fi

	update_state "disable" "$(get_local_version)" "disabled"

	if [[ "$had_entry" == "true" ]]; then
		print_success "Auto-update disabled"
	else
		print_info "Auto-update was not enabled"
	fi
	return 0
}

#######################################
# Install auto-update as a Linux cron entry
# Args: $1 = script_path, $2 = interval (minutes)
# Returns: 0 on success
#######################################
_cmd_enable_cron() {
	local script_path="$1"
	local interval="$2"

	# Build cron expression
	local cron_expr="*/${interval} * * * *"
	local cron_line="$cron_expr $script_path check >> $LOG_FILE 2>&1 $CRON_MARKER"

	# cron was selected (no systemd, or AIDEVOPS_SCHEDULER=cron): say so when it
	# is absent instead of reporting a scheduler that was never installed (GH#41262)
	if ! command -v crontab >/dev/null 2>&1; then
		print_error "cron backend selected but crontab is not installed; install cron or unset AIDEVOPS_SCHEDULER"
		return 1
	fi

	# Get existing crontab (excluding our entry)
	local temp_cron
	temp_cron=$(mktemp)
	trap 'rm -f "${temp_cron:-}"' RETURN

	crontab -l 2>/dev/null | grep -v "$CRON_MARKER" >"$temp_cron" || true

	# Add our entry and install
	echo "$cron_line" >>"$temp_cron"
	crontab "$temp_cron"
	rm -f "$temp_cron"
	# One active backend: drop a timer left by an earlier systemd install
	aidevops_systemd_timer_remove "$SYSTEMD_UNIT_NAME"

	update_state "enable" "$(get_local_version)" "enabled"

	print_success "Auto-update enabled (every ${interval} minutes)"
	echo ""
	echo "  Schedule: $cron_expr"
	echo "  Script:   $script_path"
	echo "  Logs:     $LOG_FILE"
	echo ""
	echo "  Disable with: aidevops auto-update disable"
	echo "  Check now:    aidevops auto-update check"
	return 0
}

#######################################
# Enable auto-update scheduler (platform-aware)
# On macOS: installs LaunchAgent plist
# On Linux: installs crontab entry
#######################################
cmd_enable() {
	ensure_dirs

	# Parse flags (t2898): --idempotent skips the install when already loaded.
	# Existing callers retain the same behaviour because no flag = legacy path.
	local idempotent=0
	local _arg
	while [[ $# -gt 0 ]]; do
		_arg="$1"
		case "$_arg" in
		--idempotent)
			idempotent=1
			shift
			;;
		--)
			shift
			break
			;;
		*)
			# Forward unknown args to platform installers (none today).
			break
			;;
		esac
	done

	# Idempotent fast-path: setup.sh calls this on every release so the
	# daemon self-heals, and the existing user state must survive (interval
	# and env overrides are regenerated from config). A loaded cron entry is
	# a no-op; loaded systemd units and LaunchAgents are refreshed only when
	# the generated definition differs, so service-PATH fixes reach existing
	# installs (GH#40815). "Loaded but stalled" is surfaced by `health-check`.
	local loaded=0 backend
	if [[ "$idempotent" -eq 1 ]] && _daemon_is_loaded; then
		backend="$(_resolve_status_backend "$(_get_scheduler_backend)")"
		if [[ "$backend" == "systemd" ]]; then
			loaded=1
		elif [[ "$backend" != "launchd" ]]; then
			log_info "auto-update daemon already loaded (idempotent enable — no-op)"
			return 0
		fi
	fi

	# Read from JSONC config (handles env var > user config > defaults priority)
	local interval
	interval=$(get_feature_toggle update_interval "$DEFAULT_INTERVAL")
	# Validate interval is a positive integer
	if ! [[ "$interval" =~ ^[0-9]+$ ]] || [[ "$interval" -eq 0 ]]; then
		log_warn "updates.update_interval_minutes='${interval}' is not a positive integer — using default (${DEFAULT_INTERVAL}m)"
		interval="$DEFAULT_INTERVAL"
	fi
	local script_path="$HOME/.aidevops/agents/scripts/auto-update-helper.sh"

	# Verify the script exists at the deployed location
	if [[ ! -x "$script_path" ]]; then
		# Fall back to repo location
		script_path="$INSTALL_DIR/.agents/scripts/auto-update-helper.sh"
		if [[ ! -x "$script_path" ]]; then
			print_error "auto-update-helper.sh not found"
			return 1
		fi
	fi

	backend="$(_get_scheduler_backend)"
	if [[ "$loaded" -eq 1 ]]; then
		_refresh_auto_update_systemd_units "$script_path" "$interval"
		return $?
	fi

	if [[ "$backend" == "launchd" ]]; then
		_cmd_enable_launchd "$script_path" "$interval"
		return $?
	elif [[ "$backend" == "systemd" ]]; then
		_cmd_enable_systemd "$script_path" "$interval"
		return $?
	fi

	_cmd_enable_cron "$script_path" "$interval"
	return $?
}

#######################################
# Disable auto-update scheduler (platform-aware)
# On macOS: unloads and removes LaunchAgent plist
# On Linux: removes crontab entry or systemd timer
#######################################
cmd_disable() {
	local backend
	backend="$(_get_scheduler_backend)"

	if [[ "$backend" == "launchd" ]]; then
		local had_entry=false

		# GH#41252: remove the headless system LaunchDaemon twin as well
		if launchd_daemon_twin_installed "$LAUNCHD_LABEL" || launchd_daemon_registered "$LAUNCHD_LABEL"; then
			if launchd_daemon_remove "$LAUNCHD_LABEL"; then
				had_entry=true
			else
				# Keep state "enabled": the daemon would still run the job
				print_error "${LAUNCHD_DAEMON_LAST_ERROR:-LaunchDaemon ${LAUNCHD_LABEL} was not removed}"
				return 1
			fi
		fi

		if _launchd_is_loaded; then
			had_entry=true
			launchctl unload -w "$LAUNCHD_PLIST" 2>/dev/null || true
		fi

		if [[ -f "$LAUNCHD_PLIST" ]]; then
			had_entry=true
			rm -f "$LAUNCHD_PLIST"
		fi

		# Also remove any lingering cron entry (migration cleanup)
		if _crontab_has_marker; then
			local temp_cron
			temp_cron=$(mktemp)
			crontab -l 2>/dev/null | grep -vF "$CRON_MARKER" >"$temp_cron" || true
			crontab "$temp_cron"
			rm -f "$temp_cron"
			had_entry=true
		fi

		update_state "disable" "$(get_local_version)" "disabled"

		if [[ "$had_entry" == "true" ]]; then
			print_success "Auto-update disabled"
		else
			print_info "Auto-update was not enabled"
		fi
		return 0
	elif [[ "$backend" == "systemd" ]]; then
		_cmd_disable_systemd
		return $?
	fi

	# Linux: cron backend
	local temp_cron
	temp_cron=$(mktemp)
	trap 'rm -f "${temp_cron:-}"' RETURN

	local had_entry=false
	if _crontab_has_marker; then
		had_entry=true
	fi

	crontab -l 2>/dev/null | grep -v "$CRON_MARKER" >"$temp_cron" || true
	crontab "$temp_cron"
	rm -f "$temp_cron"
	# Disable also removes a timer left by an earlier systemd install (GH#41262)
	aidevops_systemd_timer_remove "$SYSTEMD_UNIT_NAME"

	update_state "disable" "$(get_local_version)" "disabled"

	if [[ "$had_entry" == "true" ]]; then
		print_success "Auto-update disabled"
	else
		print_info "Auto-update was not enabled"
	fi
	return 0
}

#######################################
# Print linger status row for systemd user timer.
# Linger allows the user manager to keep running after logout.
# Skips silently when loginctl is absent (containers) or when user is root.
# Args: none. Reads $USER from environment.
# Returns: 0
#######################################
_print_linger_status() {
	[[ "${USER:-}" == "root" ]] && return 0
	command -v loginctl &>/dev/null || return 0
	local _linger_state _linger_cmd
	_linger_state=$(loginctl show-user "$USER" -p Linger --value 2>/dev/null || true)
	_linger_cmd="sudo loginctl enable-linger $USER"
	if [[ "$_linger_state" == "yes" ]]; then
		echo -e "  Linger:    ${GREEN}yes${NC}"
	elif [[ "$_linger_state" == "no" ]]; then
		echo -e "  Linger:    ${YELLOW}no${NC} — timer stops on logout; fix: ${_linger_cmd}"
	else
		echo -e "  Linger:    ${YELLOW}unknown${NC} — run: ${_linger_cmd}"
	fi
	return 0
}

#######################################
# Daemon-loaded check (platform-aware) — t2898.
# Returns 0 if the auto-update daemon is loaded/installed under the active
# scheduler backend, 1 otherwise. Mirrors the platform detection in
# `_cmd_status_scheduler` but without the human-readable output.
#
# This is a "is the unit registered" check, not a "did it run recently"
# check. For freshness, see `cmd_health_check` which combines both.
#######################################
_daemon_is_loaded() {
	local backend
	backend="$(_resolve_status_backend "$(_get_scheduler_backend)")"

	if [[ "$backend" == "launchd" ]]; then
		_launchd_is_running_in_domain
		return $?
	fi

	if [[ "$backend" == "systemd" ]]; then
		# `is-active --quiet` is true when the timer is running (loaded AND
		# enabled in this session). Falls back to `is-enabled` for the case
		# where the timer is registered but the user just hasn't started it
		# yet (e.g. fresh setup before logout/login). Either is fine for
		# "the daemon is registered with the scheduler".
		if command -v systemctl &>/dev/null; then
			systemctl --user is-active --quiet "${SYSTEMD_UNIT_NAME}.timer" 2>/dev/null && return 0
			systemctl --user is-enabled --quiet "${SYSTEMD_UNIT_NAME}.timer" 2>/dev/null && return 0
		fi
		return 1
	fi

	# cron fallback (Linux without systemctl)
	_crontab_has_marker
	return $?
}
