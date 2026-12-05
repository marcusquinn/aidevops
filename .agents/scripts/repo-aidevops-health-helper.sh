#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# repo-aidevops-health-helper.sh — r914 daily repo-aidevops health keeper.
#
# Three drift checks across repos in ~/.config/aidevops/repos.json:
#
#   1. Stale local-config update (autonomous, safe). For each maintained
#      initialized_repos[] entry whose path contains an untracked .aidevops.json
#      with an older .version than the installed framework: update the local
#      metadata atomically. Legacy tracked configs are preserved and routed to
#      the audited linked-worktree migration plan.
#
#   2. Missing-folder detection (human-gated, follow-up task tNNN). For each
#      entry where path does not exist and entry is not archived: file or
#      update a needs-maintainer-review issue on marcusquinn/aidevops.
#      Rate-limited via REPOS_DRIFT_FLAG_INTERVAL_DAYS (default 7).
#
#   3. No-init detection (human-gated, follow-up task tNNN). For each git repo
#      in git_parent_dirs[] not tracked in initialized_repos[] and without a
#      .aidevops-skip marker or .aidevops.json: file or update an issue.
#      Same rate-limit rules.
#
# Follows the auto-update-helper.sh / repo-sync-helper.sh pattern for
# scheduler management (launchd on darwin, systemd user timer on linux).
#
# Usage:
#   repo-aidevops-health-helper.sh enable   Install daily scheduler (launchd/systemd/cron)
#   repo-aidevops-health-helper.sh disable  Remove scheduler
#   repo-aidevops-health-helper.sh status   Show current state and last run results
#   repo-aidevops-health-helper.sh check    One-shot: run all three drift checks now
#   repo-aidevops-health-helper.sh run      Alias for 'check' (matches r914 routine run: spec)
#   repo-aidevops-health-helper.sh logs [--tail N]  View logs
#   repo-aidevops-health-helper.sh help     Show this help
#
# Configuration:
#   ~/.config/aidevops/repos.json            initialized_repos[] + git_parent_dirs[]
#   AIDEVOPS_REPO_HEALTH=false               Disable even if scheduler is installed
#   AIDEVOPS_REPO_HEALTH_INTERVAL=1440       Minutes between runs (default 1440 = daily)
#   REPOS_DRIFT_FLAG_INTERVAL_DAYS=7         Min days between re-flagging the same drift
#   AIDEVOPS_REPO_HEALTH_DRY_RUN=1           Log detections without writes or issue creation
#
# Logs: ~/.aidevops/logs/repo-aidevops-health.log
# State: ~/.aidevops/cache/repo-aidevops-health-state.json (includes last_flagged timestamps)

set -euo pipefail

# Resolve symlinks to find real script location
_resolve_script_path() {
	local src="${BASH_SOURCE[0]}"
	while [[ -L "$src" ]]; do
		local dir
		dir="$(cd "$(dirname "$src")" && pwd)" || return 1
		src="$(readlink "$src")"
		[[ "$src" != /* ]] && src="$dir/$src"
	done
	cd "$(dirname "$src")" && pwd
}
SCRIPT_DIR="$(_resolve_script_path)" || exit
unset -f _resolve_script_path
source "${SCRIPT_DIR}/shared-constants.sh"
# shellcheck source=aidevops-cli/repo-discovery-lib.sh
source "${SCRIPT_DIR}/aidevops-cli/repo-discovery-lib.sh"
# Shared scheduler helpers only; keeps the caller's AIDEVOPS_SCHEDULER override intact
# shellcheck source=platform-detect.sh
AIDEVOPS_PLATFORM_LIBRARY_ONLY=1 source "${SCRIPT_DIR}/platform-detect.sh"
# shellcheck source=aidevops-cli/aidevops-project-config-lib.sh
source "${SCRIPT_DIR}/aidevops-cli/aidevops-project-config-lib.sh"
# shellcheck source=repo-onboarding-audit-lib.sh
source "${SCRIPT_DIR}/repo-onboarding-audit-lib.sh"
# shellcheck source=/dev/null
if [[ -f "${SCRIPT_DIR}/shared-gh-wrappers.sh" ]]; then
	source "${SCRIPT_DIR}/shared-gh-wrappers.sh"
fi

init_log_file

# Configuration
readonly CONFIG_FILE="$HOME/.config/aidevops/repos.json"
readonly LOCK_DIR="$HOME/.aidevops/locks"
readonly LOCK_FILE="$LOCK_DIR/repo-aidevops-health.lock"
readonly LOG_FILE="$HOME/.aidevops/logs/repo-aidevops-health.log"
readonly STATE_FILE="$HOME/.aidevops/cache/repo-aidevops-health-state.json"
readonly HEALTH_SYSTEMD_BACKEND="systemd"
readonly HEALTH_DISPLAY_NAME="Repo aidevops health"
readonly CRON_MARKER="# aidevops-repo-aidevops-health"
readonly DEFAULT_INTERVAL=1440
readonly REPO_AIDEVOPS_HEALTH_SCHEDULE='daily(@03:30)'
readonly LAUNCHD_LABEL="sh.aidevops.repo-aidevops-health"
readonly LAUNCHD_DIR="$HOME/Library/LaunchAgents"
readonly LAUNCHD_PLIST="${LAUNCHD_DIR}/${LAUNCHD_LABEL}.plist"
readonly SYSTEMD_SERVICE_DIR="$HOME/.config/systemd/user"
readonly SYSTEMD_UNIT_NAME="aidevops-repo-aidevops-health"
readonly INSTALL_DIR="$HOME/Git/aidevops"
readonly DEFAULT_PARENT_DIRS=("$HOME/Git")

#######################################
# Logging
#######################################
log() {
	local level="$1"
	shift
	local timestamp
	timestamp="$(date '+%Y-%m-%d %H:%M:%S')"
	echo "[$timestamp] [$level] $*" >>"$LOG_FILE"
	return 0
}

log_info() {
	log "INFO" "$@"
	return 0
}
log_warn() {
	log "WARN" "$@"
	return 0
}
log_error() {
	log "ERROR" "$@"
	return 0
}

#######################################
# Ensure required directories exist
#######################################
ensure_dirs() {
	mkdir -p "$LOCK_DIR" "$HOME/.aidevops/logs" "$HOME/.aidevops/cache" 2>/dev/null || true
	return 0
}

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
	elif [[ -d /run/systemd/system ]]; then
		# Standalone fallback only (platform-detect.sh absent), as in repo-sync-helper.sh.
		echo "$HEALTH_SYSTEMD_BACKEND"
	else
		echo "cron"
	fi
	return 0
}

#######################################
# Check if the repo-aidevops-health LaunchAgent is loaded
# Returns: 0 if loaded, 1 if not
#######################################
_launchd_is_loaded() {
	# Use a variable to avoid SIGPIPE (141) when grep -q exits early
	# under set -o pipefail (t1265)
	local output
	output=$(launchctl list 2>/dev/null) || true
	grep -qF -- "$LAUNCHD_LABEL" <<<"$output"
	return $?
}

#######################################
# Generate repo-aidevops-health LaunchAgent plist content
# Arguments:
#   $1 - script_path
#   $2 - interval_seconds (legacy fallback label; schedule is canonical)
#   $3 - env_path
#######################################
_generate_plist() {
	local script_path="$1"
	local env_path="${3:-${2:-}}"
	if [[ -z "$env_path" ]]; then
		return 1
	fi
	env_path=$(aidevops_launchd_sanitized_path "$env_path")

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
	<key>StartCalendarInterval</key>
	<dict>
		<key>Hour</key>
		<integer>3</integer>
		<key>Minute</key>
		<integer>30</integer>
	</dict>
	<key>StandardOutPath</key>
	<string>${LOG_FILE}</string>
	<key>StandardErrorPath</key>
	<string>${LOG_FILE}</string>
	<key>EnvironmentVariables</key>
	<dict>
		<key>PATH</key>
		<string>${env_path}</string>
	</dict>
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
# Lock management (prevents concurrent syncs)
# Uses mkdir for atomic locking (POSIX-safe)
#######################################
acquire_lock() {
	local max_wait=30
	local waited=0

	while [[ $waited -lt $max_wait ]]; do
		if mkdir "$LOCK_FILE" 2>/dev/null; then
			echo $$ >"$LOCK_FILE/pid"
			return 0
		fi

		# Check for stale lock (dead PID)
		if [[ -f "$LOCK_FILE/pid" ]]; then
			local lock_pid
			lock_pid=$(cat "$LOCK_FILE/pid" 2>/dev/null || echo "")
			# t2421: command-aware liveness — bare kill -0 lies on macOS PID reuse
			if [[ -n "$lock_pid" ]] && ! _is_process_alive_and_matches "$lock_pid" "${FRAMEWORK_PROCESS_PATTERN:-}"; then
				log_warn "Removing stale lock (PID $lock_pid dead or reused, t2421)"
				rm -rf "$LOCK_FILE"
				continue
			fi
		fi

		# Safety net: remove locks older than 10 minutes
		if [[ -d "$LOCK_FILE" ]]; then
			local lock_age
			lock_age=$(($(date +%s) - $(_file_mtime_epoch "$LOCK_FILE")))
			if [[ $lock_age -gt 600 ]]; then
				log_warn "Removing stale lock (age ${lock_age}s > 600s)"
				rm -rf "$LOCK_FILE"
				continue
			fi
		fi

		sleep 1
		waited=$((waited + 1))
	done

	log_error "Failed to acquire lock after ${max_wait}s"
	return 1
}

release_lock() {
	rm -rf "$LOCK_FILE"
	return 0
}

#######################################
# Read configured parent directories from repos.json
# Falls back to DEFAULT_PARENT_DIRS if not configured
# Outputs one directory per line
#######################################
get_parent_dirs() {
	if [[ -f "$CONFIG_FILE" ]] && command -v jq &>/dev/null; then
		local dirs
		dirs=$(jq -r '.git_parent_dirs[]? // empty' "$CONFIG_FILE" || true)
		if [[ -n "$dirs" ]]; then
			echo "$dirs"
			return 0
		fi
	fi
	# Fall back to defaults
	for dir in "${DEFAULT_PARENT_DIRS[@]}"; do
		echo "$dir"
	done
	return 0
}

#######################################
# Update state file with an action (enable/disable)
# Arguments:
#   $1 - action (enable/disable)
#   $2 - status string
#######################################
update_state_action() {
	local action="$1"
	local status="$2"
	local timestamp
	timestamp="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

	if ! command -v jq &>/dev/null; then
		return 0
	fi

	ensure_dirs

	local tmp_state
	tmp_state=$(mktemp)
	trap 'rm -f "${tmp_state:-}"' RETURN

	if [[ -f "$STATE_FILE" ]]; then
		jq --arg ts "$timestamp" \
			--arg action "$action" \
			--arg status "$status" \
			'. + {
				last_action: $action,
				last_action_time: $ts,
				status: $status
			}' "$STATE_FILE" >"$tmp_state" 2>/dev/null && mv "$tmp_state" "$STATE_FILE"
	else
		jq -n --arg ts "$timestamp" \
			--arg action "$action" \
			--arg status "$status" \
			'{
				last_action: $action,
				last_action_time: $ts,
				status: $status
			}' >"$STATE_FILE"
	fi
	return 0
}

#######################################
# Update state file after a sync run
# Arguments: bumped, bump-skipped, bump-failed, registered-config-missing,
# missing-folder, no-init counts.
#######################################
update_state() {
	local bumped="$1"
	local bump_skipped="$2"
	local bump_failed="$3"
	local registered_config_missing="$4"
	local missing_folder="$5"
	local no_init="$6"
	local skipped_total=$((bump_skipped + registered_config_missing + missing_folder + no_init))
	local timestamp
	timestamp="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

	if ! command -v jq &>/dev/null; then
		return 0
	fi

	local tmp_state
	tmp_state=$(mktemp)
	trap 'rm -f "${tmp_state:-}"' RETURN

	if [[ -f "$STATE_FILE" ]]; then
		jq --arg ts "$timestamp" \
			--argjson bumped "$bumped" \
			--argjson bump_skipped "$bump_skipped" \
			--argjson bump_failed "$bump_failed" \
			--argjson registered_config_missing "$registered_config_missing" \
			--argjson missing_folder "$missing_folder" \
			--argjson no_init "$no_init" \
			--argjson skipped_total "$skipped_total" \
			'. + {
				last_sync: $ts,
				last_synced: $bumped,
				last_skipped: $skipped_total,
				last_failed: $bump_failed,
				last_bumped: $bumped,
				last_bump_skipped: $bump_skipped,
				last_bump_failed: $bump_failed,
				last_registered_config_missing: $registered_config_missing,
				last_missing_folder: $missing_folder,
				last_no_init: $no_init,
				total_synced: ((.total_synced // 0) + $bumped),
				total_bumped: ((.total_bumped // .total_synced // 0) + $bumped),
				total_failed: ((.total_failed // 0) + $bump_failed)
			}' "$STATE_FILE" >"$tmp_state" 2>/dev/null && mv "$tmp_state" "$STATE_FILE"
	else
		jq -n --arg ts "$timestamp" \
			--argjson bumped "$bumped" \
			--argjson bump_skipped "$bump_skipped" \
			--argjson bump_failed "$bump_failed" \
			--argjson registered_config_missing "$registered_config_missing" \
			--argjson missing_folder "$missing_folder" \
			--argjson no_init "$no_init" \
			--argjson skipped_total "$skipped_total" \
			'{
				last_sync: $ts,
				last_synced: $bumped,
				last_skipped: $skipped_total,
				last_failed: $bump_failed,
				last_bumped: $bumped,
				last_bump_skipped: $bump_skipped,
				last_bump_failed: $bump_failed,
				last_registered_config_missing: $registered_config_missing,
				last_missing_folder: $missing_folder,
				last_no_init: $no_init,
				total_synced: $bumped,
				total_bumped: $bumped,
				total_failed: $bump_failed
			}' >"$STATE_FILE"
	fi
	return 0
}

#######################################
# Update one repo's local .aidevops.json to the current framework version.
# Legacy tracked configs are preserved and routed to the audited migration plan.
# Outputs: one of "bumped", "skipped", "failed" on stdout.
#######################################
_sync_single_repo_config() {
	local slug="$1"
	local repo_path="$2"
	local target_version="$3"
	local dry_run="$4"

	local adj_file="$repo_path/.aidevops.json"
	local entry_version
	entry_version=$(_project_config_read_version "$adj_file" 2>/dev/null || true)
	if [[ -z "$entry_version" ]]; then
		log_warn "bump failed ($slug): .aidevops.json has no valid .version"
		echo failed
		return 0
	fi

	if _project_config_is_tracked "$repo_path"; then
		log_warn "bump skipped ($slug): tracked .aidevops.json requires audited linked-worktree migration"
		if [[ "$dry_run" != "1" ]] && ! _project_config_write_migration_plan "$repo_path" >>"$LOG_FILE" 2>&1; then
			log_warn "bump failed ($slug): could not write tracked-config migration plan"
			echo failed
			return 0
		fi
		echo skipped
		return 0
	fi

	if [[ "$(printf '%s\n%s\n' "$entry_version" "$target_version" | sort -V | tail -1)" == "$entry_version" ]]; then
		echo skipped
		return 0
	fi

	log_info "bump: $slug — v${entry_version} → v${target_version}"
	if [[ "$dry_run" == "1" ]]; then
		echo bumped
		return 0
	fi

	if ! _project_config_write_version "$adj_file" "$target_version"; then
		log_warn "bump failed ($slug): could not update local .version"
		echo failed
		return 0
	fi

	log_info "bumped: $slug → v${target_version}"
	echo bumped
	return 0
}

#######################################
# Drift check #1 — iterate initialized_repos[] and bump stale versions.
# Args:
#   $1 — target_version
#   $2 — dry_run flag
# Side effects: writes counters into module-scoped globals
#   _R914_BUMPED, _R914_BUMP_SKIPPED, _R914_BUMP_FAILED,
#   _R914_REGISTERED_CONFIG_MISSING (resets them to 0 first).
# Bash 3.2 compatible: uses globals instead of `local -n` namerefs.
#######################################
_check_version_bumps() {
	local target_version="$1"
	local dry_run="$2"
	_R914_BUMPED=0
	_R914_BUMP_SKIPPED=0
	_R914_BUMP_FAILED=0
	_R914_REGISTERED_CONFIG_MISSING=0

	local entries_raw
	entries_raw=$(jq -r '
		.initialized_repos[]? |
		select(.maintenance != false) |
		[.slug, (.path // "")] |
		@tsv
	' "$CONFIG_FILE" 2>/dev/null || true)

	local slug repo_path outcome
	{
		while IFS=$'\t' read -r slug repo_path; do
			[[ -z "$slug" ]] && continue
			repo_path="${repo_path/#\~/$HOME}"
			[[ -z "$repo_path" || ! -d "$repo_path" ]] && continue
			if [[ ! -f "$repo_path/.aidevops.json" ]]; then
				log_warn "registered-config-missing: $slug — registered directory has no .aidevops.json; preview aidevops project-config restore '$slug' (prefer a verified backup)"
				_R914_REGISTERED_CONFIG_MISSING=$((_R914_REGISTERED_CONFIG_MISSING + 1))
				continue
			fi
			[[ -z "$target_version" ]] && continue
			outcome=$(_sync_single_repo_config "$slug" "$repo_path" "$target_version" "$dry_run")
			case "$outcome" in
			bumped) _R914_BUMPED=$((_R914_BUMPED + 1)) ;;
			skipped) _R914_BUMP_SKIPPED=$((_R914_BUMP_SKIPPED + 1)) ;;
			failed) _R914_BUMP_FAILED=$((_R914_BUMP_FAILED + 1)) ;;
			esac
		done
	} <<<"$entries_raw"
	return 0
}

#######################################
# Drift check #2 — missing-folder detection (MVP log-only).
# Args:
#   $1 — nameref for missing_folder counter
#######################################
_check_missing_folders() {
	_R914_MISSING_FOLDER=0
	local entries_raw
	entries_raw=$(jq -r '
		.initialized_repos[]? |
		[.slug, (.path // ""), (.archived // false)] |
		@tsv
	' "$CONFIG_FILE" 2>/dev/null || true)

	local slug repo_path archived
	{
		while IFS=$'\t' read -r slug repo_path archived; do
			[[ -z "$slug" ]] && continue
			repo_path="${repo_path/#\~/$HOME}"
			[[ -z "$repo_path" ]] && continue
			if [[ ! -d "$repo_path" && "$archived" != "true" ]]; then
				log_warn "missing-folder: $slug — path '$repo_path' does not exist (not archived). Will file issue in follow-up implementation."
				_R914_MISSING_FOLDER=$((_R914_MISSING_FOLDER + 1))
			fi
		done
	} <<<"$entries_raw"
	return 0
}

#######################################
# Check if a candidate path is already tracked in initialized_repos[].
# Args:
#   $1 — candidate path
#   Remaining args: known_paths array entries
# Returns: 0 if tracked, 1 otherwise.
#######################################
_is_path_tracked() {
	local candidate="$1"
	shift
	local kp
	for kp in "$@"; do
		[[ "$candidate" == "$kp" ]] && return 0
	done
	return 1
}

#######################################
# Drift check #3 — no-init detection (MVP log-only).
# Args:
#   $1 — nameref for no_init counter
#######################################
_check_no_init_repos() {
	_R914_NO_INIT=0

	local known_paths=()
	local kp dir
	local raw
	raw=$(jq -r '.initialized_repos[]?.path // empty' "$CONFIG_FILE" 2>/dev/null || true)
	{
		while IFS= read -r kp; do
			[[ -z "$kp" ]] && continue
			kp="${kp/#\~/$HOME}"
			known_paths+=("$kp")
		done
	} <<<"$raw"

	local parent_dirs=()
	raw=$(jq -r '.git_parent_dirs[]?' "$CONFIG_FILE" 2>/dev/null || true)
	{
		while IFS= read -r dir; do
			[[ -z "$dir" ]] && continue
			dir="${dir/#\~/$HOME}"
			parent_dirs+=("$dir")
		done
	} <<<"$raw"

	local parent_dir candidate
	for parent_dir in "${parent_dirs[@]}"; do
		[[ -d "$parent_dir" ]] || continue
		while IFS= read -r -d '' candidate; do
			_is_path_tracked "$candidate" "${known_paths[@]}" && continue
			[[ -f "$candidate/.aidevops-skip" ]] && continue
			[[ -f "$candidate/.aidevops.json" ]] && continue
			log_warn "no-init: $candidate — git repo with no .aidevops.json and no .aidevops-skip marker. Will file issue in follow-up implementation."
			_R914_NO_INIT=$((_R914_NO_INIT + 1))
		done < <(aidevops_discover_canonical_repos "$parent_dir")
	done
	return 0
}

# shellcheck source=./repo-aidevops-health-trust.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via $SCRIPT_DIR
source "${SCRIPT_DIR}/repo-aidevops-health-trust.sh"

#######################################
# Read current framework version from VERSION file.
# Echoes version on stdout, empty string if unavailable.
#######################################
_current_framework_version() {
	local version_file="$HOME/.aidevops/agents/VERSION"
	[[ -f "$version_file" ]] || {
		echo ""
		return 0
	}
	tr -d '[:space:]' <"$version_file"
	return 0
}

#######################################
# r914 orchestrator — runs all three drift checks.
# Honours: AIDEVOPS_REPO_HEALTH (false disables), AIDEVOPS_REPO_HEALTH_DRY_RUN=1.
# Returns: 0 on clean run, 1 if any bump failed.
#######################################
cmd_check() {
	ensure_dirs
	if [[ "${AIDEVOPS_REPO_HEALTH:-}" == "false" ]]; then
		log_info "r914 disabled via AIDEVOPS_REPO_HEALTH=false"
		return 0
	fi
	if ! acquire_lock; then
		log_warn "Could not acquire lock, skipping run"
		return 0
	fi
	trap 'release_lock' EXIT

	if [[ ! -f "$CONFIG_FILE" ]]; then
		log_warn "No repos.json at $CONFIG_FILE — r914 has nothing to check"
		return 0
	fi
	if ! command -v jq >/dev/null 2>&1; then
		log_warn "jq not installed — r914 requires jq for safe JSON rewrites. Aborting."
		return 1
	fi

	local dry_run=0
	if [[ "${AIDEVOPS_REPO_HEALTH_DRY_RUN:-0}" == "1" ]]; then
		dry_run=1
		log_info "DRY-RUN mode: detections will log only, no writes/issues"
	fi

	local current_version
	current_version=$(_current_framework_version)
	if [[ -z "$current_version" ]]; then
		log_warn "Could not read current framework version — skipping bump check"
	else
		log_info "r914 starting: current framework version is v${current_version}"
	fi

	# Counters below are populated by the _check_* helpers into module-scoped
	# globals (_R914_BUMPED, _R914_BUMP_SKIPPED, _R914_BUMP_FAILED,
	# _R914_REGISTERED_CONFIG_MISSING, _R914_MISSING_FOLDER, _R914_NO_INIT).
	# Bash 3.2 safe — no namerefs.
	_check_version_bumps "$current_version" "$dry_run"
	_check_missing_folders
	_check_no_init_repos
	_check_required_trust_workflows "$dry_run"
	_check_onboarding_gaps "$dry_run"

	log_info "r914 complete: ${_R914_BUMPED} bumped, ${_R914_BUMP_SKIPPED} bump-skipped, ${_R914_BUMP_FAILED} bump-failed, ${_R914_REGISTERED_CONFIG_MISSING} registered-config-missing, ${_R914_MISSING_FOLDER} missing-folder, ${_R914_NO_INIT} no-init"
	update_state "$_R914_BUMPED" "$_R914_BUMP_SKIPPED" "$_R914_BUMP_FAILED" "$_R914_REGISTERED_CONFIG_MISSING" "$_R914_MISSING_FOLDER" "$_R914_NO_INIT"

	log_info "r914 trust-workflows summary: ${_R914_TRUST_INSTALLED} installed-pr, ${_R914_TRUST_PRESENT} present, ${_R914_TRUST_SKIPPED} skipped, ${_R914_TRUST_FAILED} failed"
	_trust_state_record_counts "$_R914_TRUST_INSTALLED" "$_R914_TRUST_PRESENT" "$_R914_TRUST_SKIPPED" "$_R914_TRUST_FAILED"

	[[ $_R914_BUMP_FAILED -gt 0 || $_R914_TRUST_FAILED -gt 0 ]] && return 1
	return 0
}

#######################################
# Enable repo-aidevops-health via launchd (macOS)
# Arguments:
#   $1 - script_path
#   $2 - interval (minutes)
#######################################
_enable_launchd() {
	local script_path="$1"
	local interval="$2"
	local interval_seconds=$((interval * 60))

	# Migrate from old label if present (com.aidevops -> sh.aidevops)
	local old_label="com.aidevops.aidevops-repo-aidevops-health"
	local old_plist="${LAUNCHD_DIR}/${old_label}.plist"
	# Capture output first to avoid SIGPIPE (141) under set -o pipefail (t3270)
	local launchctl_list
	launchctl_list=$(launchctl list 2>/dev/null) || true
	if grep -qF -- "$old_label" <<<"$launchctl_list"; then
		launchctl unload -w "$old_plist" 2>/dev/null || true
		log_info "Unloaded old LaunchAgent: $old_label"
	fi
	rm -f "$old_plist"

	mkdir -p "$LAUNCHD_DIR"

	# Create named symlink so macOS System Settings shows "aidevops-repo-aidevops-health".
	# Preserve an already-correct link to avoid repeat background-item notices.
	local bin_dir="$HOME/.aidevops/bin"
	mkdir -p "$bin_dir"
	local display_link="$bin_dir/aidevops-repo-aidevops-health"
	aidevops_ensure_symlink_target "$script_path" "$display_link" || return 1

	# Generate plist content and compare to existing (t1265)
	local new_content
	new_content=$(_generate_plist "$display_link" "$interval_seconds" "${PATH}")

	# Skip if already loaded with identical config (avoids macOS notification)
	if _launchd_is_loaded && [[ -f "$LAUNCHD_PLIST" ]]; then
		local existing_content
		existing_content=$(cat "$LAUNCHD_PLIST" 2>/dev/null) || existing_content=""
		if [[ "$existing_content" == "$new_content" ]]; then
			print_info "${HEALTH_DISPLAY_NAME} LaunchAgent already installed with identical config ($LAUNCHD_LABEL)"
			update_state_action "enable" "enabled"
			return 0
		fi
		print_info "${HEALTH_DISPLAY_NAME} LaunchAgent already loaded ($LAUNCHD_LABEL)"
		update_state_action "enable" "enabled"
		return 0
	fi

	echo "$new_content" >"$LAUNCHD_PLIST"

	if launchctl load -w "$LAUNCHD_PLIST" 2>/dev/null; then
		update_state_action "enable" "enabled"
		print_success "${HEALTH_DISPLAY_NAME} enabled (every ${interval} minutes)"
		echo ""
		echo "  Scheduler: launchd (macOS LaunchAgent)"
		echo "  Label:     $LAUNCHD_LABEL"
		echo "  Plist:     $LAUNCHD_PLIST"
		echo "  Script:    $script_path"
		echo "  Logs:      $LOG_FILE"
		echo ""
		echo "  Disable with: aidevops repo-aidevops-health disable"
		echo "  Sync now:     aidevops repo-aidevops-health check"
	else
		print_error "Failed to load LaunchAgent: $LAUNCHD_LABEL"
		return 1
	fi
	return 0
}

#######################################
# Enable repo-aidevops-health via systemd user timer (Linux with systemd)
# Arguments:
#   $1 - script_path
#   $2 - interval (minutes)
# Returns: 0 on success, falls back to cron on failure
# Modelled on worker-watchdog.sh:_install_systemd() (GH#17691)
#######################################
_enable_systemd() {
	local script_path="$1"
	local interval="$2"
	local service_file="${SYSTEMD_SERVICE_DIR}/${SYSTEMD_UNIT_NAME}.service"
	local timer_file="${SYSTEMD_SERVICE_DIR}/${SYSTEMD_UNIT_NAME}.timer"
	local on_calendar=""
	on_calendar=$("${SCRIPT_DIR}/routine-schedule-helper.sh" systemd-calendar "$REPO_AIDEVOPS_HEALTH_SCHEDULE") || return 1

	mkdir -p "${SYSTEMD_SERVICE_DIR}"

	printf '%s' "[Unit]
Description=aidevops repo-aidevops-health
After=network.target

[Service]
Type=oneshot
KillMode=control-group
ExecStart=/usr/bin/env bash -lc $(aidevops_systemd_login_exec "\"${script_path}\" check")
$(aidevops_systemd_path_env)
TimeoutStartSec=300
Nice=10
IOSchedulingClass=idle
StandardOutput=append:${LOG_FILE}
StandardError=append:${LOG_FILE}
" >"$service_file"

	printf '%s' "[Unit]
Description=aidevops repo-aidevops-health Timer

[Timer]
OnCalendar=${on_calendar}
Persistent=true

[Install]
WantedBy=timers.target
" >"$timer_file"

	if ! systemctl --user daemon-reload; then
		print_error "Failed to reload systemd user manager; not falling back to cron on a systemd host" >&2
		return 1
	fi
	if ! systemctl --user enable --now "${SYSTEMD_UNIT_NAME}.timer"; then
		print_error "Failed to enable systemd timer (systemctl error above); not falling back to cron on a systemd host" >&2
		return 1
	fi

	update_state_action "enable" "enabled"

	print_success "${HEALTH_DISPLAY_NAME} enabled (${REPO_AIDEVOPS_HEALTH_SCHEDULE})"
	echo ""
	echo "  Scheduler: systemd user timer"
	echo "  Unit:      ${SYSTEMD_UNIT_NAME}.timer"
	echo "  Service:   ${service_file}"
	echo "  Timer:     ${timer_file}"
	echo "  Logs:      ${LOG_FILE}"
	echo ""
	echo "  Disable with: aidevops repo-aidevops-health disable"
	return 0
}

#######################################
# Disable repo-aidevops-health systemd user timer
# Returns: 0 on success
#######################################
_disable_systemd() {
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
	if grep -qF -- "$CRON_MARKER" <<<"$(crontab -l 2>/dev/null)"; then
		local temp_cron
		temp_cron=$(mktemp)
		crontab -l 2>/dev/null | grep -vF "$CRON_MARKER" >"$temp_cron" || true
		crontab "$temp_cron"
		rm -f "$temp_cron"
		had_entry=true
	fi

	update_state_action "disable" "disabled"

	if [[ "$had_entry" == "true" ]]; then
		print_success "${HEALTH_DISPLAY_NAME} disabled"
	else
		print_info "${HEALTH_DISPLAY_NAME} was not enabled"
	fi
	return 0
}

#######################################
# Enable repo-aidevops-health via cron (Linux)
# Arguments:
#   $1 - script_path
#   $2 - interval (minutes)
#######################################
_enable_cron() {
	local script_path="$1"
	local interval="$2"

	# Build cron expression from interval (minutes)
	local cron_expr cron_desc
	if [[ "$interval" -ge 1440 ]]; then
		# Daily or longer — run at 3am
		cron_expr="0 3 * * *"
		cron_desc="daily at 3am"
	elif [[ "$interval" -ge 60 ]]; then
		# Hourly intervals
		local hours=$((interval / 60))
		cron_expr="0 */${hours} * * *"
		cron_desc="every ${hours} hours"
	else
		# Sub-hourly intervals
		cron_expr="*/${interval} * * * *"
		cron_desc="every ${interval} minutes"
	fi
	local cron_line="$cron_expr $script_path check >> $LOG_FILE 2>&1 $CRON_MARKER"

	# cron was selected (no systemd, or AIDEVOPS_SCHEDULER=cron): say so when it
	# is absent instead of reporting a scheduler that was never installed (GH#41262)
	if ! command -v crontab >/dev/null 2>&1; then
		print_error "cron backend selected but crontab is not installed; install cron or unset AIDEVOPS_SCHEDULER"
		return 1
	fi

	local temp_cron
	temp_cron=$(mktemp)
	trap 'rm -f "${temp_cron:-}"' RETURN

	crontab -l 2>/dev/null | grep -v "$CRON_MARKER" >"$temp_cron" || true
	echo "$cron_line" >>"$temp_cron"
	crontab "$temp_cron"
	rm -f "$temp_cron"
	# One active backend: drop a timer left by an earlier systemd install
	aidevops_systemd_timer_remove "$SYSTEMD_UNIT_NAME"

	update_state_action "enable" "enabled"

	print_success "${HEALTH_DISPLAY_NAME} enabled ($cron_desc)"
	echo ""
	echo "  Schedule: $cron_expr"
	echo "  Script:   $script_path"
	echo "  Logs:     $LOG_FILE"
	echo ""
	echo "  Disable with: aidevops repo-aidevops-health disable"
	echo "  Sync now:     aidevops repo-aidevops-health check"
	return 0
}

#######################################
# Enable repo-aidevops-health scheduler (platform-aware)
# On macOS: installs LaunchAgent plist (daily)
# On Linux: installs crontab entry
#######################################
cmd_enable() {
	ensure_dirs

	local interval="${AIDEVOPS_REPO_HEALTH_INTERVAL:-$DEFAULT_INTERVAL}"
	local script_path="$HOME/.aidevops/agents/scripts/repo-aidevops-health-helper.sh"

	# Verify the script exists at the deployed location
	if [[ ! -x "$script_path" ]]; then
		# Fall back to repo location
		script_path="$INSTALL_DIR/.agents/scripts/repo-aidevops-health-helper.sh"
		if [[ ! -x "$script_path" ]]; then
			print_error "repo-aidevops-health-helper.sh not found"
			return 1
		fi
	fi

	local backend
	backend="$(_get_scheduler_backend)"

	if [[ "$backend" == "launchd" ]]; then
		_enable_launchd "$script_path" "$interval"
		return $?
	elif [[ "$backend" == "$HEALTH_SYSTEMD_BACKEND" ]]; then
		_enable_systemd "$script_path" "$interval"
		return $?
	fi

	_enable_cron "$script_path" "$interval"
	return $?
}

#######################################
# Disable repo-aidevops-health scheduler (platform-aware)
#######################################
cmd_disable() {
	local backend
	backend="$(_get_scheduler_backend)"

	if [[ "$backend" == "launchd" ]]; then
		local had_entry=false

		if _launchd_is_loaded; then
			had_entry=true
			launchctl unload -w "$LAUNCHD_PLIST" 2>/dev/null || true
		fi

		if [[ -f "$LAUNCHD_PLIST" ]]; then
			had_entry=true
			rm -f "$LAUNCHD_PLIST"
		fi

		# Also clean up old label if present (com.aidevops -> sh.aidevops migration)
		local old_label="com.aidevops.aidevops-repo-aidevops-health"
		local old_plist="${LAUNCHD_DIR}/${old_label}.plist"
		# Capture output first to avoid SIGPIPE (141) under set -o pipefail (t3270)
		local launchctl_list_disable
		launchctl_list_disable=$(launchctl list 2>/dev/null) || true
		if grep -qF -- "$old_label" <<<"$launchctl_list_disable"; then
			launchctl unload -w "$old_plist" 2>/dev/null || true
			had_entry=true
		fi
		if [[ -f "$old_plist" ]]; then
			rm -f "$old_plist"
			had_entry=true
		fi

		# Also remove any lingering cron entry
		if grep -qF -- "$CRON_MARKER" <<<"$(crontab -l 2>/dev/null)"; then
			local temp_cron
			temp_cron=$(mktemp)
			crontab -l 2>/dev/null | grep -vF "$CRON_MARKER" >"$temp_cron" || true
			crontab "$temp_cron"
			rm -f "$temp_cron"
			had_entry=true
		fi

		if [[ "$had_entry" == "true" ]]; then
			update_state_action "disable" "disabled"
			print_success "${HEALTH_DISPLAY_NAME} disabled"
		else
			print_info "${HEALTH_DISPLAY_NAME} was not enabled"
		fi
		return 0
	elif [[ "$backend" == "$HEALTH_SYSTEMD_BACKEND" ]]; then
		_disable_systemd
		return $?
	fi

	# Linux: cron backend
	local temp_cron
	temp_cron=$(mktemp)
	trap 'rm -f "${temp_cron:-}"' RETURN

	local had_entry=false
	if grep -q -- "$CRON_MARKER" <<<"$(crontab -l 2>/dev/null)"; then
		had_entry=true
	fi

	crontab -l 2>/dev/null | grep -v "$CRON_MARKER" >"$temp_cron" || true
	crontab "$temp_cron"
	rm -f "$temp_cron"
	# Disable also removes a timer left by an earlier systemd install (GH#41262)
	aidevops_systemd_timer_remove "$SYSTEMD_UNIT_NAME"

	if [[ "$had_entry" == "true" ]]; then
		update_state_action "disable" "disabled"
		print_success "${HEALTH_DISPLAY_NAME} disabled"
	else
		print_info "${HEALTH_DISPLAY_NAME} was not enabled"
	fi
	return 0
}

# shellcheck source=./repo-aidevops-health-status.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via $SCRIPT_DIR
source "${SCRIPT_DIR}/repo-aidevops-health-status.sh"

# shellcheck source=./repo-aidevops-health-dirs.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via $SCRIPT_DIR
source "${SCRIPT_DIR}/repo-aidevops-health-dirs.sh"

#######################################
# View logs
#######################################
cmd_logs() {
	local tail_lines=50

	while [[ $# -gt 0 ]]; do
		case "$1" in
		--tail | -n)
			[[ $# -lt 2 ]] && {
				print_error "--tail requires a value"
				return 1
			}
			tail_lines="$2"
			shift 2
			;;
		--follow | -f)
			tail -f "$LOG_FILE" 2>/dev/null || print_info "No log file yet"
			return 0
			;;
		*) shift ;;
		esac
	done

	if [[ -f "$LOG_FILE" ]]; then
		tail -n "$tail_lines" "$LOG_FILE"
	else
		print_info "No log file yet (repo-aidevops-health hasn't run)"
	fi
	return 0
}

#######################################
# Help
#######################################
cmd_help() {
	cat <<'EOF'
repo-aidevops-health-helper.sh - Daily aidevops project-config drift check

USAGE:
    repo-aidevops-health-helper.sh <command> [options]
    aidevops repo-aidevops-health <command> [options]

COMMANDS:
    enable              Install daily scheduler (launchd on macOS, cron on Linux)
    disable             Remove scheduler
    status              Show current state and last drift-check results
    check               One-shot: check all configured repos now
    onboarding [--all]  Report onboarding gaps (all maintained candidates with --all)
    dirs [subcmd]       Manage git parent directories:
        list            Show configured directories (default)
        add <path>      Add a parent directory
        remove <path>   Remove a parent directory
    config              Show configuration and how to edit it
    logs [--tail N]     View health logs (default: last 50 lines)
    logs --follow       Follow log output in real-time
    help                Show this help

ENVIRONMENT:
    AIDEVOPS_REPO_HEALTH=false             Disable even when scheduler is installed
    AIDEVOPS_REPO_HEALTH_INTERVAL=1440     Minutes between checks (default: 1440 = daily)
    AIDEVOPS_REPO_HEALTH_DRY_RUN=1         Log drift without writing local config

CONFIGURATION:
    Manage with: aidevops repo-aidevops-health dirs [add|remove|list]
    Or manually add "git_parent_dirs" array to ~/.config/aidevops/repos.json:
      {"git_parent_dirs": ["~/Git", "~/Projects"]}
    Default: ~/Git

SAFETY:
    - Updates only the canonical .version key in untracked local config
    - Never commits, branches, pushes, or opens PRs for ignored local metadata
    - Preserves tracked legacy configs and emits an audited migration plan
    - Reports registered directories with missing config without guessing choices
    - Logs failures without stopping checks for other repositories

SCHEDULER BACKENDS:
    macOS:  launchd LaunchAgent (~/Library/LaunchAgents/sh.aidevops.repo-aidevops-health.plist)
            - Runs daily (every 1440 minutes by default)
    Linux:  cron (daily at 3am, crontab entry with # aidevops-repo-aidevops-health marker)

HOW IT WORKS:
    1. Scheduler runs 'repo-aidevops-health-helper.sh check' daily
    2. Checks initialized_repos[] for stale or missing local .aidevops.json
    3. Updates stale untracked .version values atomically
    4. Reports missing folders, missing registered configs, and no-init repos
    5. Logs and stores separate counters for every drift class

LOGS:
    ~/.aidevops/logs/repo-aidevops-health.log

EOF
	return 0
}

#######################################
# Main
#######################################
main() {
	local command="${1:-help}"
	shift || true

	case "$command" in
	enable) cmd_enable "$@" ;;
	disable) cmd_disable "$@" ;;
	status) cmd_status "$@" ;;
	check | run) cmd_check "$@" ;;
	onboarding) cmd_onboarding "$@" ;;
	dirs) cmd_dirs "$@" ;;
	config) cmd_config "$@" ;;
	logs) cmd_logs "$@" ;;
	help | --help | -h) cmd_help ;;
	*)
		print_error "Unknown command: $command"
		cmd_help
		return 1
		;;
	esac
	return 0
}

if [[ "${AIDEVOPS_REPO_HEALTH_HELPER_SOURCE_ONLY:-0}" != "1" ]]; then
	main "$@"
fi
