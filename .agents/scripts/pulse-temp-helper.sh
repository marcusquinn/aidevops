#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

# Pulse temporary workspace helpers (t3619).
# Use a per-user runtime directory for pulse worker scratch/log files. Plain
# /tmp/pulse-*.log names collide across multiple aidevops users on one server;
# this helper prefers XDG_RUNTIME_DIR when available and falls back to the
# aidevops user workspace on macOS, cron, SSH, and headless sessions.

[[ -n "${_PULSE_TEMP_HELPER_LOADED:-}" ]] && return 0
_PULSE_TEMP_HELPER_LOADED=1

aidevops_pulse_tmp_root() {
	local root=""
	if [[ -n "${AIDEVOPS_PULSE_TMP_DIR:-}" ]]; then
		root="$AIDEVOPS_PULSE_TMP_DIR"
	elif [[ -n "${XDG_RUNTIME_DIR:-}" && -d "${XDG_RUNTIME_DIR:-}" && -w "${XDG_RUNTIME_DIR:-}" ]]; then
		root="${XDG_RUNTIME_DIR}/aidevops/pulse"
	else
		root="${HOME}/.aidevops/.agent-workspace/tmp/pulse"
	fi
	mkdir -p "$root" 2>/dev/null || return 1
	chmod 700 "$root" || return 1
	printf '%s\n' "$root"
	return 0
}

aidevops_pulse_worker_log_path() {
	local repo_slug="$1"
	local issue_number="$2"
	local root="" safe_slug=""
	root=$(aidevops_pulse_tmp_root) || return 1
	safe_slug=$(printf '%s' "$repo_slug" | tr '/:' '--')
	printf '%s/pulse-%s-%s.log\n' "$root" "$safe_slug" "$issue_number"
	return 0
}

aidevops_pulse_worker_log_fallback_path() {
	local issue_number="$1"
	local root=""
	root=$(aidevops_pulse_tmp_root) || return 1
	printf '%s/pulse-%s.log\n' "$root" "$issue_number"
	return 0
}

aidevops_pulse_worker_log_candidates() {
	local repo_slug="$1"
	local issue_number="$2"
	local primary="" fallback=""
	primary=$(aidevops_pulse_worker_log_path "$repo_slug" "$issue_number") || return 1
	fallback=$(aidevops_pulse_worker_log_fallback_path "$issue_number") || return 1
	printf '%s\n%s\n' "$primary" "$fallback"
	return 0
}

# Best-effort removal of stale direct children of research-staging (GH#38366).
# A child is stale when its own mtime and its newest descendant mtime are older
# than AIDEVOPS_RESEARCH_STAGING_MAX_AGE_DAYS (default 7). Never follows symlinks.
# Every worker dispatch calls this; a full walk (60k entries took 1.2s) is
# needed at most hourly for a 7-day retention (t19021). Interval 0 = every call.
_aidevops_research_staging_sweep() {
	local staging="$1"
	local max_age_days="${AIDEVOPS_RESEARCH_STAGING_MAX_AGE_DAYS:-7}"
	local interval="${AIDEVOPS_RESEARCH_STAGING_SWEEP_INTERVAL_SECONDS:-3600}"
	[[ "$max_age_days" =~ ^[0-9]+$ ]] || max_age_days=7
	[[ "$interval" =~ ^[0-9]+$ ]] || interval=3600
	[[ -d "$staging" && ! -L "$staging" ]] || return 0
	command -v python3 >/dev/null 2>&1 || return 0
	python3 - "$staging" "$max_age_days" "${staging}.sweep-stamp" "$interval" <<'PY' 2>/dev/null || true
import os
import shutil
import sys
import time

root = sys.argv[1]
max_age = int(sys.argv[2]) * 86400
stamp = sys.argv[3]
interval = int(sys.argv[4])
now = time.time()

if os.path.islink(stamp):
    sys.exit(0)
try:
    if interval > 0 and 0 <= now - os.lstat(stamp).st_mtime < interval:
        sys.exit(0)
except OSError:
    pass
try:
    with open(stamp, 'a'):
        pass
    os.utime(stamp)
except OSError:
    pass


def newest_mtime(path, st):
    newest = st.st_mtime
    for dirpath, dirnames, filenames in os.walk(path, followlinks=False):
        for name in dirnames + filenames:
            try:
                newest = max(newest, os.lstat(os.path.join(dirpath, name)).st_mtime)
            except OSError:
                pass
    return newest


for name in os.listdir(root):
    path = os.path.join(root, name)
    try:
        st = os.lstat(path)
        newest = st.st_mtime
        if os.path.isdir(path) and not os.path.islink(path):
            newest = newest_mtime(path, st)
        if now - newest <= max_age:
            continue
        if os.path.isdir(path) and not os.path.islink(path):
            shutil.rmtree(path, ignore_errors=True)
        else:
            os.unlink(path)
    except OSError:
        continue
PY
	return 0
}

# Per-sweep timing (GH#41202). Records `cleanup.<sweep>` rows in the dispatch
# stage log when dispatch-stage-instrument.sh is loaded, so a future stall can
# be attributed to one sweep. Silent no-op otherwise; never changes the rc.
_aidevops_pulse_tmp_sweep_timed() {
	local sweep_name="$1"
	shift
	local t0=0
	if declare -F _ds_now_ns >/dev/null 2>&1 && declare -F _ds_record >/dev/null 2>&1; then
		t0=$(_ds_now_ns) || t0=0
	fi
	"$@" || true
	if [[ "$t0" =~ ^[1-9][0-9]*$ ]]; then
		_ds_record 0 "pulse/tmp-cleanup" "cleanup.${sweep_name}" "$t0" || true
	fi
	return 0
}

_aidevops_pulse_tmp_sweep_logs() {
	local root="$1"
	local max_age_minutes="$2"
	command -v python3 >/dev/null 2>&1 || return 0
	# Best-effort cleanup with exact minutes on macOS/Linux. Files currently open
	# by a worker are normally newer than the age threshold and therefore kept.
	python3 - "$root" "$max_age_minutes" <<'PY' 2>/dev/null || true
import os
import sys
import time

root = sys.argv[1]
max_age_seconds = int(sys.argv[2]) * 60
now = time.time()
for name in os.listdir(root):
    if not (name.startswith("pulse-") and name.endswith(".log")):
        continue
    path = os.path.join(root, name)
    try:
        st = os.lstat(path)
    except OSError:
        continue
    if now - st.st_mtime <= max_age_seconds:
        continue
    try:
        os.unlink(path)
    except OSError:
        pass
PY
	return 0
}

_aidevops_pulse_tmp_sweep_todo_workspaces() {
	local helper="" temp_root=""
	helper="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/pulse-todo-sync-workspace.sh"
	[[ -f "$helper" ]] || return 0
	# shellcheck source=pulse-todo-sync-workspace.sh
	source "$helper"
	temp_root="${AIDEVOPS_TEMP_DIR:-${HOME}/.aidevops/.agent-workspace/tmp}"
	AIDEVOPS_TEMP_DIR="$temp_root" \
		PULSE_TODO_SYNC_STALE_CLEANUP_MODE="${PULSE_TODO_SYNC_STALE_CLEANUP_MODE:-delete}" \
		_ptsw_sweep_stale_workspaces >/dev/null || true
	return 0
}

_aidevops_pulse_tmp_sweep_sensitive() {
	local helper=""
	helper="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/sensitive-temp-helper.sh"
	[[ -f "$helper" ]] || return 0
	# shellcheck source=sensitive-temp-helper.sh
	source "$helper"
	aidevops_sensitive_temp_sweep_stale >/dev/null 2>&1 || true
	return 0
}

# Unconditional cleanup: runs every sweep now. Not for the per-launch path
# (GH#41202); pulse cycles call aidevops_pulse_tmp_cleanup_throttled instead.
aidevops_pulse_tmp_cleanup() {
	local max_age_minutes="${1:-2880}"
	local root=""
	local temp_root=""
	[[ "$max_age_minutes" =~ ^[0-9]+$ ]] || max_age_minutes=2880
	root=$(aidevops_pulse_tmp_root) || return 0
	temp_root="${AIDEVOPS_TEMP_DIR:-${HOME}/.aidevops/.agent-workspace/tmp}"
	_aidevops_pulse_tmp_sweep_timed "pulse_logs" _aidevops_pulse_tmp_sweep_logs "$root" "$max_age_minutes"
	_aidevops_pulse_tmp_sweep_timed "research_staging" _aidevops_research_staging_sweep "${temp_root}/research-staging"
	_aidevops_pulse_tmp_sweep_timed "todo_sync_workspaces" _aidevops_pulse_tmp_sweep_todo_workspaces
	_aidevops_pulse_tmp_sweep_timed "sensitive_temp" _aidevops_pulse_tmp_sweep_sensitive
	return 0
}

# Returns 0 when the stamp records a run newer than the interval.
_aidevops_pulse_tmp_cleanup_stamp_fresh() {
	local stamp="$1"
	local now="$2"
	local interval="$3"
	local last=""
	[[ "$interval" -gt 0 && -f "$stamp" ]] || return 1
	[[ -r "$stamp" ]] && { read -r last <"$stamp" || last=""; }
	[[ "$last" =~ ^[0-9]+$ && "$now" -ge "$last" && $((now - last)) -lt "$interval" ]] || return 1
	return 0
}

# Interval-stamped, single-flight wrapper (GH#41202), the same shape as
# gh_sweep_orphan_temps in gh-api-instrument.sh. Run once per pulse cycle, never
# per worker launch: concurrent launches each ran the unbounded sweeps and one
# hang cost the whole dispatch round. A peer holding the lock, or a recent
# stamp, makes this a no-op. Override: AIDEVOPS_PULSE_TMP_CLEANUP_INTERVAL_SECONDS
# (default 300; 0 = every call), AIDEVOPS_PULSE_TMP_CLEANUP_LOCK_TTL_MINUTES (30).
aidevops_pulse_tmp_cleanup_throttled() {
	local max_age_minutes="${1:-2880}"
	local interval="${AIDEVOPS_PULSE_TMP_CLEANUP_INTERVAL_SECONDS:-300}"
	local lock_ttl="${AIDEVOPS_PULSE_TMP_CLEANUP_LOCK_TTL_MINUTES:-30}"
	local root="" stamp="" lock="" now="" owner="" attempt=0 expired=0
	[[ "$interval" =~ ^[0-9]+$ ]] || interval=300
	[[ "$lock_ttl" =~ ^[1-9][0-9]*$ ]] || lock_ttl=30
	root=$(aidevops_pulse_tmp_root) || return 0
	stamp="${root}/.tmp-cleanup.stamp"
	lock="${root}/.tmp-cleanup.lock"
	[[ ! -L "$stamp" && ! -L "$lock" ]] || return 0
	now=$(date +%s) || return 0
	[[ "$now" =~ ^[0-9]+$ ]] || return 0
	if _aidevops_pulse_tmp_cleanup_stamp_fresh "$stamp" "$now" "$interval"; then
		return 0
	fi
	while ! mkdir "$lock" 2>/dev/null; do
		attempt=$((attempt + 1))
		[[ "$attempt" -le 1 ]] || return 0
		owner=""
		[[ -r "${lock}/pid" ]] && { read -r owner <"${lock}/pid" || owner=""; }
		expired=0
		[[ -n "$(find "$lock" -maxdepth 0 -mmin "+${lock_ttl}" 2>/dev/null)" ]] && expired=1
		# Reclaim only a lock whose owner is confirmed dead or that outlived the
		# TTL. A lock with no readable owner may be mid-creation (mkdir done, pid
		# not yet written), so it holds until the TTL: skip, never wait.
		if [[ "$expired" -eq 0 ]]; then
			[[ "$owner" =~ ^[1-9][0-9]*$ ]] || return 0
			kill -0 "$owner" 2>/dev/null && return 0
		fi
		rm -rf "$lock" 2>/dev/null || return 0
	done
	printf '%s\n' "$$" >"${lock}/pid" 2>/dev/null || true
	# Re-check under the lock: a peer may have finished between check and mkdir.
	now=$(date +%s) || now=0
	if [[ "$now" =~ ^[1-9][0-9]*$ ]] && ! _aidevops_pulse_tmp_cleanup_stamp_fresh "$stamp" "$now" "$interval"; then
		# Stamp before sweeping so an interrupted run is not retried at once.
		printf '%s\n' "$now" >"$stamp" 2>/dev/null || true
		aidevops_pulse_tmp_cleanup "$max_age_minutes" || true
	fi
	rm -rf "$lock" 2>/dev/null || true
	return 0
}
