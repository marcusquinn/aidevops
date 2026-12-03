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

#######################################
# Drift check #4 — required trust workflows (GH#36907).
# Installs each REQUIRED_TRUST_WORKFLOWS entry on public, pulse-enabled,
# maintainer-role repos that classify as NO-WORKFLOW, via a tracking issue
# plus sync-workflows-helper.sh --apply --install-missing. Idempotent:
# sync-workflows-helper.sh skips repos with an open sync PR, the tracking
# issue is looked up before creation, and attempts are rate-limited in state.
# Repos where the runner lacks ADMIN/MAINTAIN are skipped before filing, and
# an existing undeliverable tracking issue is held (GH#38702).
#######################################
readonly REQUIRED_TRUST_WORKFLOWS=("issue-triage-gate")
readonly TRUST_WORKFLOW_ISSUE_TITLE="chore: install aidevops issue triage gate"
readonly TRUST_VISIBILITY_TTL_SECONDS=604800
readonly TRUST_ATTEMPT_INTERVAL_SECONDS=72000
readonly TRUST_PERMISSION_CAUSE="the runner account lacks admin or maintain permission on this repository"

#######################################
# Read one value from the keeper state file (empty when absent).
# Args: $1 — jq filter
#######################################
_trust_state_get() {
	local filter="$1"
	[[ -f "$STATE_FILE" ]] || return 0
	jq -r "$filter // empty" "$STATE_FILE" 2>/dev/null || true
	return 0
}

#######################################
# Set a numeric value under a state map key.
# Args: $1 — map name, $2 — key (slug or slug|workflow), $3 — value
#######################################
_trust_state_set() {
	local map="$1"
	local key="$2"
	local value="$3"
	local tmp_state
	tmp_state=$(mktemp)
	if [[ -f "$STATE_FILE" ]]; then
		jq --arg map "$map" --arg key "$key" --argjson value "$value" \
			'.[$map] = ((.[$map] // {}) + {($key): $value})' "$STATE_FILE" >"$tmp_state" 2>/dev/null &&
			mv "$tmp_state" "$STATE_FILE"
	else
		jq -n --arg map "$map" --arg key "$key" --argjson value "$value" \
			'{($map): {($key): $value}}' >"$tmp_state" 2>/dev/null &&
			mv "$tmp_state" "$STATE_FILE"
	fi
	rm -f "$tmp_state"
	return 0
}

#######################################
# Echo "public", "private" or "unknown" for a slug. Cached weekly in state.
# Args: $1 — slug, $2 — dry_run flag (dry run never writes the cache)
#######################################
_trust_repo_visibility() {
	local slug="$1"
	local dry_run="$2"
	local now cached_at cached_vis
	now=$(date +%s)
	cached_at=$(_trust_state_get ".visibility_checked[\"$slug\"]")
	cached_vis=$(_trust_state_get ".visibility[\"$slug\"]")
	if [[ -n "$cached_at" && -n "$cached_vis" ]] && [[ "$cached_at" =~ ^[0-9]+$ ]] &&
		((now - cached_at < TRUST_VISIBILITY_TTL_SECONDS)); then
		echo "$cached_vis"
		return 0
	fi
	local private vis
	private=$(gh api "repos/${slug}" --jq '.private' 2>/dev/null || true)
	case "$private" in
	false) vis="public" ;;
	true) vis="private" ;;
	*)
		echo "unknown"
		return 0
		;;
	esac
	if [[ "$dry_run" != "1" ]]; then
		local vis_json
		vis_json=$(jq -n --arg v "$vis" '$v')
		_trust_state_set "visibility_checked" "$slug" "$now"
		# visibility values are strings; store via a dedicated jq update
		local tmp_state
		tmp_state=$(mktemp)
		jq --arg key "$slug" --argjson v "$vis_json" \
			'.visibility = ((.visibility // {}) + {($key): $v})' "$STATE_FILE" >"$tmp_state" 2>/dev/null &&
			mv "$tmp_state" "$STATE_FILE"
		rm -f "$tmp_state"
	fi
	echo "$vis"
	return 0
}

#######################################
# Echo the open rollout tracking issue number, or nothing when none exists.
# Args: $1 — slug
#######################################
_trust_find_tracking_issue() {
	local slug="$1"
	local existing
	existing=$(gh issue list --repo "$slug" --state open --search "\"${TRUST_WORKFLOW_ISSUE_TITLE}\" in:title" \
		--json number,title --jq "[.[] | select(.title == \"${TRUST_WORKFLOW_ISSUE_TITLE}\")] | first | .number // empty" 2>/dev/null || true)
	[[ "$existing" =~ ^[0-9]+$ ]] && echo "$existing"
	return 0
}

#######################################
# Echo rollout eligibility from one REST read (GH#38702), mirroring
# sync-workflows-helper.sh _install_missing_skip_reason: eligible | archived |
# insufficient-permission | unknown. The sync helper only opens a PR for
# ADMIN/MAINTAIN, so a tracking issue filed without that permission is an
# undeliverable worker dispatch.
# Args: $1 — slug
#######################################
_trust_repo_eligibility() {
	local slug="$1"
	local state
	# A response without a permissions object proves nothing: emit nothing so
	# it maps to unknown and the caller skips without holding an existing issue.
	state=$(gh api "repos/${slug}" --jq 'if .archived == true then "archived"
		elif (.permissions | type) != "object" then empty
		elif ((.permissions.admin // false) or (.permissions.maintain // false)) then "eligible"
		else "insufficient-permission" end' 2>/dev/null || true)
	case "$state" in
	eligible | archived | insufficient-permission) echo "$state" ;;
	*) echo unknown ;;
	esac
	return 0
}

#######################################
# Hold an undeliverable tracking issue (GH#38702): status:blocked with the
# reason's needs-* companion, plus one comment naming the human step.
# Idempotent: an issue already carrying status:blocked is left unchanged.
# Args: $1 — slug, $2 — issue number, $3 — workflow,
#       $4 — reason class (blocked_needs_label_for_reason), $5 — cause text
#######################################
_trust_hold_tracking_issue() {
	local slug="$1"
	local issue_number="$2"
	local workflow="$3"
	local reason_class="$4"
	local cause="$5"
	local blocked
	blocked=$(gh api "repos/${slug}/issues/${issue_number}" \
		--jq 'any(.labels[]?; .name == "status:blocked")' 2>/dev/null || true)
	case "$blocked" in
	true)
		# Hold already applied; repair a recovery comment lost to an earlier failure.
		_trust_post_hold_comment "$slug" "$issue_number" "$workflow" "$cause" repair
		return 0
		;;
	false) ;;
	*)
		log_warn "trust-workflows: $slug — could not read #${issue_number} labels; hold not applied"
		return 0
		;;
	esac
	if ! declare -F set_issue_status >/dev/null 2>&1 || ! declare -F blocked_needs_label_for_reason >/dev/null 2>&1; then
		log_warn "trust-workflows: $slug — status wrappers unavailable; #${issue_number} left unchanged"
		return 0
	fi
	if ! set_issue_status "$issue_number" "$slug" blocked \
		--add-label "$(blocked_needs_label_for_reason "$reason_class")" >/dev/null 2>&1; then
		log_warn "trust-workflows: $slug — could not block #${issue_number}"
		return 0
	fi
	_trust_post_hold_comment "$slug" "$issue_number" "$workflow" "$cause" new
	log_info "trust-workflows: $slug — #${issue_number} blocked: ${cause}"
	return 0
}

#######################################
# Post the hold recovery comment once, identified by a stable marker.
# Mode "repair" first checks for the marker and posts only when it is absent
# (and only when the comment list was readable); mode "new" posts directly.
# Args: $1 slug, $2 issue, $3 workflow, $4 cause, $5 mode (new|repair)
#######################################
_trust_post_hold_comment() {
	local slug="$1"
	local issue_number="$2"
	local workflow="$3"
	local cause="$4"
	local mode="$5"
	local marker='<!-- aidevops:trust-hold-recovery -->'
	if [[ "$mode" == "repair" ]]; then
		local found
		if ! found=$(gh api --paginate "repos/${slug}/issues/${issue_number}/comments?per_page=100" \
			--jq '.[] | select(.body | contains("aidevops:trust-hold-recovery")) | .id' 2>/dev/null); then
			log_warn "trust-workflows: $slug — could not read #${issue_number} comments; recovery comment not verified"
			return 0
		fi
		[[ -z "$found" ]] || return 0
	fi
	local body_file
	body_file=$(mktemp)
	cat >"$body_file" <<EOF
The aidevops repo health keeper (r914) cannot install \`${workflow}\` here: ${cause}. A worker using the same account cannot push \`.github/workflows/\` changes either, so dispatch is paused.

Needed: from an account with admin or maintain permission on this repository and the \`workflow\` token scope, run:

\`aidevops sync-workflows --repo ${slug} --workflow ${workflow} --install-missing --apply --issue ${issue_number}\`

The resulting sync PR resolves this issue when it merges.

${marker}
EOF
	gh_issue_comment "$issue_number" --repo "$slug" --body-file "$body_file" >/dev/null 2>&1 ||
		log_warn "trust-workflows: $slug — could not comment on #${issue_number}"
	rm -f "$body_file"
	return 0
}

#######################################
# Find or create the single tracking issue for a rollout.
# Echoes the issue number on stdout; returns 1 on failure.
# Args: $1 — slug
#######################################
_trust_ensure_tracking_issue() {
	local slug="$1"
	local existing
	existing=$(_trust_find_tracking_issue "$slug")
	if [[ -n "$existing" ]]; then
		echo "$existing"
		return 0
	fi
	local body_file out number
	body_file=$(mktemp)
	cat >"$body_file" <<'EOF'
Automated rollout by the aidevops repo health keeper (r914): install the issue triage gate caller workflow so external issue authors get trust labels at creation time.

Closed by the sync PR (`Resolves` link). No manual step is required.

Files: `.github/workflows/issue-triage-gate.yml` (rendered from `issue-triage-gate-caller.yml`).
Reference: `.agents/scripts/sync-workflows-helper.sh --apply --install-missing --workflow issue-triage-gate`.
Verification: `gh api repos/<slug>/contents/.github/workflows/issue-triage-gate.yml` succeeds after merge.
EOF
	# Origin is derived by the wrapper from AIDEVOPS_SESSION_ORIGIN (origin:worker);
	# an explicit --label would bypass its absent-label fallback (GH#35954).
	out=$(AIDEVOPS_SESSION_ORIGIN=worker gh_create_issue --repo "$slug" \
		--title "$TRUST_WORKFLOW_ISSUE_TITLE" --body-file "$body_file" 2>&1) || {
		rm -f "$body_file"
		log_warn "trust-workflows: $slug — could not create tracking issue: ${out}"
		return 1
	}
	rm -f "$body_file"
	number=$(printf '%s\n' "$out" | grep -oE '/issues/[0-9]+' | tail -1 | grep -oE '[0-9]+' || true)
	[[ "$number" =~ ^[0-9]+$ ]] || {
		log_warn "trust-workflows: $slug — tracking issue number not parsed from wrapper output"
		return 1
	}
	echo "$number"
	return 0
}

#######################################
# Confirm a workflow caller on the remote default branch (GH#37510).
# check-workflows-helper.sh is a no-network local audit, so a canonical
# checkout behind its upstream reports NO-WORKFLOW for a caller that is
# already merged remotely. Only an explicit HTTP 404 proves absence.
# Echoes: present | absent | unknown
# Args: $1 slug, $2 workflow
#######################################
_trust_remote_workflow_state() {
	local slug="$1"
	local workflow="$2"
	local err_file rc=0
	err_file=$(mktemp)
	gh api "repos/${slug}/contents/.github/workflows/${workflow}.yml" --silent 2>"$err_file" || rc=$?
	if [[ "$rc" -eq 0 ]]; then
		rm -f "$err_file"
		echo present
		return 0
	fi
	if grep -q 'HTTP 404' "$err_file"; then
		rm -f "$err_file"
		echo absent
		return 0
	fi
	rm -f "$err_file"
	echo unknown
	return 0
}

#######################################
# Install one required workflow on one repo.
# Echoes: installed-pr | present | skipped | failed
# Args: $1 slug, $2 workflow, $3 dry_run
#######################################
_trust_install_one() {
	local slug="$1"
	local workflow="$2"
	local dry_run="$3"
	local check_helper="${SCRIPT_DIR}/check-workflows-helper.sh"
	local class
	class=$("$check_helper" --json --repo "$slug" --workflow "$workflow" 2>/dev/null |
		jq -r 'select(.workflow == "'"$workflow"'") | .classification // empty' 2>/dev/null | sed -n '1p' || true)
	if [[ -z "$class" ]]; then
		log_warn "trust-workflows: $slug — no classification returned for $workflow"
		echo failed
		return 0
	fi
	if [[ "$class" != "NO-WORKFLOW" ]]; then
		echo present
		return 0
	fi
	# Never file a tracking issue (and a worker dispatch) on stale local evidence.
	local remote_state
	remote_state=$(_trust_remote_workflow_state "$slug" "$workflow")
	case "$remote_state" in
	present)
		log_info "trust-workflows: $slug — $workflow present on remote default branch; local checkout is stale"
		echo present
		return 0
		;;
	absent) ;;
	*)
		log_warn "trust-workflows: $slug — remote $workflow state unverified; not filing this run"
		echo skipped
		return 0
		;;
	esac

	local now last
	now=$(date +%s)
	last=$(_trust_state_get ".trust_workflow_attempted[\"${slug}|${workflow}\"]")
	if [[ "$last" =~ ^[0-9]+$ ]] && ((now - last < TRUST_ATTEMPT_INTERVAL_SECONDS)); then
		log_info "trust-workflows: $slug — $workflow attempted recently, skipping (rate limit)"
		echo skipped
		return 0
	fi
	[[ "$dry_run" == "1" ]] || _trust_state_set "trust_workflow_attempted" "${slug}|${workflow}" "$now"

	# GH#38702: decide eligibility before any side effect. Only ADMIN/MAINTAIN
	# can receive the sync PR; any other filing is an undeliverable dispatch.
	local eligibility
	eligibility=$(_trust_repo_eligibility "$slug")
	case "$eligibility" in
	eligible) ;;
	insufficient-permission)
		log_info "trust-workflows: $slug — insufficient permission (needs admin or maintain), skipping $workflow"
		if [[ "$dry_run" != "1" ]]; then
			local open_issue
			open_issue=$(_trust_find_tracking_issue "$slug")
			[[ -n "$open_issue" ]] && _trust_hold_tracking_issue "$slug" "$open_issue" "$workflow" \
				permission_required "$TRUST_PERMISSION_CAUSE"
		fi
		echo skipped
		return 0
		;;
	archived)
		log_info "trust-workflows: $slug — archived, skipping $workflow"
		echo skipped
		return 0
		;;
	*)
		log_warn "trust-workflows: $slug — repository permission unverified; not filing this run"
		echo skipped
		return 0
		;;
	esac
	if [[ "$dry_run" == "1" ]]; then
		log_info "trust-workflows (dry-run): $slug — would install $workflow"
		echo installed-pr
		return 0
	fi

	local issue_number
	if ! issue_number=$(_trust_ensure_tracking_issue "$slug"); then
		echo failed
		return 0
	fi
	_trust_sync_tracked "$slug" "$workflow" "$issue_number"
	return 0
}

#######################################
# Run the install sync for a filed tracking issue and classify its result.
# Holds the issue when the sync proves it undeliverable (GH#38702).
# Echoes: installed-pr | skipped | failed
# Args: $1 slug, $2 workflow, $3 tracking issue number
#######################################
_trust_sync_tracked() {
	local slug="$1"
	local workflow="$2"
	local issue_number="$3"
	local sync_helper="${SCRIPT_DIR}/sync-workflows-helper.sh"
	local sync_out sync_rc=0
	sync_out=$("$sync_helper" --apply --install-missing --workflow "$workflow" \
		--repo "$slug" --issue "$issue_number" --json 2>&1) || sync_rc=$?
	# --json emits one object per result ({outcome, detail, ...}); diagnostics
	# that are not valid JSON objects are ignored. Rows become "OUTCOME<TAB>detail".
	local result_rows
	result_rows=$(printf '%s\n' "$sync_out" |
		jq -rR 'fromjson? | select(type == "object" and (.outcome | type) == "string") | "\(.outcome)\t\(.detail // "")"' 2>/dev/null || true)
	if [[ "$sync_rc" -eq 0 ]] && grep -qE '^APPLIED'$'\t' <<<"$result_rows"; then
		log_info "trust-workflows: $slug — $workflow sync PR opened (issue #${issue_number})"
		echo installed-pr
		return 0
	fi
	if grep -qiE 'workflow.*scope|refusing to allow.*workflow' <<<"$sync_out"; then
		log_warn "trust-workflows: $slug — blocked: token lacks 'workflow' scope (run gh auth refresh -s workflow)"
		_trust_hold_tracking_issue "$slug" "$issue_number" "$workflow" credentials \
			"the runner token lacks the \`workflow\` scope"
		echo failed
		return 0
	fi
	if [[ "$sync_rc" -ne 0 ]]; then
		log_warn "trust-workflows: $slug — sync-workflows-helper failed for $workflow: $(printf '%s' "$sync_out" | tail -n 3 | tr '\n\t' '  ')"
		echo failed
		return 0
	fi
	if grep -qE '^FAILED'$'\t' <<<"$result_rows"; then
		log_warn "trust-workflows: $slug — $workflow sync reported failure: $(printf '%s' "$sync_out" | tail -n 3 | tr '\n\t' '  ')"
		echo failed
		return 0
	fi
	local skip_row
	skip_row=$(printf '%s\n' "$result_rows" | grep -E '^SKIPPED'$'\t' | tail -n 1 || true)
	log_info "trust-workflows: $slug — $workflow sync made no PR: $(printf '%s' "$skip_row" | tr '\t' ' ')"
	if [[ "$skip_row" == *'eligibility: insufficient-permission'* ]]; then
		_trust_hold_tracking_issue "$slug" "$issue_number" "$workflow" permission_required \
			"$TRUST_PERMISSION_CAUSE"
	fi
	echo skipped
	return 0
}

#######################################
# Persist the last trust-workflow counts so `status` can show them.
# Args: $1 installed-pr, $2 present, $3 skipped, $4 failed
#######################################
_trust_state_record_counts() {
	local installed="$1"
	local present="$2"
	local skipped="$3"
	local failed="$4"
	[[ -f "$STATE_FILE" ]] || return 0
	local tmp_state
	tmp_state=$(mktemp)
	jq --argjson i "$installed" --argjson p "$present" --argjson s "$skipped" --argjson f "$failed" \
		'.last_trust_workflows = {installed_pr: $i, present: $p, skipped: $s, failed: $f}' \
		"$STATE_FILE" >"$tmp_state" 2>/dev/null &&
		mv "$tmp_state" "$STATE_FILE"
	rm -f "$tmp_state"
	return 0
}

_check_required_trust_workflows() {
	local dry_run="$1"
	_R914_TRUST_INSTALLED=0
	_R914_TRUST_PRESENT=0
	_R914_TRUST_SKIPPED=0
	_R914_TRUST_FAILED=0

	if ! command -v gh >/dev/null 2>&1; then
		log_warn "trust-workflows: gh not installed — skipping"
		return 0
	fi

	local slugs_raw slug vis workflow outcome
	slugs_raw=$(jq -r '
		.initialized_repos[]? |
		select(.pulse == true and .maintenance != false and (.local_only // false) != true
			and ((.role // "maintainer") == "maintainer")) |
		.slug // empty
	' "$CONFIG_FILE" 2>/dev/null || true)

	{
		while IFS= read -r slug; do
			[[ -z "$slug" ]] && continue
			vis=$(_trust_repo_visibility "$slug" "$dry_run")
			if [[ "$vis" != "public" ]]; then
				[[ "$vis" == "unknown" ]] && log_warn "trust-workflows: $slug — visibility unknown, skipped"
				_R914_TRUST_SKIPPED=$((_R914_TRUST_SKIPPED + 1))
				continue
			fi
			for workflow in "${REQUIRED_TRUST_WORKFLOWS[@]}"; do
				outcome=$(_trust_install_one "$slug" "$workflow" "$dry_run")
				case "$outcome" in
				installed-pr) _R914_TRUST_INSTALLED=$((_R914_TRUST_INSTALLED + 1)) ;;
				present) _R914_TRUST_PRESENT=$((_R914_TRUST_PRESENT + 1)) ;;
				skipped) _R914_TRUST_SKIPPED=$((_R914_TRUST_SKIPPED + 1)) ;;
				*) _R914_TRUST_FAILED=$((_R914_TRUST_FAILED + 1)) ;;
				esac
			done
		done
	} <<<"$slugs_raw"
	log_info "trust-workflows: ${_R914_TRUST_INSTALLED} installed-pr, ${_R914_TRUST_PRESENT} present, ${_R914_TRUST_SKIPPED} skipped, ${_R914_TRUST_FAILED} failed"
	return 0
}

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
			print_info "Repo sync LaunchAgent already installed with identical config ($LAUNCHD_LABEL)"
			update_state_action "enable" "enabled"
			return 0
		fi
		print_info "Repo sync LaunchAgent already loaded ($LAUNCHD_LABEL)"
		update_state_action "enable" "enabled"
		return 0
	fi

	echo "$new_content" >"$LAUNCHD_PLIST"

	if launchctl load -w "$LAUNCHD_PLIST" 2>/dev/null; then
		update_state_action "enable" "enabled"
		print_success "Repo sync enabled (every ${interval} minutes)"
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

	print_success "Repo sync enabled (${REPO_AIDEVOPS_HEALTH_SCHEDULE})"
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
		print_success "Repo sync disabled"
	else
		print_info "Repo sync was not enabled"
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

	print_success "Repo sync enabled ($cron_desc)"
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
			print_success "Repo sync disabled"
		else
			print_info "Repo sync was not enabled"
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
		print_success "Repo sync disabled"
	else
		print_info "Repo sync was not enabled"
	fi
	return 0
}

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
	elif [[ "$backend" == "$HEALTH_SYSTEMD_BACKEND" ]] && command -v systemctl >/dev/null 2>&1; then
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

cmd_status() {
	ensure_dirs

	local backend
	backend="$(_get_scheduler_backend)"

	echo ""
	echo -e "${BOLD:-}Repo Sync Status${NC}"
	echo "-----------------"
	echo ""

	if [[ "$backend" == "launchd" ]]; then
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

#######################################
# Ensure repos.json exists and has git_parent_dirs key
# Returns: 0 on success, 1 on failure
#######################################
_dirs_ensure_config() {
	if [[ ! -f "$CONFIG_FILE" ]]; then
		mkdir -p "$(dirname "$CONFIG_FILE")"
		echo '{"initialized_repos": [], "git_parent_dirs": ["~/Git"]}' >"$CONFIG_FILE"
		return 0
	fi
	if ! jq -e '.git_parent_dirs' "$CONFIG_FILE" &>/dev/null; then
		local temp_file="${CONFIG_FILE}.tmp"
		if jq '. + {"git_parent_dirs": ["~/Git"]}' "$CONFIG_FILE" >"$temp_file"; then
			mv "$temp_file" "$CONFIG_FILE"
		else
			rm -f "$temp_file"
			print_error "Failed to initialize git_parent_dirs in config. Please check $CONFIG_FILE"
			return 1
		fi
	fi
	return 0
}

#######################################
# List configured git parent directories
#######################################
_dirs_list() {
	local dirs
	dirs=$(jq -r '.git_parent_dirs[]? // empty' "$CONFIG_FILE" || true)
	if [[ -z "$dirs" ]]; then
		echo "No parent directories configured."
		echo "Add one with: aidevops repo-aidevops-health dirs add ~/Git"
		return 0
	fi
	echo "Configured git parent directories:"
	local dir
	{
		while IFS= read -r dir; do
			[[ -z "$dir" ]] && continue
			local expanded="${dir/#\~/$HOME}"
			if [[ -d "$expanded" ]]; then
				echo "  $dir"
			else
				echo "  $dir  (not found)"
			fi
		done
	} <<<"$dirs"
	return 0
}

#######################################
# Add a git parent directory to config
# Arguments:
#   $1 - directory path to add
#######################################
_dirs_add() {
	local new_dir="${1:-}"
	if [[ -z "$new_dir" ]]; then
		print_error "Usage: aidevops repo-aidevops-health dirs add <path>"
		return 1
	fi

	# Normalize: collapse to ~ prefix if under HOME
	local expanded="${new_dir/#\~/$HOME}"
	if [[ "$expanded" == "$HOME"/* ]]; then
		new_dir="~${expanded#"$HOME"}"
	else
		new_dir="$expanded"
	fi

	# Check if already present
	if jq -e --arg d "$new_dir" '.git_parent_dirs | index($d)' "$CONFIG_FILE" &>/dev/null; then
		print_warning "Already configured: $new_dir"
		return 0
	fi

	# Validate directory exists
	local check_path="${new_dir/#\~/$HOME}"
	if [[ ! -d "$check_path" ]]; then
		print_warning "Directory does not exist: $check_path"
		echo "Adding anyway — create it before next sync."
	fi

	local temp_file="${CONFIG_FILE}.tmp"
	if jq --arg d "$new_dir" '.git_parent_dirs += [$d]' "$CONFIG_FILE" >"$temp_file"; then
		mv "$temp_file" "$CONFIG_FILE"
		print_success "Added: $new_dir"
	else
		rm -f "$temp_file"
		print_error "Failed to add directory"
		return 1
	fi
	return 0
}

#######################################
# Remove a git parent directory from config
# Arguments:
#   $1 - directory path to remove
#######################################
_dirs_remove() {
	local rm_dir="${1:-}"
	if [[ -z "$rm_dir" ]]; then
		print_error "Usage: aidevops repo-aidevops-health dirs remove <path>"
		return 1
	fi

	# Normalize the same way as add
	local expanded="${rm_dir/#\~/$HOME}"
	if [[ "$expanded" == "$HOME"/* ]]; then
		rm_dir="~${expanded#"$HOME"}"
	else
		rm_dir="$expanded"
	fi

	# Check if present
	if ! jq -e --arg d "$rm_dir" '.git_parent_dirs | index($d)' "$CONFIG_FILE" &>/dev/null; then
		print_warning "Not configured: $rm_dir"
		return 0
	fi

	# Confirm destructive operation
	local _confirm=""
	read -r -p "Remove '$rm_dir' from git_parent_dirs? [y/N] " _confirm
	if [[ ! "$_confirm" =~ ^[Yy]$ ]]; then
		print_info "Cancelled"
		return 0
	fi

	local temp_file="${CONFIG_FILE}.tmp"
	if jq --arg d "$rm_dir" '.git_parent_dirs |= map(select(. != $d))' "$CONFIG_FILE" >"$temp_file"; then
		mv "$temp_file" "$CONFIG_FILE"
		print_success "Removed: $rm_dir"
	else
		rm -f "$temp_file"
		print_error "Failed to remove directory"
		return 1
	fi
	return 0
}

#######################################
# Manage git_parent_dirs in repos.json
# Subcommands: add <path>, remove <path>, list
#######################################
cmd_dirs() {
	local subcmd="${1:-list}"
	shift || true

	if ! command -v jq &>/dev/null; then
		print_error "jq is required for dirs management. Install: brew install jq"
		return 1
	fi

	_dirs_ensure_config || return 1

	case "$subcmd" in
	list) _dirs_list ;;
	add) _dirs_add "$@" ;;
	remove | rm) _dirs_remove "$@" ;;
	*)
		print_error "Unknown dirs subcommand: $subcmd"
		echo "Usage: aidevops repo-aidevops-health dirs [list|add|remove|rm]"
		return 1
		;;
	esac
	return 0
}

#######################################
# Print configured parent directories (cmd_config helper).
#######################################
_cmd_config_print_dirs() {
	local dirs
	dirs=$(jq -r '.git_parent_dirs[]? // empty' "$CONFIG_FILE" || true)
	if [[ -z "$dirs" ]]; then
		echo "No parent directories configured (using default: ~/Git)"
		return 0
	fi
	echo "Configured parent directories:"
	local dir
	{
		while IFS= read -r dir; do
			[[ -z "$dir" ]] && continue
			echo "  $dir"
		done
	} <<<"$dirs"
	return 0
}

#######################################
# Show or edit configuration
#######################################
cmd_config() {
	echo ""
	echo "Repo Sync Configuration"
	echo "-----------------------"
	echo ""
	echo "Config file: $CONFIG_FILE"
	echo ""

	if [[ ! -f "$CONFIG_FILE" ]] || ! command -v jq &>/dev/null; then
		echo "No config file found (using default: ~/Git)"
	else
		_cmd_config_print_dirs
	fi

	echo ""
	echo "Manage parent directories:"
	echo "  aidevops repo-aidevops-health dirs list          # Show configured directories"
	echo "  aidevops repo-aidevops-health dirs add ~/Projects  # Add a directory"
	echo "  aidevops repo-aidevops-health dirs remove ~/Old    # Remove a directory"
	echo ""
	return 0
}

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
