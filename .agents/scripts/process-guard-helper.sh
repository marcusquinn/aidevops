#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# Process Guard Helper - Monitor and kill runaway aidevops processes (t1398)
# =============================================================================
# Replaces the concept from PR #2792 (memory-pressure-monitor.sh) with a
# script that monitors the RIGHT signals: individual process RSS, process
# runtime, process count, and session count — not kern.memorystatus_level.
#
# Usage:
#   process-guard-helper.sh scan              # One-shot scan and report
#   process-guard-helper.sh kill-runaways     # Kill processes exceeding limits
#   process-guard-helper.sh sessions          # Report interactive session count
#   process-guard-helper.sh status            # Full status report (JSON)
#   process-guard-helper.sh help
#
# Integration:
#   - pulse-wrapper.sh calls guard_child_processes() every 60s (inline)
#   - This script provides standalone/cron usage for the same logic
#   - Cron: */5 * * * * ~/.aidevops/agents/scripts/process-guard-helper.sh kill-runaways
#
# Configuration (environment variables or ~/.config/aidevops/config.jsonc):
#   AIDEVOPS_DEVICE_PROFILE         - Host role: shared (default) or dedicated
#   CHILD_RSS_LIMIT_KB              - Explicit child RSS limit in KB (overrides MB/adaptive)
#   AIDEVOPS_CHILD_RSS_LIMIT_MB     - Explicit child RSS limit in MB (0 = adaptive)
#   OPENCODE_V2_SERVICE_RSS_LIMIT_KB - Explicit shared V2 service soft RSS limit in KB
#   AIDEVOPS_V2_SERVICE_RSS_LIMIT_MB - Explicit shared V2 service soft RSS limit in MB (0 = adaptive)
#   OPENCODE_V2_SERVICE_RSS_HARD_CAP_KB - Emergency shared V2 service hard RSS cap in KB
#   CHILD_RUNTIME_LIMIT             - Max unmanaged runtime in seconds (default: 7200 = 2h)
#   SHELLCHECK_RSS_LIMIT_KB         - ShellCheck-specific RSS limit (default: 1048576 = 1GB)
#   SHELLCHECK_RUNTIME_LIMIT        - ShellCheck-specific runtime (default: 300 = 5min)
#   STALE_PLAYWRIGHT_LIST_AGE_LIMIT - Max aidevops Playwright --list age (default: 900 = 15min)
#   SESSION_COUNT_WARN              - Warn when >N interactive sessions (default: 5)
#
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit

# Source shared constants for print_* functions
if [[ -f "${SCRIPT_DIR}/shared-constants.sh" ]]; then
	# shellcheck source=shared-constants.sh
	source "${SCRIPT_DIR}/shared-constants.sh"
fi

# Validate integer config: prevents command injection via arithmetic expansion.
# Same pattern as pulse-wrapper.sh _validate_int.
_validate_int() {
	local name="$1" value="$2" default="$3" min="${4:-0}"
	if ! [[ "$value" =~ ^[0-9]+$ ]]; then
		echo "[process-guard] Invalid ${name}: ${value} — using default ${default}" >&2
		printf '%s' "$default"
		return 0
	fi
	local canonical
	canonical=$(printf '%d' "$((10#$value))")
	if ((canonical < min)); then
		echo "[process-guard] ${name}=${canonical} below minimum ${min} — using default ${default}" >&2
		printf '%s' "$default"
		return 0
	fi
	printf '%s' "$canonical"
	return 0
}

readonly PROCESS_RUNTIME_OK='OK'
readonly PROCESS_RUNTIME_MANAGED='MANAGED'
readonly PROCESS_RUNTIME_OVER='OVER'
readonly PROCESS_CGROUP_UNKNOWN='unknown'
readonly PROCESS_GUARD_PLATFORM_LINUX='Linux'
readonly PROCESS_GUARD_PROFILE_SHARED='shared'
readonly PROCESS_GUARD_PROFILE_DEDICATED='dedicated'
readonly PROCESS_GUARD_CLASS_AI_RUNTIME='ai-runtime'
readonly PROCESS_GUARD_V2_OWNER='opencode-v2-service'
readonly PROCESS_GUARD_V2_RESTART_REASON='process_guard_rss'
# macOS launchd job for the aidevops persistent OpenCode server
# (opencode_service_state.py LABEL; Linux uses aidevops-opencode-server.service).
readonly PROCESS_GUARD_OPENCODE_SERVER_LABEL='sh.aidevops.opencode-server'
readonly PROCESS_GUARD_LINEAGE_MAX_DEPTH=32
readonly PROCESS_GUARD_DEFAULT_RAM_FALLBACK_MB=8192
readonly PROCESS_GUARD_V2_TOAST_COOLDOWN_DEFAULT=3600

# Read a scalar key from ~/.config/aidevops/config.jsonc when present without
# failing when deployed defaults are absent (e.g. isolated test HOME).
_process_guard_config_get() {
	local key="$1" default="${2:-}"
	local user_cfg="${JSONC_USER:-${HOME}/.config/aidevops/config.jsonc}"
	if [[ -r "$user_cfg" ]]; then
		if ! declare -F _jsonc_get_raw >/dev/null 2>&1 && [[ -r "${SCRIPT_DIR}/config-helper.sh" ]]; then
			# shellcheck source=config-helper.sh
			source "${SCRIPT_DIR}/config-helper.sh" 2>/dev/null || true
		fi
		if declare -F _jsonc_get_raw >/dev/null 2>&1; then
			local val=""
			val=$(_jsonc_get_raw "$user_cfg" "$key" 2>/dev/null || true)
			if [[ -n "$val" && "$val" != 'null' ]]; then
				printf '%s' "$val"
				return 0
			fi
		fi
	fi
	printf '%s' "$default"
	return 0
}

_process_guard_clamp_int() {
	local value="$1" min_val="$2" max_val="$3"
	if ((value < min_val)); then
		printf '%d' "$min_val"
	elif ((value > max_val)); then
		printf '%d' "$max_val"
	else
		printf '%d' "$value"
	fi
	return 0
}

# Detect total host RAM in MiB; falls back conservatively to 8192 MiB.
_process_guard_total_ram_mb() {
	if [[ -n "${AIDEVOPS_PROCESS_GUARD_TOTAL_RAM_MB:-}" && "${AIDEVOPS_PROCESS_GUARD_TOTAL_RAM_MB}" =~ ^[1-9][0-9]*$ ]]; then
		printf '%d' "$((10#${AIDEVOPS_PROCESS_GUARD_TOTAL_RAM_MB}))"
		return 0
	fi
	local ram_mb=""
	if [[ -r /proc/meminfo ]]; then
		ram_mb=$(awk '/^MemTotal:/ {print int($2/1024); exit}' /proc/meminfo 2>/dev/null || true)
	elif [[ "$(uname 2>/dev/null || true)" == 'Darwin' ]]; then
		local mem_bytes=""
		mem_bytes=$(sysctl -n hw.memsize 2>/dev/null || true)
		if [[ "$mem_bytes" =~ ^[1-9][0-9]*$ ]]; then
			ram_mb=$((mem_bytes / 1048576))
		fi
	fi
	if [[ "$ram_mb" =~ ^[1-9][0-9]*$ ]]; then
		printf '%d' "$ram_mb"
		return 0
	fi
	printf '%d' "$PROCESS_GUARD_DEFAULT_RAM_FALLBACK_MB"
	return 0
}

_process_guard_resolve_profile() {
	local raw="${AIDEVOPS_DEVICE_PROFILE:-}"
	if [[ -z "$raw" ]]; then
		raw=$(_process_guard_config_get 'safety.device_profile' "$PROCESS_GUARD_PROFILE_SHARED")
	fi
	local lowered=""
	lowered=$(printf '%s' "$raw" | tr '[:upper:]' '[:lower:]')
	case "$lowered" in
	shared | dedicated)
		printf '%s' "$lowered"
		return 0
		;;
	*)
		echo "[process-guard] Invalid safety.device_profile: ${raw} — using ${PROCESS_GUARD_PROFILE_SHARED}" >&2
		printf '%s' "$PROCESS_GUARD_PROFILE_SHARED"
		return 0
		;;
	esac
}

# Compute globally bounded adaptive child and shared-V2 soft limits in MiB.
# Prints "<child_mb> <v2_soft_mb>".
_process_guard_compute_adaptive_limits_mb() {
	local total_mb="$1" profile="$2"
	local child_mb=0 v2_soft_mb=0
	if [[ "$profile" == "$PROCESS_GUARD_PROFILE_DEDICATED" ]]; then
		child_mb=$(_process_guard_clamp_int "$((total_mb * 25 / 100))" 2048 16384)
		v2_soft_mb=$(_process_guard_clamp_int "$((total_mb * 30 / 100))" 3072 24576)
	else
		child_mb=$(_process_guard_clamp_int "$((total_mb * 15 / 100))" 1024 8192)
		v2_soft_mb=$(_process_guard_clamp_int "$((total_mb * 20 / 100))" 2048 12288)
	fi
	printf '%d %d\n' "$child_mb" "$v2_soft_mb"
	return 0
}

# Resolve adaptive + configured RSS limits once at startup (and callable in tests).
# Precedence: explicit *_KB env > explicit *_MB env > config.jsonc > adaptive RAM+profile.
_process_guard_resolve_rss_limits() {
	PROCESS_GUARD_TOTAL_RAM_MB=$(_process_guard_total_ram_mb)
	PROCESS_GUARD_DEVICE_PROFILE=$(_process_guard_resolve_profile)

	local adaptive_child_mb=0 adaptive_v2_mb=0
	read -r adaptive_child_mb adaptive_v2_mb < <(_process_guard_compute_adaptive_limits_mb "$PROCESS_GUARD_TOTAL_RAM_MB" "$PROCESS_GUARD_DEVICE_PROFILE")
	local adaptive_child_kb=$((adaptive_child_mb * 1024))
	local adaptive_v2_kb=$((adaptive_v2_mb * 1024))

	if [[ -n "${CHILD_RSS_LIMIT_KB:-}" ]]; then
		CHILD_RSS_LIMIT_KB=$(_validate_int CHILD_RSS_LIMIT_KB "$CHILD_RSS_LIMIT_KB" "$adaptive_child_kb" 1)
	else
		local child_mb_cfg="${AIDEVOPS_CHILD_RSS_LIMIT_MB:-}"
		if [[ -z "$child_mb_cfg" ]]; then
			child_mb_cfg=$(_process_guard_config_get 'safety.child_rss_limit_mb' '0')
		fi
		child_mb_cfg=$(_validate_int AIDEVOPS_CHILD_RSS_LIMIT_MB "$child_mb_cfg" 0 0)
		if ((child_mb_cfg > 0)); then
			CHILD_RSS_LIMIT_KB=$((child_mb_cfg * 1024))
		else
			CHILD_RSS_LIMIT_KB="$adaptive_child_kb"
		fi
	fi

	local v2_explicit=0
	if [[ -n "${OPENCODE_V2_SERVICE_RSS_LIMIT_KB:-}" ]]; then
		OPENCODE_V2_SERVICE_RSS_LIMIT_KB=$(_validate_int OPENCODE_V2_SERVICE_RSS_LIMIT_KB "$OPENCODE_V2_SERVICE_RSS_LIMIT_KB" "$adaptive_v2_kb" 1)
		v2_explicit=1
	else
		local v2_mb_cfg="${AIDEVOPS_V2_SERVICE_RSS_LIMIT_MB:-}"
		if [[ -z "$v2_mb_cfg" ]]; then
			v2_mb_cfg=$(_process_guard_config_get 'safety.v2_service_rss_limit_mb' '0')
		fi
		v2_mb_cfg=$(_validate_int AIDEVOPS_V2_SERVICE_RSS_LIMIT_MB "$v2_mb_cfg" 0 0)
		if ((v2_mb_cfg > 0)); then
			OPENCODE_V2_SERVICE_RSS_LIMIT_KB=$((v2_mb_cfg * 1024))
			v2_explicit=1
		else
			OPENCODE_V2_SERVICE_RSS_LIMIT_KB="$adaptive_v2_kb"
		fi
	fi
	if ((v2_explicit == 0 && OPENCODE_V2_SERVICE_RSS_LIMIT_KB < CHILD_RSS_LIMIT_KB)); then
		OPENCODE_V2_SERVICE_RSS_LIMIT_KB="$CHILD_RSS_LIMIT_KB"
	fi

	local soft_mb=$((OPENCODE_V2_SERVICE_RSS_LIMIT_KB / 1024))
	local double_soft_mb=$((soft_mb * 2))
	local half_ram_mb=$((PROCESS_GUARD_TOTAL_RAM_MB * 50 / 100))
	local default_hard_mb="$double_soft_mb"
	if ((half_ram_mb < default_hard_mb)); then
		default_hard_mb="$half_ram_mb"
	fi
	if ((default_hard_mb < soft_mb)); then
		default_hard_mb="$soft_mb"
	fi
	local default_hard_kb=$((default_hard_mb * 1024))
	if [[ -n "${OPENCODE_V2_SERVICE_RSS_HARD_CAP_KB:-}" ]]; then
		OPENCODE_V2_SERVICE_RSS_HARD_CAP_KB=$(_validate_int OPENCODE_V2_SERVICE_RSS_HARD_CAP_KB "$OPENCODE_V2_SERVICE_RSS_HARD_CAP_KB" "$default_hard_kb" "$OPENCODE_V2_SERVICE_RSS_LIMIT_KB")
	else
		OPENCODE_V2_SERVICE_RSS_HARD_CAP_KB="$default_hard_kb"
	fi
	return 0
}

# Configuration defaults
CHILD_RUNTIME_LIMIT="${CHILD_RUNTIME_LIMIT:-7200}"
SHELLCHECK_RSS_LIMIT_KB="${SHELLCHECK_RSS_LIMIT_KB:-1048576}"
SHELLCHECK_RUNTIME_LIMIT="${SHELLCHECK_RUNTIME_LIMIT:-300}"
STALE_PLAYWRIGHT_LIST_AGE_LIMIT="${STALE_PLAYWRIGHT_LIST_AGE_LIMIT:-900}"
SESSION_COUNT_WARN="${SESSION_COUNT_WARN:-5}"

# Resolve adaptive/configured RSS limits and validate all numeric config
_process_guard_resolve_rss_limits
CHILD_RUNTIME_LIMIT=$(_validate_int CHILD_RUNTIME_LIMIT "$CHILD_RUNTIME_LIMIT" 7200 1)
SHELLCHECK_RSS_LIMIT_KB=$(_validate_int SHELLCHECK_RSS_LIMIT_KB "$SHELLCHECK_RSS_LIMIT_KB" 1048576 1)
SHELLCHECK_RUNTIME_LIMIT=$(_validate_int SHELLCHECK_RUNTIME_LIMIT "$SHELLCHECK_RUNTIME_LIMIT" 300 1)
STALE_PLAYWRIGHT_LIST_AGE_LIMIT=$(_validate_int STALE_PLAYWRIGHT_LIST_AGE_LIMIT "$STALE_PLAYWRIGHT_LIST_AGE_LIMIT" 900 60)
SESSION_COUNT_WARN=$(_validate_int SESSION_COUNT_WARN "$SESSION_COUNT_WARN" 5 1)

LOGFILE="${HOME}/.aidevops/logs/process-guard.log"

mkdir -p "$(dirname "$LOGFILE")" || true

_process_guard_timestamp() {
	date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || printf '%s' 'unknown'
	return 0
}

#######################################
# Return the effective numeric UID of the current process (overridable in tests).
#######################################
_process_guard_current_uid() {
	id -u 2>/dev/null || true
	return 0
}

#######################################
# Return the effective numeric UID of a process, or fail when unknown/absent.
# Arguments:
#   $1 - PID
#######################################
_get_process_uid() {
	local pid="$1"
	local process_uid=""
	[[ "$pid" =~ ^[1-9][0-9]*$ ]] || return 1
	process_uid=$(ps -o uid= -p "$pid" 2>/dev/null | tr -d '[:space:]') || return 1
	[[ "$process_uid" =~ ^[0-9]+$ ]] || return 1
	printf '%s' "$process_uid"
	return 0
}

#######################################
# Return whether a process belongs to the current effective UID.
# Foreign and unknown UIDs fail closed (return 1).
# Arguments:
#   $1 - PID
#######################################
_is_current_user_process() {
	local pid="$1"
	local current_uid="" process_uid=""
	current_uid=$(_process_guard_current_uid)
	[[ "$current_uid" =~ ^[0-9]+$ ]] || return 1
	process_uid=$(_get_process_uid "$pid") || return 1
	[[ "$process_uid" == "$current_uid" ]]
	return $?
}

#######################################
# List aidevops-related processes owned by the current user (SC2009: avoids ps|grep).
# Output: ps fields (pid,ppid,tty,rss,etime,command) for same-UID matching processes
#######################################
_list_ai_processes() {
	local current_uid=""
	current_uid=$(_process_guard_current_uid)
	[[ "$current_uid" =~ ^[0-9]+$ ]] || return 0
	# Restrict discovery to the current effective UID so foreign-user services
	# (e.g. system earlyoom) are never scanned, counted, or signalled.
	local pids=""
	pids=$(pgrep -u "$current_uid" -f 'opencode|shellcheck|node.*opencode|playwright[[:space:]]+test[[:space:]]+--list|pnpm .*playwright[[:space:]]+test[[:space:]]+--list' 2>/dev/null | tr '\n' ',' | sed 's/,$//')
	if [[ -z "$pids" ]]; then
		return 0
	fi
	# Emit numeric UID alongside fields and filter foreign/unknown UIDs in case
	# a PID changed owner between pgrep and ps; strip only the leading UID field
	# so internal spacing in command= is preserved verbatim.
	ps -ww -p "$pids" -o uid=,pid=,ppid=,tty=,rss=,etime=,command= 2>/dev/null |
		awk -v uid="$current_uid" '$1 == uid { sub(/^[[:space:]]*[0-9]+[[:space:]]+/, ""); print }' || true
	return 0
}

#######################################
# Return the process cwd when available (Linux /proc only).
# Arguments:
#   $1 - PID
# Output: cwd path or empty when unavailable
#######################################
_get_process_cwd() {
	local pid="$1"
	local cwd_path=""
	if [[ -e "/proc/${pid}/cwd" ]]; then
		cwd_path=$(readlink "/proc/${pid}/cwd" 2>/dev/null || true)
	fi
	printf '%s' "$cwd_path"
	return 0
}

#######################################
# Return the process's systemd or unified cgroup path when available.
# Arguments:
#   $1 - PID
# Output: cgroup path or "unknown"
#######################################
_get_process_cgroup_path() {
	local pid="$1"
	local proc_root="${AIDEVOPS_PROCESS_GUARD_PROC_ROOT:-/proc}"
	local cgroup_file="${proc_root%/}/${pid}/cgroup"
	local cgroup_line=""
	local cgroup_path=""
	local fallback_path=""

	if [[ -r "$cgroup_file" ]]; then
		while IFS= read -r cgroup_line || [[ -n "$cgroup_line" ]]; do
			cgroup_path="${cgroup_line#*:*:}"
			if [[ -z "$fallback_path" && -n "$cgroup_path" ]]; then
				fallback_path="$cgroup_path"
			fi
			case "$cgroup_line" in
			0::* | *:name=systemd:*)
				printf '%s' "$cgroup_path"
				return 0
				;;
			esac
		done <"$cgroup_file"
	fi
	if [[ -n "$fallback_path" ]]; then
		printf '%s' "$fallback_path"
		return 0
	fi

	printf '%s' "$PROCESS_CGROUP_UNKNOWN"
	return 0
}

#######################################
# Return whether a process belongs to a systemd-managed aidevops worker.
# All descendants of a transient worker service share its cgroup, so this
# verifies lifecycle ownership without relying on mutable command strings.
# Arguments:
#   $1 - PID
# Returns: 0 for managed worker lineage, 1 otherwise
#######################################
_is_managed_worker_process() {
	local pid="$1"
	local proc_root="${AIDEVOPS_PROCESS_GUARD_PROC_ROOT:-/proc}"
	local cgroup_file="${proc_root%/}/${pid}/cgroup"
	local cgroup_line=""
	local cgroup_path=""
	local worker_unit_regex='/aidevops-worker(-monitor|-observer)?-[0-9]+-[0-9]+-[0-9]+(-[0-9a-f]{32})?\.service(/|$)'

	[[ "$pid" =~ ^[1-9][0-9]*$ ]] || return 1
	[[ -r "$cgroup_file" ]] || return 1

	while IFS= read -r cgroup_line || [[ -n "$cgroup_line" ]]; do
		# cgroup v1: hierarchy:controllers:path; cgroup v2: 0::path.
		cgroup_path="${cgroup_line#*:*:}"
		if [[ "$cgroup_path" =~ $worker_unit_regex ]]; then
			return 0
		fi
	done <"$cgroup_file"

	return 1
}

#######################################
# Return whether a process belongs to the OpenCode web server or its watchdog
# service. The service manager owns both long-running lifecycles; applying the
# generic two-hour process limit to either unit disrupts active web sessions.
# Arguments:
#   $1 - PID
# Returns: 0 for managed OpenCode web-service lineage, 1 otherwise
#######################################
_is_managed_opencode_web_process() {
	local pid="$1"
	local cgroup_path=""
	local service_regex='/opencode-web(-watchdog|@[^/]+)?\.service(/|$)'

	[[ "$pid" =~ ^[1-9][0-9]*$ ]] || return 1
	cgroup_path=$(_get_process_cgroup_path "$pid")
	[[ "$cgroup_path" != "$PROCESS_CGROUP_UNKNOWN" ]] || return 1
	if [[ "$cgroup_path" =~ $service_regex ]]; then
		return 0
	fi
	return 1
}

#######################################
# Return the host platform name (overridable in tests).
#######################################
_process_guard_platform() {
	uname -s 2>/dev/null || printf '%s' 'unknown'
	return 0
}

#######################################
# Return a process's parent PID, or empty when unavailable.
# Arguments:
#   $1 - PID
#######################################
_get_process_parent_pid() {
	local pid="$1"
	local parent_pid=""
	parent_pid=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ') || parent_pid=""
	printf '%s' "$parent_pid"
	return 0
}

#######################################
# Return a process's full command line, or empty when unavailable.
# Arguments:
#   $1 - PID
#######################################
_get_process_command() {
	local pid="$1"
	ps -ww -o command= -p "$pid" 2>/dev/null || true
	return 0
}

#######################################
# Return the executable image path of a macOS process. `ps -o comm=` reports
# caller-controlled argv[0], so ownership uses the mapped text image instead.
# Arguments:
#   $1 - PID
# Output: executable path, or empty when unavailable
#######################################
_get_process_executable_path() {
	local pid="$1"
	[[ "$pid" =~ ^[1-9][0-9]*$ ]] || return 0
	command -v lsof >/dev/null 2>&1 || return 0
	lsof -a -p "$pid" -d txt -Fn 2>/dev/null | awk '/^n/ { print substr($0, 2); exit }' || true
	return 0
}

#######################################
# Return the PID of a running per-user launchd job, or empty.
# Arguments:
#   $1 - launchd label
#######################################
_launchd_job_pid() {
	local label="$1"
	local user_id=""
	command -v launchctl >/dev/null 2>&1 || return 0
	user_id=$(id -u 2>/dev/null) || return 0
	launchctl print "gui/${user_id}/${label}" 2>/dev/null | awk '/^\tpid = [0-9]+$/ { print $3; exit }' || true
	return 0
}

#######################################
# Return whether a process is, or descends from, an ancestor PID.
# Arguments:
#   $1 - PID
#   $2 - ancestor PID (must be > 1)
# Returns: 0 when the ancestor is found within the bounded lineage walk
#######################################
_is_process_lineage_of() {
	local pid="$1"
	local ancestor_pid="$2"
	local current_pid="$pid"
	local depth=0

	[[ "$ancestor_pid" =~ ^[1-9][0-9]*$ ]] || return 1
	[[ "$ancestor_pid" -gt 1 ]] || return 1
	while [[ "$depth" -lt "$PROCESS_GUARD_LINEAGE_MAX_DEPTH" ]]; do
		[[ "$current_pid" =~ ^[1-9][0-9]*$ ]] || return 1
		if [[ "$current_pid" == "$ancestor_pid" ]]; then
			return 0
		fi
		[[ "$current_pid" -gt 1 ]] || return 1
		current_pid=$(_get_process_parent_pid "$current_pid")
		depth=$((depth + 1))
	done
	return 1
}

#######################################
# Return whether a process belongs to the aidevops persistent OpenCode server
# (opencode-service-helper.py). Linux evidence is the systemd unit cgroup;
# macOS evidence is lineage from the running launchd job's PID.
# Arguments:
#   $1 - PID
# Returns: 0 for managed persistent-server lineage, 1 otherwise
#######################################
_is_managed_opencode_server_process() {
	local pid="$1"
	local cgroup_path=""
	local job_pid=""
	local service_regex='/aidevops-opencode-server\.service(/|$)'

	[[ "$pid" =~ ^[1-9][0-9]*$ ]] || return 1
	cgroup_path=$(_get_process_cgroup_path "$pid")
	if [[ "$cgroup_path" != "$PROCESS_CGROUP_UNKNOWN" ]]; then
		if [[ "$cgroup_path" =~ $service_regex ]]; then
			return 0
		fi
		return 1
	fi
	[[ "$(_process_guard_platform)" == "Darwin" ]] || return 1
	job_pid=$(_launchd_job_pid "$PROCESS_GUARD_OPENCODE_SERVER_LABEL")
	if _is_process_lineage_of "$pid" "$job_pid"; then
		return 0
	fi
	return 1
}

#######################################
# Return whether a Linux process belongs to a freedesktop/systemd desktop
# application unit for OpenCode Desktop (e.g. GNOME app-gnome-ai.opencode.desktop-*.scope
# or KDE app-ai.opencode.desktop@*.service).
# Arguments:
#   $1 - PID
# Returns: 0 when in a verified OpenCode Desktop app scope/unit, 1 otherwise
#######################################
_is_linux_opencode_desktop_cgroup() {
	local pid="$1"
	local cgroup_path=""
	local scope_regex='/app\.slice/app(-[a-z0-9_.-]+)?-ai\.opencode\.desktop([@-][^/]+)?\.(scope|service)(/|$)'

	[[ "$pid" =~ ^[1-9][0-9]*$ ]] || return 1
	cgroup_path=$(_get_process_cgroup_path "$pid")
	[[ "$cgroup_path" != "$PROCESS_CGROUP_UNKNOWN" ]] || return 1
	if [[ "$cgroup_path" =~ $scope_regex ]]; then
		return 0
	fi
	return 1
}

#######################################
# Return whether a Linux process is a genuine OpenCode Desktop GUI binary
# running inside its desktop app scope (not a headless CLI subcommand).
# Arguments:
#   $1 - PID
# Returns: 0 for verified Linux OpenCode Desktop binary, 1 otherwise
#######################################
_is_linux_opencode_desktop_binary() {
	local pid="$1"
	local executable_path="" command_line="" token="" first=1

	_is_linux_opencode_desktop_cgroup "$pid" || return 1
	executable_path=$(_opencode_v2_image "$pid") || return 1
	executable_path="${executable_path% (deleted)}"
	case "$executable_path" in
	/usr/bin/opencode | /usr/local/bin/opencode | /usr/bin/opencode-rune | /usr/local/bin/opencode-rune | \
		/usr/bin/opencode-desktop | /usr/local/bin/opencode-desktop | \
		/opt/*/opencode | /opt/*/opencode-rune | /opt/*/opencode-desktop | \
		/usr/lib/opencode/* | /opt/OpenCode/* | \
		*/OpenCode*.AppImage | */opencode-rune) ;;
	*) return 1 ;;
	esac
	command_line=$(_get_process_command "$pid")
	[[ -n "$command_line" ]] || return 1
	for token in $command_line; do
		if [[ "$first" -eq 1 ]]; then
			first=0
			continue
		fi
		case "$token" in
		run | serve | acp | service | mcp | auth | models | session | db | export | import | stats | upgrade | uninstall)
			return 1
			;;
		esac
	done
	return 0
}

#######################################
# Return whether a Linux shell process is the aidevops desktop launcher actively
# parenting a verified Linux OpenCode Desktop process in the same desktop scope.
# Arbitrary bash processes and childless/unrelated shells remain governed.
# Arguments:
#   $1 - PID
# Returns: 0 for verified active Linux OpenCode Desktop launcher, 1 otherwise
#######################################
_is_linux_opencode_desktop_launcher() {
	local pid="$1"
	local executable_path="" command_line="" cgroup_path="" children="" child_pid=""
	local launcher_pattern='(^|[[:space:]])((/[^[:space:]]*/)?aidevops[[:space:]]+(opencode-rune|oc-rune|opencode-desktop|oc-desktop)|/[^[:space:]]*/agents/scripts/opencode-rune-launcher\.sh|/[^[:space:]]*/agents/scripts/opencode-launcher-helper\.sh[[:space:]]+desktop)([[:space:]]|$)'

	_is_linux_opencode_desktop_cgroup "$pid" || return 1
	executable_path=$(_opencode_v2_image "$pid") || return 1
	executable_path="${executable_path% (deleted)}"
	case "${executable_path##*/}" in
	bash | sh) ;;
	*) return 1 ;;
	esac
	command_line=$(_get_process_command "$pid")
	[[ "$command_line" =~ $launcher_pattern ]] || return 1
	cgroup_path=$(_get_process_cgroup_path "$pid")
	children=$(pgrep -P "$pid" 2>/dev/null) || return 1
	for child_pid in $children; do
		[[ "$child_pid" =~ ^[1-9][0-9]*$ ]] || continue
		if [[ "$(_get_process_cgroup_path "$child_pid")" == "$cgroup_path" ]] &&
			_is_linux_opencode_desktop_binary "$child_pid"; then
			return 0
		fi
	done
	return 1
}

#######################################
# Return whether a process is part of the OpenCode desktop app:
# - macOS: any executable inside OpenCode.app (Electron helpers, crashpad,
#   Squirrel ShipIt), or the app-bundled CLI running its `serve` subcommand.
# - Linux (GH#43662): a same-user OpenCode Desktop binary inside a verified
#   `ai.opencode.desktop` systemd app scope/unit (excluding CLI subcommands),
#   or its active aidevops launcher parenting that verified desktop process.
# Command-line text alone is never sufficient ownership evidence.
# Arguments:
#   $1 - PID
# Returns: 0 for OpenCode desktop-owned processes, 1 otherwise
#######################################
_is_opencode_desktop_process() {
	local pid="$1"
	local platform=""
	local executable_path=""
	local command_line=""
	local arguments=""

	[[ "$pid" =~ ^[1-9][0-9]*$ ]] || return 1
	platform=$(_process_guard_platform)
	if [[ "$platform" == "Linux" ]]; then
		if _is_linux_opencode_desktop_binary "$pid" || _is_linux_opencode_desktop_launcher "$pid"; then
			return 0
		fi
		return 1
	fi
	[[ "$platform" == "Darwin" ]] || return 1
	executable_path=$(_get_process_executable_path "$pid")
	[[ -n "$executable_path" ]] || return 1
	case "$executable_path" in
	*/OpenCode.app/Contents/*)
		return 0
		;;
	*"/Library/Application Support/ai.opencode.desktop/cli/"*/opencode-cli)
		command_line=$(_get_process_command "$pid")
		# The image path is the evidence; argv only narrows it to the subcommand,
		# so tolerate a relative or symlinked argv[0] spelling.
		arguments="${command_line#*opencode-cli}"
		[[ "$arguments" != "$command_line" ]] || return 1
		arguments="${arguments#"${arguments%%[![:space:]]*}"}"
		if [[ "${arguments%% *}" == "serve" ]]; then
			return 0
		fi
		return 1
		;;
	esac
	return 1
}

#######################################
# Return a log-safe executable basename for a ps command line. Executable
# paths may contain spaces (e.g. "Application Support"), so absolute paths are
# extended word by word until they name an existing file.
# Arguments:
#   $1 - full command line
#######################################
_command_basename() {
	local cmd_full="$1"
	local candidate="${cmd_full%% *}"
	local remainder="${cmd_full#"$candidate"}"
	local probe="$candidate"
	local next_word=""
	local attempts=0

	if [[ "$candidate" == /* && ! -f "$candidate" ]]; then
		while [[ -n "$remainder" && "$attempts" -lt 16 ]]; do
			remainder="${remainder# }"
			next_word="${remainder%% *}"
			probe="${probe} ${next_word}"
			remainder="${remainder#"$next_word"}"
			attempts=$((attempts + 1))
			if [[ -f "$probe" ]]; then
				candidate="$probe"
				break
			fi
		done
	fi
	candidate="${candidate##*/}"
	printf '%s' "${candidate// /_}"
	return 0
}

#######################################
# Return whether Node is running the bounded-operation supervisor directly.
# The manager launches Node with just this script; do not exempt arbitrary Node
# jobs mentioning the filename in arguments. The supervisor owns its budget and
# descendant cleanup, but its RSS remains subject to the guard's normal limit.
# Arguments:
#   $1 - PID
#######################################
_is_bounded_operation_supervisor() {
	local pid="$1"
	local command_line=""
	local supervisor_pattern='^([^[:space:]]*/)?node[[:space:]]+/[^[:space:]]*/plugins/opencode-aidevops/bounded-operation-supervisor\.mjs$'

	[[ "$pid" =~ ^[1-9][0-9]*$ ]] || return 1
	command_line=$(_get_process_command "$pid")
	if [[ "$command_line" =~ $supervisor_pattern ]]; then
		return 0
	fi
	return 1
}

# Reap only exhausted, childless supervisors whose deployed lifecycle is stale.
# Use the supervisor's maximum budget (86400s) AND maximum kill grace (300s),
# never the generic Node runtime limit. Failed process inspection is not proof
# of childlessness. Existing/current bundles remain protected absent version proof.
_is_stale_bounded_operation_supervisor() {
	local pid="$1"
	local age_seconds="$2"
	local children="" child_status=0 command_line="" script=""
	local bundle_version="" deployed_version="" index=0
	local -a bundle_parts deployed_parts

	[[ "$age_seconds" =~ ^[0-9]+$ && "$age_seconds" -gt 86700 ]] || return 1
	# GH#40830: `pgrep -P 1` lists every launchd child; never treat it as childless.
	[[ "$pid" =~ ^[1-9][0-9]*$ && "$pid" != "1" ]] || return 1
	_is_bounded_operation_supervisor "$pid" || return 1
	[[ "$(_get_process_parent_pid "$pid")" == "1" ]] || return 1
	children=$(pgrep -P "$pid" 2>/dev/null) || child_status=$?
	[[ "$child_status" -eq 1 && -z "$children" ]] || return 1
	command_line=$(_get_process_command "$pid")
	script="${command_line#* }"
	[[ ! -e "$script" ]] && return 0
	[[ -r "${script%/plugins/opencode-aidevops/*}/VERSION" && -r "${HOME}/.aidevops/agents/VERSION" ]] || return 1
	IFS= read -r bundle_version <"${script%/plugins/opencode-aidevops/*}/VERSION" || return 1
	IFS= read -r deployed_version <"${HOME}/.aidevops/agents/VERSION" || return 1
	[[ "$bundle_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && "$deployed_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
	IFS=. read -r -a bundle_parts <<<"$bundle_version"
	IFS=. read -r -a deployed_parts <<<"$deployed_version"
	for index in 0 1 2; do
		if ((10#${bundle_parts[index]} < 10#${deployed_parts[index]})); then
			return 0
		elif ((10#${bundle_parts[index]} > 10#${deployed_parts[index]})); then
			return 1
		fi
	done
	return 1
}

#######################################
# Return whether Node is running the Buzz plugin's deployed ACP cwd proxy
# exactly as `aidevops buzz acp` launches it (GH#40087). The Buzz plugin bounds
# each turn and stops the process after idle time, so it owns the runtime.
# Arguments:
#   $1 - PID
#######################################
_is_buzz_acp_proxy() {
	local pid="$1"
	local command_line=""
	local proxy_pattern='^([^[:space:]]*/)?node[[:space:]]+/[^[:space:]]*/agents/scripts/team-interface-acp-cwd-proxy\.mjs[[:space:]]+--cwd[[:space:]]+/[^[:space:]]+([[:space:]]+--agents-link[[:space:]]+/[^[:space:]]+)?[[:space:]]+--no-publish[[:space:]]+--[[:space:]]+(/[^[:space:]]*/agents/scripts/opencode-launcher-helper\.sh[[:space:]]+remote-interactive|(/[^[:space:]]*/)?opencode2[[:space:]]+acp)([[:space:]]|$)'

	[[ "$pid" =~ ^[1-9][0-9]*$ ]] || return 1
	command_line=$(_get_process_command "$pid")
	if [[ "$command_line" =~ $proxy_pattern ]]; then
		return 0
	fi
	return 1
}

#######################################
# Return whether a process is the Buzz plugin's ACP runtime: the exact proxy,
# or an `opencode acp` / `opencode2 acp` process the proxy started (directly, or
# through wrapper hops for npm/V2 installs). Other Node or OpenCode processes
# stay governed; RSS limits still apply to these.
# Arguments:
#   $1 - PID
#######################################
_is_buzz_acp_runtime() {
	local pid="$1"
	local current_pid="$pid"
	local parent_pid=""
	local hops=0
	local acp_pattern='^([^[:space:]]*/)?((node|bash|sh)[[:space:]]+/[^[:space:]]*/)?(\.?opencode|opencode2|opencode-cli|opencode\.exe)[[:space:]]+acp([[:space:]]+--cwd[[:space:]]+/|[[:space:]]*$)'

	[[ "$pid" =~ ^[1-9][0-9]*$ ]] || return 1
	if _is_buzz_acp_proxy "$pid"; then
		return 0
	fi
	while [[ "$hops" -lt 3 ]]; do
		[[ "$(_get_process_command "$current_pid")" =~ $acp_pattern ]] || return 1
		parent_pid=$(_get_process_parent_pid "$current_pid")
		[[ "$parent_pid" =~ ^[1-9][0-9]*$ && "$parent_pid" -gt 1 ]] || return 1
		if _is_buzz_acp_proxy "$parent_pid"; then
			return 0
		fi
		current_pid="$parent_pid"
		hops=$((hops + 1))
	done
	return 1
}

# Both the service and PTY need a same-user executable image, not just argv[0].
_opencode_v2_image() {
	local pid="$1"
	[[ "$pid" =~ ^[1-9][0-9]*$ && "$pid" -gt 1 ]] || return 1
	_is_current_user_process "$pid" || return 1
	case "$(_process_guard_platform)" in
	Darwin) _get_process_executable_path "$pid" ;;
	Linux) readlink "${AIDEVOPS_PROCESS_GUARD_PROC_ROOT:-/proc}/${pid}/exe" 2>/dev/null || return 1 ;;
	*) return 1 ;;
	esac
	return 0
}

#######################################
# Verify only the currently registered v2 shared service, never its children.
# Read only the PID from registration; connection information is not logged.
#######################################
_is_registered_opencode_v2_service() {
	local pid="$1"
	local v2_root="${AIDEVOPS_OPENCODE_V2_ROOT:-${HOME}/.aidevops/runtimes/opencode-v2}"
	local state_home="${AIDEVOPS_OPENCODE_V2_STATE_HOME:-${v2_root}/state}"
	local service_file="${state_home}/opencode/service.json"
	local registered_pid="" executable_path="" command_line=""

	[[ "$pid" =~ ^[1-9][0-9]*$ && "$pid" -gt 1 ]] || return 1
	[[ -r "$service_file" ]] || return 1
	command -v jq >/dev/null 2>&1 || return 1
	registered_pid=$(jq -er '.pid | select(type == "number" and . > 1 and . == floor)' "$service_file" 2>/dev/null) || return 1
	[[ "$registered_pid" == "$pid" ]] || return 1
	executable_path=$(_opencode_v2_image "$pid") || return 1
	case "$executable_path" in
	"${v2_root}/runtime/node_modules/@opencode/cli/bin/opencode" | "${v2_root}/runtime/node_modules/@opencode/cli/bin/opencode.exe") ;;
	*) return 1 ;;
	esac
	command_line=$(_get_process_command "$pid")
	if [[ "$command_line" == "$executable_path serve --service" || "$command_line" == "${executable_path##*/} serve --service" ]]; then
		return 0
	fi
	return 1
}

# The PTY daemon outlives individual commands. Only its verified service parent
# owns its lifetime; never extend the exemption to shells or arbitrary children.
_is_opencode_v2_pty_daemon() {
	local pid="$1"
	local v2_root="${AIDEVOPS_OPENCODE_V2_ROOT:-${HOME}/.aidevops/runtimes/opencode-v2}"
	local cache="${AIDEVOPS_OPENCODE_V2_CACHE_HOME:-${v2_root}/cache}/opencode/bin/opencode-pty"
	local state="${AIDEVOPS_OPENCODE_V2_STATE_HOME:-${v2_root}/state}/opencode/pty"
	local command_line="" image="" relative="" prefix="" parent_pid=""
	local build_pattern='^[0-9]+\.[0-9]+\.[0-9]+-[0-9a-f]+/opencode-pty$'
	local name_pattern='^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
	command_line=$(_get_process_command "$pid")
	[[ "$command_line" == "$cache/"* ]] || return 1
	image=$(_opencode_v2_image "$pid") || return 1
	relative="${image#"$cache/"}"
	[[ "$relative" != "$image" && "$relative" =~ $build_pattern ]] || return 1
	prefix="$image daemon --runtime-dir $state --name "
	[[ "$command_line" == "$prefix"* && "${command_line#"$prefix"}" =~ $name_pattern ]] || return 1
	parent_pid=$(_get_process_parent_pid "$pid")
	_is_registered_opencode_v2_service "$parent_pid" || return 1
	return 0
}

# =============================================================================
# Custom Linux user systemd OpenCode server classifier (GH#43743 — age only)
# Kept separable from signal-accounting helpers for independent rollback.
# =============================================================================

# Extract the unit name when a cgroup path directly names a service unit inside
# the current user's systemd user manager hierarchy (never system/other-user
# slices, scopes, or nested sub-cgroups).
_extract_current_user_systemd_service_unit() {
	local cgroup_path="$1"
	local current_uid="$2"
	local unit_regex="" unit_name=""

	[[ "$current_uid" =~ ^[0-9]+$ ]] || return 1
	unit_regex="^/user\\.slice/user-${current_uid}\\.slice/user@${current_uid}\\.service/([A-Za-z0-9\\:_@.-]+\\.slice/)*[A-Za-z0-9\\:_@.-]+\\.service\$"
	[[ "$cgroup_path" =~ $unit_regex ]] || return 1
	unit_name="${cgroup_path##*/}"
	[[ -n "$unit_name" && "$unit_name" != -* && "$unit_name" != .* && "$unit_name" != *..* ]] || return 1
	printf '%s' "$unit_name"
	return 0
}

# Query authoritative unit properties from the current user's systemd manager
# (overridable in tests). Never trusts unit enablement alone.
_get_user_systemd_service_properties() {
	local unit_name="$1"
	local current_uid="${2:-}"
	local runtime_dir=""
	command -v systemctl >/dev/null 2>&1 || return 1
	if [[ -z "${XDG_RUNTIME_DIR:-}" && "$current_uid" =~ ^[0-9]+$ ]]; then
		runtime_dir="/run/user/${current_uid}"
		if [[ -d "$runtime_dir" && -O "$runtime_dir" ]]; then
			XDG_RUNTIME_DIR="$runtime_dir" systemctl --user show \
				-p Id -p LoadState -p ActiveState -p SubState -p MainPID -p ControlGroup -- "$unit_name" 2>/dev/null
			return $?
		fi
	fi
	systemctl --user show \
		-p Id -p LoadState -p ActiveState -p SubState -p MainPID -p ControlGroup -- "$unit_name" 2>/dev/null
	return $?
}

# Verify that a Linux executable image path resolves to a trusted OpenCode
# server installation rather than an arbitrary binary or lookalike.
_is_trusted_linux_opencode_server_image() {
	local executable_path="$1"
	local v2_root="${AIDEVOPS_OPENCODE_V2_ROOT:-${HOME}/.aidevops/runtimes/opencode-v2}"
	local default_v2_root="${HOME}/.aidevops/runtimes/opencode-v2"
	local base="" dir="" parent_dir=""

	executable_path="${executable_path% (deleted)}"
	[[ "$executable_path" == /* && "$executable_path" != */../* && "$executable_path" != */.. ]] || return 1
	base="${executable_path##*/}"
	dir="${executable_path%/*}"
	case "$base" in
	opencode | opencode2 | opencode-cli | opencode.exe | .opencode) ;;
	*) return 1 ;;
	esac
	if [[ "$base" == ".opencode" && "$dir" != */node_modules/* ]]; then
		return 1
	fi
	if [[ "$dir" == */bin ]]; then
		parent_dir="${dir%/bin}"
		if [[ -n "${HOMEBREW_PREFIX:-}" && "${HOMEBREW_PREFIX}" == /*/.linuxbrew && "${HOMEBREW_PREFIX}" != */../* && "${HOMEBREW_PREFIX}" != /tmp/* && "${HOMEBREW_PREFIX}" != /var/tmp/* ]]; then
			case "$parent_dir" in
			"${HOMEBREW_PREFIX}" | "${HOMEBREW_PREFIX}/Cellar/opencode"*"/"*) return 0 ;;
			esac
		fi
		case "$parent_dir" in
		"${v2_root}/runtime/node_modules/@opencode/cli" | \
			"${v2_root}/runtime/node_modules/@opencode/"* | \
			"${default_v2_root}/runtime/node_modules/@opencode/cli" | \
			"${default_v2_root}/runtime/node_modules/@opencode/"* | \
			/usr | /usr/local | /usr/lib/opencode | \
			/usr/lib/node_modules/@opencode/* | /usr/local/lib/node_modules/@opencode/* | \
			/usr/lib/node_modules/opencode-* | /usr/local/lib/node_modules/opencode-* | \
			/opt/* | /nix/store/*-opencode* | \
			"${HOME}/.local" | "${HOME}/.opencode" | "${HOME}/.opencode2" | \
			"${HOME}/.local/share/opencode" | "${HOME}/.local/share/opencode/"* | \
			"${HOME}/.bun/install/global/node_modules/@opencode/"* | \
			"${HOME}/.bun/install/global/node_modules/opencode-"* | \
			"${HOME}/.npm-global/lib/node_modules/@opencode/"* | \
			"${HOME}/.npm-global/lib/node_modules/opencode-"* | \
			"${HOME}/.local/share/pnpm/global/"*"/node_modules/@opencode/"* | \
			"${HOME}/.nvm/versions/node/"*"/lib/node_modules/@opencode/"* | \
			"${HOME}/.fnm/node-versions/"*"/installation/lib/node_modules/@opencode/"* | \
			"${HOME}/.linuxbrew" | "${HOME}/.linuxbrew/Cellar/opencode"*"/"*)
			return 0
			;;
		esac
		return 1
	fi
	case "$dir" in
	/usr/lib/opencode | /opt/* | "${HOME}/.local/share/opencode" | "${HOME}/.local/share/opencode/"*)
		return 0
		;;
	esac
	return 1
}

# Verify that the process command line invokes the `serve` subcommand of
# OpenCode (never `run`, `acp`, bare TUI, or a wrapper shell/interpreter).
_is_opencode_serve_invocation() {
	local command_line="$1"
	local executable_path="$2"
	local -a tokens=()
	local argv0_base="" exe_base="" token=""
	local idx=0 skip_next=0 seen_serve=0

	[[ -n "$command_line" ]] || return 1
	IFS=$' \t' read -r -a tokens <<<"$command_line"
	[[ "${#tokens[@]}" -ge 2 ]] || return 1
	argv0_base="${tokens[0]##*/}"
	exe_base="${executable_path% (deleted)}"
	exe_base="${exe_base##*/}"
	if [[ "$argv0_base" != "$exe_base" ]]; then
		case "$argv0_base" in
		opencode | opencode2 | opencode-cli | opencode.exe | .opencode) ;;
		*) return 1 ;;
		esac
	fi

	for ((idx = 1; idx < ${#tokens[@]}; idx++)); do
		token="${tokens[idx]}"
		if ((seen_serve == 1)); then
			case "$token" in
			--) break ;;
			-h | --help) return 1 ;;
			esac
			continue
		fi
		if ((skip_next == 1)); then
			skip_next=0
			continue
		fi
		case "$token" in
		--) return 1 ;;
		--log-level | --config | --cwd | --directory | -c | -m | --model | -s | --session | --prompt | --agent | --hostname | --port | --mdns-domain | --cors | --replay-limit)
			skip_next=1
			;;
		-*) ;;
		serve)
			seen_serve=1
			;;
		*)
			return 1
			;;
		esac
	done
	[[ "$seen_serve" -eq 1 ]]
	return $?
}

#######################################
# Return whether a Linux process is the verified MainPID of an active user
# systemd service running a trusted OpenCode `serve` process (GH#43743).
# Delegates age only; RSS ceilings and the registered V2 restart path remain
# separate, and descendants inside the unit cgroup are never exempted.
# Arguments:
#   $1 - PID
# Returns: 0 when all five proofs agree, 1 otherwise
#######################################
_is_user_systemd_opencode_server_process() {
	local pid="$1"
	local current_uid="" cgroup_path="" unit_name=""
	local executable_path="" command_line="" props=""
	local key="" value="" prop_id="" load_state="" active_state="" sub_state="" main_pid="" control_group=""

	[[ "$pid" =~ ^[1-9][0-9]*$ && "$pid" -gt 1 ]] || return 1
	[[ "$(_process_guard_platform)" == "$PROCESS_GUARD_PLATFORM_LINUX" ]] || return 1
	current_uid=$(_process_guard_current_uid)
	[[ "$current_uid" =~ ^[0-9]+$ ]] || return 1
	cgroup_path=$(_get_process_cgroup_path "$pid")
	[[ "$cgroup_path" != "$PROCESS_CGROUP_UNKNOWN" ]] || return 1
	unit_name=$(_extract_current_user_systemd_service_unit "$cgroup_path" "$current_uid") || return 1
	executable_path=$(_opencode_v2_image "$pid") || return 1
	_is_trusted_linux_opencode_server_image "$executable_path" || return 1
	command_line=$(_get_process_command "$pid")
	_is_opencode_serve_invocation "$command_line" "$executable_path" || return 1
	props=$(_get_user_systemd_service_properties "$unit_name" "$current_uid") || return 1
	[[ -n "$props" ]] || return 1

	while IFS='=' read -r key value || [[ -n "$key" ]]; do
		case "$key" in
		Id) prop_id="$value" ;;
		LoadState) load_state="$value" ;;
		ActiveState) active_state="$value" ;;
		SubState) sub_state="$value" ;;
		MainPID) main_pid="$value" ;;
		ControlGroup) control_group="$value" ;;
		esac
	done <<<"$props"

	[[ "$prop_id" == "$unit_name" ]] || return 1
	[[ "$load_state" == "loaded" && "$active_state" == "active" && "$sub_state" == "running" ]] || return 1
	[[ "$main_pid" =~ ^[1-9][0-9]*$ && "$main_pid" == "$pid" ]] || return 1
	[[ -n "$control_group" && "$control_group" == "$cgroup_path" ]] || return 1
	return 0
}

# GH#43855: a chat service is a permanent launchd job, not an abandoned
# two-hour worker. Match only the main PID and the installed role launcher.
# Neither an argv substring nor a child of the service inherits this exemption.
_is_managed_chat_agent() {
	local pid="$1" label="" profile="" role="" user_id=""
	local pattern='^sh\.aidevops\.chat-agent-([a-z0-9][a-z0-9-]{0,40})-(bridge|server)$'
	[[ "$pid" =~ ^[1-9][0-9]*$ && "$pid" != 1 ]] || return 1
	[[ "$(_process_guard_platform)" == Darwin && "$(_get_process_parent_pid "$pid")" == 1 ]] || return 1
	user_id=$(id -u) || return 1
	label=$(launchctl list 2>/dev/null | awk -v pid="$pid" 'NF == 3 && $1 == pid {print $3}') || return 1
	[[ "$label" =~ $pattern ]] || return 1
	profile="${BASH_REMATCH[1]}"
	role="${BASH_REMATCH[2]}"
	# Confirm the GUI domain, the exact /bin/bash helper invocation and PID
	# together. Consume the whole output; never print the job environment.
	launchctl print "gui/${user_id}/${label}" 2>/dev/null | awk \
		-v pid="$pid" -v helper="$HOME/.aidevops/agents/scripts/chat-agent-helper.sh" \
		-v role="run-${role}" -v profile="$profile" '
		/^\tpid = [0-9]+$/ {owner = $3}
		/^\targuments = \{$/ {inside = 1; next}
		/^\t\}$/ {inside = 0}
		inside {sub(/^[[:space:]]+/, ""); args[++n] = $0}
		END {exit !(owner == pid && n == 4 && args[1] == "/bin/bash" &&
		    args[2] == helper && args[3] == role && args[4] == profile)}' || return 1
	return 0
}

#######################################
# Describe the lifecycle owner that supersedes the generic runtime limit.
# Arguments:
#   $1 - PID
# Output: owner label, or empty when unmanaged
#######################################
_runtime_management_owner() {
	local pid="$1"
	if _is_bounded_operation_supervisor "$pid"; then
		_is_stale_bounded_operation_supervisor "$pid" "$(_get_process_age "$pid")" && return 0
		printf '%s' "bounded-operation-supervisor"
		return 0
	fi
	if _is_buzz_acp_runtime "$pid"; then
		printf '%s' "buzz-acp-plugin"
		return 0
	fi
	if _is_managed_worker_process "$pid"; then
		printf '%s' "worker-service"
		return 0
	fi
	if _is_managed_opencode_web_process "$pid"; then
		printf '%s' "opencode-web-service"
		return 0
	fi
	if _is_managed_opencode_server_process "$pid"; then
		printf '%s' "opencode-server-service"
		return 0
	fi
	if _is_managed_chat_agent "$pid"; then
		printf '%s' "chat-agent-service"
		return 0
	fi
	if _is_registered_opencode_v2_service "$pid"; then
		printf '%s' "opencode-v2-service"
		return 0
	fi
	if _is_opencode_v2_pty_daemon "$pid"; then
		printf '%s' "opencode-v2-pty"
		return 0
	fi
	if _is_opencode_desktop_process "$pid"; then
		printf '%s' "opencode-desktop-app"
		return 0
	fi
	if _is_user_systemd_opencode_server_process "$pid"; then
		printf '%s' "opencode-systemd-user-service"
		return 0
	fi
	return 0
}

#######################################
# Classify a process against the generic runtime limit.
# Managed services delegate runtime decisions to their lifecycle-aware service,
# watchdog, or sandbox controls. RSS limits remain independently enforced.
# Arguments:
#   $1 - PID
#   $2 - process age in seconds
#   $3 - generic runtime limit in seconds
# Output: OK, MANAGED, or OVER
#######################################
_classify_runtime_limit() {
	local pid="$1"
	local age_seconds="$2"
	local runtime_limit="$3"
	local management_owner=""

	if [[ ! "$age_seconds" =~ ^[0-9]+$ || ! "$runtime_limit" =~ ^[0-9]+$ ]]; then
		printf '%s' "$PROCESS_RUNTIME_OK"
		return 0
	fi
	if _is_stale_bounded_operation_supervisor "$pid" "$age_seconds"; then
		printf '%s' "$PROCESS_RUNTIME_OVER"
		return 0
	fi
	if [[ "$age_seconds" -le "$runtime_limit" ]]; then
		printf '%s' "$PROCESS_RUNTIME_OK"
		return 0
	fi
	management_owner=$(_runtime_management_owner "$pid")
	if [[ -n "$management_owner" ]]; then
		printf '%s' "$PROCESS_RUNTIME_MANAGED"
		return 0
	fi

	printf '%s' "$PROCESS_RUNTIME_OVER"
	return 0
}

#######################################
# Determine whether a Playwright list command is aidevops-owned evidence.
# Arguments:
#   $1 - command line
#   $2 - cwd path (may be empty)
#######################################
_has_aidevops_playwright_evidence() {
	local cmd_full="$1"
	local cwd_path="$2"

	case "$cwd_path" in
	*/.aidevops/* | */Git/aidevops | */Git/aidevops-* | */Git/*/aidevops | */Git/*/aidevops-*)
		return 0
		;;
	esac

	case "$cmd_full" in
	*/.aidevops/* | */Git/aidevops/* | */Git/aidevops-* | *aidevops-feature-auto-* | *aidevops-issue-* | *WORKER_WORKTREE_PATH=*)
		return 0
		;;
	esac

	return 1
}

#######################################
# Classify stale aidevops Playwright `test --list` commands.
# Arguments:
#   $1 - age in seconds
#   $2 - tty
#   $3 - cwd path (may be empty)
#   $4 - command line
# Output: reason string
#######################################
_classify_stale_playwright_list() {
	local age_seconds="$1"
	local tty="$2"
	local cwd_path="$3"
	local cmd_full="$4"

	if [[ "$tty" != "?" && "$tty" != "??" ]]; then
		printf '%s' "SAFE interactive tty=${tty}"
		return 1
	fi

	if [[ ! "$age_seconds" =~ ^[0-9]+$ ]]; then
		printf '%s' "SAFE invalid age=${age_seconds}"
		return 1
	fi

	local playwright_regex
	playwright_regex='playwright[[:space:]]+test[[:space:]]+--list'
	if [[ ! "$cmd_full" =~ $playwright_regex ]]; then
		printf '%s' "SAFE not playwright test --list"
		return 1
	fi

	local grep_regex
	grep_regex='(^|[[:space:]])--grep([[:space:]]+|=)'
	if [[ ! "$cmd_full" =~ $grep_regex ]]; then
		printf '%s' "SAFE missing grep selector"
		return 1
	fi

	if ! _has_aidevops_playwright_evidence "$cmd_full" "$cwd_path"; then
		printf '%s' "SAFE no aidevops cwd/cmd evidence"
		return 1
	fi

	if [[ "$age_seconds" -le "$STALE_PLAYWRIGHT_LIST_AGE_LIMIT" ]]; then
		printf '%s' "SAFE age ${age_seconds}s <= ${STALE_PLAYWRIGHT_LIST_AGE_LIMIT}s"
		return 1
	fi

	printf '%s' "stale aidevops Playwright list process (age=${age_seconds}s, cwd=${cwd_path:-unknown})"
	return 0
}

#######################################
# Get process age in seconds (portable macOS + Linux)
# Arguments:
#   $1 - PID
# Output: elapsed seconds via stdout
#######################################
_get_process_age() {
	local pid="$1"
	local etime
	etime=$(ps -p "$pid" -o etime= 2>/dev/null | tr -d ' ') || etime=""

	if [[ -z "$etime" ]]; then
		echo "0"
		return 0
	fi

	local days=0 hours=0 minutes=0 seconds=0

	if [[ "$etime" == *-* ]]; then
		days="${etime%%-*}"
		etime="${etime#*-}"
	fi

	local colons_only="${etime//[!:]/}"
	local colon_count="${#colons_only}"

	if [[ "$colon_count" -eq 2 ]]; then
		IFS=':' read -r hours minutes seconds <<<"$etime"
	elif [[ "$colon_count" -eq 1 ]]; then
		IFS=':' read -r minutes seconds <<<"$etime"
	else
		seconds="$etime"
	fi

	[[ "$days" =~ ^[0-9]+$ ]] || days=0
	[[ "$hours" =~ ^[0-9]+$ ]] || hours=0
	[[ "$minutes" =~ ^[0-9]+$ ]] || minutes=0
	[[ "$seconds" =~ ^[0-9]+$ ]] || seconds=0

	days=$((10#${days}))
	hours=$((10#${hours}))
	minutes=$((10#${minutes}))
	seconds=$((10#${seconds}))

	echo $((days * 86400 + hours * 3600 + minutes * 60 + seconds))
	return 0
}

#######################################
# Scan all aidevops-related processes and report status
# Output: human-readable report to stdout
#######################################
cmd_scan() {
	echo "=== Process Guard Scan ==="
	echo "Time: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
	echo ""
	_report_orphan_test_servers report

	# Find all opencode/node processes related to aidevops
	local total_rss_kb=0
	local process_count=0
	local violations=0

	echo "--- AI Processes ---"
	printf "%-8s %-6s %-6s %-10s %-5s %-12s %-8s %s\n" "PID" "PPID" "RSS_MB" "RUNTIME" "TTY" "COMMAND" "STATUS" "DETAIL"

	while IFS= read -r line; do
		[[ -z "$line" ]] && continue
		# Fields: pid, ppid, tty, rss, etime, command (command is last — may contain spaces)
		local pid ppid tty rss etime cmd_full
		read -r pid ppid tty rss etime cmd_full <<<"$line"

		[[ "$pid" =~ ^[0-9]+$ ]] || continue
		_is_current_user_process "$pid" || continue
		[[ "$rss" =~ ^[0-9]+$ ]] || rss=0

		# Extract basename for limit selection (e.g., /usr/bin/shellcheck → shellcheck)
		local cmd_base
		cmd_base=$(_command_basename "$cmd_full")

		local rss_mb=$((rss / 1024))
		total_rss_kb=$((total_rss_kb + rss))
		process_count=$((process_count + 1))

		local age_seconds
		age_seconds=$(_get_process_age "$pid")
		local runtime_status
		local cwd_path
		cwd_path=$(_get_process_cwd "$pid")

		local rss_limit=""
		local runtime_limit="$CHILD_RUNTIME_LIMIT"
		rss_limit=$(_effective_rss_limit_kb "$pid" "$cmd_base")
		if [[ "$cmd_base" == "shellcheck" ]]; then
			runtime_limit="$SHELLCHECK_RUNTIME_LIMIT"
		fi
		runtime_status=$(_classify_runtime_limit "$pid" "$age_seconds" "$runtime_limit")

		local status="OK"
		local detail=""
		# TTY-attached processes are interactive — report but don't flag as violations
		if [[ "$tty" != "?" && "$tty" != "??" ]]; then
			status="INTERACTIVE"
			detail="TTY=$tty (protected)"
		elif [[ "$rss" -gt "$rss_limit" ]]; then
			status="OVER_RSS"
			detail="RSS ${rss_mb}MB > $((rss_limit / 1024))MB"
			violations=$((violations + 1))
		elif [[ "$runtime_status" == "$PROCESS_RUNTIME_OVER" ]]; then
			status="OVER_TIME"
			detail="runtime ${age_seconds}s > ${runtime_limit}s"
			violations=$((violations + 1))
		elif [[ "$cmd_base" == "shellcheck" ]]; then
			[[ "$ppid" =~ ^[0-9]+$ ]] || ppid=0
			if [[ "$ppid" -eq 1 ]] && [[ "$age_seconds" -gt 120 ]]; then
				status="ORPHAN"
				detail="ppid=1, age=${age_seconds}s (no consumer)"
				violations=$((violations + 1))
			fi
		else
			local playwright_detail
			if playwright_detail=$(_classify_stale_playwright_list "$age_seconds" "$tty" "$cwd_path" "$cmd_full"); then
				status="STALE"
				detail="$playwright_detail"
				violations=$((violations + 1))
			fi
		fi
		# Generic age is delegated for managed units; targeted checks above still apply.
		if [[ "$status" == "OK" && "$runtime_status" == "$PROCESS_RUNTIME_MANAGED" ]]; then
			status="MANAGED"
			detail="runtime delegated to $(_runtime_management_owner "$pid") lifecycle controls"
		fi

		printf "%-8s %-6s %-6s %-10s %-5s %-12s %-8s %s\n" "$pid" "$ppid" "${rss_mb}MB" "$etime" "$tty" "$cmd_base" "$status" "$detail"
	done < <(_list_ai_processes)

	echo ""
	echo "Total: ${process_count} processes, $((total_rss_kb / 1024))MB RSS, ${violations} violation(s)"

	# Session count
	echo ""
	echo "--- Interactive Sessions ---"
	local session_count
	session_count=$(_count_interactive_sessions)
	echo "Interactive sessions: ${session_count} (threshold: ${SESSION_COUNT_WARN})"
	if [[ "$session_count" -gt "$SESSION_COUNT_WARN" ]]; then
		echo "WARNING: Session count exceeds threshold. Each session uses 100-440MB + language servers."
	fi

	return 0
}

# Select effective RSS limit in KB for a process.
# Verified shared OpenCode V2 service uses its own adaptive soft ceiling;
# ShellCheck uses its dedicated limit; all other processes use CHILD_RSS_LIMIT_KB.
_effective_rss_limit_kb() {
	local pid="$1" cmd_base="$2"
	if [[ "$cmd_base" == "shellcheck" ]]; then
		printf '%s' "$SHELLCHECK_RSS_LIMIT_KB"
		return 0
	fi
	if _is_registered_opencode_v2_service "$pid"; then
		printf '%s' "$OPENCODE_V2_SERVICE_RSS_LIMIT_KB"
		return 0
	fi
	printf '%s' "$CHILD_RSS_LIMIT_KB"
	return 0
}

_process_guard_load_v2_upgrade_lib() {
	if declare -F _opencode_v2_upgrade_busy_sessions >/dev/null 2>&1; then
		return 0
	fi
	if [[ -r "${SCRIPT_DIR}/opencode-v2-runtime-upgrade-lib.sh" ]]; then
		# shellcheck source=opencode-v2-runtime-upgrade-lib.sh
		source "${SCRIPT_DIR}/opencode-v2-runtime-upgrade-lib.sh" 2>/dev/null || return 1
		return 0
	fi
	return 1
}

# Fail-closed idle check for the shared OpenCode V2 service before recycling.
_process_guard_v2_service_is_idle() {
	local service_pid="$1"
	local v2_root="${AIDEVOPS_OPENCODE_V2_ROOT:-${HOME}/.aidevops/runtimes/opencode-v2}"
	local state_home="${AIDEVOPS_OPENCODE_V2_STATE_HOME:-${v2_root}/state}"
	local service_file="${state_home}/opencode/service.json"
	_process_guard_load_v2_upgrade_lib || return 1
	if _opencode_v2_upgrade_process_is_self_or_ancestor "$service_pid"; then
		return 1
	fi
	local busy_sessions=0 connected_clients=0
	busy_sessions=$(_opencode_v2_upgrade_busy_sessions "$service_pid" 2>/dev/null || printf '1')
	if ! [[ "$busy_sessions" =~ ^[0-9]+$ ]] || ((busy_sessions > 0)); then
		return 1
	fi
	connected_clients=$(_opencode_v2_upgrade_connected_clients "$service_pid" "$service_file" 2>/dev/null || printf '1')
	if ! [[ "$connected_clients" =~ ^[0-9]+$ ]]; then
		return 1
	fi
	if ((connected_clients == 0)); then
		return 0
	fi
	local now_epoch="" quiet_s="${AIDEVOPS_PROCESS_GUARD_V2_IDLE_QUIET_SECONDS:-60}"
	now_epoch=$(date +%s 2>/dev/null || printf '0')
	[[ "$quiet_s" =~ ^[0-9]+$ ]] || quiet_s=60
	_opencode_v2_upgrade_verify_idle_service "$service_pid" "$service_file" "$now_epoch" "$quiet_s"
	return $?
}

# Restart the shared OpenCode V2 service via its own lifecycle CLI so it stays up.
_process_guard_v2_service_restart() {
	local service_pid="${1:-}"
	_PROCESS_GUARD_V2_FAILURE_REPORTED=0
	local v2_root="${AIDEVOPS_OPENCODE_V2_ROOT:-${HOME}/.aidevops/runtimes/opencode-v2}"
	local state_home="${AIDEVOPS_OPENCODE_V2_STATE_HOME:-${v2_root}/state}"
	local data_home="${AIDEVOPS_OPENCODE_V2_DATA_HOME:-${v2_root}/data}"
	local config_home="${AIDEVOPS_OPENCODE_V2_CONFIG_HOME:-${v2_root}/config}"
	_process_guard_load_v2_upgrade_lib || return 1
	local v2_bin=""
	v2_bin=$(_opencode_v2_upgrade_resolve_bin '' "${v2_root}/runtime" 2>/dev/null) || return 1
	local had_service_file=0
	[[ -f "${state_home}/opencode/service.json" ]] && had_service_file=1
	if [[ -n "$service_pid" ]] && declare -F opencode_v2_restart_capture_snapshot >/dev/null 2>&1; then
		opencode_v2_restart_capture_snapshot "$service_pid" "$PROCESS_GUARD_V2_RESTART_REASON" "$state_home" >/dev/null
	fi
	local restart_rc=0
	_opencode_v2_upgrade_service_cmd "$v2_bin" restart "$state_home" "$data_home" "$config_home" || restart_rc=$?
	if ((restart_rc != 0 || had_service_file == 1)) || [[ -n "$service_pid" ]]; then
		if declare -F opencode_v2_restart_verify_health >/dev/null 2>&1; then
			if ! opencode_v2_restart_verify_health "$state_home" "$restart_rc" "$PROCESS_GUARD_V2_RESTART_REASON"; then
				_PROCESS_GUARD_V2_FAILURE_REPORTED=1
				return 1
			fi
		fi
	fi
	return "$restart_rc"
}

# Emit a rate-limited V2 TUI warning toast when shared-service RSS restart is deferred.
_process_guard_emit_v2_rss_toast() {
	local rss_mb="$1" limit_mb="$2" hard_cap_mb="$3" detail_msg="${4:-}"
	local v2_root="${AIDEVOPS_OPENCODE_V2_ROOT:-${HOME}/.aidevops/runtimes/opencode-v2}"
	local state_home="${AIDEVOPS_OPENCODE_V2_STATE_HOME:-${v2_root}/state}"
	local state_dir="${state_home}/opencode"
	local stamp_file="${state_dir}/process-guard-rss-toast.epoch"
	local toast_dir="${AIDEVOPS_V2_TOAST_DIR:-${HOME}/.aidevops/.agent-workspace/state/v2-tui-toasts}"
	local spool_path="${toast_dir}/toasts.jsonl"
	# #aidevops:trust-boundary: refuse symlinked state or toast spool paths.
	[[ ! -L "$state_dir" && ! -L "$stamp_file" && ! -L "$toast_dir" && ! -L "$spool_path" ]] || return 1
	command -v jq >/dev/null 2>&1 || return 1
	local now_epoch="" cooldown="${AIDEVOPS_PROCESS_GUARD_RSS_TOAST_COOLDOWN_SECONDS:-$PROCESS_GUARD_V2_TOAST_COOLDOWN_DEFAULT}"
	now_epoch="${AIDEVOPS_PROCESS_GUARD_NOW_EPOCH:-$(date +%s 2>/dev/null || printf '0')}"
	[[ "$now_epoch" =~ ^[0-9]+$ ]] || now_epoch=0
	[[ "$cooldown" =~ ^[0-9]+$ ]] || cooldown="$PROCESS_GUARD_V2_TOAST_COOLDOWN_DEFAULT"
	if [[ -f "$stamp_file" && ! -L "$stamp_file" ]]; then
		local last_epoch=""
		IFS= read -r last_epoch <"$stamp_file" 2>/dev/null || last_epoch=0
		if [[ "$last_epoch" =~ ^[0-9]+$ ]] && ((last_epoch > 0 && now_epoch >= last_epoch && now_epoch - last_epoch < cooldown)); then
			return 0
		fi
	fi
	mkdir -p "$state_dir" "$toast_dir" 2>/dev/null || return 1
	chmod 700 "$state_dir" "$toast_dir" 2>/dev/null || true
	local msg="${detail_msg:-opencode2 shared service RSS ${rss_mb}MB exceeds ${limit_mb}MB soft limit (hard cap ${hard_cap_mb}MB); run 'opencode2 service restart' when idle}"
	local entry="" tmp_file=""
	entry=$(jq -cn \
		--arg id "pg-v2rss-${now_epoch}-$$" \
		--argjson ts "$((now_epoch * 1000))" \
		--arg title 'OpenCode V2 service memory high' \
		--arg msg "$msg" \
		'{id: $id, ts: $ts, sessionID: "", toast: {title: $title, message: $msg, variant: "warning", duration: 12000}}' 2>/dev/null) || return 1
	tmp_file="${toast_dir}/.toasts.pg.$$.tmp"
	if [[ -f "$spool_path" && ! -L "$spool_path" ]]; then
		{
			tail -n 39 "$spool_path" 2>/dev/null || true
			printf '%s\n' "$entry"
		} >"$tmp_file" || {
			rm -f "$tmp_file" 2>/dev/null || true
			return 1
		}
	else
		printf '%s\n' "$entry" >"$tmp_file" || {
			rm -f "$tmp_file" 2>/dev/null || true
			return 1
		}
	fi
	chmod 600 "$tmp_file" 2>/dev/null || true
	mv -f "$tmp_file" "$spool_path" 2>/dev/null || {
		rm -f "$tmp_file" 2>/dev/null || true
		return 1
	}
	printf '%s\n' "$now_epoch" >"$stamp_file" 2>/dev/null || true
	return 0
}

# Handle verified shared OpenCode V2 service over RSS without blind SIGTERM/SIGKILL:
# recycle via `opencode2 service restart` when idle or >= hard cap; otherwise defer and notify.
_handle_opencode_v2_service_over_rss() {
	local pid="$1" ppid="$2" cmd_base="$3" rss="$4" rss_limit="$5" age_seconds="$6"
	local rss_mb=$((rss / 1024))
	local limit_mb=$((rss_limit / 1024))
	local hard_cap_kb="$OPENCODE_V2_SERVICE_RSS_HARD_CAP_KB"
	local hard_cap_mb=$((hard_cap_kb / 1024))
	local ts="" cgroup_path="" reason="" should_restart=0
	ts=$(_process_guard_timestamp)
	cgroup_path=$(_get_process_cgroup_path "$pid")

	if ((rss >= hard_cap_kb)); then
		should_restart=1
		reason="RSS ${rss_mb}MB >= hard cap ${hard_cap_mb}MB (soft ${limit_mb}MB)"
	elif _process_guard_v2_service_is_idle "$pid"; then
		should_restart=1
		reason="RSS ${rss_mb}MB > ${limit_mb}MB (service idle)"
	else
		reason="RSS ${rss_mb}MB > ${limit_mb}MB (active sessions; hard cap ${hard_cap_mb}MB)"
	fi

	if ((should_restart == 1)); then
		if _process_guard_v2_service_restart "$pid"; then
			echo "Restarted ${PROCESS_GUARD_V2_OWNER} PID ${pid} (${cmd_base}) — ${reason}"
			printf '[process-guard] %s action=restart owner=%s pid=%s ppid=%s class=%s cmd=%s rss_mb=%s limit_mb=%s hard_cap_mb=%s age_seconds=%s cgroup=%s reason=%s\n' \
				"$ts" "$PROCESS_GUARD_V2_OWNER" "$pid" "$ppid" "$PROCESS_GUARD_CLASS_AI_RUNTIME" "$cmd_base" "$rss_mb" "$limit_mb" "$hard_cap_mb" "$age_seconds" "$cgroup_path" "$reason" >>"$LOGFILE"
		else
			echo "Failed to restart ${PROCESS_GUARD_V2_OWNER} PID ${pid} (${cmd_base}) — ${reason}"
			printf '[process-guard] %s action=restart-failed owner=%s pid=%s ppid=%s class=%s cmd=%s rss_mb=%s limit_mb=%s hard_cap_mb=%s age_seconds=%s cgroup=%s reason=%s\n' \
				"$ts" "$PROCESS_GUARD_V2_OWNER" "$pid" "$ppid" "$PROCESS_GUARD_CLASS_AI_RUNTIME" "$cmd_base" "$rss_mb" "$limit_mb" "$hard_cap_mb" "$age_seconds" "$cgroup_path" "$reason" >>"$LOGFILE"
			_process_guard_emit_v2_rss_toast "$rss_mb" "$limit_mb" "$hard_cap_mb" \
				"opencode2 shared service RSS ${rss_mb}MB exceeded ${limit_mb}MB and graceful restart failed; run 'opencode2 service restart'" || true
			if ((${_PROCESS_GUARD_V2_FAILURE_REPORTED:-0} == 0)) && declare -F opencode_v2_restart_record_failure >/dev/null 2>&1; then
				opencode_v2_restart_record_failure "$PROCESS_GUARD_V2_RESTART_REASON" "RSS ${rss_mb}MB exceeded ${limit_mb}MB and graceful restart failed" || true
			fi
		fi
		return 0
	fi

	echo "Deferred restart for ${PROCESS_GUARD_V2_OWNER} PID ${pid} (${cmd_base}) — ${reason}"
	printf '[process-guard] %s action=defer-restart owner=%s pid=%s ppid=%s class=%s cmd=%s rss_mb=%s limit_mb=%s hard_cap_mb=%s age_seconds=%s cgroup=%s reason=%s\n' \
		"$ts" "$PROCESS_GUARD_V2_OWNER" "$pid" "$ppid" "$PROCESS_GUARD_CLASS_AI_RUNTIME" "$cmd_base" "$rss_mb" "$limit_mb" "$hard_cap_mb" "$age_seconds" "$cgroup_path" "$reason" >>"$LOGFILE"
	_process_guard_emit_v2_rss_toast "$rss_mb" "$limit_mb" "$hard_cap_mb" || true
	return 0
}

# Emit final summary lines for cmd_kill_runaways.
_emit_kill_runaways_summary() {
	local killed="$1" total_freed_mb="$2" v2_handled="$3" refused="$4" unconfirmed="$5"
	if [[ "$killed" -gt 0 ]]; then
		echo "Killed $killed process(es), freed ~${total_freed_mb}MB"
		printf '[process-guard] %s Killed %s process(es), freed ~%sMB\n' "$(_process_guard_timestamp)" "$killed" "$total_freed_mb" >>"$LOGFILE"
	fi
	if [[ "$refused" -gt 0 || "$unconfirmed" -gt 0 ]]; then
		echo "Termination incomplete: ${refused} refused, ${unconfirmed} unconfirmed"
		printf '[process-guard] %s action=kill-summary killed=%s freed_mb=%s refused=%s unconfirmed=%s\n' \
			"$(_process_guard_timestamp)" "$killed" "$total_freed_mb" "$refused" "$unconfirmed" >>"$LOGFILE"
	fi
	if [[ "$killed" -eq 0 && "$v2_handled" -eq 0 && "$refused" -eq 0 && "$unconfirmed" -eq 0 ]]; then
		echo "No runaway processes found"
	fi
	return 0
}

# Reap one non-V2 runaway violation and record confirmed vs refused/unconfirmed outcome.
# Returns: 0 confirmed kill, 1 refused, 2 unconfirmed, 3 skipped (stale supervisor recovered).
_reap_runaway_violation() {
	local pid="$1" ppid="$2" cmd_base="$3" cmd_full="$4"
	local rss="$5" rss_limit="$6" age_seconds="$7" runtime_limit="$8" violation="$9"
	local stale_supervisor=0 rss_mb=$((rss / 1024)) cgroup_path="" term_rc=0

	if _is_bounded_operation_supervisor "$pid"; then
		# Recheck ownership/children immediately before signalling. A supervisor
		# that is no longer stale may only be terminated for excessive RSS.
		if _is_stale_bounded_operation_supervisor "$pid" "$(_get_process_age "$pid")"; then
			stale_supervisor=1
			violation="stale orphan bounded-operation supervisor (budget and kill grace exhausted, bundle missing or older)"
		elif [[ "$rss" -le "$rss_limit" ]]; then
			return 3
		fi
	fi
	# Capture cgroup before signalling because /proc/<pid>/cgroup vanishes on exit.
	cgroup_path=$(_get_process_cgroup_path "$pid")
	_terminate_runaway_pid "$pid" "$cmd_full" "$stale_supervisor" || term_rc=$?
	if [[ "$term_rc" -eq 0 && "${_PROCESS_GUARD_TERM_OUTCOME:-}" == "$PROCESS_GUARD_OUTCOME_CONFIRMED" ]]; then
		_log_runaway_kill "$pid" "$ppid" "$cmd_base" "$cmd_full" "$rss_mb" "$age_seconds" "$runtime_limit" "$violation" "$cgroup_path"
		return 0
	fi
	if [[ "${_PROCESS_GUARD_TERM_OUTCOME:-}" == "$PROCESS_GUARD_OUTCOME_REFUSED" ]]; then
		_log_runaway_attempt "$PROCESS_GUARD_OUTCOME_REFUSED" "${_PROCESS_GUARD_TERM_DETAIL:-unknown}" \
			"$pid" "$ppid" "$cmd_base" "$cmd_full" "$rss_mb" "$age_seconds" "$runtime_limit" "$violation" "$cgroup_path"
		return 1
	fi
	_log_runaway_attempt "$PROCESS_GUARD_OUTCOME_UNCONFIRMED" "${_PROCESS_GUARD_TERM_DETAIL:-unknown}" \
		"$pid" "$ppid" "$cmd_base" "$cmd_full" "$rss_mb" "$age_seconds" "$runtime_limit" "$violation" "$cgroup_path"
	return 2
}

#######################################
# Kill processes exceeding RSS or runtime limits
# Output: report of killed processes
#######################################
cmd_kill_runaways() {
	local killed=0
	local refused=0
	local unconfirmed=0
	local v2_handled=0
	local total_freed_mb=0
	_report_orphan_test_servers reap

	while IFS= read -r line; do
		[[ -z "$line" ]] && continue
		# Fields: pid, ppid, tty, rss, etime, command (command is last — may contain spaces)
		local pid ppid tty rss etime cmd_full
		read -r pid ppid tty rss etime cmd_full <<<"$line"

		[[ "$pid" =~ ^[0-9]+$ ]] || continue
		_is_current_user_process "$pid" || continue
		[[ "$rss" =~ ^[0-9]+$ ]] || rss=0

		# Skip TTY-attached processes — these are interactive user sessions
		if [[ "$tty" != "?" && "$tty" != "??" ]]; then
			continue
		fi

		local cmd_base age_seconds runtime_status cwd_path
		cmd_base=$(_command_basename "$cmd_full")
		age_seconds=$(_get_process_age "$pid")
		cwd_path=$(_get_process_cwd "$pid")

		local rss_limit="" runtime_limit="$CHILD_RUNTIME_LIMIT"
		rss_limit=$(_effective_rss_limit_kb "$pid" "$cmd_base")
		if [[ "$cmd_base" == "shellcheck" ]]; then
			runtime_limit="$SHELLCHECK_RUNTIME_LIMIT"
		fi
		runtime_status=$(_classify_runtime_limit "$pid" "$age_seconds" "$runtime_limit")

		local violation=""
		if [[ "$rss" -gt "$rss_limit" ]]; then
			violation="RSS $((rss / 1024))MB > $((rss_limit / 1024))MB"
		elif [[ "$runtime_status" == "$PROCESS_RUNTIME_OVER" ]]; then
			violation="runtime ${age_seconds}s > ${runtime_limit}s"
		fi

		# Managed service trees delegate generic age-based cleanup only; orphan and
		# stale-Playwright checks below still apply to them.
		if [[ -z "$violation" ]] && [[ "$cmd_base" == "shellcheck" ]]; then
			[[ "$ppid" =~ ^[0-9]+$ ]] || ppid=0
			if [[ "$ppid" -eq 1 ]] && [[ "$age_seconds" -gt 120 ]]; then
				violation="orphan (ppid=1, age=${age_seconds}s)"
			fi
		fi

		if [[ -z "$violation" ]] && _classify_stale_playwright_list "$age_seconds" "$tty" "$cwd_path" "$cmd_full" >/dev/null; then
			violation=$(_classify_stale_playwright_list "$age_seconds" "$tty" "$cwd_path" "$cmd_full")
		fi

		[[ -n "$violation" ]] || continue
		if [[ "$rss" -gt "$rss_limit" ]] && _is_registered_opencode_v2_service "$pid"; then
			_handle_opencode_v2_service_over_rss "$pid" "$ppid" "$cmd_base" "$rss" "$rss_limit" "$age_seconds"
			v2_handled=$((v2_handled + 1))
			continue
		fi
		local reap_rc=0
		_reap_runaway_violation "$pid" "$ppid" "$cmd_base" "$cmd_full" "$rss" "$rss_limit" "$age_seconds" "$runtime_limit" "$violation" || reap_rc=$?
		case "$reap_rc" in
		0)
			killed=$((killed + 1))
			total_freed_mb=$((total_freed_mb + rss / 1024))
			;;
		1) refused=$((refused + 1)) ;;
		2) unconfirmed=$((unconfirmed + 1)) ;;
		esac
	done < <(_list_ai_processes)

	_emit_kill_runaways_summary "$killed" "$total_freed_mb" "$v2_handled" "$refused" "$unconfirmed"
	return 0
}

# Classify process basename/cmdline for structured audit logging.
_classify_process_log_class() {
	local cmd_base="$1" cmd_full="$2"
	local process_class='other'
	case "$cmd_base" in
	shellcheck) process_class='lint' ;;
	node)
		if [[ $cmd_full == *playwright* && $cmd_full == *--list* ]]; then
			process_class='playwright-list'
		else
			process_class='node'
		fi
		;;
	opencode | opencode2 | opencode.exe | opencode-cli | opencode-ai | claude | claude-ai)
		process_class="$PROCESS_GUARD_CLASS_AI_RUNTIME"
		;;
	esac
	printf '%s' "$process_class"
	return 0
}

# Keep process attribution and audit formatting separate from reap policy.
# Called only after a confirmed exit of the original target process.
_log_runaway_kill() {
	local pid="$1" ppid="$2" cmd_base="$3" cmd_full="$4"
	local rss_mb="$5" age_seconds="$6" runtime_limit="$7" violation="$8"
	local cgroup_path="${9:-}"
	local process_class="" killed_at=""
	process_class=$(_classify_process_log_class "$cmd_base" "$cmd_full")
	killed_at=$(_process_guard_timestamp)
	if [[ -z "$cgroup_path" ]]; then
		cgroup_path=$(_get_process_cgroup_path "$pid")
	fi
	# Preserve legacy stdout prefix for existing callers/tests; emitted post-exit only.
	echo "Killing PID $pid ($cmd_base) — $violation"
	printf '[process-guard] %s action=kill pid=%s ppid=%s class=%s cmd=%s rss_mb=%s age_seconds=%s runtime_limit_seconds=%s cgroup=%s reason=%s\n' \
		"$killed_at" "$pid" "$ppid" "$process_class" "$cmd_base" "$rss_mb" "$age_seconds" "$runtime_limit" "$cgroup_path" "$violation" >>"$LOGFILE"
	return 0
}

# Record a refused or unconfirmed termination attempt separately from confirmed kills.
_log_runaway_attempt() {
	local outcome="$1" detail="$2" pid="$3" ppid="$4" cmd_base="$5" cmd_full="$6"
	local rss_mb="$7" age_seconds="$8" runtime_limit="$9" violation="${10}"
	local cgroup_path="${11:-}"
	local process_class="" logged_at="" action="kill-unconfirmed" label="Unconfirmed kill"
	if [[ "$outcome" == "$PROCESS_GUARD_OUTCOME_REFUSED" ]]; then
		action="kill-refused"
		label="Refused kill"
	fi
	process_class=$(_classify_process_log_class "$cmd_base" "$cmd_full")
	logged_at=$(_process_guard_timestamp)
	if [[ -z "$cgroup_path" ]]; then
		cgroup_path=$(_get_process_cgroup_path "$pid")
	fi
	echo "${label} for PID ${pid} (${cmd_base}) [${detail}] — ${violation}"
	printf '[process-guard] %s action=%s outcome=%s detail=%s pid=%s ppid=%s class=%s cmd=%s rss_mb=%s age_seconds=%s runtime_limit_seconds=%s cgroup=%s reason=%s\n' \
		"$logged_at" "$action" "$outcome" "$detail" "$pid" "$ppid" "$process_class" "$cmd_base" "$rss_mb" "$age_seconds" "$runtime_limit" "$cgroup_path" "$violation" >>"$LOGFILE"
	return 0
}

# =============================================================================
# Signal verification, PID-reuse protection, and exit accounting (GH#43743)
# Kept separable from custom systemd unit classification for independent rollback.
# =============================================================================

readonly PROCESS_GUARD_OUTCOME_CONFIRMED='confirmed'
readonly PROCESS_GUARD_OUTCOME_REFUSED='refused'
readonly PROCESS_GUARD_OUTCOME_UNCONFIRMED='unconfirmed'
readonly PROCESS_GUARD_PROBE_ALIVE_SAME='alive_same'
readonly PROCESS_GUARD_PROBE_ALIVE_REUSED='alive_reused'
readonly PROCESS_GUARD_PROBE_GONE='gone'
readonly PROCESS_GUARD_PROBE_DENIED='denied'
readonly PROCESS_GUARD_DETAIL_PROBE_DENIED='probe_permission_denied'

_PROCESS_GUARD_LAST_KILL_ERR=""
_PROCESS_GUARD_TERM_OUTCOME=""
_PROCESS_GUARD_TERM_DETAIL=""
_PROCESS_GUARD_VERIFIED_IDENTITY=""

_is_eperm_error() {
	local err_text="$1"
	local err_lower=""
	err_lower=$(printf '%s' "$err_text" | tr '[:upper:]' '[:lower:]')
	case "$err_lower" in
	*"operation not permitted"* | *"permission denied"* | *"eperm"*) return 0 ;;
	esac
	return 1
}

_is_esrch_error() {
	local err_text="$1"
	local err_lower=""
	err_lower=$(printf '%s' "$err_text" | tr '[:upper:]' '[:lower:]')
	case "$err_lower" in
	*"no such process"* | *"esrch"*) return 0 ;;
	esac
	return 1
}

# Return an immutable process birth token: kernel /proc/<pid>/stat starttime on
# Linux when available, else portable `ps -o lstart=`.
_get_process_start_token() {
	local pid="$1"
	local proc_root="${AIDEVOPS_PROCESS_GUARD_PROC_ROOT:-/proc}"
	local stat_file="${proc_root%/}/${pid}/stat"
	local stat_line="" rest="" starttime="" lstart=""

	[[ "$pid" =~ ^[1-9][0-9]*$ ]] || return 1
	if [[ "$(_process_guard_platform)" == "$PROCESS_GUARD_PLATFORM_LINUX" && -r "$stat_file" ]]; then
		IFS= read -r stat_line <"$stat_file" 2>/dev/null || stat_line=""
		if [[ "$stat_line" == *") "* ]]; then
			rest="${stat_line##*) }"
			starttime=$(awk '{print $20}' <<<"$rest" 2>/dev/null || true)
			if [[ "$starttime" =~ ^[0-9]+$ ]]; then
				printf 'stat:%s' "$starttime"
				return 0
			fi
		fi
	fi
	lstart=$(ps -o lstart= -p "$pid" 2>/dev/null | awk '{$1=$1; print}' || true)
	if [[ -n "$lstart" ]]; then
		printf 'lstart:%s' "$lstart"
		return 0
	fi
	return 1
}

# Snapshot a process's identity (UID, start token, trimmed command) to detect
# PID reuse or ownership changes across signal/escalation boundaries.
_get_process_identity() {
	local pid="$1"
	local uid="" start_token="" cmd=""

	[[ "$pid" =~ ^[1-9][0-9]*$ ]] || return 1
	uid=$(_get_process_uid "$pid") || return 1
	start_token=$(_get_process_start_token "$pid") || return 1
	cmd=$(_get_process_command "$pid")
	cmd="${cmd#"${cmd%%[![:space:]]*}"}"
	cmd="${cmd%"${cmd##*[![:space:]]}"}"
	[[ -n "$cmd" ]] || return 1
	printf '%s\t%s\t%s' "$uid" "$start_token" "$cmd"
	return 0
}

# Send a signal (or null probe -0) while capturing stderr under C locale.
_send_signal() {
	local sig="$1"
	local pid="$2"
	local err="" rc=0
	if [[ -n "$sig" ]]; then
		err=$(LC_ALL=C kill "$sig" "$pid" 2>&1) || rc=$?
	else
		err=$(LC_ALL=C kill "$pid" 2>&1) || rc=$?
	fi
	_PROCESS_GUARD_LAST_KILL_ERR="$err"
	return "$rc"
}

# Classify a non-zero kill(1) failure without ever inferring death from EPERM.
_classify_signal_failure() {
	local sig_err="$1"
	local sig_name="$2"
	if _is_eperm_error "$sig_err"; then
		_PROCESS_GUARD_TERM_OUTCOME="$PROCESS_GUARD_OUTCOME_REFUSED"
		_PROCESS_GUARD_TERM_DETAIL="${sig_name}_denied"
		return 1
	fi
	if _is_esrch_error "$sig_err"; then
		_PROCESS_GUARD_TERM_OUTCOME="$PROCESS_GUARD_OUTCOME_UNCONFIRMED"
		_PROCESS_GUARD_TERM_DETAIL="already_gone_before_${sig_name}"
		return 2
	fi
	_PROCESS_GUARD_TERM_OUTCOME="$PROCESS_GUARD_OUTCOME_UNCONFIRMED"
	_PROCESS_GUARD_TERM_DETAIL="${sig_name}_failed"
	return 2
}

# Verify PID safety, same-UID ownership, and command identity before sending any signal.
# Populates _PROCESS_GUARD_VERIFIED_IDENTITY on success.
_verify_target_before_signal() {
	local pid="$1"
	local expected_cmd="${2:-}"
	local current_uid="" live_uid="" identity=""

	_PROCESS_GUARD_VERIFIED_IDENTITY=""
	_PROCESS_GUARD_TERM_OUTCOME="$PROCESS_GUARD_OUTCOME_REFUSED"
	_PROCESS_GUARD_TERM_DETAIL="invalid_or_protected_pid"
	# GH#40830: pattern-matched runaways are never PID <= 1 or this guard itself.
	[[ "$pid" =~ ^[1-9][0-9]*$ && "$pid" != "1" && "$pid" != "$$" ]] || return 1

	current_uid=$(_process_guard_current_uid)
	if [[ ! "$current_uid" =~ ^[0-9]+$ ]]; then
		_PROCESS_GUARD_TERM_DETAIL="unknown_current_uid"
		return 1
	fi
	live_uid=$(_get_process_uid "$pid") || {
		_PROCESS_GUARD_TERM_DETAIL="unknown_uid"
		return 1
	}
	if [[ "$live_uid" != "$current_uid" ]]; then
		_PROCESS_GUARD_TERM_DETAIL="foreign_uid=${live_uid}"
		return 1
	fi
	identity=$(_get_process_identity "$pid") || {
		_PROCESS_GUARD_TERM_DETAIL="identity_unavailable"
		return 1
	}
	if [[ -n "$expected_cmd" ]]; then
		local trimmed_expected="" live_cmd=""
		trimmed_expected="${expected_cmd#"${expected_cmd%%[![:space:]]*}"}"
		trimmed_expected="${trimmed_expected%"${trimmed_expected##*[![:space:]]}"}"
		live_cmd="${identity#*$'\t'}"
		live_cmd="${live_cmd#*$'\t'}"
		if [[ "$live_cmd" != "$trimmed_expected" ]]; then
			_PROCESS_GUARD_TERM_OUTCOME="$PROCESS_GUARD_OUTCOME_UNCONFIRMED"
			_PROCESS_GUARD_TERM_DETAIL="pid_reused_before_signal"
			return 2
		fi
	fi
	_PROCESS_GUARD_VERIFIED_IDENTITY="$identity"
	return 0
}

# Probe target PID state without ever inferring death from a permission error.
# Output: alive_same | alive_reused | gone | denied | unconfirmed
_probe_target_status() {
	local pid="$1"
	local expected_identity="$2"
	local probe_rc=0 probe_err="" live_identity="" live_rc=0

	_send_signal -0 "$pid" || probe_rc=$?
	probe_err="$_PROCESS_GUARD_LAST_KILL_ERR"
	if [[ "$probe_rc" -eq 0 ]]; then
		live_identity=$(_get_process_identity "$pid") || live_rc=$?
		if [[ "$live_rc" -eq 0 ]]; then
			if [[ "$live_identity" == "$expected_identity" ]]; then
				printf '%s' "$PROCESS_GUARD_PROBE_ALIVE_SAME"
			else
				printf '%s' "$PROCESS_GUARD_PROBE_ALIVE_REUSED"
			fi
			return 0
		fi
		# Process may have exited right between kill -0 and ps inspection; re-probe once.
		probe_rc=0
		_send_signal -0 "$pid" || probe_rc=$?
		probe_err="$_PROCESS_GUARD_LAST_KILL_ERR"
		if [[ "$probe_rc" -ne 0 ]] && _is_eperm_error "$probe_err"; then
			printf '%s' "$PROCESS_GUARD_PROBE_DENIED"
			return 0
		fi
		if [[ "$probe_rc" -ne 0 ]] && _is_esrch_error "$probe_err" && ! _get_process_uid "$pid" >/dev/null; then
			printf '%s' "$PROCESS_GUARD_PROBE_GONE"
			return 0
		fi
		printf '%s' "$PROCESS_GUARD_OUTCOME_UNCONFIRMED"
		return 0
	fi

	# Never infer death from EPERM / permission denial.
	if _is_eperm_error "$probe_err"; then
		printf '%s' "$PROCESS_GUARD_PROBE_DENIED"
		return 0
	fi
	if _is_esrch_error "$probe_err"; then
		if ! _get_process_uid "$pid" >/dev/null; then
			printf '%s' "$PROCESS_GUARD_PROBE_GONE"
			return 0
		fi
		live_identity=$(_get_process_identity "$pid") || live_rc=$?
		if [[ "$live_rc" -eq 0 && "$live_identity" != "$expected_identity" ]]; then
			printf '%s' "$PROCESS_GUARD_PROBE_ALIVE_REUSED"
		else
			printf '%s' "$PROCESS_GUARD_OUTCOME_UNCONFIRMED"
		fi
		return 0
	fi
	if _get_process_uid "$pid" >/dev/null; then
		printf '%s' "$PROCESS_GUARD_PROBE_DENIED"
		return 0
	fi
	printf '%s' "$PROCESS_GUARD_OUTCOME_UNCONFIRMED"
	return 0
}

# Confirm post-SIGKILL exit with one bounded wait when the target is still shutting down.
_confirm_sigkill_exit() {
	local pid="$1"
	local expected_identity="$2"
	local state=""

	state=$(_probe_target_status "$pid" "$expected_identity")
	if [[ "$state" == "$PROCESS_GUARD_PROBE_ALIVE_SAME" ]]; then
		sleep 1
		state=$(_probe_target_status "$pid" "$expected_identity")
	fi
	case "$state" in
	"$PROCESS_GUARD_PROBE_GONE")
		_PROCESS_GUARD_TERM_OUTCOME="$PROCESS_GUARD_OUTCOME_CONFIRMED"
		_PROCESS_GUARD_TERM_DETAIL="sigkill_confirmed"
		return 0
		;;
	"$PROCESS_GUARD_PROBE_DENIED")
		_PROCESS_GUARD_TERM_OUTCOME="$PROCESS_GUARD_OUTCOME_REFUSED"
		_PROCESS_GUARD_TERM_DETAIL="$PROCESS_GUARD_DETAIL_PROBE_DENIED"
		return 1
		;;
	"$PROCESS_GUARD_PROBE_ALIVE_SAME")
		_PROCESS_GUARD_TERM_OUTCOME="$PROCESS_GUARD_OUTCOME_UNCONFIRMED"
		_PROCESS_GUARD_TERM_DETAIL="still_alive_after_sigkill"
		return 2
		;;
	"$PROCESS_GUARD_PROBE_ALIVE_REUSED")
		_PROCESS_GUARD_TERM_OUTCOME="$PROCESS_GUARD_OUTCOME_UNCONFIRMED"
		_PROCESS_GUARD_TERM_DETAIL="pid_reused_after_sigkill"
		return 2
		;;
	*)
		_PROCESS_GUARD_TERM_OUTCOME="$PROCESS_GUARD_OUTCOME_UNCONFIRMED"
		_PROCESS_GUARD_TERM_DETAIL="exit_unconfirmed"
		return 2
		;;
	esac
}

# Escalate to SIGKILL after SIGTERM and confirm exit of the original target.
_escalate_sigkill_verified() {
	local pid="$1"
	local expected_identity="$2"
	local allow_esrch_confirm="${3:-0}"
	local sig_rc=0 sig_err="" state=""

	_send_signal -9 "$pid" || sig_rc=$?
	sig_err="$_PROCESS_GUARD_LAST_KILL_ERR"
	if [[ "$sig_rc" -ne 0 ]]; then
		if [[ "$allow_esrch_confirm" -eq 1 ]] && _is_esrch_error "$sig_err"; then
			state=$(_probe_target_status "$pid" "$expected_identity")
			if [[ "$state" == "$PROCESS_GUARD_PROBE_GONE" ]]; then
				_PROCESS_GUARD_TERM_OUTCOME="$PROCESS_GUARD_OUTCOME_CONFIRMED"
				_PROCESS_GUARD_TERM_DETAIL="exited_before_sigkill"
				return 0
			fi
			if [[ "$state" == "$PROCESS_GUARD_PROBE_DENIED" ]]; then
				_PROCESS_GUARD_TERM_OUTCOME="$PROCESS_GUARD_OUTCOME_REFUSED"
				_PROCESS_GUARD_TERM_DETAIL="$PROCESS_GUARD_DETAIL_PROBE_DENIED"
				return 1
			fi
			_PROCESS_GUARD_TERM_OUTCOME="$PROCESS_GUARD_OUTCOME_UNCONFIRMED"
			_PROCESS_GUARD_TERM_DETAIL="exit_unconfirmed_after_sigkill_esrch"
			return 2
		fi
		_classify_signal_failure "$sig_err" "sigkill"
		return $?
	fi
	_confirm_sigkill_exit "$pid" "$expected_identity"
	return $?
}

# Terminate a verified current-user runaway PID with identity recheck before
# escalation and confirmed exit verification.
# Arguments:
#   $1 - PID
#   $2 - optional expected command line captured during scan
#   $3 - optional direct_sigkill flag (1 skips SIGTERM for deadlocked stale supervisors)
# Returns: 0 confirmed exit, 1 refused (no/denied signal), 2 unconfirmed
_terminate_runaway_pid() {
	local pid="$1"
	local expected_cmd="${2:-}"
	local direct_sigkill="${3:-0}"
	local verify_rc=0 expected_identity="" sig_rc=0 state=""

	_verify_target_before_signal "$pid" "$expected_cmd" || verify_rc=$?
	if [[ "$verify_rc" -ne 0 ]]; then
		return "$verify_rc"
	fi
	expected_identity="$_PROCESS_GUARD_VERIFIED_IDENTITY"

	if [[ "$direct_sigkill" -eq 1 ]]; then
		# Pre-GH#40209 deadlocks cannot run the SIGTERM handler.
		_escalate_sigkill_verified "$pid" "$expected_identity" 0
		return $?
	fi

	_send_signal "" "$pid" || sig_rc=$?
	if [[ "$sig_rc" -ne 0 ]]; then
		_classify_signal_failure "$_PROCESS_GUARD_LAST_KILL_ERR" "sigterm"
		return $?
	fi

	sleep 1
	state=$(_probe_target_status "$pid" "$expected_identity")
	case "$state" in
	"$PROCESS_GUARD_PROBE_GONE")
		_PROCESS_GUARD_TERM_OUTCOME="$PROCESS_GUARD_OUTCOME_CONFIRMED"
		_PROCESS_GUARD_TERM_DETAIL="sigterm_confirmed"
		return 0
		;;
	"$PROCESS_GUARD_PROBE_DENIED")
		_PROCESS_GUARD_TERM_OUTCOME="$PROCESS_GUARD_OUTCOME_REFUSED"
		_PROCESS_GUARD_TERM_DETAIL="$PROCESS_GUARD_DETAIL_PROBE_DENIED"
		return 1
		;;
	"$PROCESS_GUARD_PROBE_ALIVE_REUSED")
		_PROCESS_GUARD_TERM_OUTCOME="$PROCESS_GUARD_OUTCOME_UNCONFIRMED"
		_PROCESS_GUARD_TERM_DETAIL="pid_reused_before_sigkill"
		return 2
		;;
	"$PROCESS_GUARD_PROBE_ALIVE_SAME")
		_escalate_sigkill_verified "$pid" "$expected_identity" 1
		return $?
		;;
	*)
		_PROCESS_GUARD_TERM_OUTCOME="$PROCESS_GUARD_OUTCOME_UNCONFIRMED"
		_PROCESS_GUARD_TERM_DETAIL="identity_unconfirmed_before_sigkill"
		return 2
		;;
	esac
}

# Historical orphan servers are report-only by default. Opt in to same-user
# Linux reaping with ORPHAN_TEST_SERVER_REAP=1; scan never sends signals.
_report_orphan_test_servers() {
	local mode="${1:-report}"
	local age_limit="${ORPHAN_TEST_SERVER_AGE_LIMIT:-7200}"
	local guard_path="${BASH_SOURCE[0]%/*}/orphan-test-server-guard.py"
	local -a options=(--age-limit "$age_limit")
	if [[ "$mode" == "reap" && "${ORPHAN_TEST_SERVER_REAP:-0}" == "1" ]]; then
		options+=(--reap)
	fi
	if command -v python3 >/dev/null 2>&1 && [[ -f "$guard_path" ]]; then
		python3 "$guard_path" "${options[@]}" | tee -a "$LOGFILE"
	fi
	return 0
}

#######################################
# Count interactive AI sessions: distinct TTYs running an opencode/claude
# process. Matches the argv[0] basename (Homebrew/PATH installs run as bare
# `opencode`), plus the legacy ~/.opencode/ and npm package markers. Keep in
# sync with worker-lifecycle-common.sh check_session_count.
# t2190: ps axwwo avoids Linux procps command truncation.
#######################################
_count_interactive_sessions() {
	local session_count
	session_count=$(ps axwwo tty=,command= 2>/dev/null | awk '
		$1 == "?" || $1 == "??" { next }
		{ n = split($2, parts, "/"); base = parts[n] }
		base == "awk" { next }
		base == "opencode" || base == "claude" || base == "agy" || $0 ~ /(\.(opencode|claude)\/|opencode-ai|claude-ai)/ {
			if (!($1 in seen)) { seen[$1] = 1; count++ }
		}
		END { print count + 0 }
	') || session_count=0
	printf '%s\n' "${session_count:-0}"
	return 0
}

#######################################
# Report interactive session count
#######################################
cmd_sessions() {
	local session_count
	session_count=$(_count_interactive_sessions)

	echo "$session_count"

	if [[ "$session_count" -gt "$SESSION_COUNT_WARN" ]]; then
		echo "WARNING: $session_count sessions open (threshold: $SESSION_COUNT_WARN)" >&2
		echo "Each session consumes 100-440MB + language servers (~50-100MB each)." >&2
		echo "Consider closing unused terminal tabs." >&2
		return 1
	fi
	return 0
}

#######################################
# Full status report in JSON format
#######################################
cmd_status() {
	local total_rss_kb=0
	local process_count=0
	local violations=0

	while IFS= read -r line; do
		[[ -z "$line" ]] && continue
		# Fields: pid, ppid, tty, rss, etime, command (command is last — may contain spaces)
		local pid ppid tty rss etime cmd_full
		read -r pid ppid tty rss etime cmd_full <<<"$line"
		[[ "$pid" =~ ^[0-9]+$ ]] || continue
		_is_current_user_process "$pid" || continue
		[[ "$rss" =~ ^[0-9]+$ ]] || rss=0
		total_rss_kb=$((total_rss_kb + rss))
		process_count=$((process_count + 1))

		# Skip TTY-attached processes — interactive user sessions
		if [[ "$tty" != "?" && "$tty" != "??" ]]; then
			continue
		fi

		local cmd_base
		cmd_base=$(_command_basename "$cmd_full")
		local age_seconds
		age_seconds=$(_get_process_age "$pid")
		local runtime_status
		local cwd_path
		cwd_path=$(_get_process_cwd "$pid")
		local rss_limit=""
		local runtime_limit="$CHILD_RUNTIME_LIMIT"
		rss_limit=$(_effective_rss_limit_kb "$pid" "$cmd_base")
		if [[ "$cmd_base" == "shellcheck" ]]; then
			runtime_limit="$SHELLCHECK_RUNTIME_LIMIT"
		fi
		runtime_status=$(_classify_runtime_limit "$pid" "$age_seconds" "$runtime_limit")
		if [[ "$rss" -gt "$rss_limit" ]] || [[ "$runtime_status" == "$PROCESS_RUNTIME_OVER" ]]; then
			violations=$((violations + 1))
		elif [[ "$cmd_base" == "shellcheck" ]]; then
			[[ "$ppid" =~ ^[0-9]+$ ]] || ppid=0
			if [[ "$ppid" -eq 1 ]] && [[ "$age_seconds" -gt 120 ]]; then
				violations=$((violations + 1))
			fi
		elif _classify_stale_playwright_list "$age_seconds" "$tty" "$cwd_path" "$cmd_full" >/dev/null; then
			violations=$((violations + 1))
		fi
	done < <(_list_ai_processes)

	local session_count
	session_count=$(_count_interactive_sessions)

	# Available memory (Linux)
	local mem_avail_mb="unknown"
	if [[ -f /proc/meminfo ]]; then
		mem_avail_mb=$(awk '/MemAvailable/ {print int($2/1024)}' /proc/meminfo 2>/dev/null || echo "unknown")
	elif [[ "$(uname)" == "Darwin" ]]; then
		local page_size vm_free vm_inactive
		page_size=$(sysctl -n hw.pagesize 2>/dev/null || echo "16384")
		vm_free=$(vm_stat 2>/dev/null | awk '/Pages free/ {gsub(/\./,"",$3); print $3}')
		vm_inactive=$(vm_stat 2>/dev/null | awk '/Pages inactive/ {gsub(/\./,"",$3); print $3}')
		[[ "$page_size" =~ ^[0-9]+$ ]] || page_size=16384
		[[ "$vm_free" =~ ^[0-9]+$ ]] || vm_free=0
		[[ "$vm_inactive" =~ ^[0-9]+$ ]] || vm_inactive=0
		mem_avail_mb=$(((vm_free + vm_inactive) * page_size / 1048576))
	fi

	printf '{"timestamp":"%s","process_count":%d,"total_rss_mb":%d,"violations":%d,"session_count":%d,"session_warn_threshold":%d,"mem_available_mb":"%s","device_profile":"%s","total_ram_mb":%d,"child_rss_limit_mb":%d,"v2_service_rss_limit_mb":%d,"v2_service_rss_hard_cap_mb":%d}\n' \
		"$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
		"$process_count" \
		"$((total_rss_kb / 1024))" \
		"$violations" \
		"$session_count" \
		"$SESSION_COUNT_WARN" \
		"$mem_avail_mb" \
		"$PROCESS_GUARD_DEVICE_PROFILE" \
		"$PROCESS_GUARD_TOTAL_RAM_MB" \
		"$((CHILD_RSS_LIMIT_KB / 1024))" \
		"$((OPENCODE_V2_SERVICE_RSS_LIMIT_KB / 1024))" \
		"$((OPENCODE_V2_SERVICE_RSS_HARD_CAP_KB / 1024))"
	return 0
}

#######################################
# Dry-run matcher for stale Playwright list command lines.
#######################################
cmd_match_playwright_list() {
	local age_seconds="${1:-}"
	local tty="${2:-?}"
	local cwd_path="${3:-}"
	shift 3 2>/dev/null || true
	local cmd_full="$*"

	if [[ -z "$age_seconds" || -z "$cmd_full" ]]; then
		echo "Usage: process-guard-helper.sh match-playwright-list <age-seconds> <tty> <cwd> <command...>" >&2
		return 1
	fi

	local reason
	if reason=$(_classify_stale_playwright_list "$age_seconds" "$tty" "$cwd_path" "$cmd_full"); then
		printf 'MATCH %s\n' "$reason"
		return 0
	fi

	printf 'NO_MATCH %s\n' "$reason"
	return 1
}

#######################################
# Help
#######################################
cmd_help() {
	echo "process-guard-helper.sh — Monitor and kill runaway aidevops processes (t1398)"
	echo ""
	echo "Usage:"
	echo "  process-guard-helper.sh scan              One-shot scan and report"
	echo "  process-guard-helper.sh kill-runaways     Kill processes exceeding limits"
	echo "  process-guard-helper.sh match-playwright-list <age> <tty> <cwd> <command...>"
	echo "  process-guard-helper.sh sessions          Report interactive session count"
	echo "  process-guard-helper.sh status            Full status report (JSON)"
	echo "  process-guard-helper.sh help              Show this help"
	echo ""
	echo "Configuration (environment variables or ~/.config/aidevops/config.jsonc):"
	echo "  AIDEVOPS_DEVICE_PROFILE=${PROCESS_GUARD_DEVICE_PROFILE} (host RAM: ${PROCESS_GUARD_TOTAL_RAM_MB}MB)"
	echo "  CHILD_RSS_LIMIT_KB=${CHILD_RSS_LIMIT_KB} ($((CHILD_RSS_LIMIT_KB / 1024))MB)"
	echo "  OPENCODE_V2_SERVICE_RSS_LIMIT_KB=${OPENCODE_V2_SERVICE_RSS_LIMIT_KB} ($((OPENCODE_V2_SERVICE_RSS_LIMIT_KB / 1024))MB soft, hard cap $((OPENCODE_V2_SERVICE_RSS_HARD_CAP_KB / 1024))MB)"
	echo "  CHILD_RUNTIME_LIMIT=${CHILD_RUNTIME_LIMIT}s"
	echo "  SHELLCHECK_RSS_LIMIT_KB=${SHELLCHECK_RSS_LIMIT_KB} ($((SHELLCHECK_RSS_LIMIT_KB / 1024))MB)"
	echo "  SHELLCHECK_RUNTIME_LIMIT=${SHELLCHECK_RUNTIME_LIMIT}s"
	echo "  STALE_PLAYWRIGHT_LIST_AGE_LIMIT=${STALE_PLAYWRIGHT_LIST_AGE_LIMIT}s"
	echo "  ORPHAN_TEST_SERVER_AGE_LIMIT=${ORPHAN_TEST_SERVER_AGE_LIMIT:-7200}s (Linux orphan servers)"
	echo "  ORPHAN_TEST_SERVER_REAP=${ORPHAN_TEST_SERVER_REAP:-0} (1 enables TERM/KILL in kill-runaways; scan is report-only)"
	echo "  SESSION_COUNT_WARN=${SESSION_COUNT_WARN}"
	return 0
}

#######################################
# Main dispatch
#######################################
main() {
	local command="${1:-help}"

	case "$command" in
	scan) cmd_scan ;;
	kill-runaways) cmd_kill_runaways ;;
	match-playwright-list)
		shift
		cmd_match_playwright_list "$@"
		;;
	sessions) cmd_sessions ;;
	status) cmd_status ;;
	help | --help | -h) cmd_help ;;
	*)
		echo "Unknown command: $command" >&2
		cmd_help >&2
		return 1
		;;
	esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
	main "$@"
fi
