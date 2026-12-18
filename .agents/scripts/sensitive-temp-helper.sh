#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# Managed Sensitive Temporary Artifact Helpers
# =============================================================================
# Creates private framework-owned temporary directories and starts detached
# cleanup guardians. Callers still remove artifacts synchronously; guardians
# cover SIGKILL/abrupt parent loss and enforce a bounded maximum lifetime.

[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

[[ -n "${_SENSITIVE_TEMP_HELPER_LOADED:-}" ]] && return 0
_SENSITIVE_TEMP_HELPER_LOADED=1
_AIDEVOPS_SENSITIVE_TEMP_UNKNOWN="unknown"

_aidevops_sensitive_temp_reject() {
	local component="$1"
	local owner_uid="$2"
	local mode="$3"
	local reason="$4"
	printf '[sensitive-temp] rejected component=%q owner_uid=%s mode=%s reason=%s\n' \
		"$component" "${owner_uid:-$_AIDEVOPS_SENSITIVE_TEMP_UNKNOWN}" \
		"${mode:-$_AIDEVOPS_SENSITIVE_TEMP_UNKNOWN}" "$reason" >&2
	return 1
}

_aidevops_sensitive_temp_stat_owner_uid() {
	local path="$1"
	local owner_uid=""
	owner_uid=$(stat -c '%u' "$path" 2>/dev/null || true)
	if [[ ! "$owner_uid" =~ ^[0-9]+$ ]]; then
		owner_uid=$(stat -f '%u' "$path" 2>/dev/null || true)
	fi
	[[ "$owner_uid" =~ ^[0-9]+$ ]] || return 1
	printf '%s\n' "$owner_uid"
	return 0
}

_aidevops_sensitive_temp_stat_mode() {
	local path="$1"
	local bsd_format="$2"
	local mode=""
	mode=$(stat -c '%a' "$path" 2>/dev/null || true)
	if [[ ! "$mode" =~ ^[0-7]{3,6}$ ]]; then
		mode=$(stat -f "$bsd_format" "$path" 2>/dev/null || true)
	fi
	[[ "$mode" =~ ^[0-7]{3,6}$ ]] || return 1
	printf '%s\n' "$mode"
	return 0
}

_aidevops_sensitive_temp_physical_path_is_safe() {
	local candidate="$1"
	local remainder="${candidate#/}"
	local current=""
	local component=""
	local mode=""
	local owner_uid=""
	local current_uid=""
	local mode_value=0
	local is_final=0

	if [[ "$candidate" != /* || "$candidate" == "/" ]]; then
		_aidevops_sensitive_temp_reject "$candidate" "$_AIDEVOPS_SENSITIVE_TEMP_UNKNOWN" \
			"$_AIDEVOPS_SENSITIVE_TEMP_UNKNOWN" "absolute_non_root_path_required"
		return 1
	fi
	current_uid=$(id -u) || {
		_aidevops_sensitive_temp_reject "$candidate" "$_AIDEVOPS_SENSITIVE_TEMP_UNKNOWN" \
			"$_AIDEVOPS_SENSITIVE_TEMP_UNKNOWN" "current_uid_unavailable"
		return 1
	}
	while [[ -n "$remainder" ]]; do
		component="${remainder%%/*}"
		if [[ "$remainder" == */* ]]; then
			remainder="${remainder#*/}"
		else
			remainder=""
		fi
		if [[ -z "$component" || "$component" == "." || "$component" == ".." ]]; then
			_aidevops_sensitive_temp_reject "${current}/${component}" "$_AIDEVOPS_SENSITIVE_TEMP_UNKNOWN" \
				"$_AIDEVOPS_SENSITIVE_TEMP_UNKNOWN" "invalid_path_component"
			return 1
		fi
		current="${current}/${component}"
		if [[ ! -d "$current" || -L "$current" ]]; then
			_aidevops_sensitive_temp_reject "$current" "$_AIDEVOPS_SENSITIVE_TEMP_UNKNOWN" \
				"$_AIDEVOPS_SENSITIVE_TEMP_UNKNOWN" "missing_non_directory_or_symlink_component"
			return 1
		fi
		owner_uid=$(_aidevops_sensitive_temp_stat_owner_uid "$current") || {
			_aidevops_sensitive_temp_reject "$current" "$_AIDEVOPS_SENSITIVE_TEMP_UNKNOWN" \
				"$_AIDEVOPS_SENSITIVE_TEMP_UNKNOWN" "owner_stat_failed"
			return 1
		}
		# BSD %Lp omits special bits; %p retains the sticky bit (and file type).
		# GNU %a returns permission bits only. The masks below work for either.
		mode=$(_aidevops_sensitive_temp_stat_mode "$current" '%p') || {
			_aidevops_sensitive_temp_reject "$current" "$owner_uid" \
				"$_AIDEVOPS_SENSITIVE_TEMP_UNKNOWN" "mode_stat_failed"
			return 1
		}
		if [[ ! "$owner_uid" =~ ^[0-9]+$ || ! "$mode" =~ ^[0-7]{3,6}$ ]]; then
			_aidevops_sensitive_temp_reject "$current" "$owner_uid" "$mode" "invalid_owner_or_mode"
			return 1
		fi
		if [[ "$owner_uid" != "0" && "$owner_uid" != "$current_uid" ]]; then
			_aidevops_sensitive_temp_reject "$current" "$owner_uid" "$mode" "foreign_owned_component"
			return 1
		fi
		mode_value=$((8#$mode))
		[[ -z "$remainder" ]] && is_final=1 || is_final=0
		if ((mode_value & 0022)); then
			if [[ "$is_final" -eq 1 ]]; then
				_aidevops_sensitive_temp_reject "$current" "$owner_uid" "$mode" "writable_sensitive_root"
				return 1
			fi
			if ! ((mode_value & 01000)); then
				_aidevops_sensitive_temp_reject "$current" "$owner_uid" "$mode" "writable_non_sticky_ancestor"
				return 1
			fi
		fi
	done
	return 0
}

aidevops_sensitive_temp_root() {
	# AIDEVOPS_TEMP_DIR is intentionally not used here: it is the collaborative
	# framework workspace and may legitimately inherit a group-friendly umask.
	# Sensitive runtime output instead uses a private sibling hierarchy whose
	# nearest mutable ancestor is created under umask 077.
	local configured_root="${AIDEVOPS_SENSITIVE_TEMP_DIR:-${HOME:?}/.aidevops-private/tmp}"
	local temp_root=""
	local owner_uid=""
	local current_uid=""
	local mode=""

	if [[ "$configured_root" != /* || "$configured_root" == "/" ]]; then
		_aidevops_sensitive_temp_reject "$configured_root" "$_AIDEVOPS_SENSITIVE_TEMP_UNKNOWN" \
			"$_AIDEVOPS_SENSITIVE_TEMP_UNKNOWN" "configured_root_must_be_absolute"
		return 1
	fi
	if [[ "$configured_root" == *$'\n'* || "$configured_root" == *$'\r'* || "$configured_root" == *$'\t'* ]]; then
		_aidevops_sensitive_temp_reject "$configured_root" "$_AIDEVOPS_SENSITIVE_TEMP_UNKNOWN" \
			"$_AIDEVOPS_SENSITIVE_TEMP_UNKNOWN" "configured_root_contains_control_character"
		return 1
	fi
	if [[ -L "$configured_root" ]]; then
		_aidevops_sensitive_temp_reject "$configured_root" "$_AIDEVOPS_SENSITIVE_TEMP_UNKNOWN" \
			"$_AIDEVOPS_SENSITIVE_TEMP_UNKNOWN" "configured_root_is_symlink"
		return 1
	fi
	(umask 077 && mkdir -p "$configured_root") || {
		_aidevops_sensitive_temp_reject "$configured_root" "$_AIDEVOPS_SENSITIVE_TEMP_UNKNOWN" \
			"$_AIDEVOPS_SENSITIVE_TEMP_UNKNOWN" "configured_root_creation_failed"
		return 1
	}
	if [[ ! -d "$configured_root" || -L "$configured_root" ]]; then
		_aidevops_sensitive_temp_reject "$configured_root" "$_AIDEVOPS_SENSITIVE_TEMP_UNKNOWN" \
			"$_AIDEVOPS_SENSITIVE_TEMP_UNKNOWN" "configured_root_not_private_directory"
		return 1
	fi
	temp_root=$(cd "$configured_root" 2>/dev/null && pwd -P) || {
		_aidevops_sensitive_temp_reject "$configured_root" "$_AIDEVOPS_SENSITIVE_TEMP_UNKNOWN" \
			"$_AIDEVOPS_SENSITIVE_TEMP_UNKNOWN" "configured_root_resolution_failed"
		return 1
	}
	_aidevops_sensitive_temp_physical_path_is_safe "$temp_root" || return 1
	current_uid=$(id -u) || {
		_aidevops_sensitive_temp_reject "$temp_root" "$_AIDEVOPS_SENSITIVE_TEMP_UNKNOWN" \
			"$_AIDEVOPS_SENSITIVE_TEMP_UNKNOWN" "current_uid_unavailable"
		return 1
	}
	owner_uid=$(_aidevops_sensitive_temp_stat_owner_uid "$temp_root") || {
		_aidevops_sensitive_temp_reject "$temp_root" "$_AIDEVOPS_SENSITIVE_TEMP_UNKNOWN" \
			"$_AIDEVOPS_SENSITIVE_TEMP_UNKNOWN" "owner_stat_failed"
		return 1
	}
	if [[ "$owner_uid" != "$current_uid" ]]; then
		_aidevops_sensitive_temp_reject "$temp_root" "$owner_uid" \
			"$_AIDEVOPS_SENSITIVE_TEMP_UNKNOWN" "sensitive_root_not_current_user_owned"
		return 1
	fi
	chmod 700 "$temp_root" || {
		_aidevops_sensitive_temp_reject "$temp_root" "$owner_uid" \
			"$_AIDEVOPS_SENSITIVE_TEMP_UNKNOWN" "sensitive_root_chmod_failed"
		return 1
	}
	mode=$(_aidevops_sensitive_temp_stat_mode "$temp_root" '%Lp') || {
		_aidevops_sensitive_temp_reject "$temp_root" "$owner_uid" \
			"$_AIDEVOPS_SENSITIVE_TEMP_UNKNOWN" "mode_stat_failed"
		return 1
	}
	if [[ "$mode" != "700" ]]; then
		_aidevops_sensitive_temp_reject "$temp_root" "$owner_uid" "$mode" "sensitive_root_mode_not_700"
		return 1
	fi
	printf '%s\n' "$temp_root"
	return 0
}

aidevops_sensitive_temp_create_dir() {
	local purpose="$1"
	local temp_root=""
	[[ "$purpose" =~ ^[a-z0-9-]+$ ]] || return 1
	temp_root=$(aidevops_sensitive_temp_root) || return 1
	(umask 077 && mktemp -d "${temp_root}/aidevops-${purpose}.XXXXXX") || return 1
	return 0
}

# Start a detached process that removes one managed path when its owner exits
# or the retention deadline expires. Only the path is passed to the guardian;
# artifact contents never enter argv, stdout, stderr, or logs.
aidevops_sensitive_temp_start_guardian() {
	local guarded_path="$1"
	local owner_pid="$2"
	local max_age_seconds="$3"
	local poll_seconds="$4"
	local managed_temp_root=""
	local guarded_parent="${guarded_path%/*}"
	local guarded_name="${guarded_path##*/}"
	managed_temp_root=$(aidevops_sensitive_temp_root) || return 1

	[[ "$guarded_path" == /* && "$guarded_parent" == "$managed_temp_root" ]] || return 1
	[[ "$guarded_name" == aidevops-* && "$guarded_name" != */* ]] || return 1
	[[ -e "$guarded_path" && ! -L "$guarded_path" ]] || return 1
	[[ "$owner_pid" =~ ^[1-9][0-9]*$ ]] || return 1
	[[ "$max_age_seconds" =~ ^[1-9][0-9]*$ ]] || return 1
	[[ "$poll_seconds" =~ ^[1-9][0-9]*$ ]] || return 1
	command -v python3 >/dev/null 2>&1 || return 1

	(
		exec python3 - "$guarded_path" "$owner_pid" "$max_age_seconds" "$poll_seconds" \
			"$managed_temp_root" </dev/null >/dev/null 2>&1 <<'PY'
import os
import shutil
import signal
import stat
import sys
import time

path, owner_text, max_age_text, poll_text, managed_root = sys.argv[1:]
owner_pid = int(owner_text)
max_age = int(max_age_text)
poll = int(poll_text)
parent = os.path.realpath(os.path.dirname(path))
name = os.path.basename(path)
if parent != os.path.realpath(managed_root) or not name.startswith("aidevops-"):
    raise SystemExit(1)

try:
    os.setsid()
except OSError:
    pass

def cleanup():
    try:
        mode = os.lstat(path).st_mode
    except FileNotFoundError:
        return True
    try:
        if stat.S_ISDIR(mode) and not stat.S_ISLNK(mode):
            shutil.rmtree(path)
        else:
            os.unlink(path)
    except FileNotFoundError:
        return True
    except OSError:
        return False
    return not os.path.lexists(path)

def cleanup_until(cleanup_deadline):
    while True:
        if cleanup():
            return True
        if time.monotonic() >= cleanup_deadline:
            return False
        time.sleep(min(poll, 1))

def stop(_signum, _frame):
    for signum in (signal.SIGHUP, signal.SIGINT, signal.SIGTERM):
        signal.signal(signum, signal.SIG_IGN)
    cleanup_ok = cleanup_until(time.monotonic() + max(60, poll * 5))
    raise SystemExit(0 if cleanup_ok else 1)

for signum in (signal.SIGHUP, signal.SIGINT, signal.SIGTERM):
    signal.signal(signum, stop)

deadline = time.monotonic() + max_age
while time.monotonic() < deadline:
    try:
        os.kill(owner_pid, 0)
    except (ProcessLookupError, PermissionError):
        break
    if not os.path.lexists(path):
        raise SystemExit(0)
    time.sleep(poll)
cleanup_ok = cleanup_until(time.monotonic() + max(60, poll * 5))
raise SystemExit(0 if cleanup_ok else 1)
PY
	) &
	local guardian_pid=$!
	disown "$guardian_pid" 2>/dev/null || true
	return 0
}

aidevops_sensitive_temp_cleanup() {
	local guarded_path="$1"
	local managed_temp_root=""
	local guarded_parent="${guarded_path%/*}"
	local guarded_name="${guarded_path##*/}"
	managed_temp_root=$(aidevops_sensitive_temp_root) || return 1
	[[ "$guarded_path" == /* && "$guarded_parent" == "$managed_temp_root" ]] || return 1
	[[ "$guarded_name" == aidevops-* && "$guarded_name" != */* ]] || return 1
	rm -rf -- "$guarded_path" || return 1
	[[ ! -e "$guarded_path" && ! -L "$guarded_path" ]] || return 1
	return 0
}

# Backstop guardians lost to reboot: only expire framework entries after at
# least a day, and retain directories with fresh content or any symlink.
aidevops_sensitive_temp_sweep_stale() {
	local root=""
	local max_age_seconds="${HEADLESS_RUNTIME_TEMP_MAX_AGE_SECONDS:-25200}"
	local exclusion=""
	root=$(aidevops_sensitive_temp_root) || return 0
	if [[ "$(uname -s)" == "Darwin" ]] && command -v tmutil >/dev/null 2>&1; then
		exclusion=$(tmutil isexcluded "$root" 2>/dev/null) || exclusion=""
		case "$exclusion" in
		"[Included]"*) tmutil addexclusion "$root" >/dev/null 2>&1 || true ;;
		esac
	fi
	command -v python3 >/dev/null 2>&1 || return 0
	[[ "$max_age_seconds" =~ ^[0-9]+$ ]] || max_age_seconds=25200
	python3 - "$root" "$max_age_seconds" <<'PY' 2>/dev/null || true
import os
import shutil
import stat
import sys
import time

root = sys.argv[1]
cutoff = time.time() - max(86400, 2 * int(sys.argv[2]))

def walk_error(error):
    raise error

def stale(path, directory_fd=None):
    info = os.stat(path, dir_fd=directory_fd, follow_symlinks=False)
    return not stat.S_ISLNK(info.st_mode) and info.st_mtime < cutoff

try:
    names = os.listdir(root)
except OSError:
    names = []
for name in names:
    if not name.startswith("aidevops-"):
        continue
    path = os.path.join(root, name)
    try:
        if not stale(path):
            continue
        if stat.S_ISDIR(os.lstat(path).st_mode):
            # fwalk is the descriptor-relative, no-follow variant of walk:
            # a directory replaced by a symlink cannot redirect the scan.
            if not shutil.rmtree.avoids_symlink_attacks:
                continue
            old_tree = True
            for _parent, dirs, files, directory_fd in os.fwalk(
                path, follow_symlinks=False, onerror=walk_error
            ):
                if not stale(".", directory_fd) or any(
                    not stale(child, directory_fd) for child in dirs + files
                ):
                    old_tree = False
                    break
            if old_tree:
                shutil.rmtree(path)
        else:
            os.unlink(path)
    except FileNotFoundError:
        pass  # A guardian or another sweep removed it first.
    except OSError:
        pass  # Best effort; retry on the next pulse launch.
PY
	return 0
}

# Fail-closed orphan sweep for entries whose guardian died with its cgroup
# (systemd KillMode=control-group). Usage: [--dry-run|--apply]
# [--min-age-seconds N] (default 86400, floor 3600). Only direct, non-symlink
# aidevops-* children are considered; an entry is skipped when its newest
# content is younger than the floor or a live PID is recorded in an
# optional `.owner-pid` file. Prints counts and bytes only, never contents.
aidevops_sensitive_temp_sweep() {
	local mode="dry-run"
	local min_age="${AIDEVOPS_SENSITIVE_TEMP_ORPHAN_MIN_AGE_SECONDS:-86400}"
	local root=""
	while [[ $# -gt 0 ]]; do
		local arg="$1"
		case "$arg" in
		--dry-run) mode="dry-run" ;;
		--apply) mode="apply" ;;
		--min-age-seconds)
			min_age="${2:-}"
			shift
			;;
		*) return 2 ;;
		esac
		shift
	done
	[[ "$min_age" =~ ^[0-9]+$ ]] || return 2
	((min_age >= 3600)) || min_age=3600
	root=$(aidevops_sensitive_temp_root) || return 1
	command -v python3 >/dev/null 2>&1 || return 1
	python3 - "$root" "$mode" "$min_age" <<'PY'
import os
import shutil
import stat
import sys
import time

PREFIX = "aidevops" + "-"
root, mode, min_age = sys.argv[1], sys.argv[2], int(sys.argv[3])
cutoff = time.time() - min_age
count = 0
reclaimed = 0
failed = 0

def owner_alive(path):
    try:
        fd = os.open(os.path.join(path, ".owner-pid"), os.O_RDONLY | os.O_NOFOLLOW)
        with os.fdopen(fd) as handle:
            pid = int(handle.read(32).strip())
    except (OSError, ValueError):
        return False
    if pid < 1:
        return False
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    return True

def measure(path):
    newest = 0.0
    size = 0
    for _p, dirs, files, dfd in os.fwalk(path, follow_symlinks=False):
        for child in [None] + dirs + files:
            info = os.stat(child if child else ".", dir_fd=dfd, follow_symlinks=False)
            newest = max(newest, info.st_mtime)
            size += info.st_size
    return newest, size

for name in sorted(os.listdir(root)):
    if not name.startswith(PREFIX):
        continue
    path = os.path.join(root, name)
    try:
        info = os.lstat(path)
        if stat.S_ISLNK(info.st_mode):
            continue
        if stat.S_ISDIR(info.st_mode):
            if not shutil.rmtree.avoids_symlink_attacks:
                continue
            newest, size = measure(path)
            if newest >= cutoff or owner_alive(path):
                continue
        else:
            if info.st_mtime >= cutoff:
                continue
            size = info.st_size
        count += 1
        reclaimed += size
        if mode == "apply":
            if stat.S_ISDIR(info.st_mode):
                shutil.rmtree(path)
            else:
                os.unlink(path)
        print("[sensitive-temp] candidate %s" % name)
    except FileNotFoundError:
        continue
    except OSError:
        failed += 1
print("[sensitive-temp] mode=%s candidates=%d bytes=%d failed=%d" % (mode, count, reclaimed, failed))
sys.exit(1 if failed else 0)
PY
	return $?
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
	case "${1:-}" in
	sweep)
		shift
		aidevops_sensitive_temp_sweep "$@"
		exit $?
		;;
	*)
		printf 'Usage: %s sweep [--dry-run|--apply] [--min-age-seconds N]\n' "${0##*/}" >&2
		exit 2
		;;
	esac
fi
