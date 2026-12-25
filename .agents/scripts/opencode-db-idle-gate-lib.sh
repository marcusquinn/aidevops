#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# opencode-db-idle-gate-lib.sh — GH#35517 idle gate for archiving a DB that
# OpenCode holds open. `lsof` proves only that a process holds the DB; the
# opencode-aidevops plugin heartbeat (db-activity-heartbeat.mjs) proves whether
# that process has a busy session and when it last did work.
#
# The gate passes only when every holder is an `opencode` process whose
# heartbeat files all report zero busy sessions for the configured quiet
# period, and (where measurable) the user has not touched keyboard/mouse
# recently. Missing, unreadable or foreign evidence always defers.
#
# Environment:
#   OPENCODE_DB_ACTIVITY_DIR                 heartbeat directory
#   OPENCODE_DB_ARCHIVE_IDLE_SECONDS         holder quiet period (default 900)
#   OPENCODE_DB_ARCHIVE_USER_IDLE_SECONDS    user input quiet period (default 1800; 0 disables)
#   OPENCODE_DB_USER_IDLE_COMMAND            override user-idle probe (prints seconds)
#   OPENCODE_DB_PS_COMMAND                   override `ps` (fixtures)
#   OPENCODE_V2_SERVICE_FILE                 override V2 service.json path
#   OPENCODE_DB_V2_SERVICE_TIMEOUT_SECONDS   loopback V2 API probe timeout (default 2)
#   OPENCODE_DB_V2_SERVICE_PROBE_COMMAND     override V2 service active-session probe (fixtures)

[[ -n "${_OPENCODE_DB_IDLE_GATE_LOADED:-}" ]] && return 0
_OPENCODE_DB_IDLE_GATE_LOADED=1

OPENCODE_DB_IDLE_GATE_REASON=""
OPENCODE_DB_IDLE_GATE_SESSIONS=""
OPENCODE_DB_IDLE_GATE_HOLDERS=0

opencode_db_activity_dir() {
	printf '%s' "${OPENCODE_DB_ACTIVITY_DIR:-${HOME:-}/.aidevops/.agent-workspace/state/opencode-activity}"
	return 0
}

# Print seconds since last user input, or nothing when unmeasurable
# (headless hosts, SSH-only Linux). Callers treat "nothing" as not required.
opencode_db_user_idle_seconds() {
	local idle_ns=""
	local idle_ms=""

	if [[ -n "${OPENCODE_DB_USER_IDLE_COMMAND:-}" ]]; then
		"$OPENCODE_DB_USER_IDLE_COMMAND" 2>/dev/null || true
		return 0
	fi
	if [[ "$(uname -s)" == "Darwin" ]] && command -v ioreg >/dev/null 2>&1; then
		idle_ns=$(ioreg -c IOHIDSystem 2>/dev/null | awk '/HIDIdleTime/ {gsub(/[^0-9]/, "", $NF); print $NF; exit}')
		if [[ "$idle_ns" =~ ^[0-9]+$ ]]; then
			printf '%s' "$((idle_ns / 1000000000))"
		fi
		return 0
	fi
	if [[ -n "${DISPLAY:-}" ]] && command -v xprintidle >/dev/null 2>&1; then
		idle_ms=$(xprintidle 2>/dev/null || true)
		if [[ "$idle_ms" =~ ^[0-9]+$ ]]; then
			printf '%s' "$((idle_ms / 1000))"
		fi
	fi
	return 0
}

_opencode_db_idle_gate_defer() {
	local reason="$1"
	OPENCODE_DB_IDLE_GATE_REASON="$reason"
	return 2
}

_opencode_db_holder_is_opencode() {
	local pid="$1"
	local comm=""
	comm=$("${OPENCODE_DB_PS_COMMAND:-ps}" -o comm= -p "$pid" 2>/dev/null || true)
	comm="${comm##*/}"
	comm="${comm//[[:space:]]/}"
	case "$comm" in
	opencode | .opencode | opencode-cli | .opencode-cli | opencode2 | .opencode2 | opencode.exe | .opencode.exe)
		return 0
		;;
	esac
	return 1
}

# Print the epoch a PID started, from portable `ps -o etime=`
# ([[dd-]hh:]mm:ss on macOS and Linux); nothing when unknown.
_opencode_db_holder_start_epoch() {
	local pid="$1"
	local now="$2"
	local etime=""
	local days=0
	local rest=""
	local h=0
	local m=0
	local s=0

	etime=$("${OPENCODE_DB_PS_COMMAND:-ps}" -o etime= -p "$pid" 2>/dev/null || true)
	etime="${etime//[[:space:]]/}"
	[[ "$etime" =~ ^([0-9]+-)?([0-9]+:){1,2}[0-9]+$ ]] || return 0
	if [[ "$etime" == *-* ]]; then
		days="${etime%%-*}"
		rest="${etime#*-}"
	else
		rest="$etime"
	fi
	IFS=: read -r h m s <<<"$rest"
	if [[ -z "$s" ]]; then
		s="$m"
		m="$h"
		h=0
	fi
	printf '%s' "$((now - (10#$days * 86400 + 10#$h * 3600 + 10#$m * 60 + 10#$s)))"
	return 0
}

# Resolve the OpenCode V2 service.json file matching holder PID, refusing symlinks.
_opencode_db_v2_service_file_for_pid() {
	local db="$1"
	local pid="$2"
	local candidate="" svc_pid="" v2_root="" state_home=""

	if [[ -n "${OPENCODE_V2_SERVICE_FILE:-}" ]]; then
		candidate="$OPENCODE_V2_SERVICE_FILE"
	else
		if [[ "$db" == */data/opencode/opencode.db ]]; then
			candidate="${db%/data/opencode/opencode.db}/state/opencode/service.json"
		fi
		if [[ -z "$candidate" || (! -f "$candidate" && ! -L "$candidate") ]]; then
			if [[ -n "${AIDEVOPS_OPENCODE_V2_STATE_HOME:-}" ]]; then
				state_home="$AIDEVOPS_OPENCODE_V2_STATE_HOME"
			else
				v2_root="${AIDEVOPS_OPENCODE_V2_ROOT:-${HOME:-}/.aidevops/runtimes/opencode-v2}"
				state_home="${v2_root}/state"
			fi
			candidate="${state_home}/opencode/service.json"
		fi
	fi
	# #aidevops:trust-boundary: refuse symlinked service.json files.
	[[ -f "$candidate" && ! -L "$candidate" ]] || return 1
	svc_pid=$(jq -r '.pid // empty' "$candidate" 2>/dev/null || true)
	[[ "$svc_pid" == "$pid" ]] || return 1
	printf '%s' "$candidate"
	return 0
}

# Query the authenticated loopback V2 service for active sessions (GH#43026).
# Reads service.json directly in Python so the Basic Auth password never appears
# in process argv or logs. Verifies /api/info .pid == holder PID before reading
# /api/session/active; fails closed (non-zero) on any mismatch or error.
_opencode_db_v2_service_probe() {
	local pid="$1"
	local service_file="$2"
	local timeout_s="${OPENCODE_DB_V2_SERVICE_TIMEOUT_SECONDS:-2}"

	if [[ -n "${OPENCODE_DB_V2_SERVICE_PROBE_COMMAND:-}" ]]; then
		"$OPENCODE_DB_V2_SERVICE_PROBE_COMMAND" "$pid" "$service_file" 2>/dev/null
		return $?
	fi
	[[ "$timeout_s" =~ ^[1-9][0-9]*$ ]] || timeout_s=2
	command -v python3 >/dev/null 2>&1 || return 1
	python3 - "$pid" "$service_file" "$timeout_s" 2>/dev/null <<'PY'
import base64
import json
import os
import re
import sys
import urllib.parse
import urllib.request

expected_pid = int(sys.argv[1])
svc_path = sys.argv[2]
timeout_s = float(sys.argv[3])
encoding = "utf-8"
if os.path.islink(svc_path):
    sys.exit(1)
with open(svc_path, "r", encoding=encoding) as fh:
    svc = json.load(fh)
if not isinstance(svc, dict) or type(svc.get("pid")) is not int or svc.get("pid") != expected_pid:
    sys.exit(1)
url = svc.get("url")
password = svc.get("password")
if not isinstance(url, str) or not isinstance(password, str) or not password:
    sys.exit(1)
parsed = urllib.parse.urlparse(url)
host = (parsed.hostname or "").lower()
if parsed.scheme != "http" or parsed.port is None:
    sys.exit(1)
if host in ("127.0.0.1", "localhost", "0.0.0.0"):
    loopback = f"http://127.0.0.1:{parsed.port}"
elif host in ("::1", "::"):
    loopback = f"http://[::1]:{parsed.port}"
else:
    sys.exit(1)
token = base64.b64encode(("opencode:" + password).encode(encoding)).decode("ascii")
headers = {"Authorization": "Basic " + token}
opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))

def get_json(path):
    req = urllib.request.Request(loopback + path, headers=headers)
    with opener.open(req, timeout=timeout_s) as resp:
        if resp.status != 200:
            sys.exit(1)
        return json.loads(resp.read().decode(encoding))

info = get_json("/api/info")
if not isinstance(info, dict) or type(info.get("pid")) is not int or info.get("pid") != expected_pid:
    sys.exit(1)
active = get_json("/api/session/active")
if not isinstance(active, dict) or not isinstance(active.get("data"), dict):
    sys.exit(1)
safe_re = re.compile(r"^[A-Za-z0-9_-]{1,128}$")
for sid in sorted(active["data"].keys()):
    if not isinstance(sid, str) or not safe_re.match(sid):
        print("UNSAFE_ACTIVE_SESSION")
        sys.exit(0)
    print(sid)
PY
	return $?
}

_opencode_db_v2_service_sessions_check() {
	local pid="$1"
	local service_file="$2"
	local active_out="" sid="" active_count=0

	if ! active_out=$(_opencode_db_v2_service_probe "$pid" "$service_file"); then
		_opencode_db_idle_gate_defer "holder PID ${pid} V2 service API probe unavailable"
		return 2
	fi
	while IFS= read -r sid; do
		[[ -n "$sid" ]] || continue
		if [[ "$sid" == "UNSAFE_ACTIVE_SESSION" || ! "$sid" =~ ^[A-Za-z0-9_-]{1,128}$ ]]; then
			_opencode_db_idle_gate_defer "holder PID ${pid} has active session with unparseable ID"
			return 2
		fi
		active_count=$((active_count + 1))
		if ! grep -qxF -- "$sid" <<<"$OPENCODE_DB_IDLE_GATE_SESSIONS"; then
			OPENCODE_DB_IDLE_GATE_SESSIONS="${OPENCODE_DB_IDLE_GATE_SESSIONS}${OPENCODE_DB_IDLE_GATE_SESSIONS:+$'\n'}${sid}"
		fi
	done <<<"$active_out"
	if ((active_count > 0)) && [[ "${OPENCODE_DB_ARCHIVE_PER_SESSION_GATE:-1}" != 1 ]]; then
		_opencode_db_idle_gate_defer "holder PID ${pid} has ${active_count} busy session(s)"
		return 2
	fi
	return 0
}

# Check every heartbeat file for one holder PID; append its session IDs.
# Files written before the process started belong to an earlier process that
# reused the PID and are ignored, so a plugin-less OpenCode never inherits them.
# For the resident OpenCode V2 service (`serve --service`), plugins are
# location-scoped so an idle service with no open workspace has zero heartbeat
# files; fall back to (and cross-check against) the authenticated loopback
# /api/session/active endpoint verified by /api/info PID equality (GH#43026).
_opencode_db_holder_heartbeats_idle() {
	local pid="$1"
	local dir="$2"
	local now="$3"
	local quiet_seconds="$4"
	local db="${5:-}"
	local file=""
	local found=0
	local fields=""
	local hb_pid=""
	local busy=""
	local bg_jobs=""
	local last=""
	local updated=""
	local complete="1"
	local sessions=""
	local started=""
	local service_file=""

	started=$(_opencode_db_holder_start_epoch "$pid" "$now")
	if [[ ! "$started" =~ ^[0-9]+$ ]]; then
		_opencode_db_idle_gate_defer "holder PID ${pid} start time is unknown"
		return 2
	fi
	for file in "$dir/${pid}"-*.json; do
		[[ -f "$file" ]] || continue
		fields=$(jq -r '[(.pid // "" | tostring), (.busy_sessions // "" | tostring), (.background_jobs // 0 | tostring), (.last_activity_epoch // "" | tostring), (.updated_epoch // "" | tostring), (if .sessions_complete == false then "0" else "1" end)] | join(" ")' "$file" 2>/dev/null || true)
		read -r hb_pid busy bg_jobs last updated complete <<<"$fields"
		if [[ "$hb_pid" != "$pid" || ! "$busy" =~ ^[0-9]+$ || ! "$bg_jobs" =~ ^[0-9]+$ || ! "$last" =~ ^[0-9]+$ || ! "$updated" =~ ^[0-9]+$ ]]; then
			_opencode_db_idle_gate_defer "holder PID ${pid} heartbeat is unreadable"
			return 2
		fi
		# 2s tolerance: etime and epoch seconds round independently.
		((updated + 2 >= started)) || continue
		found=1
		sessions=$(jq -r '.sessions[]? | strings | select(test("^[A-Za-z0-9_-]{1,128}$"))' "$file" 2>/dev/null || true)
		# GH#37656: a busy or recently active holder only blocks archiving of
		# the sessions it owns. When its heartbeat names them, the caller
		# excludes them, so the holder need not defer the whole archive.
		if ((busy > 0 || bg_jobs > 0 || now - last < quiet_seconds)) &&
			! { [[ "${OPENCODE_DB_ARCHIVE_PER_SESSION_GATE:-1}" == 1 ]] && [[ -n "$sessions" && "$complete" == 1 ]]; }; then
			if ((busy > 0)); then
				_opencode_db_idle_gate_defer "holder PID ${pid} has ${busy} busy session(s)"
			elif ((bg_jobs > 0)); then
				_opencode_db_idle_gate_defer "holder PID ${pid} has ${bg_jobs} background job(s)"
			else
				_opencode_db_idle_gate_defer "holder PID ${pid} was active $((now - last))s ago (need ${quiet_seconds}s)"
			fi
			return 2
		fi
		if [[ -n "$sessions" ]]; then
			OPENCODE_DB_IDLE_GATE_SESSIONS="${OPENCODE_DB_IDLE_GATE_SESSIONS}${OPENCODE_DB_IDLE_GATE_SESSIONS:+$'\n'}${sessions}"
		fi
	done
	if [[ -n "$db" ]] && service_file=$(_opencode_db_v2_service_file_for_pid "$db" "$pid"); then
		_opencode_db_v2_service_sessions_check "$pid" "$service_file" || return 2
		return 0
	fi
	if ((found == 0)); then
		_opencode_db_idle_gate_defer "holder PID ${pid} has no activity heartbeat"
		return 2
	fi
	return 0
}

# opencode_db_idle_gate <db> [holder_command]
# Return 0 when the DB has no holders or every holder is an idle OpenCode
# process; 2 otherwise. Sets OPENCODE_DB_IDLE_GATE_REASON, _SESSIONS (IDs the
# holders have open; never archive these) and _HOLDERS.
opencode_db_idle_gate() {
	local db="$1"
	local holder_command="${2:-lsof}"
	local quiet_seconds="${OPENCODE_DB_ARCHIVE_IDLE_SECONDS:-900}"
	local user_quiet_seconds="${OPENCODE_DB_ARCHIVE_USER_IDLE_SECONDS:-1800}"
	local pids=""
	local pid=""
	local now=""
	local dir=""
	local user_idle=""

	OPENCODE_DB_IDLE_GATE_REASON=""
	OPENCODE_DB_IDLE_GATE_SESSIONS=""
	OPENCODE_DB_IDLE_GATE_HOLDERS=0
	if [[ ! "$quiet_seconds" =~ ^[0-9]+$ || ! "$user_quiet_seconds" =~ ^[0-9]+$ ]]; then
		_opencode_db_idle_gate_defer "idle gate thresholds are not non-negative integers"
		return 2
	fi
	if ! command -v "$holder_command" >/dev/null 2>&1; then
		_opencode_db_idle_gate_defer "holder state is unavailable"
		return 2
	fi
	pids=$("$holder_command" -t "$db" 2>/dev/null | awk 'NF' | sort -u || true)
	[[ -n "$pids" ]] || return 0
	OPENCODE_DB_IDLE_GATE_HOLDERS=$(printf '%s\n' "$pids" | wc -l | tr -d ' ')
	if ! command -v jq >/dev/null 2>&1; then
		_opencode_db_idle_gate_defer "jq is required to read activity heartbeats"
		return 2
	fi
	if ((user_quiet_seconds > 0)); then
		user_idle=$(opencode_db_user_idle_seconds)
		if [[ "$user_idle" =~ ^[0-9]+$ ]] && ((user_idle < user_quiet_seconds)); then
			_opencode_db_idle_gate_defer "user input ${user_idle}s ago (need ${user_quiet_seconds}s)"
			return 2
		fi
	fi
	dir=$(opencode_db_activity_dir)
	now=$(date +%s)
	while IFS= read -r pid; do
		if [[ ! "$pid" =~ ^[0-9]+$ ]]; then
			_opencode_db_idle_gate_defer "holder state is unreadable"
			return 2
		fi
		if ! _opencode_db_holder_is_opencode "$pid"; then
			_opencode_db_idle_gate_defer "holder PID ${pid} is not an OpenCode process"
			return 2
		fi
		_opencode_db_holder_heartbeats_idle "$pid" "$dir" "$now" "$quiet_seconds" "$db" || return 2
	done <<<"$pids"
	return 0
}
