#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# opencode-v2-runtime-upgrade-lib.sh — GH#42483: safely converge an installed
# isolated OpenCode V2 runtime (~/.aidevops/runtimes/opencode-v2/runtime) to
# npm's stable V2 release without disrupting live sessions or databases.
#
# Sourced by setup/modules/tool-install.sh and aidevops-cli/aidevops-update-lib.sh.
# opencode_v2_channel.py owns the cross-process lock, version and rollback slots.
# Activation prep: 0 = offline, 2 = deferred, 3 = restart required.

[[ -n "${_OPENCODE_V2_RUNTIME_UPGRADE_LIB_LOADED:-}" ]] && return 0
_OPENCODE_V2_RUNTIME_UPGRADE_LIB_LOADED=1

OPENCODE_V2_UPGRADE_STATUS=""
_OV2U_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_OV2U_CHANNEL="${_OV2U_SCRIPT_DIR}/opencode_v2_channel.py"
_OV2U_STATUS_DEFERRED="deferred"
_OV2U_REASON_BG_JOBS="background_jobs"
_OV2U_ZERO="0"
_OV2U_SEMVER_RE='^([0-9]+)\.([0-9]+)\.([0-9]+)$'
_OV2U_UINT_RE='^[0-9]+$'
_OV2U_DEFERRAL_FILENAME="upgrade-deferral.json"
_OV2U_BUNDLE_DEFERRAL_FILENAME="bundle-restart-deferral.json"
_OV2U_FORCE_CMD="AIDEVOPS_FORCE_OPENCODE_V2_SERVICE_RESTART=1 aidevops update"
_OV2U_DEFAULT_IDLE_QUIET_SECONDS=60
_OV2U_DEFAULT_BUNDLE_IDLE_GRACE_SECONDS=14400
_OV2U_DEFAULT_BUNDLE_IDLE_QUIET_SECONDS=900
_OV2U_DEFAULT_TOAST_INTERVAL_SECONDS=86400
_OV2U_LAST_DEFERRAL_AGE=""
_OV2U_LAST_DEFERRAL_COUNT=0
_OV2U_SCOPE_SEQ=0
if [[ -f "${_OV2U_SCRIPT_DIR}/systemd-scope-launch.sh" ]]; then
	# shellcheck source=systemd-scope-launch.sh
	# shellcheck disable=SC1091
	source "${_OV2U_SCRIPT_DIR}/systemd-scope-launch.sh"
fi
if [[ -f "${_OV2U_SCRIPT_DIR}/opencode-v2-restart-recovery-lib.sh" ]]; then
	# shellcheck source=opencode-v2-restart-recovery-lib.sh
	# shellcheck disable=SC1091
	source "${_OV2U_SCRIPT_DIR}/opencode-v2-restart-recovery-lib.sh"
fi

_opencode_v2_upgrade_info() {
	local msg="${1:-}"
	if declare -F print_info >/dev/null 2>&1; then
		print_info "$msg"
	else
		printf '[INFO] %s\n' "$msg"
	fi
	return 0
}

_opencode_v2_upgrade_warn() {
	local msg="${1:-}"
	if declare -F print_warning >/dev/null 2>&1; then
		print_warning "$msg"
	else
		printf '[WARN] %s\n' "$msg" >&2
	fi
	return 0
}

_opencode_v2_extract_semver() {
	local raw="${1:-}"
	if [[ "$raw" =~ ([0-9]+\.[0-9]+\.[0-9]+) ]]; then
		printf '%s\n' "${BASH_REMATCH[1]}"
		return 0
	fi
	return 1
}

# Return 0 iff semver $1 < semver $2 (strictly older). Unparseable fails closed (1).
_opencode_v2_semver_lt() {
	local ver_a="${1:-}" ver_b="${2:-}"
	[[ "$ver_a" =~ $_OV2U_SEMVER_RE ]] || return 1
	local a_maj="${BASH_REMATCH[1]}" a_min="${BASH_REMATCH[2]}" a_pat="${BASH_REMATCH[3]}"
	[[ "$ver_b" =~ $_OV2U_SEMVER_RE ]] || return 1
	local b_maj="${BASH_REMATCH[1]}" b_min="${BASH_REMATCH[2]}" b_pat="${BASH_REMATCH[3]}"

	if ((10#$a_maj != 10#$b_maj)); then
		((10#$a_maj < 10#$b_maj))
		return $?
	fi
	if ((10#$a_min != 10#$b_min)); then
		((10#$a_min < 10#$b_min))
		return $?
	fi
	((10#$a_pat < 10#$b_pat))
	return $?
}

# Return 0 iff upgrading from $1 to $2 crosses a major or minor version.
_opencode_v2_minor_changed() {
	local ver_a="${1:-}" ver_b="${2:-}"
	[[ "$ver_a" =~ $_OV2U_SEMVER_RE ]] || return 1
	local a_maj="${BASH_REMATCH[1]}" a_min="${BASH_REMATCH[2]}"
	[[ "$ver_b" =~ $_OV2U_SEMVER_RE ]] || return 1
	local b_maj="${BASH_REMATCH[1]}" b_min="${BASH_REMATCH[2]}"
	((10#$a_maj != 10#$b_maj || 10#$a_min != 10#$b_min))
	return $?
}

_opencode_v2_upgrade_process_is_self_or_ancestor() {
	local target_pid="$1"
	local current_pid="$$"
	local depth=0
	while [[ "$current_pid" =~ $_OV2U_UINT_RE && "$current_pid" -gt 1 && "$depth" -lt 64 ]]; do
		[[ "$current_pid" == "$target_pid" ]] && return 0
		current_pid=$(ps -o ppid= -p "$current_pid" 2>/dev/null | tr -d '[:space:]')
		depth=$((depth + 1))
	done
	return 1
}

_opencode_v2_upgrade_resolve_lsof() {
	if [[ -n "${OPENCODE_V2_UPGRADE_LSOF_CMD:-}" ]]; then
		printf '%s\n' "$OPENCODE_V2_UPGRADE_LSOF_CMD"
		return 0
	fi
	if command -v lsof >/dev/null 2>&1; then
		command -v lsof
		return 0
	fi
	if [[ -x /usr/sbin/lsof ]]; then
		printf '/usr/sbin/lsof\n'
		return 0
	fi
	return 1
}

_opencode_v2_load_restart_safety_lib() {
	declare -F restart_safety_heartbeat_inspect >/dev/null 2>&1 && return 0
	local lib_path=""
	for lib_path in \
		"${_OV2U_SCRIPT_DIR}/restart-safety-helper.sh" \
		"${HOME}/.aidevops/agents/scripts/restart-safety-helper.sh"; do
		if [[ -f "$lib_path" && ! -L "$lib_path" ]]; then
			# shellcheck source=restart-safety-helper.sh
			# shellcheck disable=SC1091
			source "$lib_path" && return 0
		fi
	done
	return 1
}

# Print busy_sessions + background_jobs for a live V2 service PID.
# Fail-closed (GH#43690): returns 1 and prints "unknown" when heartbeats are
# missing, stale (>900s), symlinked, or unreadable — never prints 0 on unknown.
_opencode_v2_upgrade_busy_sessions() {
	local service_pid="$1"
	if ! _opencode_v2_load_restart_safety_lib; then
		printf 'unknown\n'
		return 1
	fi
	local now_epoch="" hb_rc=0
	now_epoch=$(_opencode_v2_upgrade_now_epoch)
	restart_safety_heartbeat_inspect "$service_pid" "$now_epoch" 900 0 || hb_rc=$?
	if ((hb_rc == 2)); then
		printf 'unknown\n'
		return 1
	fi
	printf '%s\n' "$((RESTART_SAFETY_HB_BUSY + RESTART_SAFETY_HB_BG_JOBS))"
	return 0
}

_opencode_v2_upgrade_connected_clients() {
	local service_pid="$1" service_file="$2"
	local service_url="" service_port="" count=0 lsof_bin=""
	if command -v jq >/dev/null 2>&1; then
		service_url=$(jq -r '.url // empty' "$service_file" 2>/dev/null) || service_url=""
	fi
	if [[ "$service_url" =~ :([0-9]+)(/|$) ]]; then
		service_port="${BASH_REMATCH[1]}"
	fi
	if [[ -z "$service_port" ]]; then
		printf '%s\n' "$_OV2U_ZERO"
		return 0
	fi
	if lsof_bin=$(_opencode_v2_upgrade_resolve_lsof 2>/dev/null); then
		count=$("$lsof_bin" -nP -iTCP:"$service_port" -sTCP:ESTABLISHED -F p 2>/dev/null |
			awk -v svc="p${service_pid}" '/^p[0-9]+$/ && $0 != svc && !seen[$0]++ { c++ } END { print c + 0 }') || count=0
	elif command -v ss >/dev/null 2>&1; then
		count=$(ss -Htn state established "( sport = :${service_port} )" 2>/dev/null |
			awk 'NF > 0 { c++ } END { print c + 0 }') || count=0
	fi
	[[ "$count" =~ $_OV2U_UINT_RE ]] || count=0
	printf '%s\n' "$count"
	return 0
}

# Print count of live processes holding $db_path other than $service_pid.
# Returns 1 when $db_path exists and no holder-inspection tool is available (fail closed).
_opencode_v2_upgrade_external_db_holders() {
	local db_path="$1" service_pid="${2:-}"
	if [[ ! -f "$db_path" ]]; then
		printf '%s\n' "$_OV2U_ZERO"
		return 0
	fi
	local lsof_bin="" pids="" count=0 pid=""
	if lsof_bin=$(_opencode_v2_upgrade_resolve_lsof 2>/dev/null); then
		pids=$("$lsof_bin" -t "$db_path" 2>/dev/null | awk 'NF' | sort -u || true)
	elif command -v fuser >/dev/null 2>&1; then
		pids=$(fuser "$db_path" 2>/dev/null | tr ' ' '\n' | grep -oE '[0-9]+' | sort -u || true)
	else
		return 1
	fi
	while IFS= read -r pid; do
		[[ "$pid" =~ $_OV2U_UINT_RE ]] || continue
		if [[ -n "$service_pid" && "$pid" == "$service_pid" ]]; then
			continue
		fi
		count=$((count + 1))
	done <<<"$pids"
	printf '%s\n' "$count"
	return 0
}

# Back up the V2 SQLite database with `sqlite3 .backup` before a minor-version jump.
# Returns 0 on success (or when no DB exists), 1 on failure.
_opencode_v2_upgrade_backup_db() {
	local db_path="$1" from_ver="$2" to_ver="$3"
	[[ -f "$db_path" ]] || return 0
	local sqlite_bin="${OPENCODE_V2_UPGRADE_SQLITE3_CMD:-}"
	if [[ -z "$sqlite_bin" ]]; then
		sqlite_bin=$(command -v sqlite3 2>/dev/null || true)
	fi
	if [[ -z "$sqlite_bin" ]]; then
		_opencode_v2_upgrade_warn "sqlite3 not found; deferring OpenCode V2 minor-version upgrade (${from_ver} -> ${to_ver}) until ${db_path} can be backed up"
		return 1
	fi
	local backup_dir="${db_path%/*}/backups"
	mkdir -p "$backup_dir" 2>/dev/null || return 1
	chmod 700 "$backup_dir" 2>/dev/null || true
	local ts="" backup_file=""
	ts=$(date -u +%Y%m%dT%H%M%SZ 2>/dev/null || date +%s)
	backup_file="${backup_dir}/opencode.db.pre-${from_ver}-to-${to_ver}-${ts}.bak"
	if [[ "$backup_file" == *"'"* ]]; then
		_opencode_v2_upgrade_warn "Backup path contains unsupported quote characters; deferring OpenCode V2 upgrade"
		return 1
	fi
	if ! "$sqlite_bin" "$db_path" ".backup '${backup_file}'" >/dev/null 2>&1 || [[ ! -s "$backup_file" ]]; then
		rm -f "$backup_file" 2>/dev/null || true
		_opencode_v2_upgrade_warn "Failed to back up ${db_path} with sqlite3 .backup; deferring OpenCode V2 upgrade (${from_ver} -> ${to_ver})"
		return 1
	fi
	chmod 600 "$backup_file" 2>/dev/null || true
	_opencode_v2_upgrade_info "Backed up OpenCode V2 database to ${backup_file}"
	return 0
}

_opencode_v2_upgrade_binary_is_isolated() {
	local binary_path="${1:-}" install_root="$2"
	local isolated_bin="${install_root}/node_modules/.bin/opencode2"
	if [[ -z "$binary_path" ]]; then
		[[ -x "$isolated_bin" ]]
		return $?
	fi
	case "$binary_path" in
	"${install_root}/"*) return 0 ;;
	esac
	if [[ -f "$binary_path" && -r "$binary_path" ]]; then
		# Check if binary_path is the managed ~/.local/bin/opencode2 shim targeting install_root.
		local exec_line=""
		exec_line=$(grep -m1 '^exec "' "$binary_path" 2>/dev/null || true)
		if [[ "$exec_line" == *"${install_root}/"* ]]; then
			return 0
		fi
	fi
	return 1
}

_opencode_v2_upgrade_service_cmd() {
	local service_bin="$1" subcmd="$2" state_home="${3:-}" data_home="${4:-}" config_home="${5:-}"
	local rc=0
	local -a target_cmd=()
	if [[ -n "$state_home" || -n "$data_home" || -n "$config_home" ]]; then
		target_cmd=(env)
		[[ -n "$state_home" ]] && target_cmd+=("XDG_STATE_HOME=${state_home}")
		[[ -n "$data_home" ]] && target_cmd+=("XDG_DATA_HOME=${data_home}")
		[[ -n "$config_home" ]] && target_cmd+=("XDG_CONFIG_HOME=${config_home}")
		target_cmd+=("$service_bin" service "$subcmd")
	else
		target_cmd=("$service_bin" service "$subcmd")
	fi

	# GH#43689: on Linux systemd --user hosts, start/restart spawns opencode.exe
	# via setsid(), which stays in the caller's unit cgroup and is SIGTERMed when
	# KillMode=control-group oneshot units (auto-update, process-guard, pulse) exit.
	# Run start/restart synchronously inside its own transient .scope unit.
	if [[ "$subcmd" == "start" || "$subcmd" == "restart" ]] &&
		declare -F systemd_scope_available >/dev/null 2>&1 &&
		declare -F systemd_scope_run >/dev/null 2>&1 &&
		systemd_scope_available; then
		_OV2U_SCOPE_SEQ=$((_OV2U_SCOPE_SEQ + 1))
		local scope_name="aidevops-opencode2-service-${subcmd}-$$-${_OV2U_SCOPE_SEQ}-${RANDOM:-0}"
		systemd_scope_run --timeout 60 "$scope_name" "aidevops opencode2 service ${subcmd}" "${target_cmd[@]}" >/dev/null 2>&1 || rc=$?
		return "$rc"
	fi

	if declare -F timeout_sec >/dev/null 2>&1; then
		timeout_sec 60 "${target_cmd[@]}" >/dev/null 2>&1 || rc=$?
	else
		"${target_cmd[@]}" >/dev/null 2>&1 || rc=$?
	fi
	return "$rc"
}

_opencode_v2_upgrade_now_epoch() {
	if [[ -n "${OPENCODE_V2_UPGRADE_NOW_EPOCH:-}" && "${OPENCODE_V2_UPGRADE_NOW_EPOCH}" =~ $_OV2U_UINT_RE ]]; then
		printf '%s\n' "$OPENCODE_V2_UPGRADE_NOW_EPOCH"
		return 0
	fi
	date +%s
	return 0
}

_opencode_v2_upgrade_deferral_path() {
	local state_home="${1:-}"
	if [[ -z "$state_home" ]]; then
		local v2_root="${AIDEVOPS_OPENCODE_V2_ROOT:-${HOME}/.aidevops/runtimes/opencode-v2}"
		state_home="${AIDEVOPS_OPENCODE_V2_STATE_HOME:-${v2_root}/state}"
	fi
	printf '%s/opencode/%s\n' "$state_home" "$_OV2U_DEFERRAL_FILENAME"
	return 0
}

_opencode_v2_upgrade_format_age() {
	local age_s="${1:-0}"
	[[ "$age_s" =~ $_OV2U_UINT_RE ]] || age_s=0
	if ((age_s >= 86400)); then
		printf '%sd\n' "$((age_s / 86400))"
	elif ((age_s >= 3600)); then
		printf '%sh\n' "$((age_s / 3600))"
	else
		printf '<1h\n'
	fi
	return 0
}

_opencode_v2_upgrade_clear_deferral() {
	local deferral_file="$1"
	# #aidevops:trust-boundary: never follow or delete symlinked deferral state.
	[[ -f "$deferral_file" && ! -L "$deferral_file" ]] || return 0
	rm -f "$deferral_file" 2>/dev/null || true
	return 0
}

_opencode_v2_upgrade_read_deferral_meta() {
	local deferral_file="$1" installed_ver="$2" target_ver="$3"
	# #aidevops:trust-boundary: refuse symlinked deferral state.
	[[ -f "$deferral_file" && ! -L "$deferral_file" ]] || return 1
	command -v jq >/dev/null 2>&1 || return 1
	jq -er --arg iv "$installed_ver" --arg tv "$target_ver" '
		select(.installed_ver == $iv and .target_ver == $tv)
		| [(.first_deferred_epoch // 0), (.deferral_count // 0), (.last_toast_epoch // 0)]
		| @tsv
	' "$deferral_file" 2>/dev/null || return 1
	return 0
}

_opencode_v2_upgrade_emit_tui_toast() {
	local installed_ver="$1" target_ver="$2" age_label="$3" now_epoch="$4"
	local toast_dir="${AIDEVOPS_V2_TOAST_DIR:-${HOME}/.aidevops/.agent-workspace/state/v2-tui-toasts}"
	local spool_path="${toast_dir}/toasts.jsonl"
	# #aidevops:trust-boundary: refuse symlinked toast spool directory or file.
	[[ ! -L "$toast_dir" && ! -L "$spool_path" ]] || return 1
	command -v jq >/dev/null 2>&1 || return 1
	mkdir -p "$toast_dir" 2>/dev/null || return 1
	chmod 700 "$toast_dir" 2>/dev/null || true
	local msg="opencode2 upgrade (${installed_ver} -> ${target_ver}) pending ${age_label}; run '${_OV2U_FORCE_CMD}' when idle"
	local entry="" tmp_file=""
	entry=$(jq -cn \
		--arg id "ov2u-${now_epoch}-$$" \
		--argjson ts "$((now_epoch * 1000))" \
		--arg title "OpenCode V2 upgrade pending" \
		--arg msg "$msg" \
		'{id: $id, ts: $ts, sessionID: "", toast: {title: $title, message: $msg, variant: "warning", duration: 12000}}' 2>/dev/null) || return 1
	tmp_file="${toast_dir}/.toasts.ov2u.$$.tmp"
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
	return 0
}

_opencode_v2_upgrade_record_deferral() {
	local deferral_file="$1" installed_ver="$2" target_ver="$3"
	local reason="$4" connected_clients="${5:-0}" now_epoch="$6"
	local deferral_dir="${deferral_file%/*}"
	_OV2U_LAST_DEFERRAL_AGE="<1h"
	_OV2U_LAST_DEFERRAL_COUNT=1
	# #aidevops:trust-boundary: refuse symlinked state dir or deferral file.
	[[ ! -L "$deferral_dir" && ! -L "$deferral_file" ]] || return 0
	command -v jq >/dev/null 2>&1 || return 0
	mkdir -p "$deferral_dir" 2>/dev/null || return 0
	chmod 700 "$deferral_dir" 2>/dev/null || true
	local first_epoch="$now_epoch" count=0 last_toast=0 existing=""
	if existing=$(_opencode_v2_upgrade_read_deferral_meta "$deferral_file" "$installed_ver" "$target_ver"); then
		local ex_first="" ex_count="" ex_toast=""
		IFS=$'\t' read -r ex_first ex_count ex_toast <<<"$existing"
		[[ "$ex_first" =~ $_OV2U_UINT_RE && "$ex_first" -gt 0 ]] && first_epoch="$ex_first"
		[[ "$ex_count" =~ $_OV2U_UINT_RE ]] && count="$ex_count"
		[[ "$ex_toast" =~ $_OV2U_UINT_RE ]] && last_toast="$ex_toast"
	fi
	count=$((count + 1))
	local age_s=$((now_epoch >= first_epoch ? now_epoch - first_epoch : 0))
	local age_label=""
	age_label=$(_opencode_v2_upgrade_format_age "$age_s")
	_OV2U_LAST_DEFERRAL_AGE="$age_label"
	_OV2U_LAST_DEFERRAL_COUNT="$count"
	local toast_interval="${AIDEVOPS_OPENCODE_V2_UPGRADE_TOAST_INTERVAL_SECONDS:-$_OV2U_DEFAULT_TOAST_INTERVAL_SECONDS}"
	[[ "$toast_interval" =~ $_OV2U_UINT_RE ]] || toast_interval="$_OV2U_DEFAULT_TOAST_INTERVAL_SECONDS"
	if ((count >= 2 || age_s >= toast_interval)) && ((last_toast == 0 || now_epoch - last_toast >= toast_interval)); then
		if _opencode_v2_upgrade_emit_tui_toast "$installed_ver" "$target_ver" "$age_label" "$now_epoch"; then
			last_toast="$now_epoch"
		fi
	fi
	local tmp_file="${deferral_file}.$$.tmp"
	if jq -n \
		--arg iv "$installed_ver" --arg tv "$target_ver" --arg reason "$reason" \
		--argjson first "$first_epoch" --argjson last "$now_epoch" \
		--argjson cnt "$count" --argjson clients "$connected_clients" --argjson toast "$last_toast" \
		'{installed_ver: $iv, target_ver: $tv, first_deferred_epoch: $first, last_deferred_epoch: $last, deferral_count: $cnt, reason: $reason, connected_clients: $clients, last_toast_epoch: $toast}' \
		>"$tmp_file" 2>/dev/null; then
		chmod 600 "$tmp_file" 2>/dev/null || true
		mv -f "$tmp_file" "$deferral_file" 2>/dev/null || rm -f "$tmp_file" 2>/dev/null || true
	else
		rm -f "$tmp_file" 2>/dev/null || true
	fi
	return 0
}

_opencode_v2_upgrade_heartbeats_quiet() {
	local service_pid="$1" now_epoch="$2" quiet_seconds="$3"
	# #aidevops:trust-boundary: missing or stale heartbeats fail closed (GH#43690).
	_opencode_v2_load_restart_safety_lib || return 1
	restart_safety_heartbeat_inspect "$service_pid" "$now_epoch" 900 "$quiet_seconds"
	return $?
}

# Fail-closed verification that a running V2 service has no active restart hold,
# fresh quiet heartbeats (0 busy sessions, 0 background jobs), zero live PTY /
# background descendants, and a positive loopback API idle check (GH#43690).
_opencode_v2_upgrade_verify_idle_service() {
	local service_pid="$1" service_file="$2" now_epoch="$3" quiet_seconds="$4"
	# #aidevops:trust-boundary: never restart on heartbeat absence alone;
	# require no restart hold, fresh quiet heartbeats, zero live background
	# descendants AND a positive loopback API idle check.
	_opencode_v2_load_restart_safety_lib || return 1
	restart_safety_has_active_hold || return 1
	_opencode_v2_upgrade_heartbeats_quiet "$service_pid" "$now_epoch" "$quiet_seconds" || return 1
	local bg_procs=""
	bg_procs=$(restart_safety_pid_background_jobs "$service_pid" "${service_file%/service.json}/pty") || return 1
	[[ -z "${bg_procs//[[:space:]]/}" ]] || return 1
	local active_out=""
	if [[ -n "${OPENCODE_V2_UPGRADE_SERVICE_PROBE_CMD:-}" ]]; then
		active_out=$("$OPENCODE_V2_UPGRADE_SERVICE_PROBE_CMD" "$service_pid" "$service_file" 2>/dev/null) || return 1
	else
		python3 "$_OV2U_CHANNEL" idle --service "$service_file" --pid "$service_pid" 2>/dev/null || return 1
	fi
	# Any non-empty line means an active session ID or UNSAFE_ACTIVE_SESSION.
	[[ -z "${active_out//[[:space:]]/}" ]] || return 1
	return 0
}

_opencode_v2_upgrade_connected_clients_gate() {
	local service_pid="$1" service_file="$2" deferral_file="$3"
	local installed_ver="$4" target_ver="$5" connected_clients="$6" now_epoch="$7"
	local grace_s="${AIDEVOPS_OPENCODE_V2_UPGRADE_IDLE_GRACE_SECONDS:-}"
	local quiet_s="${AIDEVOPS_OPENCODE_V2_UPGRADE_IDLE_QUIET_SECONDS:-$_OV2U_DEFAULT_IDLE_QUIET_SECONDS}"
	[[ "$quiet_s" =~ $_OV2U_UINT_RE ]] || quiet_s="$_OV2U_DEFAULT_IDLE_QUIET_SECONDS"

	local existing="" first_epoch="" _cnt="" _toast="" reason="connected_clients" probe=0
	# No stability lag by default. An explicit zero still disables idle-client restarts.
	if [[ -z "$grace_s" ]]; then
		probe=1
	elif [[ "$grace_s" =~ $_OV2U_UINT_RE ]] && ((10#$grace_s > 0)) &&
		existing=$(_opencode_v2_upgrade_read_deferral_meta "$deferral_file" "$installed_ver" "$target_ver"); then
		IFS=$'\t' read -r first_epoch _cnt _toast <<<"$existing"
		if [[ "$first_epoch" =~ $_OV2U_UINT_RE && "$first_epoch" -gt 0 ]] && ((now_epoch - first_epoch >= 10#$grace_s)); then
			probe=1
		fi
	fi
	if ((probe)); then
		_opencode_v2_upgrade_verify_idle_service "$service_pid" "$service_file" "$now_epoch" "$quiet_s" && return 0
		reason="connected_clients_unverified_idle"
	fi

	_opencode_v2_upgrade_record_deferral "$deferral_file" "$installed_ver" "$target_ver" "$reason" "$connected_clients" "$now_epoch"
	OPENCODE_V2_UPGRADE_STATUS="$_OV2U_STATUS_DEFERRED"
	_opencode_v2_upgrade_warn "OpenCode V2 service has ${connected_clients} connected client(s); deferring isolated runtime upgrade (${installed_ver} -> ${target_ver}, pending ${_OV2U_LAST_DEFERRAL_AGE}, attempt ${_OV2U_LAST_DEFERRAL_COUNT}) — run '${_OV2U_FORCE_CMD}' when idle"
	return 2
}

opencode_v2_upgrade_deferral_summary() {
	local state_home="${1:-}"
	local deferral_file=""
	deferral_file=$(_opencode_v2_upgrade_deferral_path "$state_home")
	# #aidevops:trust-boundary: refuse symlinked deferral state.
	[[ -f "$deferral_file" && ! -L "$deferral_file" ]] || return 1
	command -v jq >/dev/null 2>&1 || return 1
	local fields="" installed_ver="" target_ver="" first_epoch="" count="" reason=""
	fields=$(jq -r '[(.installed_ver // ""), (.target_ver // ""), (.first_deferred_epoch // 0 | tostring), (.deferral_count // 1 | tostring), (.reason // "deferred")] | @tsv' "$deferral_file" 2>/dev/null) || return 1
	IFS=$'\t' read -r installed_ver target_ver first_epoch count reason <<<"$fields"
	[[ -n "$installed_ver" && -n "$target_ver" && "$first_epoch" =~ $_OV2U_UINT_RE ]] || return 1
	local v2_root="${AIDEVOPS_OPENCODE_V2_ROOT:-${HOME}/.aidevops/runtimes/opencode-v2}"
	local v2_bin="" cur_raw="" cur_ver=""
	if v2_bin=$(_opencode_v2_upgrade_resolve_bin "" "${v2_root}/runtime" 2>/dev/null); then
		cur_raw=$("$v2_bin" --version 2>/dev/null || true)
		cur_raw="${cur_raw%%$'\n'*}"
		cur_ver=$(_opencode_v2_extract_semver "$cur_raw" 2>/dev/null || true)
		if [[ -n "$cur_ver" ]] && ! _opencode_v2_semver_lt "$cur_ver" "$target_ver"; then
			_opencode_v2_upgrade_clear_deferral "$deferral_file"
			return 1
		fi
	fi
	local now_epoch="" age_s=0 age_label=""
	now_epoch=$(_opencode_v2_upgrade_now_epoch)
	((now_epoch >= first_epoch)) && age_s=$((now_epoch - first_epoch))
	age_label=$(_opencode_v2_upgrade_format_age "$age_s")
	printf 'opencode2 upgrade pending (%s -> %s, deferred %s, %s run(s), reason: %s); run '\''%s'\'' when idle\n' \
		"$installed_ver" "$target_ver" "$age_label" "$count" "$reason" "$_OV2U_FORCE_CMD"
	return 0
}

_opencode_v2_upgrade_check_safety() {
	local service_running="$1" service_pid="$2" service_file="$3" db_path="$4"
	local installed_ver="$5" target_ver="$6" deferral_file="${7:-}"
	local now_epoch=""
	now_epoch=$(_opencode_v2_upgrade_now_epoch)
	if [[ "$service_running" -eq 1 ]]; then
		if _opencode_v2_upgrade_process_is_self_or_ancestor "$service_pid"; then
			[[ -n "$deferral_file" ]] && _opencode_v2_upgrade_record_deferral "$deferral_file" "$installed_ver" "$target_ver" "self_hosted" 1 "$now_epoch"
			OPENCODE_V2_UPGRADE_STATUS="$_OV2U_STATUS_DEFERRED"
			_opencode_v2_upgrade_warn "OpenCode V2 service hosts this session; deferring isolated runtime upgrade (${installed_ver} -> ${target_ver}) — run 'aidevops update' outside opencode2 when idle"
			return 2
		fi
		if [[ "${AIDEVOPS_FORCE_OPENCODE_V2_SERVICE_RESTART:-0}" != "1" ]]; then
			if ! _opencode_v2_load_restart_safety_lib; then
				[[ -n "$deferral_file" ]] && _opencode_v2_upgrade_record_deferral "$deferral_file" "$installed_ver" "$target_ver" "restart_safety_lib_missing" 0 "$now_epoch"
				OPENCODE_V2_UPGRADE_STATUS="$_OV2U_STATUS_DEFERRED"
				_opencode_v2_upgrade_warn "Restart safety helper unavailable; deferring isolated runtime upgrade (${installed_ver} -> ${target_ver})"
				return 2
			fi
			local hold_rc=0
			restart_safety_has_active_hold || hold_rc=$?
			if ((hold_rc != 0)); then
				local hold_reason_code="restart_hold"
				((hold_rc == 2)) && hold_reason_code="restart_hold_unverifiable"
				[[ -n "$deferral_file" ]] && _opencode_v2_upgrade_record_deferral "$deferral_file" "$installed_ver" "$target_ver" "$hold_reason_code" 0 "$now_epoch"
				OPENCODE_V2_UPGRADE_STATUS="$_OV2U_STATUS_DEFERRED"
				_opencode_v2_upgrade_warn "Active restart hold (${RESTART_SAFETY_HOLD_REASON}); deferring isolated runtime upgrade (${installed_ver} -> ${target_ver})"
				return 2
			fi
			local hb_rc=0 connected_clients=0
			restart_safety_heartbeat_inspect "$service_pid" "$now_epoch" 900 0 || hb_rc=$?
			if ((hb_rc == 2)); then
				[[ -n "$deferral_file" ]] && _opencode_v2_upgrade_record_deferral "$deferral_file" "$installed_ver" "$target_ver" "heartbeat_unknown" 0 "$now_epoch"
				OPENCODE_V2_UPGRADE_STATUS="$_OV2U_STATUS_DEFERRED"
				_opencode_v2_upgrade_warn "OpenCode V2 service heartbeat is unknown (${RESTART_SAFETY_HB_REASON}); deferring isolated runtime upgrade (${installed_ver} -> ${target_ver})"
				return 2
			fi
			if ((hb_rc == 1)); then
				local busy_reason="busy_sessions"
				if ((RESTART_SAFETY_HB_BUSY == 0 && RESTART_SAFETY_HB_BG_JOBS > 0)); then
					busy_reason="$_OV2U_REASON_BG_JOBS"
				fi
				[[ -n "$deferral_file" ]] && _opencode_v2_upgrade_record_deferral "$deferral_file" "$installed_ver" "$target_ver" "$busy_reason" 0 "$now_epoch"
				OPENCODE_V2_UPGRADE_STATUS="$_OV2U_STATUS_DEFERRED"
				_opencode_v2_upgrade_warn "OpenCode V2 service has ${RESTART_SAFETY_HB_REASON}; deferring isolated runtime upgrade (${installed_ver} -> ${target_ver}) until idle"
				return 2
			fi
			local bg_procs=""
			if ! bg_procs=$(restart_safety_pid_background_jobs "$service_pid" "${service_file%/service.json}/pty"); then
				[[ -n "$deferral_file" ]] && _opencode_v2_upgrade_record_deferral "$deferral_file" "$installed_ver" "$target_ver" "process_scan_unknown" 0 "$now_epoch"
				OPENCODE_V2_UPGRADE_STATUS="$_OV2U_STATUS_DEFERRED"
				_opencode_v2_upgrade_warn "Cannot inspect OpenCode V2 service descendant processes; deferring isolated runtime upgrade (${installed_ver} -> ${target_ver})"
				return 2
			fi
			if [[ -n "${bg_procs//[[:space:]]/}" ]]; then
				[[ -n "$deferral_file" ]] && _opencode_v2_upgrade_record_deferral "$deferral_file" "$installed_ver" "$target_ver" "$_OV2U_REASON_BG_JOBS" 0 "$now_epoch"
				OPENCODE_V2_UPGRADE_STATUS="$_OV2U_STATUS_DEFERRED"
				_opencode_v2_upgrade_warn "OpenCode V2 service has live background shell/PTY process(es); deferring isolated runtime upgrade (${installed_ver} -> ${target_ver})"
				return 2
			fi
			connected_clients=$(_opencode_v2_upgrade_connected_clients "$service_pid" "$service_file")
			if [[ "$connected_clients" =~ $_OV2U_UINT_RE ]] && ((connected_clients > 0)); then
				_opencode_v2_upgrade_connected_clients_gate "$service_pid" "$service_file" "$deferral_file" "$installed_ver" "$target_ver" "$connected_clients" "$now_epoch" || return $?
			fi
		fi
	fi

	local ext_holders=""
	if ! ext_holders=$(_opencode_v2_upgrade_external_db_holders "$db_path" "$service_pid"); then
		[[ -n "$deferral_file" ]] && _opencode_v2_upgrade_record_deferral "$deferral_file" "$installed_ver" "$target_ver" "db_holders_unverifiable" 0 "$now_epoch"
		OPENCODE_V2_UPGRADE_STATUS="$_OV2U_STATUS_DEFERRED"
		_opencode_v2_upgrade_warn "Cannot verify OpenCode V2 database holders for ${db_path}; deferring isolated runtime upgrade (${installed_ver} -> ${target_ver})"
		return 2
	fi
	if [[ "$ext_holders" =~ $_OV2U_UINT_RE ]] && ((ext_holders > 0)); then
		[[ -n "$deferral_file" ]] && _opencode_v2_upgrade_record_deferral "$deferral_file" "$installed_ver" "$target_ver" "external_db_holders" 0 "$now_epoch"
		OPENCODE_V2_UPGRADE_STATUS="$_OV2U_STATUS_DEFERRED"
		_opencode_v2_upgrade_warn "OpenCode V2 database has ${ext_holders} live non-service holder(s); deferring isolated runtime upgrade (${installed_ver} -> ${target_ver})"
		return 2
	fi
	return 0
}

_opencode_v2_upgrade_resolve_bin() {
	local requested_bin="${1:-}" install_root="$2"
	local v2_bin="$requested_bin"
	if [[ -z "$v2_bin" ]]; then
		local resolved_file="${HOME}/.aidevops/.opencode-v2-bin-resolved"
		[[ -f "$resolved_file" ]] && v2_bin=$(<"$resolved_file")
		[[ -n "$v2_bin" && -x "$v2_bin" ]] || v2_bin="${HOME}/.local/bin/opencode2"
		[[ -x "$v2_bin" ]] || v2_bin="${install_root}/node_modules/.bin/opencode2"
	fi
	[[ -x "$v2_bin" ]] || return 1
	_opencode_v2_upgrade_binary_is_isolated "$v2_bin" "$install_root" || return 1
	printf '%s\n' "$v2_bin"
	return 0
}

opencode_v2_upgrade_isolated_runtime() {
	local binary_path="${1:-}"
	local root="${AIDEVOPS_OPENCODE_V2_ROOT:-${HOME}/.aidevops/runtimes/opencode-v2}"
	_opencode_v2_upgrade_resolve_bin "$binary_path" "$root/runtime" >/dev/null || return 0
	python3 "$_OV2U_CHANNEL" update || return $?
	return 0
}

_opencode_v2_prepare_activation() {
	local installed_ver="$1" target_ver="$2"
	local v2_root="${AIDEVOPS_OPENCODE_V2_ROOT:-${HOME}/.aidevops/runtimes/opencode-v2}"
	local install_root="${v2_root}/runtime"
	local state_home="${AIDEVOPS_OPENCODE_V2_STATE_HOME:-${v2_root}/state}"
	local data_home="${AIDEVOPS_OPENCODE_V2_DATA_HOME:-${v2_root}/data}"
	local config_home="${AIDEVOPS_OPENCODE_V2_CONFIG_HOME:-${v2_root}/config}"
	local db_path="${data_home}/opencode/opencode.db"
	local service_file="${state_home}/opencode/service.json"
	local deferral_file="${state_home}/opencode/${_OV2U_DEFERRAL_FILENAME}"
	local v2_bin=""
	v2_bin=$(_opencode_v2_upgrade_resolve_bin "$install_root/node_modules/.bin/opencode2" "$install_root") || return 2

	local service_running=0 service_pid=""
	if [[ -f "$service_file" ]]; then
		[[ ! -L "$service_file" ]] || return 2
		service_pid=$(jq -er '.pid | select(type == "number" and . > 1)' "$service_file" 2>/dev/null) || return 2
		if [[ "$service_pid" =~ $_OV2U_UINT_RE ]] && kill -0 "$service_pid" 2>/dev/null; then
			service_running=1
		else
			service_pid=""
		fi
	fi

	local safety_rc=0
	_opencode_v2_upgrade_check_safety "$service_running" "$service_pid" "$service_file" "$db_path" "$installed_ver" "$target_ver" "$deferral_file" || safety_rc=$?
	[[ "$safety_rc" -eq 0 ]] || return "$safety_rc"

	if [[ "$service_running" -eq 1 && "${AIDEVOPS_FORCE_OPENCODE_V2_SERVICE_RESTART:-0}" != "1" ]] && ! _opencode_v2_upgrade_verify_idle_service "$service_pid" "$service_file" "$(_opencode_v2_upgrade_now_epoch)" 0; then
		_opencode_v2_upgrade_record_deferral "$deferral_file" "$installed_ver" "$target_ver" "activity_unverified" 0 "$(_opencode_v2_upgrade_now_epoch)"
		_opencode_v2_upgrade_warn "OpenCode V2 activity is busy or unknown; retaining staged runtime — run '${_OV2U_FORCE_CMD}' when idle"
		return 2
	fi
	if _opencode_v2_minor_changed "$installed_ver" "$target_ver" && [[ -f "$db_path" ]]; then
		if ! _opencode_v2_upgrade_backup_db "$db_path" "$installed_ver" "$target_ver"; then
			OPENCODE_V2_UPGRADE_STATUS="$_OV2U_STATUS_DEFERRED"
			return 2
		fi
	fi

	local default_v2_root="${HOME}/.aidevops/runtimes/opencode-v2"
	local service_bin="$v2_bin"
	if [[ "$v2_root" == "$default_v2_root" && -x "${HOME}/.local/bin/opencode2" ]] &&
		_opencode_v2_upgrade_binary_is_isolated "$HOME/.local/bin/opencode2" "$install_root"; then
		service_bin="${HOME}/.local/bin/opencode2"
	fi
	if [[ "$service_running" -eq 1 ]]; then
		# A backup can take time. Recheck native activity immediately before stop.
		if [[ "${AIDEVOPS_FORCE_OPENCODE_V2_SERVICE_RESTART:-0}" != "1" ]] && ! _opencode_v2_upgrade_verify_idle_service "$service_pid" "$service_file" "$(_opencode_v2_upgrade_now_epoch)" 0; then
			_opencode_v2_upgrade_warn "OpenCode V2 activity is busy or unknown; retaining staged runtime — run '${_OV2U_FORCE_CMD}' when idle"
			return 2
		fi
		local restart_snapshot_id=""
		if declare -F opencode_v2_restart_capture_snapshot >/dev/null 2>&1; then
			restart_snapshot_id=$(opencode_v2_restart_capture_snapshot "$service_pid" "runtime_upgrade" "$state_home")
		fi
		if ! _opencode_v2_upgrade_service_cmd "$service_bin" stop "$state_home" "$data_home" "$config_home"; then
			if [[ -n "$restart_snapshot_id" ]] && declare -F opencode_v2_restart_clear_snapshot >/dev/null 2>&1; then
				opencode_v2_restart_clear_snapshot "$restart_snapshot_id" "$state_home"
			fi
			OPENCODE_V2_UPGRADE_STATUS="$_OV2U_STATUS_DEFERRED"
			_opencode_v2_upgrade_warn "Failed to stop OpenCode V2 service before upgrade; deferring isolated runtime upgrade (${installed_ver} -> ${target_ver})"
			return 2
		fi
		local post_stop_holders=""
		if ! post_stop_holders=$(_opencode_v2_upgrade_external_db_holders "$db_path" "") ||
			[[ ! "$post_stop_holders" =~ $_OV2U_UINT_RE ]] || ((post_stop_holders > 0)); then
			_opencode_v2_upgrade_service_cmd "$service_bin" start "$state_home" "$data_home" "$config_home" || true
			OPENCODE_V2_UPGRADE_STATUS="$_OV2U_STATUS_DEFERRED"
			_opencode_v2_upgrade_warn "OpenCode V2 database still in use after stopping service; restarted service and deferred upgrade (${installed_ver} -> ${target_ver})"
			return 2
		fi
		return 3
	fi
	return 0
}

_opencode_v2_restart_after_rotation() {
	local root="${AIDEVOPS_OPENCODE_V2_ROOT:-${HOME}/.aidevops/runtimes/opencode-v2}"
	local state_home="${AIDEVOPS_OPENCODE_V2_STATE_HOME:-$root/state}"
	local bin="$root/runtime/node_modules/.bin/opencode2"
	if [[ "$root" == "$HOME/.aidevops/runtimes/opencode-v2" && -x "$HOME/.local/bin/opencode2" ]] &&
		_opencode_v2_upgrade_binary_is_isolated "$HOME/.local/bin/opencode2" "$root/runtime"; then
		bin="$HOME/.local/bin/opencode2"
	fi
	local start_rc=0
	_opencode_v2_upgrade_service_cmd "$bin" start "$state_home" \
		"${AIDEVOPS_OPENCODE_V2_DATA_HOME:-$root/data}" "${AIDEVOPS_OPENCODE_V2_CONFIG_HOME:-$root/config}" || start_rc=$?
	if declare -F opencode_v2_restart_verify_health >/dev/null 2>&1; then
		opencode_v2_restart_verify_health "$state_home" "$start_rc" "runtime_upgrade" || return 1
	elif [[ "$start_rc" -ne 0 ]]; then
		return 1
	fi
	return 0
}

# =============================================================================
# GH#43392: Deferred OpenCode V2 bundle-restart persistence & safe recovery
# =============================================================================

_opencode_v2_bundle_state_home() {
	local state_home="${1:-}"
	if [[ -z "$state_home" ]]; then
		local v2_root="${AIDEVOPS_OPENCODE_V2_ROOT:-${HOME}/.aidevops/runtimes/opencode-v2}"
		state_home="${AIDEVOPS_OPENCODE_V2_STATE_HOME:-${v2_root}/state}"
	fi
	printf '%s\n' "$state_home"
	return 0
}

_opencode_v2_bundle_deferral_path() {
	local state_home=""
	state_home=$(_opencode_v2_bundle_state_home "${1:-}")
	printf '%s/opencode/%s\n' "$state_home" "$_OV2U_BUNDLE_DEFERRAL_FILENAME"
	return 0
}

opencode_v2_bundle_clear_deferral() {
	local state_home="${1:-}"
	local deferral_file=""
	deferral_file=$(_opencode_v2_bundle_deferral_path "$state_home")
	# #aidevops:trust-boundary: never follow or delete symlinked deferral state.
	[[ -f "$deferral_file" && ! -L "$deferral_file" ]] || return 0
	rm -f "$deferral_file" 2>/dev/null || true
	return 0
}

_opencode_v2_bundle_live_pid() {
	local state_home="$1"
	local service_file="${state_home}/opencode/service.json"
	# #aidevops:trust-boundary: refuse symlinked service.json.
	[[ -f "$service_file" && ! -L "$service_file" ]] || return 1
	command -v jq >/dev/null 2>&1 || return 1
	local pid=""
	pid=$(jq -r '.pid // empty' "$service_file" 2>/dev/null) || return 1
	[[ "$pid" =~ $_OV2U_UINT_RE ]] && kill -0 "$pid" 2>/dev/null || return 1
	printf '%s\n' "$pid"
	return 0
}

_opencode_v2_bundle_read_deferral() {
	local deferral_file="$1"
	# #aidevops:trust-boundary: refuse symlinked deferral state.
	[[ -f "$deferral_file" && ! -L "$deferral_file" ]] || return 1
	command -v jq >/dev/null 2>&1 || return 1
	jq -er --arg def "$_OV2U_STATUS_DEFERRED" '[(.service_pid // 0 | tostring), (.first_deferred_epoch // 0 | tostring), (.deferral_count // 0 | tostring), (.reason // $def)] | @tsv' \
		"$deferral_file" 2>/dev/null || return 1
	return 0
}

opencode_v2_bundle_record_deferral() {
	local service_pid="$1"
	local reason="$2"
	local connected_clients="${3:-0}"
	local busy_sessions="${4:-0}"
	local state_home="${5:-}"
	local deferral_file="" deferral_dir=""
	deferral_file=$(_opencode_v2_bundle_deferral_path "$state_home")
	deferral_dir="${deferral_file%/*}"
	# #aidevops:trust-boundary: refuse symlinked state dir or deferral file.
	[[ ! -L "$deferral_dir" && ! -L "$deferral_file" ]] || return 0
	command -v jq >/dev/null 2>&1 || return 0
	mkdir -p "$deferral_dir" 2>/dev/null || return 0
	chmod 700 "$deferral_dir" 2>/dev/null || true
	local now_epoch=""
	local first_epoch=""
	local count=0
	local existing=""
	now_epoch=$(_opencode_v2_upgrade_now_epoch)
	first_epoch="$now_epoch"
	if existing=$(_opencode_v2_bundle_read_deferral "$deferral_file"); then
		local ex_pid=""
		local ex_first=""
		local ex_count=""
		local _ex_reason=""
		IFS=$'\t' read -r ex_pid ex_first ex_count _ex_reason <<<"$existing"
		if [[ "$ex_pid" == "$service_pid" ]]; then
			[[ "$ex_first" =~ $_OV2U_UINT_RE && "$ex_first" -gt 0 ]] && first_epoch="$ex_first"
			[[ "$ex_count" =~ $_OV2U_UINT_RE ]] && count="$ex_count"
		fi
	fi
	count=$((count + 1))
	local deployed_ver=""
	deployed_ver=$(cat "${HOME}/.aidevops/agents/VERSION" 2>/dev/null || printf '')
	local tmp_file="${deferral_file}.$$.tmp"
	if jq -n \
		--argjson pid "$service_pid" \
		--arg ver "$deployed_ver" \
		--arg reason "$reason" \
		--argjson first "$first_epoch" \
		--argjson last "$now_epoch" \
		--argjson cnt "$count" \
		--argjson clients "$connected_clients" \
		--argjson busy "$busy_sessions" \
		'{service_pid: $pid, deployed_version: $ver, first_deferred_epoch: $first, last_deferred_epoch: $last, deferral_count: $cnt, reason: $reason, connected_clients: $clients, busy_sessions: $busy}' \
		>"$tmp_file" 2>/dev/null; then
		chmod 600 "$tmp_file" 2>/dev/null || true
		mv -f "$tmp_file" "$deferral_file" 2>/dev/null || rm -f "$tmp_file" 2>/dev/null || true
	else
		rm -f "$tmp_file" 2>/dev/null || true
	fi
	return 0
}

# Fail-closed idle check before restarting a V2 service that has connected TCP
# clients after a runtime-bundle activation (GH#43392, GH#43459).
# Unlike infrequent OpenCode binary upgrades, runtime bundles activate frequently,
# so connected-client restarts coalesce behind a default grace window (4h) and
# require a longer quiet period (15m) plus an empty loopback /api/session/active
# probe. Setting AIDEVOPS_OPENCODE_V2_BUNDLE_RESTART_IDLE_GRACE_SECONDS=0
# disables automatic connected-client bundle restarts entirely.
opencode_v2_bundle_verify_idle_for_restart() {
	local service_pid="$1"
	local service_file="$2"
	local state_home="${3:-}"
	local grace_s="${AIDEVOPS_OPENCODE_V2_BUNDLE_RESTART_IDLE_GRACE_SECONDS:-$_OV2U_DEFAULT_BUNDLE_IDLE_GRACE_SECONDS}"
	local quiet_s="${AIDEVOPS_OPENCODE_V2_BUNDLE_RESTART_IDLE_QUIET_SECONDS:-${AIDEVOPS_OPENCODE_V2_UPGRADE_IDLE_QUIET_SECONDS:-$_OV2U_DEFAULT_BUNDLE_IDLE_QUIET_SECONDS}}"
	[[ "$quiet_s" =~ $_OV2U_UINT_RE ]] || quiet_s="$_OV2U_DEFAULT_BUNDLE_IDLE_QUIET_SECONDS"
	local now_epoch=""
	now_epoch=$(_opencode_v2_upgrade_now_epoch)

	local probe=0
	if [[ "$grace_s" =~ $_OV2U_UINT_RE ]] && ((10#$grace_s > 0)); then
		local deferral_file=""
		local existing=""
		local ex_pid=""
		local ex_first=""
		local _ex_cnt=""
		local _ex_reason=""
		deferral_file=$(_opencode_v2_bundle_deferral_path "$state_home")
		if existing=$(_opencode_v2_bundle_read_deferral "$deferral_file"); then
			IFS=$'\t' read -r ex_pid ex_first _ex_cnt _ex_reason <<<"$existing"
			if [[ "$ex_pid" == "$service_pid" && "$ex_first" =~ $_OV2U_UINT_RE && "$ex_first" -gt 0 ]] &&
				((now_epoch - ex_first >= 10#$grace_s)); then
				probe=1
			fi
		fi
	fi
	((probe)) || return 1
	_opencode_v2_upgrade_verify_idle_service "$service_pid" "$service_file" "$now_epoch" "$quiet_s"
	return $?
}

opencode_v2_bundle_deferral_summary() {
	local state_home=""
	state_home=$(_opencode_v2_bundle_state_home "${1:-}")
	local deferral_file=""
	local existing=""
	deferral_file=$(_opencode_v2_bundle_deferral_path "$state_home")
	existing=$(_opencode_v2_bundle_read_deferral "$deferral_file") || return 1
	local deferred_pid=""
	local first_epoch=""
	local count=""
	local reason=""
	IFS=$'\t' read -r deferred_pid first_epoch count reason <<<"$existing"
	[[ "$deferred_pid" =~ $_OV2U_UINT_RE && "$first_epoch" =~ $_OV2U_UINT_RE ]] || return 1
	local live_pid=""
	if ! live_pid=$(_opencode_v2_bundle_live_pid "$state_home") || [[ "$live_pid" != "$deferred_pid" ]]; then
		opencode_v2_bundle_clear_deferral "$state_home"
		return 1
	fi
	local now_epoch="" age_s=0 age_label=""
	now_epoch=$(_opencode_v2_upgrade_now_epoch)
	((now_epoch >= first_epoch)) && age_s=$((now_epoch - first_epoch))
	age_label=$(_opencode_v2_upgrade_format_age "$age_s")
	printf "opencode2 bundle restart pending (deferred %s, %s run(s), reason: %s); run 'opencode2 service restart' when idle\n" \
		"$age_label" "$count" "$reason"
	return 0
}

opencode_v2_apply_deferred_bundle_restart() {
	[[ "${AIDEVOPS_SKIP_OPENCODE_V2_SERVICE_RESTART:-0}" == "1" ]] && return 0
	local state_home=""
	state_home=$(_opencode_v2_bundle_state_home "${1:-}")
	local deferral_file=""
	local existing=""
	deferral_file=$(_opencode_v2_bundle_deferral_path "$state_home")
	existing=$(_opencode_v2_bundle_read_deferral "$deferral_file") || return 0
	local deferred_pid=""
	local _first=""
	local _cnt=""
	local _reason=""
	IFS=$'\t' read -r deferred_pid _first _cnt _reason <<<"$existing"
	local live_pid=""
	if ! live_pid=$(_opencode_v2_bundle_live_pid "$state_home") || [[ "$live_pid" != "$deferred_pid" ]]; then
		opencode_v2_bundle_clear_deferral "$state_home"
		return 0
	fi
	if _opencode_v2_upgrade_process_is_self_or_ancestor "$live_pid"; then
		opencode_v2_bundle_record_deferral "$live_pid" "self_hosted" 1 0 "$state_home"
		return 0
	fi
	local service_file="${state_home}/opencode/service.json"
	if [[ "${AIDEVOPS_FORCE_OPENCODE_V2_SERVICE_RESTART:-0}" != "1" ]]; then
		if ! _opencode_v2_load_restart_safety_lib; then
			opencode_v2_bundle_record_deferral "$live_pid" "restart_safety_lib_missing" 0 0 "$state_home"
			return 0
		fi
		local hold_rc=0
		restart_safety_has_active_hold || hold_rc=$?
		if ((hold_rc != 0)); then
			local hold_reason_code="restart_hold"
			((hold_rc == 2)) && hold_reason_code="restart_hold_unverifiable"
			opencode_v2_bundle_record_deferral "$live_pid" "$hold_reason_code" 0 0 "$state_home"
			return 0
		fi
		local now_epoch="" hb_rc=0 connected_clients=0
		now_epoch=$(_opencode_v2_upgrade_now_epoch)
		restart_safety_heartbeat_inspect "$live_pid" "$now_epoch" 900 0 || hb_rc=$?
		if ((hb_rc == 2)); then
			opencode_v2_bundle_record_deferral "$live_pid" "heartbeat_unknown" 0 0 "$state_home"
			return 0
		fi
		if ((hb_rc == 1)); then
			local busy_reason="busy_sessions"
			if ((RESTART_SAFETY_HB_BUSY == 0 && RESTART_SAFETY_HB_BG_JOBS > 0)); then
				busy_reason="$_OV2U_REASON_BG_JOBS"
			fi
			opencode_v2_bundle_record_deferral "$live_pid" "$busy_reason" 0 "$((RESTART_SAFETY_HB_BUSY + RESTART_SAFETY_HB_BG_JOBS))" "$state_home"
			return 0
		fi
		local bg_procs=""
		if ! bg_procs=$(restart_safety_pid_background_jobs "$live_pid" "${state_home}/opencode/pty"); then
			opencode_v2_bundle_record_deferral "$live_pid" "process_scan_unknown" 0 0 "$state_home"
			return 0
		fi
		if [[ -n "${bg_procs//[[:space:]]/}" ]]; then
			opencode_v2_bundle_record_deferral "$live_pid" "$_OV2U_REASON_BG_JOBS" 0 1 "$state_home"
			return 0
		fi
		connected_clients=$(_opencode_v2_upgrade_connected_clients "$live_pid" "$service_file" 2>/dev/null || printf '0')
		if [[ "$connected_clients" =~ $_OV2U_UINT_RE ]] && ((connected_clients > 0)); then
			if ! opencode_v2_bundle_verify_idle_for_restart "$live_pid" "$service_file" "$state_home"; then
				opencode_v2_bundle_record_deferral "$live_pid" "connected_clients" "$connected_clients" 0 "$state_home"
				return 0
			fi
		else
			if ! _opencode_v2_upgrade_verify_idle_service "$live_pid" "$service_file" "$now_epoch" 0; then
				opencode_v2_bundle_record_deferral "$live_pid" "activity_unverified" 0 0 "$state_home"
				return 0
			fi
		fi
	fi
	local v2_bin="" resolved_file="${HOME}/.aidevops/.opencode-v2-bin-resolved"
	[[ -f "$resolved_file" && ! -L "$resolved_file" ]] && v2_bin=$(<"$resolved_file")
	[[ -n "$v2_bin" && -x "$v2_bin" ]] || v2_bin="${HOME}/.local/bin/opencode2"
	[[ -x "$v2_bin" ]] || return 0
	if declare -F opencode_v2_restart_capture_snapshot >/dev/null 2>&1; then
		opencode_v2_restart_capture_snapshot "$live_pid" "deferred_bundle_restart" "$state_home" >/dev/null
	fi
	local restart_rc=0 health_rc=0
	_opencode_v2_upgrade_service_cmd "$v2_bin" restart || restart_rc=$?
	if declare -F opencode_v2_restart_verify_health >/dev/null 2>&1; then
		opencode_v2_restart_verify_health "$state_home" "$restart_rc" "deferred_bundle_restart" || health_rc=$?
	else
		health_rc="$restart_rc"
	fi
	if [[ "$restart_rc" -eq 0 && "$health_rc" -eq 0 ]]; then
		opencode_v2_bundle_clear_deferral "$state_home"
		_opencode_v2_upgrade_info "Applied deferred OpenCode V2 service restart to load the active aidevops bundle"
	else
		opencode_v2_bundle_record_deferral "$live_pid" "restart_failed" 0 0 "$state_home"
		_opencode_v2_upgrade_warn "Deferred OpenCode V2 service restart failed (exit $restart_rc, health $health_rc); run 'opencode2 service restart' manually"
	fi
	return 0
}
