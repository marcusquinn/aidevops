#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# opencode-v2-runtime-upgrade-lib.sh — GH#42483: safely converge an installed
# isolated OpenCode V2 runtime (~/.aidevops/runtimes/opencode-v2/runtime) to
# the profile testedVersion without disrupting live sessions or databases.
#
# Sourced by setup/modules/tool-install.sh and aidevops-cli/aidevops-update-lib.sh.
# Return codes for opencode_v2_upgrade_isolated_runtime:
#   0 = upgraded to target_ver (sets OPENCODE_V2_UPGRADE_STATUS=upgraded)
#       or already current / non-isolated (OPENCODE_V2_UPGRADE_STATUS=current|skipped)
#   1 = npm install failed (OPENCODE_V2_UPGRADE_STATUS=failed)
#   2 = deferred because service/DB is busy, caller-hosted, or backup failed
#       (OPENCODE_V2_UPGRADE_STATUS=deferred)

[[ -n "${_OPENCODE_V2_RUNTIME_UPGRADE_LIB_LOADED:-}" ]] && return 0
_OPENCODE_V2_RUNTIME_UPGRADE_LIB_LOADED=1

OPENCODE_V2_UPGRADE_STATUS=""
_OV2U_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_OV2U_STATUS_SKIPPED="skipped"
_OV2U_STATUS_CURRENT="current"
_OV2U_STATUS_DEFERRED="deferred"
_OV2U_STATUS_UPGRADED="upgraded"
_OV2U_STATUS_FAILED="failed"
_OV2U_ZERO="0"
_OV2U_SEMVER_RE='^([0-9]+)\.([0-9]+)\.([0-9]+)$'
_OV2U_V2_SEMVER_RE='^2\.[0-9]+\.[0-9]+$'
_OV2U_UINT_RE='^[0-9]+$'
_OV2U_DEFERRAL_FILENAME="upgrade-deferral.json"
_OV2U_FORCE_CMD="AIDEVOPS_FORCE_OPENCODE_V2_SERVICE_RESTART=1 aidevops update"
_OV2U_DEFAULT_IDLE_GRACE_SECONDS=86400
_OV2U_DEFAULT_IDLE_QUIET_SECONDS=900
_OV2U_DEFAULT_TOAST_INTERVAL_SECONDS=86400
_OV2U_LAST_DEFERRAL_AGE=""
_OV2U_LAST_DEFERRAL_COUNT=0

_opencode_v2_upgrade_info() {
	local msg="${1:-}"
	if declare -F print_info >/dev/null 2>&1; then
		print_info "$msg"
	else
		printf '[INFO] %s\n' "$msg"
	fi
	return 0
}

_opencode_v2_upgrade_success() {
	local msg="${1:-}"
	if declare -F print_success >/dev/null 2>&1; then
		print_success "$msg"
	else
		printf '[OK] %s\n' "$msg"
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

_opencode_v2_upgrade_busy_sessions() {
	local service_pid="$1"
	local activity_dir="${OPENCODE_DB_ACTIVITY_DIR:-${HOME}/.aidevops/.agent-workspace/state/opencode-activity}"
	if [[ -z "${OPENCODE_DB_ACTIVITY_DIR:-}" && ! -d "$activity_dir" && -d "${HOME}/.aidevops/.agent-workspace/work/opencode-activity" ]]; then
		activity_dir="${HOME}/.aidevops/.agent-workspace/work/opencode-activity"
	fi
	if [[ ! -d "$activity_dir" ]] || ! command -v jq >/dev/null 2>&1; then
		printf '%s\n' "$_OV2U_ZERO"
		return 0
	fi
	local now_epoch="" max_age=900 total_busy=0 hb="" hb_pid="" hb_busy="" hb_updated=""
	now_epoch=$(date +%s)
	for hb in "$activity_dir"/*.json; do
		[[ -f "$hb" && ! -L "$hb" ]] || continue
		hb_pid=$(jq -r '.pid // empty' "$hb" 2>/dev/null) || continue
		[[ "$hb_pid" == "$service_pid" ]] || continue
		hb_updated=$(jq -r '.updated_epoch // 0' "$hb" 2>/dev/null) || hb_updated=0
		hb_busy=$(jq -r '.busy_sessions // 0' "$hb" 2>/dev/null) || hb_busy=0
		[[ "$hb_updated" =~ $_OV2U_UINT_RE && "$hb_busy" =~ $_OV2U_UINT_RE ]] || continue
		if ((now_epoch - hb_updated <= max_age && hb_busy > 0)); then
			total_busy=$((total_busy + hb_busy))
		fi
	done
	printf '%s\n' "$total_busy"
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
	if declare -F timeout_sec >/dev/null 2>&1; then
		XDG_STATE_HOME="${state_home:-${XDG_STATE_HOME:-}}" \
			XDG_DATA_HOME="${data_home:-${XDG_DATA_HOME:-}}" \
			XDG_CONFIG_HOME="${config_home:-${XDG_CONFIG_HOME:-}}" \
			timeout_sec 60 "$service_bin" service "$subcmd" >/dev/null 2>&1 || rc=$?
	else
		XDG_STATE_HOME="${state_home:-${XDG_STATE_HOME:-}}" \
			XDG_DATA_HOME="${data_home:-${XDG_DATA_HOME:-}}" \
			XDG_CONFIG_HOME="${config_home:-${XDG_CONFIG_HOME:-}}" \
			"$service_bin" service "$subcmd" >/dev/null 2>&1 || rc=$?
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
	local activity_dir="${OPENCODE_DB_ACTIVITY_DIR:-${HOME}/.aidevops/.agent-workspace/state/opencode-activity}"
	if [[ -z "${OPENCODE_DB_ACTIVITY_DIR:-}" && ! -d "$activity_dir" && -d "${HOME}/.aidevops/.agent-workspace/work/opencode-activity" ]]; then
		activity_dir="${HOME}/.aidevops/.agent-workspace/work/opencode-activity"
	fi
	[[ -d "$activity_dir" ]] || return 0
	command -v jq >/dev/null 2>&1 || return 1
	local hb="" fields="" hb_pid="" hb_busy="" hb_last="" hb_updated=""
	for hb in "$activity_dir"/*.json; do
		[[ -f "$hb" && ! -L "$hb" ]] || continue
		hb_pid=$(jq -r '.pid // empty' "$hb" 2>/dev/null) || return 1
		[[ "$hb_pid" == "$service_pid" ]] || continue
		fields=$(jq -r '[(.busy_sessions // "" | tostring), (.last_activity_epoch // "" | tostring), (.updated_epoch // "" | tostring)] | join(" ")' "$hb" 2>/dev/null) || return 1
		read -r hb_busy hb_last hb_updated <<<"$fields"
		[[ "$hb_busy" =~ $_OV2U_UINT_RE && "$hb_last" =~ $_OV2U_UINT_RE && "$hb_updated" =~ $_OV2U_UINT_RE ]] || return 1
		((hb_busy == 0)) || return 1
		((now_epoch - hb_last >= quiet_seconds)) || return 1
	done
	return 0
}

# Fail-closed verification that a running V2 service with connected TCP clients
# has zero active sessions and quiet heartbeats before allowing a post-grace
# automatic upgrade restart (GH#43199, reusing GH#43026 loopback API probe).
_opencode_v2_upgrade_verify_idle_service() {
	local service_pid="$1" service_file="$2" now_epoch="$3" quiet_seconds="$4"
	# #aidevops:trust-boundary: never restart on heartbeat absence alone;
	# require quiet heartbeats AND a positive loopback /api/session/active empty check.
	_opencode_v2_upgrade_heartbeats_quiet "$service_pid" "$now_epoch" "$quiet_seconds" || return 1
	if ! declare -F _opencode_db_v2_service_probe >/dev/null 2>&1; then
		local idle_gate_lib="${_OV2U_SCRIPT_DIR}/opencode-db-idle-gate-lib.sh"
		[[ -f "$idle_gate_lib" ]] || return 1
		# shellcheck source=./opencode-db-idle-gate-lib.sh
		# shellcheck disable=SC1091
		source "$idle_gate_lib"
	fi
	declare -F _opencode_db_v2_service_probe >/dev/null 2>&1 || return 1
	local active_out=""
	if [[ -n "${OPENCODE_V2_UPGRADE_SERVICE_PROBE_CMD:-}" ]]; then
		active_out=$(OPENCODE_DB_V2_SERVICE_PROBE_COMMAND="$OPENCODE_V2_UPGRADE_SERVICE_PROBE_CMD" \
			_opencode_db_v2_service_probe "$service_pid" "$service_file") || return 1
	else
		active_out=$(_opencode_db_v2_service_probe "$service_pid" "$service_file") || return 1
	fi
	# Any non-empty line means an active session ID or UNSAFE_ACTIVE_SESSION.
	[[ -z "${active_out//[[:space:]]/}" ]] || return 1
	return 0
}

_opencode_v2_upgrade_connected_clients_gate() {
	local service_pid="$1" service_file="$2" deferral_file="$3"
	local installed_ver="$4" target_ver="$5" connected_clients="$6" now_epoch="$7"
	local grace_s="${AIDEVOPS_OPENCODE_V2_UPGRADE_IDLE_GRACE_SECONDS:-$_OV2U_DEFAULT_IDLE_GRACE_SECONDS}"
	local quiet_s="${AIDEVOPS_OPENCODE_V2_UPGRADE_IDLE_QUIET_SECONDS:-$_OV2U_DEFAULT_IDLE_QUIET_SECONDS}"
	[[ "$grace_s" =~ $_OV2U_UINT_RE ]] || grace_s="$_OV2U_DEFAULT_IDLE_GRACE_SECONDS"
	[[ "$quiet_s" =~ $_OV2U_UINT_RE ]] || quiet_s="$_OV2U_DEFAULT_IDLE_QUIET_SECONDS"

	local existing="" first_epoch="" _cnt="" _toast="" reason="connected_clients"
	if ((grace_s > 0)) && existing=$(_opencode_v2_upgrade_read_deferral_meta "$deferral_file" "$installed_ver" "$target_ver"); then
		IFS=$'\t' read -r first_epoch _cnt _toast <<<"$existing"
		if [[ "$first_epoch" =~ $_OV2U_UINT_RE && "$first_epoch" -gt 0 ]] && ((now_epoch - first_epoch >= grace_s)); then
			if _opencode_v2_upgrade_verify_idle_service "$service_pid" "$service_file" "$now_epoch" "$quiet_s"; then
				local age_label=""
				age_label=$(_opencode_v2_upgrade_format_age "$((now_epoch - first_epoch))")
				_opencode_v2_upgrade_info "OpenCode V2 service has ${connected_clients} idle connected client(s) with 0 active sessions after ${age_label} deferral; proceeding with upgrade (${installed_ver} -> ${target_ver})"
				return 0
			fi
			reason="connected_clients_unverified_idle"
		fi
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
			local busy_sessions=0 connected_clients=0
			busy_sessions=$(_opencode_v2_upgrade_busy_sessions "$service_pid")
			if [[ "$busy_sessions" =~ $_OV2U_UINT_RE ]] && ((busy_sessions > 0)); then
				[[ -n "$deferral_file" ]] && _opencode_v2_upgrade_record_deferral "$deferral_file" "$installed_ver" "$target_ver" "busy_sessions" 0 "$now_epoch"
				OPENCODE_V2_UPGRADE_STATUS="$_OV2U_STATUS_DEFERRED"
				_opencode_v2_upgrade_warn "OpenCode V2 service has ${busy_sessions} busy session(s); deferring isolated runtime upgrade (${installed_ver} -> ${target_ver}) until idle"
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

_opencode_v2_upgrade_install_pkg() {
	local install_root="$1" target_ver="$2"
	local install_pkg="@opencode/cli@${target_ver}"
	if declare -F _setup_install_opencode_package >/dev/null 2>&1; then
		AIDEVOPS_OPENCODE_PROFILE=v2 _setup_install_opencode_package "$install_pkg"
		return $?
	fi
	if command -v npm >/dev/null 2>&1; then
		mkdir -p "$install_root" &&
			chmod 700 "${install_root%/runtime}" "$install_root" 2>/dev/null || true
		npm install --no-audit --no-fund --prefix "$install_root" "$install_pkg"
		return $?
	fi
	return 1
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
	local installed_ver="${1:-}" target_ver="${2:-}" binary_path="${3:-}"
	OPENCODE_V2_UPGRADE_STATUS="$_OV2U_STATUS_SKIPPED"
	[[ "$target_ver" =~ $_OV2U_V2_SEMVER_RE ]] || return 0

	local v2_root="${AIDEVOPS_OPENCODE_V2_ROOT:-${HOME}/.aidevops/runtimes/opencode-v2}"
	local install_root="${v2_root}/runtime"
	local state_home="${AIDEVOPS_OPENCODE_V2_STATE_HOME:-${v2_root}/state}"
	local data_home="${AIDEVOPS_OPENCODE_V2_DATA_HOME:-${v2_root}/data}"
	local config_home="${AIDEVOPS_OPENCODE_V2_CONFIG_HOME:-${v2_root}/config}"
	local db_path="${data_home}/opencode/opencode.db"
	local service_file="${state_home}/opencode/service.json"
	local deferral_file="${state_home}/opencode/${_OV2U_DEFERRAL_FILENAME}"
	local v2_bin=""
	v2_bin=$(_opencode_v2_upgrade_resolve_bin "$binary_path" "$install_root") || return 0

	if [[ -z "$installed_ver" ]]; then
		local raw_ver=""
		raw_ver=$("$v2_bin" --version 2>/dev/null || true)
		raw_ver="${raw_ver%%$'\n'*}"
		installed_ver=$(_opencode_v2_extract_semver "$raw_ver" 2>/dev/null || true)
	else
		installed_ver=$(_opencode_v2_extract_semver "$installed_ver" 2>/dev/null || true)
	fi
	[[ -n "$installed_ver" ]] || return 0
	if ! _opencode_v2_semver_lt "$installed_ver" "$target_ver"; then
		_opencode_v2_upgrade_clear_deferral "$deferral_file"
		OPENCODE_V2_UPGRADE_STATUS="$_OV2U_STATUS_CURRENT"
		return 0
	fi

	local service_running=0 service_pid=""
	if [[ -f "$service_file" ]] && command -v jq >/dev/null 2>&1; then
		service_pid=$(jq -r '.pid // empty' "$service_file" 2>/dev/null) || service_pid=""
		if [[ "$service_pid" =~ $_OV2U_UINT_RE ]] && kill -0 "$service_pid" 2>/dev/null; then
			service_running=1
		else
			service_pid=""
		fi
	fi

	local safety_rc=0
	_opencode_v2_upgrade_check_safety "$service_running" "$service_pid" "$service_file" "$db_path" "$installed_ver" "$target_ver" "$deferral_file" || safety_rc=$?
	[[ "$safety_rc" -eq 0 ]] || return "$safety_rc"

	if _opencode_v2_minor_changed "$installed_ver" "$target_ver" && [[ -f "$db_path" ]]; then
		if ! _opencode_v2_upgrade_backup_db "$db_path" "$installed_ver" "$target_ver"; then
			OPENCODE_V2_UPGRADE_STATUS="$_OV2U_STATUS_DEFERRED"
			return 2
		fi
	fi

	local default_v2_root="${HOME}/.aidevops/runtimes/opencode-v2"
	local service_bin="$v2_bin"
	if [[ "$v2_root" == "$default_v2_root" && -x "${HOME}/.local/bin/opencode2" ]]; then
		service_bin="${HOME}/.local/bin/opencode2"
	fi
	local stopped_service=0
	if [[ "$service_running" -eq 1 ]]; then
		if ! _opencode_v2_upgrade_service_cmd "$service_bin" stop "$state_home" "$data_home" "$config_home"; then
			OPENCODE_V2_UPGRADE_STATUS="$_OV2U_STATUS_DEFERRED"
			_opencode_v2_upgrade_warn "Failed to stop OpenCode V2 service before upgrade; deferring isolated runtime upgrade (${installed_ver} -> ${target_ver})"
			return 2
		fi
		stopped_service=1
		local post_stop_holders=""
		if ! post_stop_holders=$(_opencode_v2_upgrade_external_db_holders "$db_path" "") ||
			[[ ! "$post_stop_holders" =~ $_OV2U_UINT_RE ]] || ((post_stop_holders > 0)); then
			_opencode_v2_upgrade_service_cmd "$service_bin" start "$state_home" "$data_home" "$config_home" || true
			OPENCODE_V2_UPGRADE_STATUS="$_OV2U_STATUS_DEFERRED"
			_opencode_v2_upgrade_warn "OpenCode V2 database still in use after stopping service; restarted service and deferred upgrade (${installed_ver} -> ${target_ver})"
			return 2
		fi
	fi

	_opencode_v2_upgrade_info "Upgrading isolated OpenCode V2 runtime (${installed_ver} -> ${target_ver})..."
	local install_rc=0
	_opencode_v2_upgrade_install_pkg "$install_root" "$target_ver" || install_rc=$?

	if [[ "$stopped_service" -eq 1 ]]; then
		if ! _opencode_v2_upgrade_service_cmd "$service_bin" start "$state_home" "$data_home" "$config_home"; then
			_opencode_v2_upgrade_warn "OpenCode V2 service did not restart automatically; run 'opencode2 service start'"
		fi
	fi

	if [[ "$install_rc" -ne 0 ]]; then
		OPENCODE_V2_UPGRADE_STATUS="$_OV2U_STATUS_FAILED"
		_opencode_v2_upgrade_warn "Isolated OpenCode V2 upgrade to ${target_ver} failed (exit ${install_rc})"
		return 1
	fi

	local new_raw="" new_ver=""
	new_raw=$("${install_root}/node_modules/.bin/opencode2" --version 2>/dev/null || true)
	new_raw="${new_raw%%$'\n'*}"
	new_ver=$(_opencode_v2_extract_semver "$new_raw" 2>/dev/null || printf '%s' "$target_ver")
	_opencode_v2_upgrade_clear_deferral "$deferral_file"
	OPENCODE_V2_UPGRADE_STATUS="$_OV2U_STATUS_UPGRADED"
	_opencode_v2_upgrade_success "Upgraded isolated OpenCode V2 runtime: ${installed_ver} -> ${new_ver}"
	return 0
}
