#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
#
# restart-safety-helper.sh — Fail-closed host/service restart safety (GH#43690).
#
# Provides:
#   1. Restart holds (`aidevops restart-hold set|clear|list|check`):
#      Owner-only (0700/0600, symlink-refusing) hold files with reason,
#      owner_session, PID, process_start_token and bounded TTL. Dead or
#      PID-reused holders are reported as stale and never block forever.
#   2. Read-only host restart preflight (`aidevops restart-check`):
#      Aggregates active holds, session-bus busy/background-job sessions,
#      OpenCode V2 service heartbeats/API/PTY descendants, live headless
#      workers, and imminent scheduled automations. Fails closed (non-zero)
#      when any blocker or unverifiable/unknown state exists.
#   3. Optional guarded command runner (`aidevops restart-guard -- <cmd...>`):
#      Re-runs `restart-check` immediately before executing the command.
#   4. Sourceable shell primitives shared with the existing restart paths:
#      opencode-v2-runtime-upgrade-lib.sh, setup/modules/agent-deploy.sh,
#      and opencode-session-restart-helper.sh.
#
# Exit codes for `check` / `guard`:
#   0 = safe to restart
#   1 = usage or internal error
#   2 = unsafe to restart (active blocker found)
#   3 = unknown / unverifiable state (fail-closed)

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
	set -euo pipefail
	umask 077
else
	[[ -n "${_RESTART_SAFETY_HELPER_LOADED:-}" ]] && return 0
	_RESTART_SAFETY_HELPER_LOADED=1
fi

_RS_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_RS_UINT_RE='^[0-9]+$'
_RS_POS_INT_RE='^[1-9][0-9]*$'
_RS_HOLD_ID_RE='^[A-Za-z0-9._-]{1,96}$'
_RS_SESSION_ID_RE='^[A-Za-z0-9_-]{1,128}$'
_RS_DEFAULT_HOLD_TTL=3600
_RS_DEFAULT_HOLD_MAX_TTL=86400
_RS_HARD_HOLD_MAX_TTL=604800
_RS_DEFAULT_HEARTBEAT_MAX_AGE=900
_RS_DEFAULT_AUTOMATION_WINDOW=15
_RS_SEP=$'\x1f'
_RS_ST_ACTIVE="active"
_RS_ST_STALE="stale"
_RS_ST_EXPIRED="expired"
_RS_ST_UNREADABLE="unreadable"
_RS_ST_IDLE="idle"
_RS_ST_BUSY="busy"
_RS_CAT_BG_JOB="background_job"
_RS_CAT_BG_PROC="background_process"
_RS_CAT_BUSY="busy_session"
_RS_CAT_HB_UNK="heartbeat_unknown"
_RS_CAT_PROC_UNK="process_scan_unknown"
_RS_CAT_BUS_UNK="session_bus_unknown"
_RS_CAT_V2_UNK="v2_service_unknown"
_RS_CAT_WORKERS_UNK="workers_unknown"
_RS_CAT_AUTO_UNK="automations_unknown"
_RS_RUN_ARG=" run "
_RS_JQ_JOIN_CLEAN='map(tostring | gsub("[" + $sep + "\r\n]"; " ")) | join($sep)'

RESTART_SAFETY_HOLD_REASON=""
RESTART_SAFETY_HOLD_COUNT=0
RESTART_SAFETY_HB_STATE=""
RESTART_SAFETY_HB_BUSY=0
RESTART_SAFETY_HB_BG_JOBS=0
RESTART_SAFETY_HB_LAST_ACTIVITY=0
RESTART_SAFETY_HB_REASON=""

# -----------------------------------------------------------------------------
# Path & runtime helpers
# -----------------------------------------------------------------------------

_rs_now_epoch() {
	if [[ -n "${AIDEVOPS_RESTART_SAFETY_NOW_EPOCH:-}" && "${AIDEVOPS_RESTART_SAFETY_NOW_EPOCH}" =~ $_RS_UINT_RE ]]; then
		printf '%s\n' "$AIDEVOPS_RESTART_SAFETY_NOW_EPOCH"
		return 0
	fi
	if [[ -n "${OPENCODE_V2_UPGRADE_NOW_EPOCH:-}" && "${OPENCODE_V2_UPGRADE_NOW_EPOCH}" =~ $_RS_UINT_RE ]]; then
		printf '%s\n' "$OPENCODE_V2_UPGRADE_NOW_EPOCH"
		return 0
	fi
	date +%s
	return 0
}

_rs_ps_bin() {
	printf '%s\n' "${AIDEVOPS_RESTART_SAFETY_PS:-ps}"
	return 0
}

_rs_holds_dir() {
	printf '%s\n' "${AIDEVOPS_RESTART_HOLDS_DIR:-${HOME}/.aidevops/.agent-workspace/state/restart-holds}"
	return 0
}

_rs_activity_dir() {
	local dir="${OPENCODE_DB_ACTIVITY_DIR:-${HOME}/.aidevops/.agent-workspace/state/opencode-activity}"
	if [[ -z "${OPENCODE_DB_ACTIVITY_DIR:-}" && ! -d "$dir" && ! -L "$dir" && -d "${HOME}/.aidevops/.agent-workspace/work/opencode-activity" ]]; then
		dir="${HOME}/.aidevops/.agent-workspace/work/opencode-activity"
	fi
	printf '%s\n' "$dir"
	return 0
}

_rs_presence_dir() {
	printf '%s/presence\n' "${AIDEVOPS_SESSION_BUS_DIR:-${HOME}/.aidevops/.agent-workspace/state/session-bus}"
	return 0
}

_rs_v2_state_home() {
	local v2_root="${AIDEVOPS_OPENCODE_V2_ROOT:-${HOME}/.aidevops/runtimes/opencode-v2}"
	printf '%s\n' "${AIDEVOPS_OPENCODE_V2_STATE_HOME:-${v2_root}/state}"
	return 0
}

_rs_ledger_file() {
	printf '%s/dispatch-ledger.jsonl\n' "${AIDEVOPS_DISPATCH_LEDGER_DIR:-${HOME}/.aidevops/.agent-workspace/tmp}"
	return 0
}

_rs_deferred_jobs_dir() {
	printf '%s/jobs\n' "${AIDEVOPS_DEFERRED_JOB_DIR:-${HOME}/.aidevops/.agent-workspace/scheduled}"
	return 0
}

_rs_current_session_id() {
	local sid="${OPENCODE_SESSION_ID:-${AIDEVOPS_SESSION_ID:-${ANTIGRAVITY_SESSION_ID:-}}}"
	if [[ "$sid" =~ $_RS_SESSION_ID_RE ]]; then
		printf '%s\n' "$sid"
	fi
	return 0
}

_rs_sanitize_reason() {
	local raw="$1"
	local cleaned=""
	cleaned=$(printf '%s' "$raw" | tr '\r\n\t' '   ' | tr -cd '[:print:]' | sed 's/  */ /g; s/^ //; s/ $//')
	printf '%s' "${cleaned:0:240}"
	return 0
}

_rs_parse_duration() {
	local spec="$1"
	local max_ttl="${AIDEVOPS_RESTART_HOLD_MAX_TTL:-$_RS_DEFAULT_HOLD_MAX_TTL}"
	[[ "$max_ttl" =~ $_RS_POS_INT_RE ]] || max_ttl="$_RS_DEFAULT_HOLD_MAX_TTL"
	((max_ttl <= _RS_HARD_HOLD_MAX_TTL)) || max_ttl="$_RS_HARD_HOLD_MAX_TTL"
	local num="" unit="s" mult=1 seconds=0
	if [[ "$spec" =~ ^([1-9][0-9]*)(s|m|h|d)?$ ]]; then
		num="${BASH_REMATCH[1]}"
		unit="${BASH_REMATCH[2]:-s}"
	else
		return 1
	fi
	[[ "${#num}" -le 9 ]] || return 1
	case "$unit" in
	s) mult=1 ;;
	m) mult=60 ;;
	h) mult=3600 ;;
	d) mult=86400 ;;
	*) return 1 ;;
	esac
	seconds=$((10#$num * mult))
	((seconds >= 1 && seconds <= max_ttl)) || return 1
	printf '%s\n' "$seconds"
	return 0
}

# Return codes: 0 = alive (non-zombie), 1 = confirmed dead/zombie, 2 = unverifiable.
_rs_pid_alive() {
	local pid="$1"
	local ps_bin="" stat="" ps_rc=0 diagnostic=""
	[[ "$pid" =~ $_RS_POS_INT_RE ]] || return 2
	ps_bin=$(_rs_ps_bin)
	stat=$(LC_ALL=C "$ps_bin" -o stat= -p "$pid" 2>/dev/null) || ps_rc=$?
	stat="${stat//[[:space:]]/}"
	if ((ps_rc != 0)) || [[ -z "$stat" ]]; then
		# A denied signal probe (EPERM) is not evidence of process exit.
		if ! diagnostic=$(LC_ALL=C kill -0 "$pid" 2>&1); then
			[[ "$diagnostic" == *" No such process" ]] && return 1
		fi
		return 2
	fi
	[[ "$stat" != Z* ]] || return 1
	return 0
}

_rs_pid_start_token() {
	local pid="$1"
	local ps_bin="" lstart=""
	[[ "$pid" =~ $_RS_POS_INT_RE ]] || return 0
	ps_bin=$(_rs_ps_bin)
	lstart=$(LC_ALL=C TZ=UTC "$ps_bin" -o lstart= -p "$pid" 2>/dev/null || true)
	lstart=$(printf '%s' "$lstart" | tr -s '[:space:]' ' ')
	lstart="${lstart# }"
	lstart="${lstart% }"
	[[ -z "$lstart" ]] || printf 'ps:%s' "$lstart"
	return 0
}

# The dispatch ledger stores Linux ticks or raw lstart, not heartbeat tokens.
# Load its producer only in the command substitution, away from sourcing callers.
_rs_ledger_start_token() {
	local pid="$1"
	if ! declare -F _process_start_token >/dev/null; then
		# shellcheck source=./shared-constants.sh
		source "${_RS_SCRIPT_DIR}/shared-constants.sh" || return 1
	fi
	_process_start_token "$pid" || return 1
	return 0
}

_rs_is_self_or_ancestor() {
	local target_pid="$1"
	local current_pid="$$" depth=0 ps_bin=""
	ps_bin=$(_rs_ps_bin)
	while [[ "$current_pid" =~ $_RS_POS_INT_RE && "$current_pid" -gt 1 && "$depth" -lt 64 ]]; do
		[[ "$current_pid" == "$target_pid" ]] && return 0
		current_pid=$(LC_ALL=C "$ps_bin" -o ppid= -p "$current_pid" 2>/dev/null | tr -d '[:space:]' || true)
		depth=$((depth + 1))
	done
	return 1
}

# -----------------------------------------------------------------------------
# Portable process-tree descendant inspection (macOS BSD ps & Linux procps)
# -----------------------------------------------------------------------------

# Print one tab-separated safe line per live background job descendant of
# <root_pid> (and optional <pty_runtime_dir>):
#   <pid>\t<ppid>\t<kind>\t<label>
# Returns 0 on clean scan (empty output = 0 jobs), 1 if ps scan failed.
restart_safety_pid_background_jobs() {
	local root_pid="$1"
	local pty_runtime_dir="${2:-}"
	[[ "$root_pid" =~ $_RS_POS_INT_RE ]] || return 1
	local ps_bin="" snapshot=""
	ps_bin=$(_rs_ps_bin)
	if ! snapshot=$(LC_ALL=C "$ps_bin" -axo pid=,ppid=,stat=,args= 2>/dev/null); then
		return 1
	fi
	printf '%s\n' "$snapshot" | awk \
		-v root="$root_pid" \
		-v self_pid="$$" \
		-v pty_dir="$pty_runtime_dir" '
		function is_idle_sidecar(args, label) {
			if (label ~ /^(ps|awk|gawk|mawk|gopls|rust-analyzer|clangd|zls|jdtls|sourcekit-lsp|based?pyright)$/) return 1
			if (label ~ /-language-server$/ || label ~ /^based?pyright/) return 1
			if (args ~ /(^|[\/ \t])(mcp-server|@modelcontextprotocol|context7-mcp)/) return 1
			return 0
		}
		function safe_label(args,   tok, base) {
			tok = args
			sub(/^[ \t]+/, "", tok)
			sub(/[ \t].*$/, "", tok)
			base = tok
			sub(/^.*\//, "", base)
			gsub(/[^A-Za-z0-9._-]/, "", base)
			if (base == "") base = "process"
			return substr(base, 1, 48)
		}
		{
			if ($1 !~ /^[0-9]+$/ || $2 !~ /^[0-9]+$/ || $3 == "") next
			if (substr($3, 1, 1) == "Z") next
			p = $1 + 0
			pp = $2 + 0
			line = $0
			sub(/^[ \t]*[0-9]+[ \t]+[0-9]+[ \t]+[^ \t]+[ \t]*/, "", line)
			pid_seen[p] = 1
			ppid[p] = pp
			args_of[p] = line
			order[++n] = p
		}
		END {
			# Mark self and ancestors of our inspection shell so we never match our own ps pipe.
			cur = self_pid + 0
			for (d = 0; d < 64 && cur > 1; d++) {
				skip_self[cur] = 1
				if (!(cur in ppid)) break
				cur = ppid[cur]
			}
			# Collect descendants of root.
			desc[root + 0] = 1
			changed = 1
			while (changed) {
				changed = 0
				for (i = 1; i <= n; i++) {
					p = order[i]
					if (!desc[p] && desc[ppid[p]]) {
						desc[p] = 1
						changed = 1
					}
				}
			}
			# Identify opencode-pty daemons owned by root or matching pty_runtime_dir.
			for (i = 1; i <= n; i++) {
				p = order[i]
				a = args_of[p]
				if (a ~ /(^|[\/ \t])opencode-pty([ \t]|$)/ && a ~ /[ \t]daemon([ \t]|$)/) {
					if (desc[p] || (pty_dir != "" && index(a, pty_dir) > 0)) {
						pty_daemon[p] = 1
					}
				}
			}
			for (i = 1; i <= n; i++) {
				p = order[i]
				if (p == root + 0 || skip_self[p] || pty_daemon[p]) continue
				if (pty_daemon[ppid[p]]) {
					printf "%d\t%d\tpty_child\t%s\n", p, ppid[p], safe_label(args_of[p])
					continue
				}
				if (ppid[p] == root + 0) {
					lbl = safe_label(args_of[p])
					if (!is_idle_sidecar(args_of[p], lbl)) {
						printf "%d\t%d\tchild_process\t%s\n", p, ppid[p], lbl
					}
				}
			}
		}
	'
	return 0
}

# -----------------------------------------------------------------------------
# Fail-closed heartbeat inspection
# -----------------------------------------------------------------------------

# Evaluate one heartbeat JSON file against <pid>.
# Return codes: 0 = matched (updates _RS_HB_* accumulators), 1 = unrelated/skip, 2 = unknown/fatal.
_rs_inspect_single_heartbeat_file() {
	local hb="$1" pid="$2" now_epoch="$3" max_age="$4" quiet_seconds="$5" live_token="$6"
	local hb_base="${hb##*/}"
	if [[ -L "$hb" ]]; then
		if [[ "$hb_base" == "${pid}-"* ]]; then
			RESTART_SAFETY_HB_REASON="heartbeat file for PID ${pid} is a symlink"
			return 2
		fi
		return 1
	fi
	[[ -f "$hb" ]] || return 1
	local fields="" hb_pid="" hb_busy="" hb_bg="" hb_last="" hb_updated="" hb_tok=""
	if ! fields=$(jq -r --arg sep "$_RS_SEP" "[(.pid // \"\" | tostring), (.busy_sessions // \"\" | tostring), (.background_jobs // 0 | tostring), (.last_activity_epoch // \"\" | tostring), (.updated_epoch // \"\" | tostring), (.process_start_token // \"\")] | ${_RS_JQ_JOIN_CLEAN}" "$hb" 2>/dev/null); then
		if [[ "$hb_base" == "${pid}-"* ]]; then
			RESTART_SAFETY_HB_REASON="heartbeat file for PID ${pid} is unreadable"
			return 2
		fi
		return 1
	fi
	IFS="$_RS_SEP" read -r hb_pid hb_busy hb_bg hb_last hb_updated hb_tok <<<"$fields"
	if [[ "$hb_pid" != "$pid" ]]; then
		if [[ "$hb_base" == "${pid}-"* ]]; then
			RESTART_SAFETY_HB_REASON="heartbeat file for PID ${pid} has mismatched or missing pid"
			return 2
		fi
		return 1
	fi
	# Heartbeats use process-liveness.mjs, unlike UTC ps-based restart holds.
	if [[ "$hb_tok" =~ $_RS_UINT_RE && "$pid" =~ $_RS_POS_INT_RE ]]; then
		# Field 22 is the twentieth field after the final ')' of comm.
		live_token=$(awk '{sub(/^.*\) /, ""); print $20}' "/proc/$pid/stat" 2>/dev/null || true)
	elif [[ "$hb_tok" == ps:* && "$hb_tok" != "$live_token" ]]; then
		live_token=$(LC_ALL=C "$(_rs_ps_bin)" -o lstart= -p "$pid" 2>/dev/null | awk '{$1=$1; print "ps:" $0}' || true)
	fi
	if [[ -n "$hb_tok" && "$hb_tok" != "$live_token" ]]; then
		return 1
	fi
	if [[ ! "$hb_busy" =~ $_RS_UINT_RE || ! "$hb_bg" =~ $_RS_UINT_RE || ! "$hb_updated" =~ $_RS_UINT_RE ]]; then
		RESTART_SAFETY_HB_REASON="heartbeat file for PID ${pid} has invalid counters"
		return 2
	fi
	local age=$((now_epoch >= hb_updated ? now_epoch - hb_updated : 0))
	if ((age > max_age)); then
		RESTART_SAFETY_HB_REASON="heartbeat for PID ${pid} is stale (${age}s old > ${max_age}s)"
		return 2
	fi
	if ((quiet_seconds > 0)) && [[ ! "$hb_last" =~ $_RS_UINT_RE ]]; then
		RESTART_SAFETY_HB_REASON="heartbeat for PID ${pid} is missing last_activity_epoch"
		return 2
	fi
	_RS_HB_FOUND=$((_RS_HB_FOUND + 1))
	_RS_HB_TOTAL_BUSY=$((_RS_HB_TOTAL_BUSY + hb_busy))
	_RS_HB_TOTAL_BG=$((_RS_HB_TOTAL_BG + hb_bg))
	if [[ "$hb_last" =~ $_RS_UINT_RE ]] && ((hb_last > _RS_HB_MAX_LAST)); then
		_RS_HB_MAX_LAST="$hb_last"
	fi
	return 0
}

# Inspect activity heartbeats for <pid>.
# Return codes: 0 = verified idle, 1 = busy/background_jobs/recent, 2 = unknown.
restart_safety_heartbeat_inspect() {
	local pid="$1"
	local now_epoch="${2:-}"
	local max_age="${3:-${AIDEVOPS_RESTART_HEARTBEAT_MAX_AGE:-$_RS_DEFAULT_HEARTBEAT_MAX_AGE}}"
	local quiet_seconds="${4:-0}"

	RESTART_SAFETY_HB_STATE="unknown"
	RESTART_SAFETY_HB_BUSY=0
	RESTART_SAFETY_HB_BG_JOBS=0
	RESTART_SAFETY_HB_LAST_ACTIVITY=0
	RESTART_SAFETY_HB_REASON=""

	[[ -n "$now_epoch" ]] || now_epoch=$(_rs_now_epoch)
	[[ "$max_age" =~ $_RS_UINT_RE ]] || max_age="$_RS_DEFAULT_HEARTBEAT_MAX_AGE"
	[[ "$quiet_seconds" =~ $_RS_UINT_RE ]] || quiet_seconds=0

	if ! command -v jq >/dev/null 2>&1; then
		RESTART_SAFETY_HB_REASON="jq unavailable to read activity heartbeats"
		return 2
	fi

	local activity_dir=""
	activity_dir=$(_rs_activity_dir)
	# #aidevops:trust-boundary: refuse symlinked activity directory; missing dir is unknown, never 0.
	if [[ -L "$activity_dir" || ! -d "$activity_dir" ]]; then
		RESTART_SAFETY_HB_REASON="activity heartbeat directory missing or symlinked"
		return 2
	fi

	local live_token="" hb="" rc=0 prev_nullglob=0
	live_token=$(_rs_pid_start_token "$pid")
	_RS_HB_FOUND=0
	_RS_HB_TOTAL_BUSY=0
	_RS_HB_TOTAL_BG=0
	_RS_HB_MAX_LAST=0

	shopt -q nullglob && prev_nullglob=1
	shopt -s nullglob
	for hb in "$activity_dir"/*.json; do
		rc=0
		_rs_inspect_single_heartbeat_file "$hb" "$pid" "$now_epoch" "$max_age" "$quiet_seconds" "$live_token" || rc=$?
		if ((rc == 2)); then
			((prev_nullglob)) || shopt -u nullglob
			return 2
		fi
	done
	((prev_nullglob)) || shopt -u nullglob

	if ((_RS_HB_FOUND == 0)); then
		RESTART_SAFETY_HB_REASON="no fresh activity heartbeat found for PID ${pid}"
		return 2
	fi

	RESTART_SAFETY_HB_BUSY="$_RS_HB_TOTAL_BUSY"
	RESTART_SAFETY_HB_BG_JOBS="$_RS_HB_TOTAL_BG"
	RESTART_SAFETY_HB_LAST_ACTIVITY="$_RS_HB_MAX_LAST"

	if ((_RS_HB_TOTAL_BUSY > 0)); then
		RESTART_SAFETY_HB_STATE="$_RS_ST_BUSY"
		RESTART_SAFETY_HB_REASON="${_RS_HB_TOTAL_BUSY} busy session(s)"
		return 1
	fi
	if ((_RS_HB_TOTAL_BG > 0)); then
		RESTART_SAFETY_HB_STATE="$_RS_ST_BUSY"
		RESTART_SAFETY_HB_REASON="${_RS_HB_TOTAL_BG} background job(s)"
		return 1
	fi
	if ((quiet_seconds > 0)) && ((now_epoch - _RS_HB_MAX_LAST < quiet_seconds)); then
		RESTART_SAFETY_HB_STATE="recent"
		RESTART_SAFETY_HB_REASON="active $((now_epoch - _RS_HB_MAX_LAST))s ago (need ${quiet_seconds}s quiet)"
		return 1
	fi
	RESTART_SAFETY_HB_STATE="$_RS_ST_IDLE"
	RESTART_SAFETY_HB_REASON="$_RS_ST_IDLE"
	return 0
}

# -----------------------------------------------------------------------------
# Restart holds (owner-only 0700/0600, symlink-refusing, PID+start-token+TTL)
# -----------------------------------------------------------------------------

_rs_emit_hold_row() {
	local row_status="$1" row_detail="$2" row_id="$3" row_pid="$4"
	local row_session="$5" row_expires="$6" row_reason="$7" row_file="$8"
	printf '%s%s%s%s%s%s%s%s%s%s%s%s%s%s%s\n' \
		"$row_status" "$_RS_SEP" "$row_detail" "$_RS_SEP" "$row_id" "$_RS_SEP" "$row_pid" "$_RS_SEP" \
		"$row_session" "$_RS_SEP" "$row_expires" "$_RS_SEP" "$row_reason" "$_RS_SEP" "$row_file"
	return 0
}

# Emit one SEP-delimited line per hold file in holds_dir:
#   status(active|stale|expired|unreadable) | detail | id | pid | owner_session | expires_epoch | reason | file
_rs_scan_holds() {
	local holds_dir="" now_epoch=""
	holds_dir=$(_rs_holds_dir)
	now_epoch=$(_rs_now_epoch)
	if [[ -L "$holds_dir" ]]; then
		_rs_emit_hold_row unreadable holds_dir_symlink holds-dir 0 "" 0 "restart holds directory is a symlink" "$holds_dir"
		return 0
	fi
	[[ -d "$holds_dir" ]] || return 0
	if [[ ! -r "$holds_dir" || ! -x "$holds_dir" ]]; then
		_rs_emit_hold_row unreadable holds_dir_inaccessible holds-dir 0 "" 0 "cannot list or search restart holds directory" "$holds_dir"
		return 0
	fi
	if ! command -v jq >/dev/null 2>&1; then
		_rs_emit_hold_row unreadable jq_missing holds-dir 0 "" 0 "jq unavailable to inspect restart holds" "$holds_dir"
		return 0
	fi

	local file='' base='' fields='' hid='' hreason='' hsession='' hpid='' htok='' hexpires=''
	local prev_nullglob=0
	shopt -q nullglob && prev_nullglob=1
	shopt -s nullglob
	for file in "$holds_dir"/*.json; do
		base="${file##*/}"
		# #aidevops:trust-boundary: never follow symlinked hold files.
		if [[ -L "$file" || ! -f "$file" ]]; then
			_rs_emit_hold_row unreadable symlink_refused "${base%.json}" 0 "" 0 "hold file is a symlink or non-regular file" "$file"
			continue
		fi
		if ! fields=$(jq -r --arg sep "$_RS_SEP" "[(.id // \"\"), (.reason // \"\"), (.owner_session // \"\"), (.pid // \"\" | tostring), (.process_start_token // \"\"), (.expires_epoch // \"\" | tostring)] | ${_RS_JQ_JOIN_CLEAN}" "$file" 2>/dev/null); then
			_rs_emit_hold_row unreadable malformed_json "${base%.json}" 0 "" 0 "hold file is not valid JSON" "$file"
			continue
		fi
		IFS="$_RS_SEP" read -r hid hreason hsession hpid htok hexpires <<<"$fields"
		if [[ ! "$hid" =~ $_RS_HOLD_ID_RE || -z "$hreason" || ! "$hpid" =~ $_RS_POS_INT_RE || ! "$hexpires" =~ $_RS_POS_INT_RE ]]; then
			_rs_emit_hold_row unreadable invalid_fields "${base%.json}" 0 "" 0 "hold file is missing required fields" "$file"
			continue
		fi
		local status="$_RS_ST_ACTIVE" detail="$_RS_ST_ACTIVE" alive_rc=0
		if ((hexpires <= now_epoch)); then
			status="$_RS_ST_EXPIRED"
			detail="$_RS_ST_EXPIRED"
		else
			_rs_pid_alive "$hpid" || alive_rc=$?
			if ((alive_rc == 2)); then
				status="$_RS_ST_UNREADABLE"
				detail="pid_inspect_failed"
			elif ((alive_rc != 0)); then
				status="$_RS_ST_STALE"
				detail="process_dead"
			elif [[ -n "$htok" ]]; then
				local cur_tok=""
				cur_tok=$(_rs_pid_start_token "$hpid")
				if [[ -n "$cur_tok" && "$cur_tok" != "$htok" ]]; then
					status="$_RS_ST_STALE"
					detail="pid_reused"
				fi
			fi
		fi
		_rs_emit_hold_row "$status" "$detail" "$hid" "$hpid" "$hsession" "$hexpires" "$hreason" "$file"
	done
	((prev_nullglob)) || shopt -u nullglob
	return 0
}

# Library check for restart paths:
#   0 = no active holds (stale/expired holds do not block)
#   1 = active hold(s) present (sets RESTART_SAFETY_HOLD_REASON & _COUNT)
#   2 = unverifiable holds (symlink/malformed; fail-closed)
restart_safety_has_active_hold() {
	RESTART_SAFETY_HOLD_REASON=""
	RESTART_SAFETY_HOLD_COUNT=0
	local rows='' status='' detail='' hid='' hpid='' hsession='' hexpires='' hreason='' _file=''
	local unreadable_reason=""
	rows=$(_rs_scan_holds)
	[[ -n "$rows" ]] || return 0
	while IFS="$_RS_SEP" read -r status detail hid hpid hsession hexpires hreason _file; do
		[[ -n "$status" ]] || continue
		if [[ "$status" == "$_RS_ST_ACTIVE" ]]; then
			RESTART_SAFETY_HOLD_COUNT=$((RESTART_SAFETY_HOLD_COUNT + 1))
			local item="${hid} (pid ${hpid}${hsession:+, session ${hsession}}): ${hreason}"
			RESTART_SAFETY_HOLD_REASON="${RESTART_SAFETY_HOLD_REASON:+${RESTART_SAFETY_HOLD_REASON}; }${item}"
		elif [[ "$status" == "$_RS_ST_UNREADABLE" && -z "$unreadable_reason" ]]; then
			unreadable_reason="${hid} (${detail}): ${hreason}"
		fi
	done <<<"$rows"
	if ((RESTART_SAFETY_HOLD_COUNT > 0)); then
		return 1
	fi
	if [[ -n "$unreadable_reason" ]]; then
		RESTART_SAFETY_HOLD_REASON="$unreadable_reason"
		return 2
	fi
	return 0
}

_rs_write_hold_file() {
	local reason="$1" ttl_seconds="$2" pid="$3" session="$4" name="$5" json_out="$6"
	local holds_dir="" now_epoch="" expires_epoch="" start_token="" hold_id="" target="" tmp_file=""
	holds_dir=$(_rs_holds_dir)
	# #aidevops:trust-boundary: refuse symlinked holds directory or hold file.
	if [[ -L "$holds_dir" ]]; then
		printf '[ERROR] Refusing symlinked restart holds directory: %s\n' "$holds_dir" >&2
		return 1
	fi
	mkdir -p "$holds_dir"
	chmod 700 "$holds_dir" 2>/dev/null || true

	now_epoch=$(_rs_now_epoch)
	expires_epoch=$((now_epoch + ttl_seconds))
	start_token=$(_rs_pid_start_token "$pid")
	if [[ -n "$name" ]]; then
		if [[ ! "$name" =~ $_RS_HOLD_ID_RE ]]; then
			printf '[ERROR] Invalid --name "%s" (use [A-Za-z0-9._-])\n' "$name" >&2
			return 1
		fi
		hold_id="$name"
	else
		hold_id="hold-${pid}-${now_epoch}-${RANDOM:-0}"
	fi
	target="${holds_dir}/${hold_id}.json"
	if [[ -L "$target" ]]; then
		printf '[ERROR] Refusing to overwrite symlinked hold file: %s\n' "$target" >&2
		return 1
	fi
	tmp_file="${holds_dir}/.${hold_id}.$$.tmp"
	if ! jq -n \
		--arg id "$hold_id" \
		--arg reason "$reason" \
		--arg session "$session" \
		--argjson pid "$pid" \
		--arg token "$start_token" \
		--argjson created "$now_epoch" \
		--argjson expires "$expires_epoch" \
		'{v: 1, id: $id, reason: $reason, owner_session: $session, pid: $pid, process_start_token: $token, created_epoch: $created, expires_epoch: $expires}' \
		>"$tmp_file"; then
		rm -f "$tmp_file"
		return 1
	fi
	chmod 600 "$tmp_file" 2>/dev/null || true
	mv -f "$tmp_file" "$target"
	if ((json_out)); then
		cat "$target"
	else
		printf '%s\n' "$hold_id"
	fi
	return 0
}

_rs_cmd_hold_set() {
	local reason="" ttl_spec="$_RS_DEFAULT_HOLD_TTL" pid="" session="" name="" json_out=0
	while [[ $# -gt 0 ]]; do
		local arg="$1"
		local optval="${2:-}"
		case "$arg" in
		--reason)
			[[ $# -ge 2 ]] || { printf '[ERROR] --reason requires a value\n' >&2; return 1; }
			reason="$optval"
			shift 2
			;;
		--ttl)
			[[ $# -ge 2 ]] || { printf '[ERROR] --ttl requires a value\n' >&2; return 1; }
			ttl_spec="$optval"
			shift 2
			;;
		--pid)
			[[ $# -ge 2 ]] || { printf '[ERROR] --pid requires a value\n' >&2; return 1; }
			pid="$optval"
			shift 2
			;;
		--session)
			[[ $# -ge 2 ]] || { printf '[ERROR] --session requires a value\n' >&2; return 1; }
			session="$optval"
			shift 2
			;;
		--name)
			[[ $# -ge 2 ]] || { printf '[ERROR] --name requires a value\n' >&2; return 1; }
			name="$optval"
			shift 2
			;;
		--json)
			json_out=1
			shift
			;;
		*)
			printf '[ERROR] Unknown restart-hold set option: %s\n' "$arg" >&2
			return 1
			;;
		esac
	done

	reason=$(_rs_sanitize_reason "$reason")
	if [[ -z "$reason" ]]; then
		printf '[ERROR] restart-hold set requires --reason "<text>"\n' >&2
		return 1
	fi
	local ttl_seconds=""
	if ! ttl_seconds=$(_rs_parse_duration "$ttl_spec"); then
		printf '[ERROR] Invalid or out-of-range --ttl "%s" (use e.g. 30m, 2h, 3600s)\n' "$ttl_spec" >&2
		return 1
	fi
	[[ -n "$pid" ]] || pid="${AIDEVOPS_RESTART_HOLD_CALLER_PID:-$PPID}"
	local alive_rc=0
	_rs_pid_alive "$pid" || alive_rc=$?
	if ((alive_rc == 2)); then
		printf '[ERROR] Cannot verify holder PID %s with ps\n' "$pid" >&2
		return 1
	elif ((alive_rc != 0)); then
		printf '[ERROR] Holder PID %s is not a live process\n' "$pid" >&2
		return 1
	fi
	if [[ -z "$session" ]]; then
		session=$(_rs_current_session_id)
	elif [[ ! "$session" =~ $_RS_SESSION_ID_RE ]]; then
		printf '[ERROR] Invalid --session ID\n' >&2
		return 1
	fi
	if ! command -v jq >/dev/null 2>&1; then
		printf '[ERROR] jq is required for restart holds\n' >&2
		return 1
	fi
	_rs_write_hold_file "$reason" "$ttl_seconds" "$pid" "$session" "$name" "$json_out"
	return $?
}

_rs_cmd_hold_clear() {
	local target_id="" all_stale=0 mine=0
	while [[ $# -gt 0 ]]; do
		local arg="$1"
		case "$arg" in
		--all-stale) all_stale=1; shift ;;
		--mine) mine=1; shift ;;
		-*)
			printf '[ERROR] Unknown restart-hold clear option: %s\n' "$arg" >&2
			return 1
			;;
		*)
			if [[ -n "$target_id" ]]; then
				printf '[ERROR] Unexpected extra argument: %s\n' "$arg" >&2
				return 1
			fi
			target_id="$arg"
			shift
			;;
		esac
	done

	local holds_dir=""
	holds_dir=$(_rs_holds_dir)
	# #aidevops:trust-boundary: refuse symlinked holds directory.
	if [[ -L "$holds_dir" ]]; then
		printf '[ERROR] Refusing symlinked restart holds directory\n' >&2
		return 1
	fi
	[[ -d "$holds_dir" ]] || return 0

	if ((all_stale)); then
		local rows='' removed=0 status='' detail='' hid='' hpid='' hsession='' hexpires='' hreason='' file=''
		rows=$(_rs_scan_holds)
		while IFS="$_RS_SEP" read -r status detail hid hpid hsession hexpires hreason file; do
			if [[ "$status" == "$_RS_ST_STALE" || "$status" == "$_RS_ST_EXPIRED" ]] && [[ -f "$file" && ! -L "$file" ]]; then
				rm -f "$file"
				removed=$((removed + 1))
			fi
		done <<<"$rows"
		printf 'Cleared %s stale/expired restart hold(s)\n' "$removed"
		return 0
	fi

	if ((mine)); then
		local caller_pid="${AIDEVOPS_RESTART_HOLD_CALLER_PID:-$PPID}"
		local caller_sid='' rows='' removed=0 status='' detail='' hid='' hpid='' hsession='' hexpires='' hreason='' file=''
		caller_sid=$(_rs_current_session_id)
		rows=$(_rs_scan_holds)
		while IFS="$_RS_SEP" read -r status detail hid hpid hsession hexpires hreason file; do
			[[ -f "$file" && ! -L "$file" ]] || continue
			if [[ "$hpid" == "$caller_pid" ]] || [[ -n "$caller_sid" && "$hsession" == "$caller_sid" ]]; then
				rm -f "$file"
				removed=$((removed + 1))
			fi
		done <<<"$rows"
		printf 'Cleared %s restart hold(s)\n' "$removed"
		return 0
	fi

	if [[ ! "$target_id" =~ $_RS_HOLD_ID_RE ]]; then
		printf '[ERROR] restart-hold clear requires <HOLD_ID>, --all-stale, or --mine\n' >&2
		return 1
	fi
	local target="${holds_dir}/${target_id}.json"
	if [[ -L "$target" ]]; then
		printf '[ERROR] Refusing to delete symlinked hold file\n' >&2
		return 1
	fi
	if [[ ! -f "$target" ]]; then
		printf '[ERROR] Restart hold not found: %s\n' "$target_id" >&2
		return 1
	fi
	rm -f "$target"
	printf 'Cleared restart hold: %s\n' "$target_id"
	return 0
}

_rs_holds_rows_to_json() {
	local rows="$1"
	if [[ -z "${rows//[[:space:]]/}" ]]; then
		printf '[]\n'
		return 0
	fi
	printf '%s\n' "$rows" | jq -R -s -c --arg sep "$_RS_SEP" '
		[split("\n")[] | select(length > 0) | split($sep)
		 | {status: .[0], detail: .[1], id: .[2], pid: (.[3] | tonumber? // 0),
		    owner_session: .[4], expires_epoch: (.[5] | tonumber? // 0), reason: .[6]}]'
	return 0
}

_rs_cmd_hold_list() {
	local json_out=0 check_mode=0
	while [[ $# -gt 0 ]]; do
		local arg="$1"
		case "$arg" in
		--json) json_out=1; shift ;;
		--check-mode) check_mode=1; shift ;;
		*) printf '[ERROR] Unknown restart-hold list option: %s\n' "$arg" >&2; return 1 ;;
		esac
	done
	local rows=""
	rows=$(_rs_scan_holds)
	local active=0 unreadable=0 status='' detail='' hid='' hpid='' hsession='' hexpires='' hreason='' _file=''
	while IFS="$_RS_SEP" read -r status detail hid hpid hsession hexpires hreason _file; do
		[[ -n "$status" ]] || continue
		[[ "$status" == "$_RS_ST_ACTIVE" ]] && active=$((active + 1))
		[[ "$status" == "$_RS_ST_UNREADABLE" ]] && unreadable=$((unreadable + 1))
	done <<<"$rows"

	if ((json_out)); then
		_rs_holds_rows_to_json "$rows"
	elif [[ -z "${rows//[[:space:]]/}" ]]; then
		printf 'No restart holds.\n'
	else
		while IFS="$_RS_SEP" read -r status detail hid hpid hsession hexpires hreason _file; do
			[[ -n "$status" ]] || continue
			printf '[%s] %s · pid=%s%s · expires=%s · %s (%s)\n' \
				"$status" "$hid" "$hpid" "${hsession:+ · session=${hsession}}" "$hexpires" "$hreason" "$detail"
		done <<<"$rows"
	fi
	if ((check_mode)); then
		((active > 0)) && return 2
		((unreadable > 0)) && return 3
	fi
	return 0
}

cmd_hold() {
	local subcmd="${1:-list}"
	[[ $# -gt 0 ]] && shift
	case "$subcmd" in
	set) _rs_cmd_hold_set "$@" ;;
	clear | rm | remove) _rs_cmd_hold_clear "$@" ;;
	list | ls | status) _rs_cmd_hold_list "$@" ;;
	check) _rs_cmd_hold_list --check-mode "$@" ;;
	help | --help | -h)
		cat <<'EOF'
Usage: aidevops restart-hold <command> [options]

Commands:
  set --reason TEXT [--ttl 1h] [--pid PID] [--session ID] [--name LABEL] [--json]
      Create a restart hold bound to a live PID + process start token and TTL.
  clear (<HOLD_ID> | --all-stale | --mine)
      Remove a hold by ID, clear stale/expired holds, or clear caller holds.
  list [--json]
      List holds with live status (active, stale, expired, unreadable).
  check [--json]
      Read-only exit check: 0 if no active/unreadable holds, 2 active, 3 unreadable.
EOF
		return 0
		;;
	*)
		printf '[ERROR] Unknown restart-hold subcommand: %s\n' "$subcmd" >&2
		return 1
		;;
	esac
	return $?
}

# -----------------------------------------------------------------------------
# Read-only host restart check (`aidevops restart-check`)
# -----------------------------------------------------------------------------

_rs_append_item() {
	local list_var="$1" category="$2" summary="$3"
	local current="${!list_var:-}"
	local entry="${category}${_RS_SEP}${summary}"
	if [[ -n "$current" ]]; then
		printf -v "$list_var" '%s\n%s' "$current" "$entry"
	else
		printf -v "$list_var" '%s' "$entry"
	fi
	return 0
}

_rs_items_to_json() {
	local items="$1"
	if [[ -z "${items//[[:space:]]/}" ]]; then
		printf '[]\n'
		return 0
	fi
	printf '%s\n' "$items" | jq -R -s -c --arg sep "$_RS_SEP" '
		[split("\n")[] | select(length > 0) | split($sep)
		 | {category: .[0], detail: .[1]}]'
	return 0
}

_rs_check_holds_into() {
	local rows='' status='' detail='' hid='' hpid='' hsession='' hexpires='' hreason='' _file=''
	rows=$(_rs_scan_holds)
	while IFS="$_RS_SEP" read -r status detail hid hpid hsession hexpires hreason _file; do
		[[ -n "$status" ]] || continue
		case "$status" in
		active)
			_rs_append_item _RS_BLOCKERS "restart_hold" \
				"hold ${hid} (pid ${hpid}${hsession:+, session ${hsession}}, expires ${hexpires}): ${hreason}"
			;;
		unreadable)
			_rs_append_item _RS_UNKNOWNS "restart_hold_unknown" \
				"hold ${hid} (${detail}): ${hreason}"
			;;
		stale | expired)
			_rs_append_item _RS_WARNINGS "restart_hold_stale" \
				"stale hold ${hid} (${detail}, pid ${hpid}): ${hreason}"
			;;
		esac
	done <<<"$rows"
	return 0
}

_rs_check_sessions_into() {
	local exclude_self="$1" self_sid="$2"
	local presence_dir=""
	presence_dir=$(_rs_presence_dir)
	if [[ -L "$presence_dir" ]]; then
		_rs_append_item _RS_UNKNOWNS "$_RS_CAT_BUS_UNK" "session-bus presence directory is a symlink"
		return 0
	fi
	[[ -d "$presence_dir" ]] || return 0
	if ! command -v jq >/dev/null 2>&1; then
		_rs_append_item _RS_UNKNOWNS "$_RS_CAT_BUS_UNK" "jq unavailable to inspect session-bus presence"
		return 0
	fi

	local file="" fields="" sid="" handle="" kind="" status="" pid="" tok="" bg_jobs=""
	local checked_pids=" "
	local prev_nullglob=0
	shopt -q nullglob && prev_nullglob=1
	shopt -s nullglob
	for file in "$presence_dir"/*.json; do
		if [[ -L "$file" ]]; then
			_rs_append_item _RS_UNKNOWNS "$_RS_CAT_BUS_UNK" "symlinked presence file: ${file##*/}"
			continue
		fi
		[[ -f "$file" ]] || continue
		if ! fields=$(jq -r --arg sep "$_RS_SEP" "[(.session_id // \"\"), (.handle // \"\"), (.kind // \"\"), (.status // \"\"), (.pid // 0 | tostring), (.start_token // \"\"), (.background_jobs // 0 | tostring)] | ${_RS_JQ_JOIN_CLEAN}" "$file" 2>/dev/null); then
			_rs_append_item _RS_UNKNOWNS "$_RS_CAT_BUS_UNK" "unreadable presence file: ${file##*/}"
			continue
		fi
		IFS="$_RS_SEP" read -r sid handle kind status pid tok bg_jobs <<<"$fields"
		[[ -n "$sid" && "$pid" =~ $_RS_POS_INT_RE ]] || continue
		local alive_rc=0
		_rs_pid_alive "$pid" || alive_rc=$?
		if ((alive_rc == 2)); then
			_rs_append_item _RS_UNKNOWNS "$_RS_CAT_PROC_UNK" \
				"could not inspect process state for session ${handle:-$sid} (${sid}, pid ${pid})"
			continue
		elif ((alive_rc != 0)); then
			continue
		fi
		if [[ -n "$tok" ]]; then
			local cur_tok=""
			cur_tok=$(_rs_pid_start_token "$pid")
			if [[ -n "$cur_tok" && "$cur_tok" != "$tok" ]]; then
				continue
			fi
		fi
		[[ "$bg_jobs" =~ $_RS_UINT_RE ]] || bg_jobs=0
		local label="${handle:-$sid} (${sid}, ${kind:-session}, pid ${pid})"
		if ((bg_jobs > 0)); then
			_rs_append_item _RS_BLOCKERS "$_RS_CAT_BG_JOB" \
				"session ${label} has ${bg_jobs} background job(s) (status: ${status:-unknown})"
		fi
		if [[ "$status" == "$_RS_ST_BUSY" || "$status" == "permission" ]]; then
			if ! ((exclude_self)) || [[ -z "$self_sid" || "$sid" != "$self_sid" ]]; then
				_rs_append_item _RS_BLOCKERS "$_RS_CAT_BUSY" "session ${label} is ${status}"
			fi
		elif [[ "$status" != "$_RS_ST_IDLE" ]]; then
			_rs_append_item _RS_UNKNOWNS "session_status_unknown" "session ${label} has status '${status:-missing}'"
		fi
		# Inspect TUI/serve process children for untracked PTY/background shells.
		if [[ "$kind" == "tui" || "$kind" == "serve" ]] && [[ "$checked_pids" != *" ${pid} "* ]]; then
			checked_pids+="${pid} "
			_RS_KNOWN_OC_PIDS+="${pid} "
			local bg_procs='' bg_count=0 job_pid='' _jppid='' jkind='' jlabel=''
			if bg_procs=$(restart_safety_pid_background_jobs "$pid"); then
				if [[ -n "${bg_procs//[[:space:]]/}" ]]; then
					while IFS=$'\t' read -r job_pid _jppid jkind jlabel; do
						[[ -n "$job_pid" ]] || continue
						bg_count=$((bg_count + 1))
						_rs_append_item _RS_BLOCKERS "$_RS_CAT_BG_PROC" \
							"session ${label} owns live ${jkind} ${jlabel} (pid ${job_pid})"
					done <<<"$bg_procs"
				fi
			else
				_rs_append_item _RS_UNKNOWNS "$_RS_CAT_PROC_UNK" \
					"could not inspect descendant processes for session ${label}"
			fi
		fi
	done
	((prev_nullglob)) || shopt -u nullglob
	return 0
}

_rs_check_v2_service_into() {
	local now_epoch="$1" max_age="$2" exclude_self="$3" self_sid="$4"
	local state_home="" service_file=""
	state_home=$(_rs_v2_state_home)
	service_file="${state_home}/opencode/service.json"
	_RS_V2_SVC_PID=""

	if [[ -L "$service_file" ]]; then
		_rs_append_item _RS_UNKNOWNS "$_RS_CAT_V2_UNK" "OpenCode V2 service.json is a symlink"
		return 0
	fi
	[[ -f "$service_file" ]] || return 0
	if ! command -v jq >/dev/null 2>&1; then
		_rs_append_item _RS_UNKNOWNS "$_RS_CAT_V2_UNK" "jq unavailable to read OpenCode V2 service.json"
		return 0
	fi
	local raw_pid=""
	raw_pid=$(jq -r '.pid // empty' "$service_file" 2>/dev/null || true)
	if [[ -z "$raw_pid" ]]; then
		_rs_append_item _RS_UNKNOWNS "$_RS_CAT_V2_UNK" "OpenCode V2 service.json is unreadable or missing pid"
		return 0
	fi
	[[ "$raw_pid" =~ $_RS_POS_INT_RE ]] || return 0
	local alive_rc=0
	_rs_pid_alive "$raw_pid" || alive_rc=$?
	if ((alive_rc == 2)); then
		_rs_append_item _RS_UNKNOWNS "$_RS_CAT_V2_UNK" \
			"could not inspect process state for OpenCode V2 service (pid ${raw_pid})"
		return 0
	elif ((alive_rc != 0)); then
		return 0
	fi
	_RS_V2_SVC_PID="$raw_pid"
	_RS_KNOWN_OC_PIDS+="${raw_pid} "

	local hb_rc=0
	restart_safety_heartbeat_inspect "$raw_pid" "$now_epoch" "$max_age" 0 || hb_rc=$?
	if ((hb_rc == 2)); then
		_rs_append_item _RS_UNKNOWNS "$_RS_CAT_HB_UNK" \
			"OpenCode V2 service (pid ${raw_pid}): ${RESTART_SAFETY_HB_REASON}"
	elif ((hb_rc == 1)); then
		if ((RESTART_SAFETY_HB_BG_JOBS > 0)); then
			_rs_append_item _RS_BLOCKERS "$_RS_CAT_BG_JOB" \
				"OpenCode V2 service (pid ${raw_pid}) heartbeat reports ${RESTART_SAFETY_HB_BG_JOBS} background job(s)"
		fi
		if ((RESTART_SAFETY_HB_BUSY > 0)); then
			if ! ((exclude_self && RESTART_SAFETY_HB_BUSY == 1 && RESTART_SAFETY_HB_BG_JOBS == 0)) || [[ -z "$self_sid" ]]; then
				_rs_append_item _RS_BLOCKERS "$_RS_CAT_BUSY" \
					"OpenCode V2 service (pid ${raw_pid}) heartbeat reports ${RESTART_SAFETY_HB_BUSY} busy session(s)"
			fi
		fi
	fi

	local pty_procs='' job_pid='' _jppid='' jkind='' jlabel=''
	if pty_procs=$(restart_safety_pid_background_jobs "$raw_pid" "${state_home}/opencode/pty"); then
		while IFS=$'\t' read -r job_pid _jppid jkind jlabel; do
			[[ -n "$job_pid" ]] || continue
			_rs_append_item _RS_BLOCKERS "$_RS_CAT_BG_PROC" \
				"OpenCode V2 service (pid ${raw_pid}) owns live ${jkind} ${jlabel} (pid ${job_pid})"
		done <<<"$pty_procs"
	else
		_rs_append_item _RS_UNKNOWNS "$_RS_CAT_PROC_UNK" \
			"could not inspect descendant processes of OpenCode V2 service (pid ${raw_pid})"
	fi

	local probe_out="" probe_rc=0 svc_url=""
	svc_url=$(jq -r '.url // empty' "$service_file" 2>/dev/null || true)
	if [[ -n "${OPENCODE_V2_UPGRADE_SERVICE_PROBE_CMD:-}" ]]; then
		probe_out=$("$OPENCODE_V2_UPGRADE_SERVICE_PROBE_CMD" "$raw_pid" "$service_file" 2>/dev/null) || probe_rc=$?
		if ((probe_rc != 0)) || [[ -n "${probe_out//[[:space:]]/}" ]]; then
			_rs_append_item _RS_BLOCKERS "v2_service_active" \
				"OpenCode V2 service (pid ${raw_pid}) API probe reports active work or unavailable endpoint"
		fi
	elif [[ -n "$svc_url" ]]; then
		if command -v python3 >/dev/null 2>&1; then
			local idle_args=(idle --service "$service_file" --pid "$raw_pid")
			if ((exclude_self)) && [[ -n "$self_sid" ]]; then
				idle_args+=(--exclude-session "$self_sid")
			fi
			python3 "${_RS_SCRIPT_DIR}/opencode_v2_channel.py" "${idle_args[@]}" >/dev/null 2>&1 || probe_rc=$?
			if ((probe_rc != 0)); then
				_rs_append_item _RS_BLOCKERS "v2_service_active" \
					"OpenCode V2 service (pid ${raw_pid}) loopback API reports active session/job or is unreachable"
			fi
		else
			_rs_append_item _RS_UNKNOWNS "$_RS_CAT_V2_UNK" \
				"python3 unavailable to probe OpenCode V2 service (pid ${raw_pid}) loopback API"
		fi
	else
		_rs_append_item _RS_UNKNOWNS "$_RS_CAT_V2_UNK" \
			"OpenCode V2 service (pid ${raw_pid}) service.json has no loopback URL to verify"
	fi
	return 0
}

_rs_check_other_heartbeats_into() {
	local now_epoch="$1" max_age="$2" svc_pid="$3"
	local activity_dir=""
	activity_dir=$(_rs_activity_dir)
	if [[ -L "$activity_dir" ]]; then
		_rs_append_item _RS_UNKNOWNS "$_RS_CAT_HB_UNK" "activity heartbeat directory is a symlink"
		return 0
	fi
	[[ -d "$activity_dir" ]] && command -v jq >/dev/null 2>&1 || return 0
	local hb="" hb_pid="" seen_hb_pids=" ${svc_pid} " prev_nullglob=0
	shopt -q nullglob && prev_nullglob=1
	shopt -s nullglob
	for hb in "$activity_dir"/*.json; do
		[[ -f "$hb" && ! -L "$hb" ]] || continue
		hb_pid=$(jq -r '.pid // empty' "$hb" 2>/dev/null || true)
		[[ "$hb_pid" =~ $_RS_POS_INT_RE ]] || continue
		[[ "$seen_hb_pids" != *" ${hb_pid} "* ]] || continue
		seen_hb_pids+="${hb_pid} "
		local alive_rc=0
		_rs_pid_alive "$hb_pid" || alive_rc=$?
		if ((alive_rc == 2)); then
			_rs_append_item _RS_UNKNOWNS "$_RS_CAT_PROC_UNK" \
				"could not inspect process state for OpenCode heartbeat owner (pid ${hb_pid})"
			continue
		elif ((alive_rc != 0)); then
			continue
		fi
		_RS_KNOWN_OC_PIDS+="${hb_pid} "
		local other_rc=0
		restart_safety_heartbeat_inspect "$hb_pid" "$now_epoch" "$max_age" 0 || other_rc=$?
		if ((other_rc == 2)); then
			_rs_append_item _RS_UNKNOWNS "$_RS_CAT_HB_UNK" \
				"OpenCode process (pid ${hb_pid}): ${RESTART_SAFETY_HB_REASON}"
		elif ((other_rc == 1)); then
			if ((RESTART_SAFETY_HB_BG_JOBS > 0)); then
				_rs_append_item _RS_BLOCKERS "$_RS_CAT_BG_JOB" \
					"OpenCode process (pid ${hb_pid}) heartbeat reports ${RESTART_SAFETY_HB_BG_JOBS} background job(s)"
			fi
			if ((RESTART_SAFETY_HB_BUSY > 0)); then
				_rs_append_item _RS_BLOCKERS "$_RS_CAT_BUSY" \
					"OpenCode process (pid ${hb_pid}) heartbeat reports ${RESTART_SAFETY_HB_BUSY} busy session(s)"
			fi
		fi
	done
	((prev_nullglob)) || shopt -u nullglob
	return 0
}

_rs_check_untracked_opencode_procs_into() {
	local now_epoch="$1" max_age="$2"
	local ps_bin="" ps_out="" p="" pp="" st="" args=""
	ps_bin=$(_rs_ps_bin)
	if ! ps_out=$(LC_ALL=C "$ps_bin" -axo pid=,ppid=,stat=,args= 2>/dev/null); then
		_rs_append_item _RS_UNKNOWNS "$_RS_CAT_PROC_UNK" "failed to list processes with ps"
		return 0
	fi
	while read -r p pp st args; do
		[[ "$p" =~ $_RS_POS_INT_RE && -n "$args" && "$st" != Z* ]] || continue
		[[ "$args" == *opencode* ]] || continue
		# Use comm= to extract the executable basename cleanly even when paths
		# contain spaces (e.g. macOS Application Support/rune-opencode.stable).
		local comm="" first=""
		comm=$(LC_ALL=C "$ps_bin" -o comm= -p "$p" 2>/dev/null || true)
		comm="${comm#"${comm%%[![:space:]]*}"}"
		comm="${comm%"${comm##*[![:space:]]}"}"
		first="${comm##*/}"
		if [[ -z "$first" ]]; then
			first="${args%% *}"
			first="${first##*/}"
		fi
		case "$first" in
		opencode | .opencode | opencode2 | .opencode2 | opencode-cli | .opencode-cli) ;;
		*) continue ;;
		esac
		[[ " $args " != *"$_RS_RUN_ARG"* ]] || continue
		[[ "$_RS_KNOWN_OC_PIDS" != *" ${p} "* ]] || continue
		_RS_KNOWN_OC_PIDS+="${p} "
		local bg_procs='' job_pid='' _jppid='' jkind='' jlabel=''
		if bg_procs=$(restart_safety_pid_background_jobs "$p"); then
			while IFS=$'\t' read -r job_pid _jppid jkind jlabel; do
				[[ -n "$job_pid" ]] || continue
				_rs_append_item _RS_BLOCKERS "$_RS_CAT_BG_PROC" \
					"live ${first} process (pid ${p}) owns live ${jkind} ${jlabel} (pid ${job_pid})"
			done <<<"$bg_procs"
		fi
		local un_rc=0
		restart_safety_heartbeat_inspect "$p" "$now_epoch" "$max_age" 0 || un_rc=$?
		if ((un_rc == 2)); then
			_rs_append_item _RS_UNKNOWNS "$_RS_CAT_HB_UNK" \
				"live ${first} process (pid ${p}) has unverifiable state: ${RESTART_SAFETY_HB_REASON}"
		elif ((un_rc == 1)); then
			_rs_append_item _RS_BLOCKERS "$_RS_CAT_BUSY" \
				"live ${first} process (pid ${p}): ${RESTART_SAFETY_HB_REASON}"
		fi
	done <<<"$ps_out"
	return 0
}

_rs_check_v2_service_and_heartbeats_into() {
	local now_epoch="$1" exclude_self="$2" self_sid="$3"
	local max_age="${AIDEVOPS_RESTART_HEARTBEAT_MAX_AGE:-$_RS_DEFAULT_HEARTBEAT_MAX_AGE}"
	[[ "$max_age" =~ $_RS_UINT_RE ]] || max_age="$_RS_DEFAULT_HEARTBEAT_MAX_AGE"
	_rs_check_v2_service_into "$now_epoch" "$max_age" "$exclude_self" "$self_sid"
	_rs_check_other_heartbeats_into "$now_epoch" "$max_age" "$_RS_V2_SVC_PID"
	_rs_check_untracked_opencode_procs_into "$now_epoch" "$max_age"
	return 0
}

_rs_check_workers_into() {
	local now_epoch="$1" exclude_self="$2"
	local ledger_file=""
	ledger_file=$(_rs_ledger_file)
	local seen_worker_pids=" "

	if [[ -L "$ledger_file" ]]; then
		_rs_append_item _RS_UNKNOWNS "$_RS_CAT_WORKERS_UNK" "dispatch ledger is a symlink"
	elif [[ -f "$ledger_file" ]]; then
		if ! command -v jq >/dev/null 2>&1; then
			_rs_append_item _RS_UNKNOWNS "$_RS_CAT_WORKERS_UNK" "jq unavailable to read dispatch ledger"
		else
			local entries="" sk="" repo="" issue="" wpid="" wtok="" wexp=""
			if entries=$(jq -sr --argjson now "$now_epoch" --arg sep "$_RS_SEP" "
				group_by(.session_key)[]
				| last
				| select(.status == \"in-flight\" and (.lease_phase // \"\") != \"terminal\")
				| select((.lease_expires_at // 0) == 0 or (.lease_expires_at // 0) >= \$now)
				| [(.session_key // \"\"), (.repo_slug // \"\"), (.issue_number // \"\" | tostring),
				   (.pid // 0 | tostring), (.owner_process_start // \"\"), (.lease_expires_at // 0 | tostring)]
				| ${_RS_JQ_JOIN_CLEAN}
			" "$ledger_file" 2>/dev/null); then
				while IFS="$_RS_SEP" read -r sk repo issue wpid wtok wexp; do
					[[ -n "$sk" ]] || continue
					local target="${repo}${issue:+#${issue}}"
					if [[ "$wpid" =~ $_RS_POS_INT_RE ]]; then
						local alive_rc=0
						_rs_pid_alive "$wpid" || alive_rc=$?
						if ((alive_rc == 2)); then
							_rs_append_item _RS_UNKNOWNS "$_RS_CAT_WORKERS_UNK" \
								"could not inspect process state for worker ${sk}${target:+ (${target})} (pid ${wpid})"
							continue
						elif ((alive_rc != 0)); then
							continue
						fi
						if [[ -n "$wtok" ]]; then
							local cur_tok=""
							cur_tok=$(_rs_ledger_start_token "$wpid") || cur_tok=""
							if [[ -n "$cur_tok" && "$cur_tok" != "$wtok" ]]; then
								continue
							fi
						fi
						if ((exclude_self)) && _rs_is_self_or_ancestor "$wpid"; then
							continue
						fi
						seen_worker_pids+="${wpid} "
					fi
					_rs_append_item _RS_BLOCKERS "headless_worker" \
						"in-flight worker ${sk}${target:+ (${target})}${wpid:+ pid ${wpid}}"
				done <<<"$entries"
			else
				_rs_append_item _RS_UNKNOWNS "$_RS_CAT_WORKERS_UNK" "dispatch ledger is unreadable or malformed"
			fi
		fi
	fi

	local ps_bin="" ps_out="" p="" pp="" st="" args=""
	ps_bin=$(_rs_ps_bin)
	if ps_out=$(LC_ALL=C "$ps_bin" -axo pid=,ppid=,stat=,args= 2>/dev/null); then
		while read -r p pp st args; do
			[[ "$p" =~ $_RS_POS_INT_RE && -n "$args" && "$st" != Z* ]] || continue
			[[ "$seen_worker_pids" != *" ${p} "* ]] || continue
			local matched=0
			case "$args" in
			*headless-runtime-worker.sh* | *"sandbox-exec-helper.sh"*"--worker-id"*) matched=1 ;;
			*"opencode "*"$_RS_RUN_ARG"* | *"opencode2 "*"$_RS_RUN_ARG"* | *"opencode-cli "*"$_RS_RUN_ARG"*) matched=1 ;;
			esac
			((matched)) || continue
			if ((exclude_self)) && _rs_is_self_or_ancestor "$p"; then
				continue
			fi
			seen_worker_pids+="${p} "
			local lbl="${args%% *}"
			lbl="${lbl##*/}"
			_rs_append_item _RS_BLOCKERS "headless_worker" \
				"live headless worker process ${lbl} (pid ${p})"
		done <<<"$ps_out"
	fi
	return 0
}

_rs_check_automations_into() {
	local now_epoch="$1" window_minutes="$2"
	((window_minutes > 0)) || return 0
	local jobs_dir="" launchd_dir="" systemd_dir="" crontab_file=""
	jobs_dir=$(_rs_deferred_jobs_dir)
	launchd_dir="${AIDEVOPS_RESTART_CHECK_LAUNCHD_DIR:-${HOME}/Library/LaunchAgents}"
	systemd_dir="${AIDEVOPS_RESTART_CHECK_SYSTEMD_DIR:-${HOME}/.config/systemd/user}"
	crontab_file="${AIDEVOPS_RESTART_CHECK_CRONTAB_FILE:-}"

	local probe_py="${_RS_SCRIPT_DIR}/lib/restart_safety_schedules.py"
	if command -v python3 >/dev/null 2>&1 && [[ -f "$probe_py" && ! -L "$probe_py" ]]; then
		local out=""
		if out=$(python3 "$probe_py" \
			--now-epoch "$now_epoch" \
			--window-minutes "$window_minutes" \
			--deferred-jobs-dir "$jobs_dir" \
			--launchd-dir "$launchd_dir" \
			--systemd-dir "$systemd_dir" \
			--crontab-file "$crontab_file" 2>/dev/null); then
			if command -v jq >/dev/null 2>&1; then
				local line='' kind='' label='' due='' detail=''
				while IFS="$_RS_SEP" read -r kind label due; do
					[[ -n "$kind" ]] || continue
					_rs_append_item _RS_BLOCKERS "automation_due" \
						"${label} (${kind}, due in $((due / 60))m${due:+ / ${due}s})"
				done < <(jq -r --arg sep "$_RS_SEP" '.blockers[]? | [.kind, .label, (.due_in_seconds | tostring)] | join($sep)' <<<"$out" 2>/dev/null || true)
				while IFS="$_RS_SEP" read -r kind detail; do
					[[ -n "$kind" ]] || continue
					_rs_append_item _RS_UNKNOWNS "$kind" "$detail"
				done < <(jq -r --arg sep "$_RS_SEP" '.unknowns[]? | [.kind, .detail] | join($sep)' <<<"$out" 2>/dev/null || true)
			else
				_rs_append_item _RS_UNKNOWNS "$_RS_CAT_AUTO_UNK" "jq unavailable to parse scheduled automations"
			fi
		else
			_rs_append_item _RS_UNKNOWNS "$_RS_CAT_AUTO_UNK" "failed to inspect scheduled automations"
		fi
	else
		_rs_append_item _RS_UNKNOWNS "$_RS_CAT_AUTO_UNK" "python3 or schedule probe unavailable to inspect scheduled automations"
	fi
	return 0
}

_rs_render_check_output() {
	local json_out="$1" quiet="$2" exit_code="$3" safe_bool="$4" status_label="$5"
	local now_epoch="$6" blocker_count="$7" unknown_count="$8" warning_count="$9"
	if ((json_out)); then
		if command -v jq >/dev/null 2>&1; then
			local b_json="" u_json="" w_json=""
			b_json=$(_rs_items_to_json "$_RS_BLOCKERS")
			u_json=$(_rs_items_to_json "$_RS_UNKNOWNS")
			w_json=$(_rs_items_to_json "$_RS_WARNINGS")
			jq -n \
				--argjson safe "$safe_bool" \
				--arg status "$status_label" \
				--argjson exit_code "$exit_code" \
				--argjson checked_epoch "$now_epoch" \
				--argjson blockers "$b_json" \
				--argjson unknowns "$u_json" \
				--argjson warnings "$w_json" \
				'{safe: $safe, status: $status, exit_code: $exit_code, checked_epoch: $checked_epoch, blockers: $blockers, unknowns: $unknowns, warnings: $warnings}'
		else
			printf '{"safe":%s,"status":"%s","exit_code":%s,"checked_epoch":%s}\n' \
				"$safe_bool" "$status_label" "$exit_code" "$now_epoch"
		fi
		return 0
	fi
	((quiet)) && return 0
	if ((exit_code == 0)); then
		printf 'SAFE: host restart check passed (0 blockers, 0 unknowns)\n'
	elif ((exit_code == 2)); then
		printf 'DO NOT RESTART: %s blocker(s), %s unknown(s)\n' "$blocker_count" "$unknown_count"
	else
		printf 'DO NOT RESTART (UNKNOWN): %s unverifiable check(s)\n' "$unknown_count"
	fi
	local cat='' detail=''
	if ((blocker_count > 0)); then
		printf 'Blockers:\n'
		while IFS="$_RS_SEP" read -r cat detail; do
			[[ -n "$cat" ]] && printf '  - [%s] %s\n' "$cat" "$detail"
		done <<<"$_RS_BLOCKERS"
	fi
	if ((unknown_count > 0)); then
		printf 'Unknown / unverifiable:\n'
		while IFS="$_RS_SEP" read -r cat detail; do
			[[ -n "$cat" ]] && printf '  - [%s] %s\n' "$cat" "$detail"
		done <<<"$_RS_UNKNOWNS"
	fi
	if ((warning_count > 0)); then
		printf 'Warnings (non-blocking):\n'
		while IFS="$_RS_SEP" read -r cat detail; do
			[[ -n "$cat" ]] && printf '  - [%s] %s\n' "$cat" "$detail"
		done <<<"$_RS_WARNINGS"
	fi
	return 0
}

cmd_check() {
	local json_out=0 quiet=0 exclude_self=0 check_workers=1 check_automations=1
	local window_minutes="${AIDEVOPS_RESTART_AUTOMATION_WINDOW_MINUTES:-$_RS_DEFAULT_AUTOMATION_WINDOW}"

	while [[ $# -gt 0 ]]; do
		local arg="$1"
		local optval="${2:-}"
		case "$arg" in
		--json) json_out=1; shift ;;
		--quiet | -q) quiet=1; shift ;;
		--exclude-self) exclude_self=1; shift ;;
		--no-workers) check_workers=0; shift ;;
		--no-automations) check_automations=0; shift ;;
		--window)
			[[ $# -ge 2 ]] || { printf '[ERROR] --window requires minutes\n' >&2; return 1; }
			window_minutes="$optval"
			shift 2
			;;
		help | --help | -h)
			cat <<'EOF'
Usage: aidevops restart-check [options]

Read-only host restart preflight. Exits 0 only when safe to restart; exits 2
when active work or holds block restart; exits 3 when any check is unknown.

Options:
  --json             Print structured JSON report
  --quiet, -q        Suppress text output (exit code only)
  --exclude-self     Ignore the calling session's own model turn (still blocks
                     on its background jobs, holds, or any other session)
  --window MINUTES   Lookahead window for due automations (default: 15; 0 disables)
  --no-workers       Skip headless worker inspection
  --no-automations   Skip scheduled automation inspection
EOF
			return 0
			;;
		*)
			printf '[ERROR] Unknown restart-check option: %s\n' "$arg" >&2
			return 1
			;;
		esac
	done

	if [[ ! "$window_minutes" =~ $_RS_UINT_RE ]]; then
		printf '[ERROR] --window must be a non-negative integer (minutes)\n' >&2
		return 1
	fi

	local now_epoch="" self_sid=""
	now_epoch=$(_rs_now_epoch)
	self_sid=$(_rs_current_session_id)

	_RS_BLOCKERS=""
	_RS_UNKNOWNS=""
	_RS_WARNINGS=""
	_RS_KNOWN_OC_PIDS=" "

	_rs_check_holds_into
	_rs_check_sessions_into "$exclude_self" "$self_sid"
	_rs_check_v2_service_and_heartbeats_into "$now_epoch" "$exclude_self" "$self_sid"
	((check_workers)) && _rs_check_workers_into "$now_epoch" "$exclude_self"
	((check_automations)) && _rs_check_automations_into "$now_epoch" "$window_minutes"

	local blocker_count=0 unknown_count=0 warning_count=0
	[[ -n "${_RS_BLOCKERS//[[:space:]]/}" ]] && blocker_count=$(printf '%s\n' "$_RS_BLOCKERS" | wc -l | tr -d ' ')
	[[ -n "${_RS_UNKNOWNS//[[:space:]]/}" ]] && unknown_count=$(printf '%s\n' "$_RS_UNKNOWNS" | wc -l | tr -d ' ')
	[[ -n "${_RS_WARNINGS//[[:space:]]/}" ]] && warning_count=$(printf '%s\n' "$_RS_WARNINGS" | wc -l | tr -d ' ')

	local exit_code=0 safe_bool="true" status_label="SAFE"
	if ((blocker_count > 0)); then
		exit_code=2
		safe_bool="false"
		status_label="BLOCKED"
	elif ((unknown_count > 0)); then
		exit_code=3
		safe_bool="false"
		status_label="UNKNOWN"
	fi

	_rs_render_check_output "$json_out" "$quiet" "$exit_code" "$safe_bool" "$status_label" \
		"$now_epoch" "$blocker_count" "$unknown_count" "$warning_count"
	return "$exit_code"
}

cmd_guard() {
	local check_args=()
	while [[ $# -gt 0 ]]; do
		local arg="$1"
		local optval="${2:-}"
		case "$arg" in
		--) shift; break ;;
		--window)
			[[ $# -ge 2 ]] || { printf '[ERROR] --window requires minutes\n' >&2; return 1; }
			check_args+=("$arg" "$optval")
			shift 2
			;;
		--exclude-self | --no-workers | --no-automations | --quiet | -q)
			check_args+=("$arg")
			shift
			;;
		help | --help | -h)
			cat <<'EOF'
Usage: aidevops restart-guard [restart-check options] -- <command...>

Re-runs `aidevops restart-check` immediately before executing <command...>.
Refuses to run the command if any blocker or unknown state is present.
EOF
			return 0
			;;
		*)
			printf '[ERROR] Pass -- before the command to execute (unknown option: %s)\n' "$arg" >&2
			return 1
			;;
		esac
	done
	if [[ $# -eq 0 ]]; then
		printf '[ERROR] restart-guard requires a command after --\n' >&2
		return 1
	fi
	local rc=0
	cmd_check ${check_args[@]+"${check_args[@]}"} || rc=$?
	if ((rc != 0)); then
		printf '[ERROR] Refusing to execute command because restart-check failed (exit %s)\n' "$rc" >&2
		return "$rc"
	fi
	exec "$@"
}

cmd_help() {
	cat <<'EOF'
restart-safety-helper.sh — Host and service restart safety (GH#43690)

Usage:
  restart-safety-helper.sh check [options]       Read-only host restart check
  restart-safety-helper.sh hold <subcmd> [opts]  Manage restart holds (set/clear/list/check)
  restart-safety-helper.sh guard [opts] -- <cmd> Re-verify restart-check immediately before running <cmd>
  restart-safety-helper.sh help

CLI shortcuts:
  aidevops restart-check [options]
  aidevops restart-hold <set|clear|list|check> [options]
  aidevops restart-guard [options] -- <command...>
EOF
	return 0
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
	_rs_cmd="${1:-check}"
	[[ $# -gt 0 ]] && shift
	case "$_rs_cmd" in
	check) cmd_check "$@" ;;
	hold) cmd_hold "$@" ;;
	guard) cmd_guard "$@" ;;
	help | --help | -h) cmd_help ;;
	*)
		printf '[ERROR] Unknown command: %s (try: check, hold, guard, help)\n' "$_rs_cmd" >&2
		exit 1
		;;
	esac
	exit $?
fi
