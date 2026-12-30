#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Shared filesystem-capacity checks for worktree creation and dispatch.

[[ -n "${_AIDEVOPS_DISK_CAPACITY_LIB_LOADED:-}" ]] && return 0
_AIDEVOPS_DISK_CAPACITY_LIB_LOADED=1

AIDEVOPS_DISK_CAPACITY_TOTAL_KB=0
AIDEVOPS_DISK_CAPACITY_AVAILABLE_KB=0
AIDEVOPS_DISK_CAPACITY_AVAILABLE_PERCENT=0
AIDEVOPS_DISK_CAPACITY_PROBE_PATH=""
AIDEVOPS_DISK_CAPACITY_REASON="unknown"
# The *_CAPACITY_* values above are effective: the lower of df and quota
# headroom. These keep the raw df numbers for the filesystem thresholds.
AIDEVOPS_DISK_FILESYSTEM_TOTAL_KB=0
AIDEVOPS_DISK_FILESYSTEM_AVAILABLE_KB=0
AIDEVOPS_DISK_FILESYSTEM_MOUNT_POINT=""
# GH#38026: effective percentage floor after the large-volume ceiling, so
# block messages report the threshold that actually applied.
AIDEVOPS_DISK_PERCENT_FLOOR_KB=0
# 50 GiB: 5% of a 1 TB volume. Volumes up to 1 TB keep the plain 5% floor.
AIDEVOPS_DEFAULT_MIN_WORKTREE_FREE_PERCENT_CEILING_KB=52428800
# filesystem: df headroom is binding; quota: account quota headroom is lower.
AIDEVOPS_DISK_CAPACITY_SOURCE="filesystem"
# GH#37922: disabled | unsupported | unavailable | none | limited | exhausted.
# Only "exhausted" and "limited" are positive evidence; the other states never
# block admission on their own, so hosts without quotas keep the df policy.
# GH#41726: HEADROOM/LIMIT stay hard-limit based; SOFT_* describe the soft
# block limit, SOFT_EXCEEDED=1 means usage is above a soft limit while its
# grace period is still running (expired grace is "exhausted").
# ADMISSION_HEADROOM_KB is the quota headroom admission actually uses: soft
# headroom when a soft limit applies, otherwise hard headroom.
_AIDEVOPS_DISK_REASON_SOFT_EXCEEDED="quota-soft-exceeded"
_aidevops_disk_quota_reset() {
	AIDEVOPS_DISK_QUOTA_STATE="unavailable"
	AIDEVOPS_DISK_QUOTA_HEADROOM_KB=0
	AIDEVOPS_DISK_QUOTA_LIMIT_KB=0
	AIDEVOPS_DISK_QUOTA_SOFT_HEADROOM_KB=0
	AIDEVOPS_DISK_QUOTA_SOFT_LIMIT_KB=0
	AIDEVOPS_DISK_QUOTA_SOFT_EXCEEDED=0
	AIDEVOPS_DISK_QUOTA_ADMISSION_HEADROOM_KB=0
	_AIDEVOPS_DISK_QUOTA_ADMISSION_LIMIT_KB=0
	AIDEVOPS_DISK_QUOTA_SOFT_POLICY_EFFECTIVE="off"
	return 0
}
_aidevops_disk_quota_reset
# GH#41726: admission evidence for quota hosts. FOOTPRINT_KB is the expected
# size of one new worktree for the target repo, FOOTPRINT_FLOOR_KB the floor
# that quota headroom minus RESERVED_KB (concurrent admissions) must cover.
# WARNING names a non-blocking condition (quota-soft-exceeded under "warn").
_aidevops_disk_admission_reset() {
	AIDEVOPS_DISK_FOOTPRINT_KB=0
	AIDEVOPS_DISK_FOOTPRINT_FLOOR_KB=0
	AIDEVOPS_DISK_RESERVED_KB=0
	AIDEVOPS_DISK_CAPACITY_WARNING=""
	AIDEVOPS_DISK_RESERVATION_EPOCH=""
	AIDEVOPS_DISK_RESERVATION_KB=0
	return 0
}
_aidevops_disk_admission_reset
# GH#40266: macOS APFS "important usage" capacity: df headroom plus space the
# OS holds as purgeable (Time Machine local snapshots, purgeable caches) and
# reclaims on demand for user-initiated writes. States: disabled | unsupported
# | unavailable | measured. Probed only when raw df headroom is below the
# percentage floor; read-only, never thins, deletes or modifies snapshots.
_aidevops_disk_important_reset() {
	AIDEVOPS_DISK_IMPORTANT_STATE="unavailable"
	AIDEVOPS_DISK_IMPORTANT_AVAILABLE_KB=0
	return 0
}
_aidevops_disk_important_reset

# Run a read-only probe under the first available bounded runner. Returns 124
# when none exists, so callers never run an unbounded probe.
_aidevops_disk_bounded() {
	local seconds="$1"
	shift
	if declare -F timeout_sec >/dev/null 2>&1; then
		timeout_sec "$seconds" "$@"
		return $?
	fi
	if command -v timeout >/dev/null 2>&1; then
		timeout "$seconds" "$@"
		return $?
	fi
	if command -v gtimeout >/dev/null 2>&1; then
		gtimeout "$seconds" "$@"
		return $?
	fi
	return 124
}

aidevops_disk_capacity_existing_path() {
	local candidate="${1:-${HOME:-/}}"
	[[ -n "$candidate" ]] || candidate="/"
	while [[ ! -e "$candidate" ]]; do
		local parent=""
		parent=$(dirname "$candidate") || return 1
		[[ -n "$parent" && "$parent" != "$candidate" ]] || return 1
		candidate="$parent"
	done
	printf '%s\n' "$candidate"
	return 0
}

# GH#37922: account quotas can be exhausted while df still reports free space.
# Read the Linux quota-tools report for the mount point (user and group, raw
# 1 KiB blocks, unwrapped rows, raw grace epochs) under a bounded timeout.
# Sets AIDEVOPS_DISK_QUOTA_* and always returns 0: missing tooling, timeouts
# and unparseable or quota-disabled reports are recorded as unsupported or
# unavailable evidence, never as exhaustion. Output paths are never retained.
aidevops_disk_quota_snapshot() {
	local mount_point="$1"
	local quota_cmd="${AIDEVOPS_DISK_QUOTA_COMMAND:-quota}"
	local timeout_seconds="${AIDEVOPS_DISK_QUOTA_TIMEOUT_SECONDS:-5}"
	local timeout_cmd="" report="" quota_rc=0 parsed="" state="" headroom="" limit="" now=""
	local soft_headroom="" soft_limit="" soft_exceeded=""

	_aidevops_disk_quota_reset
	if [[ "${AIDEVOPS_DISK_QUOTA_CHECK:-1}" == "0" ]]; then
		AIDEVOPS_DISK_QUOTA_STATE="disabled"
		return 0
	fi
	if ! command -v "$quota_cmd" >/dev/null 2>&1; then
		AIDEVOPS_DISK_QUOTA_STATE="unsupported"
		return 0
	fi
	[[ -n "$mount_point" ]] || return 0
	[[ "$timeout_seconds" =~ ^[1-9][0-9]*$ ]] || timeout_seconds=5
	# Remote quota lookups can hang; an unbounded probe would stall admission.
	timeout_cmd=$(command -v timeout 2>/dev/null || command -v gtimeout 2>/dev/null) || return 0
	now=$(date +%s 2>/dev/null) || now=""
	[[ "$now" =~ ^[0-9]+$ ]] || return 0
	# quota exits non-zero when a limit is exceeded, so parse rows regardless.
	report=$("$timeout_cmd" "$timeout_seconds" "$quota_cmd" -w -p -u -g -f "$mount_point" 2>/dev/null) || quota_rc=$?
	parsed=$(printf '%s\n' "$report" | awk -v now="$now" '
		function n(v) { sub(/\*$/, "", v); return v }
		function over(used, soft, hard, grace) {
			if (hard > 0 && used >= hard) return 1
			return soft > 0 && used > soft && grace > 0 && grace <= now
		}
		NF >= 9 {
			ok = 1
			for (i = NF - 7; i <= NF; i++) { v[i - NF + 7] = n($i); if (v[i - NF + 7] !~ /^[0-9]+$/) ok = 0 }
			if (!ok) next
			rows++
			if (over(v[0] + 0, v[1] + 0, v[2] + 0, v[3] + 0) || over(v[4] + 0, v[5] + 0, v[6] + 0, v[7] + 0)) exhausted = 1
			# GH#41726: above soft with grace still running (blocks or files).
			else if (((v[1] + 0) > 0 && (v[0] + 0) > (v[1] + 0)) || ((v[5] + 0) > 0 && (v[4] + 0) > (v[5] + 0))) soft_over = 1
			lim = ((v[2] + 0) > 0) ? v[2] + 0 : v[1] + 0
			if (lim > 0) {
				room = lim - v[0]
				if (room < 0) room = 0
				if (best_lim == 0 || room < best) { best = room; best_lim = lim }
			}
			if ((v[1] + 0) > 0) {
				sroom = v[1] - v[0]
				if (sroom < 0) sroom = 0
				if (soft_lim == 0 || sroom < sbest) { sbest = sroom; soft_lim = v[1] + 0 }
			}
		}
		END {
			if (exhausted) print "exhausted", 0, best_lim + 0, 0, soft_lim + 0, 0
			else if (best_lim > 0) print "limited", best + 0, best_lim, sbest + 0, soft_lim + 0, soft_over + 0
			# File-only quotas leave block headroom unbounded but keep the
			# soft-overrun evidence so the block policy still refuses.
			else if (rows > 0) print "none", 0, 0, 0, 0, soft_over + 0
			else print "empty", 0, 0, 0, 0, 0
		}') || return 0
	read -r state headroom limit soft_headroom soft_limit soft_exceeded <<<"$parsed"
	[[ "$headroom" =~ ^[0-9]+$ && "$limit" =~ ^[0-9]+$ ]] || return 0
	[[ "$soft_headroom" =~ ^[0-9]+$ && "$soft_limit" =~ ^[0-9]+$ && "$soft_exceeded" =~ ^[01]$ ]] || return 0
	case "$state" in
	exhausted | limited | none) ;;
	empty)
		# A successful report without limit rows means no quota applies; a
		# failed, timed-out or quota-disabled report stays unavailable.
		[[ "$quota_rc" -eq 0 ]] || return 0
		state="none"
		;;
	*) return 0 ;;
	esac
	AIDEVOPS_DISK_QUOTA_STATE="$state"
	AIDEVOPS_DISK_QUOTA_HEADROOM_KB="$headroom"
	AIDEVOPS_DISK_QUOTA_LIMIT_KB="$limit"
	AIDEVOPS_DISK_QUOTA_SOFT_HEADROOM_KB="$soft_headroom"
	AIDEVOPS_DISK_QUOTA_SOFT_LIMIT_KB="$soft_limit"
	AIDEVOPS_DISK_QUOTA_SOFT_EXCEEDED="$soft_exceeded"
	return 0
}

# True in pulse, worker and CI contexts (same markers as other headless
# guards); interactive sessions set none of them.
_aidevops_disk_headless_context() {
	local marker="" lower=""
	for marker in "${AIDEVOPS_HEADLESS:-}" "${FULL_LOOP_HEADLESS:-}" "${OPENCODE_HEADLESS:-}" \
		"${CLAUDE_HEADLESS:-}" "${HEADLESS:-}" "${GITHUB_ACTIONS:-}"; do
		lower=$(printf '%s' "$marker" | tr '[:upper:]' '[:lower:]')
		case "$lower" in
		1 | true | yes | on) return 0 ;;
		esac
	done
	[[ -z "${WORKER_ISSUE_NUMBER:-}${WORKER_TASK_NUMBER:-}${WORKER_WORKTREE_PATH:-}${AIDEVOPS_WORKTREE_PULSE_CREATE:-}" ]] || return 0
	return 1
}

# GH#41726: AIDEVOPS_DISK_QUOTA_SOFT_POLICY decides what a soft quota means:
#   auto (default) - "block" in headless/worker contexts, "warn" interactively
#   block - usage above soft (grace running) refuses new worktrees
#           ("quota-soft-exceeded"); below it, headroom is measured to soft
#   warn  - headroom is measured to soft; once exceeded, admission falls back
#           to hard headroom and records AIDEVOPS_DISK_CAPACITY_WARNING
#   off   - pre-GH#41726 behaviour: hard-limit headroom only
# Prints the effective policy (block | warn | off).
aidevops_disk_quota_soft_policy() {
	local policy="${AIDEVOPS_DISK_QUOTA_SOFT_POLICY:-auto}"
	case "$policy" in
	block | warn | off) ;;
	*)
		policy="warn"
		_aidevops_disk_headless_context && policy="block"
		;;
	esac
	printf '%s\n' "$policy"
	return 0
}

# Choose the quota headroom admission uses for the current snapshot.
_aidevops_disk_quota_admission_select() {
	AIDEVOPS_DISK_QUOTA_SOFT_POLICY_EFFECTIVE=$(aidevops_disk_quota_soft_policy)
	AIDEVOPS_DISK_QUOTA_ADMISSION_HEADROOM_KB="$AIDEVOPS_DISK_QUOTA_HEADROOM_KB"
	_AIDEVOPS_DISK_QUOTA_ADMISSION_LIMIT_KB="$AIDEVOPS_DISK_QUOTA_LIMIT_KB"
	[[ "$AIDEVOPS_DISK_QUOTA_STATE" == limited ]] || return 0
	[[ "$AIDEVOPS_DISK_QUOTA_SOFT_POLICY_EFFECTIVE" != off ]] || return 0
	[[ "$AIDEVOPS_DISK_QUOTA_SOFT_LIMIT_KB" -gt 0 ]] || return 0
	# block: the check refuses outright; warn: keep hard headroom so an
	# interactive session can still work while the account converges.
	[[ "$AIDEVOPS_DISK_QUOTA_SOFT_EXCEEDED" -eq 0 ]] || return 0
	# Soft headroom may come from another row (e.g. a group quota); never let
	# it loosen a tighter hard headroom.
	[[ "$AIDEVOPS_DISK_QUOTA_SOFT_HEADROOM_KB" -lt "$AIDEVOPS_DISK_QUOTA_HEADROOM_KB" ]] || return 0
	AIDEVOPS_DISK_QUOTA_ADMISSION_HEADROOM_KB="$AIDEVOPS_DISK_QUOTA_SOFT_HEADROOM_KB"
	_AIDEVOPS_DISK_QUOTA_ADMISSION_LIMIT_KB="$AIDEVOPS_DISK_QUOTA_SOFT_LIMIT_KB"
	return 0
}

# GH#40266: read NSURLVolumeAvailableCapacityForImportantUsageKey for the
# volume holding probe_path through JXA. The path is passed as argv, never as
# script text. Sets AIDEVOPS_DISK_IMPORTANT_*; always returns 0. Opt-out,
# non-Darwin hosts, timeouts and non-numeric replies leave no capacity credit.
aidevops_disk_important_capacity_snapshot() {
	local probe_path="$1"
	local timeout_seconds="${AIDEVOPS_DISK_IMPORTANT_TIMEOUT_SECONDS:-5}"
	local reply=""
	# shellcheck disable=SC2016 # literal JXA source: $ is the ObjC bridge, not shell expansion
	local program='function run(argv) { ObjC.import("Foundation"); var key = "NSURLVolumeAvailableCapacityForImportantUsageKey"; var values = $.NSURL.fileURLWithPath(argv[0]).resourceValuesForKeysError($([key]), null); if (!values) return ""; var value = values.objectForKey(key); return value ? String(ObjC.unwrap(value)) : ""; }'

	_aidevops_disk_important_reset
	if [[ "${AIDEVOPS_DISK_COUNT_PURGEABLE:-1}" == "0" ]]; then
		AIDEVOPS_DISK_IMPORTANT_STATE="disabled"
		return 0
	fi
	if [[ "$(uname -s 2>/dev/null)" != Darwin ]] || ! command -v osascript >/dev/null 2>&1; then
		AIDEVOPS_DISK_IMPORTANT_STATE="unsupported"
		return 0
	fi
	[[ -n "$probe_path" ]] || return 0
	[[ "$timeout_seconds" =~ ^[1-9][0-9]*$ ]] || timeout_seconds=5
	reply=$(_aidevops_disk_bounded "$timeout_seconds" osascript -l JavaScript -e "$program" "$probe_path" 2>/dev/null) || return 0
	[[ "$reply" =~ ^[0-9]+$ ]] || return 0
	AIDEVOPS_DISK_IMPORTANT_STATE="measured"
	AIDEVOPS_DISK_IMPORTANT_AVAILABLE_KB=$((reply / 1024))
	return 0
}

# GH#40266: true when important-usage capacity covers the percentage floor.
# The absolute minimum stays on raw df, so purge latency cannot reach ENOSPC.
_aidevops_disk_important_meets_floor() {
	aidevops_disk_important_capacity_snapshot "$AIDEVOPS_DISK_CAPACITY_PROBE_PATH"
	[[ "$AIDEVOPS_DISK_IMPORTANT_STATE" == measured ]] || return 1
	[[ "$AIDEVOPS_DISK_IMPORTANT_AVAILABLE_KB" -ge "$AIDEVOPS_DISK_PERCENT_FLOOR_KB" ]] || return 1
	return 0
}

aidevops_disk_capacity_snapshot() {
	local target_path="${1:-${HOME:-/}}"
	local capacity_line=""
	local total_kb=""
	local available_kb=""
	local mount_point=""

	AIDEVOPS_DISK_CAPACITY_TOTAL_KB=0
	AIDEVOPS_DISK_CAPACITY_AVAILABLE_KB=0
	AIDEVOPS_DISK_CAPACITY_AVAILABLE_PERCENT=0
	AIDEVOPS_DISK_CAPACITY_PROBE_PATH=""
	AIDEVOPS_DISK_CAPACITY_REASON="unknown"
	AIDEVOPS_DISK_FILESYSTEM_TOTAL_KB=0
	AIDEVOPS_DISK_FILESYSTEM_AVAILABLE_KB=0
	AIDEVOPS_DISK_FILESYSTEM_MOUNT_POINT=""
	AIDEVOPS_DISK_CAPACITY_SOURCE="filesystem"
	_aidevops_disk_quota_reset
	_aidevops_disk_important_reset

	AIDEVOPS_DISK_CAPACITY_PROBE_PATH=$(aidevops_disk_capacity_existing_path "$target_path") || return 1
	capacity_line=$(df -Pk "$AIDEVOPS_DISK_CAPACITY_PROBE_PATH" 2>/dev/null | awk 'NR == 2 { m = $6; for (i = 7; i <= NF; i++) m = m " " $i; print $2, $4, m; exit }') || return 1
	read -r total_kb available_kb mount_point <<<"$capacity_line"
	[[ "$total_kb" =~ ^[0-9]+$ && "$available_kb" =~ ^[0-9]+$ && "$total_kb" -gt 0 ]] || return 1
	AIDEVOPS_DISK_FILESYSTEM_TOTAL_KB="$total_kb"
	AIDEVOPS_DISK_FILESYSTEM_AVAILABLE_KB="$available_kb"
	AIDEVOPS_DISK_FILESYSTEM_MOUNT_POINT="$mount_point"

	aidevops_disk_quota_snapshot "$mount_point"
	_aidevops_disk_quota_admission_select
	if [[ "$AIDEVOPS_DISK_QUOTA_STATE" == exhausted ]]; then
		AIDEVOPS_DISK_CAPACITY_SOURCE="quota"
		available_kb=0
		if [[ "$AIDEVOPS_DISK_QUOTA_LIMIT_KB" -gt 0 ]]; then
			total_kb="$AIDEVOPS_DISK_QUOTA_LIMIT_KB"
		fi
	elif [[ "$AIDEVOPS_DISK_QUOTA_STATE" == limited && "$AIDEVOPS_DISK_QUOTA_ADMISSION_HEADROOM_KB" -lt "$available_kb" ]]; then
		# The account can write no more than its quota headroom on this mount
		# (GH#41726: measured to the soft limit unless the policy is "off").
		AIDEVOPS_DISK_CAPACITY_SOURCE="quota"
		available_kb="$AIDEVOPS_DISK_QUOTA_ADMISSION_HEADROOM_KB"
		total_kb="$_AIDEVOPS_DISK_QUOTA_ADMISSION_LIMIT_KB"
	fi

	AIDEVOPS_DISK_CAPACITY_TOTAL_KB="$total_kb"
	AIDEVOPS_DISK_CAPACITY_AVAILABLE_KB="$available_kb"
	AIDEVOPS_DISK_CAPACITY_AVAILABLE_PERCENT=$(((available_kb * 100) / total_kb))
	AIDEVOPS_DISK_CAPACITY_REASON="available"
	return 0
}

# GH#38026: the percentage floor in KB for a filesystem of total_kb, capped by
# AIDEVOPS_MIN_WORKTREE_FREE_PERCENT_CEILING_KB (default 50 GiB). An uncapped
# 5% demands ~100 GiB on a 2 TB volume and idled every worker with 80 GiB free;
# the absolute floor still guards against filling the disk.
aidevops_worktree_percent_floor_kb() {
	local total_kb="$1"
	local minimum_percent="${2:-5}"
	local ceiling_kb="${AIDEVOPS_MIN_WORKTREE_FREE_PERCENT_CEILING_KB:-$AIDEVOPS_DEFAULT_MIN_WORKTREE_FREE_PERCENT_CEILING_KB}"
	local floor_kb=0
	[[ "$total_kb" =~ ^[0-9]+$ ]] || total_kb=0
	[[ "$ceiling_kb" =~ ^[0-9]+$ ]] || ceiling_kb="$AIDEVOPS_DEFAULT_MIN_WORKTREE_FREE_PERCENT_CEILING_KB"
	floor_kb=$(((total_kb * minimum_percent + 99) / 100))
	[[ "$floor_kb" -le "$ceiling_kb" ]] || floor_kb="$ceiling_kb"
	printf '%s\n' "$floor_kb"
	return 0
}

# Format a KB count as GiB with one decimal place.
_aidevops_disk_kb_to_gib() {
	local kb="$1"
	awk -v k="$kb" 'BEGIN{printf "%.1fG", k/1048576}'
	return 0
}

# GH#41417: name large regenerable toolchain caches on the blocked mount. They
# are external, tool-owned data (reference/storage-lifecycle.md), so this only
# reports sizes and each tool's own clean command; it never deletes anything.
# Probes are bounded and skipped when no bounded runner exists. Caches below
# AIDEVOPS_DISK_CACHE_HINT_MIN_KB (default 1 GiB) are omitted, and
# AIDEVOPS_DISK_CACHE_HINT=0 disables the probe. Prints one line or nothing.
_aidevops_disk_toolchain_cache_hint() {
	local mount_point="$1"
	local min_kb="${AIDEVOPS_DISK_CACHE_HINT_MIN_KB:-1048576}"
	local entries="" spec="" tool="" label="" clean_cmd="" dir="" kb="" cache_mount="" listed=""
	[[ "${AIDEVOPS_DISK_CACHE_HINT:-1}" != 0 ]] || return 0
	[[ "$min_kb" =~ ^[0-9]+$ ]] || min_kb=1048576
	for spec in "go|Go build cache|go clean -cache" "uv|uv cache|uv cache prune" "npm|npm cache|npm cache verify"; do
		IFS='|' read -r tool label clean_cmd <<<"$spec"
		command -v "$tool" >/dev/null 2>&1 || continue
		case "$tool" in
		go) dir=$(_aidevops_disk_bounded 5 go env GOCACHE 2>/dev/null) || dir="" ;;
		uv) dir=$(_aidevops_disk_bounded 5 uv cache dir 2>/dev/null) || dir="" ;;
		npm) dir=$(_aidevops_disk_bounded 5 npm config get cache 2>/dev/null) || dir="" ;;
		esac
		[[ "$dir" == /* && "$dir" != *$'\n'* && -d "$dir" ]] || continue
		if [[ -n "$mount_point" ]]; then
			cache_mount=$(df -Pk "$dir" 2>/dev/null | awk 'NR == 2 { m = $6; for (i = 7; i <= NF; i++) m = m " " $i; print m }') || cache_mount=""
			[[ "$cache_mount" == "$mount_point" ]] || continue
		fi
		kb=$(_aidevops_disk_bounded 15 du -sk "$dir" 2>/dev/null | awk 'NR == 1 { print $1 }') || kb=""
		[[ "$kb" =~ ^[0-9]+$ && "$kb" -ge "$min_kb" ]] || continue
		entries+="${kb}|${label}|${clean_cmd}"$'\n'
	done
	[[ -n "$entries" ]] || return 0
	while IFS='|' read -r kb label clean_cmd; do
		[[ -n "$kb" ]] || continue
		listed+="${listed:+, }${label} $(_aidevops_disk_kb_to_gib "$kb") (${clean_cmd})"
	done < <(printf '%s' "$entries" | sort -t '|' -k1,1nr)
	printf 'Advisory: regenerable toolchain caches on %s: %s. These are tool-owned, so aidevops never cleans them automatically; run the command shown when no build is using the cache.\n' \
		"${mount_point:-this volume}" "$listed"
	return 0
}

# GH#43883: read-only advisory when linked worktrees in AIDEVOPS_WORKTREE_BASE_DIR
# belong to repositories outside repos.json explicit cleanup scope (e.g. legacy
# pre-GH#42833 release trees). Never mutates worktrees or changes the gate.
_aidevops_disk_unregistered_worktree_hint() {
	local mount_point="$1"
	local worktree_base="${AIDEVOPS_WORKTREE_BASE_DIR:-${HOME:-}/Git/_worktrees}"
	local repos_file="${AIDEVOPS_REPOS_JSON:-${HOME:-}/.config/aidevops/repos.json}"
	local base_mount="" python_bin="" summary="" first_repo="" total_count="" details=""
	[[ "${AIDEVOPS_DISK_UNREGISTERED_WORKTREE_HINT:-1}" != 0 ]] || return 0
	[[ -n "$worktree_base" && -d "$worktree_base" ]] || return 0
	python_bin=$(type -P python3 2>/dev/null || true)
	[[ -n "$python_bin" ]] || return 0
	if [[ -n "$mount_point" ]]; then
		base_mount=$(df -Pk "$worktree_base" 2>/dev/null | awk 'NR == 2 { m = $6; for (i = 7; i <= NF; i++) m = m " " $i; print m }') || base_mount=""
		[[ "$base_mount" == "$mount_point" ]] || return 0
	fi
	summary=$(_aidevops_disk_bounded 5 "$python_bin" -E -s -B -c '
import json, os, sys
from pathlib import Path
base, repos_path = Path(sys.argv[1]), Path(sys.argv[2])
enc = "utf-8"
scope = set()
if repos_path.is_file() and not repos_path.is_symlink():
    try:
        data = json.loads(repos_path.read_text(encoding=enc))
        for entry in data.get("initialized_repos") or []:
            if not isinstance(entry, dict) or entry.get("local_only") is True:
                continue
            p = entry.get("path")
            if isinstance(p, str) and p:
                git_dir = Path(os.path.expanduser(p)) / ".git"
                if git_dir.is_dir():
                    scope.add(os.path.realpath(str(git_dir)))
    except Exception:
        sys.exit(0)
counts = {}
try:
    entries = sorted(base.iterdir())[:500]
except OSError:
    sys.exit(0)
for child in entries:
    if child.is_symlink() or not child.is_dir():
        continue
    dotgit = child / ".git"
    if dotgit.is_symlink() or not dotgit.is_file():
        continue
    try:
        first = dotgit.read_text(encoding=enc, errors="ignore").splitlines()[0]
    except (OSError, IndexError):
        continue
    if not first.startswith("gitdir:"):
        continue
    gitdir = Path(first.split(":", 1)[1].strip())
    if not gitdir.is_absolute():
        gitdir = (child / gitdir).resolve()
    common_file = gitdir / "commondir"
    if common_file.is_file():
        rel = common_file.read_text(encoding=enc, errors="ignore").strip()
        common = os.path.realpath(str((gitdir / rel) if not os.path.isabs(rel) else Path(rel)))
    elif gitdir.parent.name == "worktrees":
        common = os.path.realpath(str(gitdir.parent.parent))
    else:
        continue
    if common in scope:
        continue
    repo = common[:-5] if common.endswith("/.git") else common
    counts[repo] = counts.get(repo, 0) + 1
if not counts:
    sys.exit(0)
ranked = sorted(counts.items(), key=lambda kv: (-kv[1], kv[0]))
total = sum(v for _, v in ranked)
details = ", ".join(f"{k} ({v})" for k, v in ranked[:3])
print(f"{total}\t{ranked[0][0]}\t{details}")
' "$worktree_base" "$repos_file" 2>/dev/null) || summary=""
	[[ -n "$summary" ]] || return 0
	IFS=$'\t' read -r total_count first_repo details <<<"$summary"
	[[ -n "$total_count" && -n "$first_repo" ]] || return 0
	printf 'Advisory: %s linked worktree(s) in %s belong to repository(s) outside %s cleanup scope (%s). Cleanup cannot retire them while unregistered; register with: aidevops repos add %s --sync-only, then run full-loop-release-helper.sh reap-stale or worktree-helper.sh clean --auto --capacity.\n' \
		"$total_count" "$worktree_base" "$repos_file" "$details" "$first_repo"
	return 0
}

# GH#38026: read-only advisory for a blocked capacity check. Prints the
# Darwin snapshot line below, then the toolchain-cache line (GH#41417), then
# the unregistered-worktree advisory (GH#43883), one advisory per line. Never
# changes the gate decision.
aidevops_disk_capacity_reclaim_hint() {
	case "${AIDEVOPS_DISK_CAPACITY_REASON:-}" in
	below-minimum-kb | below-minimum-percent) ;;
	*) return 0 ;;
	esac
	_aidevops_disk_snapshot_hint
	_aidevops_disk_toolchain_cache_hint "${AIDEVOPS_DISK_FILESYSTEM_MOUNT_POINT:-}"
	_aidevops_disk_unregistered_worktree_hint "${AIDEVOPS_DISK_FILESYSTEM_MOUNT_POINT:-}"
	return 0
}

# GH#38026: Darwin snapshot advisory. APFS df
# space excludes blocks held by Time Machine local snapshots, which macOS thins
# only under acute pressure. GH#41330: prints one line with the raw df figure,
# the measured important-usage figure (or "unavailable") and the snapshot
# count, and says the block is on raw df by design. The probe here is advisory
# only and never changes the gate decision. Prints nothing off Darwin or when
# there is nothing to report. Never thins, deletes or modifies backups:
# retention belongs to the backup owner.
_aidevops_disk_snapshot_hint() {
	local mount_point="${AIDEVOPS_DISK_FILESYSTEM_MOUNT_POINT:-}"
	local listing="" count=0 df_h="" imp_h="" snapshot_note=""
	[[ "$(uname -s 2>/dev/null)" == Darwin && -n "$mount_point" ]] || return 0
	if command -v tmutil >/dev/null 2>&1; then
		listing=$(_aidevops_disk_bounded 5 tmutil listlocalsnapshots "$mount_point" 2>/dev/null) || listing=""
		count=$(printf '%s\n' "$listing" | grep -c '^com\.apple\.TimeMachine\.' 2>/dev/null) || count=0
		[[ "$count" =~ ^[0-9]+$ ]] || count=0
	fi
	if [[ "${AIDEVOPS_DISK_IMPORTANT_STATE:-}" != measured && -n "${AIDEVOPS_DISK_CAPACITY_PROBE_PATH:-}" ]]; then
		aidevops_disk_important_capacity_snapshot "$AIDEVOPS_DISK_CAPACITY_PROBE_PATH"
	fi
	if [[ "${AIDEVOPS_DISK_IMPORTANT_STATE:-}" == measured ]]; then
		imp_h="$(_aidevops_disk_kb_to_gib "$AIDEVOPS_DISK_IMPORTANT_AVAILABLE_KB")"
	elif [[ "$count" -eq 0 ]]; then
		return 0
	else
		imp_h="$AIDEVOPS_DISK_IMPORTANT_STATE"
	fi
	df_h="$(_aidevops_disk_kb_to_gib "${AIDEVOPS_DISK_FILESYSTEM_AVAILABLE_KB:-0}")"
	if [[ "$count" -gt 0 ]]; then
		snapshot_note=" To reclaim snapshot space, let Time Machine complete a backup or run: tmutil thinlocalsnapshots ${mount_point} <bytes> 4 (see man tmutil)."
	fi
	printf 'Advisory: raw df available %s on %s; macOS important-usage available (df plus purgeable) %s; %s Time Machine local snapshot(s). Admission is blocked on raw df by design (purgeable space may not be reclaimed fast enough to avoid ENOSPC), so this is not necessarily a full disk.%s aidevops never deletes backups automatically.\n' \
		"$df_h" "$mount_point" "$imp_h" "$count" "$snapshot_note"
	return 0
}

# GH#41319: read-only report line for `aidevops cleanup report`. Prints local
# snapshot count, df available space beside macOS important-usage available
# space (the gap is purgeable space) and the manual reclaim command. Prints
# "unknown" off Darwin or when tmutil is missing, slow or unparseable. Reuses
# the bounded probes above; never thins, deletes or modifies snapshots.
aidevops_disk_snapshot_report_line() {
	local mount_point="${1:-/}"
	local listing="" count=0 df_kb="" df_h="" imp_h="" gap_h=""
	if [[ "$(uname -s 2>/dev/null)" != Darwin ]] || ! command -v tmutil >/dev/null 2>&1; then
		printf 'unknown\n'
		return 0
	fi
	listing=$(_aidevops_disk_bounded 5 tmutil listlocalsnapshots "$mount_point" 2>/dev/null) || {
		printf 'unknown\n'
		return 0
	}
	count=$(printf '%s\n' "$listing" | grep -c '^com\.apple\.TimeMachine\.' 2>/dev/null) || count=0
	[[ "$count" =~ ^[0-9]+$ ]] || count=0
	df_kb=$(df -Pk "$mount_point" 2>/dev/null | awk 'NR==2 {print $4}')
	[[ "$df_kb" =~ ^[0-9]+$ ]] || df_kb=""
	aidevops_disk_important_capacity_snapshot "$mount_point"
	[[ -n "$df_kb" ]] && df_h="$(_aidevops_disk_kb_to_gib "$df_kb")"
	if [[ "$AIDEVOPS_DISK_IMPORTANT_STATE" == "measured" ]]; then
		imp_h="$(_aidevops_disk_kb_to_gib "$AIDEVOPS_DISK_IMPORTANT_AVAILABLE_KB")"
		if [[ -n "$df_kb" && "$AIDEVOPS_DISK_IMPORTANT_AVAILABLE_KB" -ge "$df_kb" ]]; then
			gap_h="$(awk -v a="$AIDEVOPS_DISK_IMPORTANT_AVAILABLE_KB" -v b="$df_kb" 'BEGIN{printf "%.1fG", (a-b)/1048576}')"
		fi
	fi
	printf '%s local snapshot(s); df available %s vs important-usage available %s (purgeable gap %s). Manual reclaim (user-initiated, can exceed 10 min: run in background): tmutil thinlocalsnapshots %s <bytes> 4. com.apple.os.update-* may be the active boot snapshot (not reclaimable); only update-preparation snapshots clear on install, while com.apple.TimeMachine.* snapshots are reclaimable. aidevops never thins snapshots automatically.\n' \
		"$count" "${df_h:-unknown}" "${imp_h:-unknown}" "${gap_h:-unknown}" "$mount_point"
	return 0
}

# Return 0 when a new worktree may be created, 1 when a threshold blocks it,
# and 2 when capacity cannot be established. Callers fail closed on 1 or 2.
# GH#37922: a positively exhausted quota blocks first; a binding quota adds
# only the absolute floor ("quota-below-minimum-kb"). The percentage floor
# protects the shared filesystem, so it stays on the raw df numbers, except
# that GH#40266 lets macOS important-usage capacity (df plus purgeable space
# the OS reclaims on demand) satisfy it; AIDEVOPS_DISK_COUNT_PURGEABLE=0
# restores the raw-only floor.
# GH#41726 (quota hosts only; quota-less hosts keep the df policy unchanged):
#   - usage above a soft limit with grace running blocks with
#     "quota-soft-exceeded" under the "block" soft policy (default for
#     headless/worker contexts, see aidevops_disk_quota_soft_policy);
#   - with optional repo_path, quota admission headroom minus reserved_kb
#     (KB already reserved by concurrent admissions) must cover
#     max(AIDEVOPS_MIN_WORKTREE_FREE_KB, footprint x
#     AIDEVOPS_WORKTREE_FOOTPRINT_MULTIPLIER), else "quota-below-footprint".
# Usage: aidevops_worktree_capacity_check [target_path] [repo_path] [reserved_kb]
aidevops_worktree_capacity_check() {
	local target_path="${1:-${HOME:-/}}"
	local repo_path="${2:-}"
	local reserved_kb="${3:-0}"
	local minimum_kb="${AIDEVOPS_MIN_WORKTREE_FREE_KB:-5242880}"
	local minimum_percent="${AIDEVOPS_MIN_WORKTREE_FREE_PERCENT:-5}"

	[[ "$minimum_kb" =~ ^[0-9]+$ ]] || minimum_kb=5242880
	[[ "$minimum_percent" =~ ^[0-9]+$ && "$minimum_percent" -le 100 ]] || minimum_percent=5
	[[ "$reserved_kb" =~ ^[0-9]+$ ]] || reserved_kb=0
	AIDEVOPS_DISK_PERCENT_FLOOR_KB=0
	_aidevops_disk_admission_reset
	if ! aidevops_disk_capacity_snapshot "$target_path"; then
		AIDEVOPS_DISK_CAPACITY_REASON="capacity-unknown"
		return 2
	fi
	AIDEVOPS_DISK_PERCENT_FLOOR_KB=$(aidevops_worktree_percent_floor_kb "$AIDEVOPS_DISK_FILESYSTEM_TOTAL_KB" "$minimum_percent")
	if [[ "$AIDEVOPS_DISK_QUOTA_STATE" == exhausted ]]; then
		AIDEVOPS_DISK_CAPACITY_REASON="quota-exhausted"
		return 1
	fi
	if [[ "$AIDEVOPS_DISK_FILESYSTEM_AVAILABLE_KB" -lt "$minimum_kb" ]]; then
		AIDEVOPS_DISK_CAPACITY_REASON="below-minimum-kb"
		return 1
	fi
	if [[ "$AIDEVOPS_DISK_FILESYSTEM_AVAILABLE_KB" -lt "$AIDEVOPS_DISK_PERCENT_FLOOR_KB" ]] &&
		! _aidevops_disk_important_meets_floor; then
		AIDEVOPS_DISK_CAPACITY_REASON="below-minimum-percent"
		return 1
	fi
	# Soft overrun is only ever set for "limited" or file-only "none" rows.
	if [[ "$AIDEVOPS_DISK_QUOTA_SOFT_EXCEEDED" -eq 1 ]]; then
		case "$AIDEVOPS_DISK_QUOTA_SOFT_POLICY_EFFECTIVE" in
		block)
			AIDEVOPS_DISK_CAPACITY_REASON="$_AIDEVOPS_DISK_REASON_SOFT_EXCEEDED"
			return 1
			;;
		warn) AIDEVOPS_DISK_CAPACITY_WARNING="$_AIDEVOPS_DISK_REASON_SOFT_EXCEEDED" ;;
		esac
	fi
	if [[ "$AIDEVOPS_DISK_CAPACITY_SOURCE" == quota && "$AIDEVOPS_DISK_CAPACITY_AVAILABLE_KB" -lt "$minimum_kb" ]]; then
		AIDEVOPS_DISK_CAPACITY_REASON="quota-below-minimum-kb"
		return 1
	fi
	if [[ "$AIDEVOPS_DISK_QUOTA_STATE" == limited && -n "$repo_path" ]] &&
		! _aidevops_disk_footprint_admits "$repo_path" "$minimum_kb" "$reserved_kb"; then
		AIDEVOPS_DISK_CAPACITY_REASON="quota-below-footprint"
		return 1
	fi
	AIDEVOPS_DISK_CAPACITY_REASON="available"
	return 0
}

# GH#41726: set the footprint evidence for repo_path and return 0 when the
# quota admission headroom minus reserved_kb covers the footprint floor.
_aidevops_disk_footprint_admits() {
	local repo_path="$1"
	local minimum_kb="$2"
	local reserved_kb="$3"
	local multiplier="${AIDEVOPS_WORKTREE_FOOTPRINT_MULTIPLIER:-1}"
	local floor_kb=0 room_kb=0
	[[ "$multiplier" =~ ^[1-9][0-9]*$ ]] || multiplier=1
	AIDEVOPS_DISK_FOOTPRINT_KB=$(aidevops_worktree_footprint_kb "$repo_path")
	[[ "$AIDEVOPS_DISK_FOOTPRINT_KB" =~ ^[0-9]+$ ]] || AIDEVOPS_DISK_FOOTPRINT_KB=0
	floor_kb=$((AIDEVOPS_DISK_FOOTPRINT_KB * multiplier))
	[[ "$floor_kb" -ge "$minimum_kb" ]] || floor_kb="$minimum_kb"
	AIDEVOPS_DISK_FOOTPRINT_FLOOR_KB="$floor_kb"
	AIDEVOPS_DISK_RESERVED_KB="$reserved_kb"
	room_kb=$((AIDEVOPS_DISK_QUOTA_ADMISSION_HEADROOM_KB - reserved_kb))
	[[ "$room_kb" -ge "$floor_kb" ]] || return 1
	# The filesystem must also hold the footprint, not just the quota.
	[[ $((AIDEVOPS_DISK_FILESYSTEM_AVAILABLE_KB - reserved_kb)) -ge "$floor_kb" ]] || return 1
	return 0
}

# GH#41726: state for footprint estimates and the reservation ledger.
_aidevops_disk_state_dir() {
	printf '%s\n' "${AIDEVOPS_DISK_STATE_DIR:-${HOME:-/tmp}/.aidevops/.agent-workspace/supervisor/disk-capacity}"
	return 0
}

# Most recently modified registered linked worktree of repo_path (not the
# canonical checkout, whose .git holds the shared object store). Prints
# nothing when none exists.
_aidevops_disk_newest_linked_worktree() {
	local repo_path="$1"
	local listing="" line="" seen_main=0
	local -a paths=()
	listing=$(_aidevops_disk_bounded 10 git -C "$repo_path" worktree list --porcelain 2>/dev/null) || return 0
	while IFS= read -r line; do
		case "$line" in
		"worktree "*)
			if [[ "$seen_main" -eq 0 ]]; then
				seen_main=1
				continue
			fi
			[[ -d "${line#worktree }" ]] && paths+=("${line#worktree }")
			;;
		esac
	done <<<"$listing"
	[[ "${#paths[@]}" -gt 0 ]] || return 0
	ls -td -- "${paths[@]}" 2>/dev/null | awk 'NR == 1 { print }'
	return 0
}

# GH#41726: expected KB footprint of one new worktree for repo_path: the
# larger of the HEAD checkout size (tracked blob sizes) and the measured size
# of the newest linked worktree (which includes installed dependencies and
# build output). AIDEVOPS_WORKTREE_FOOTPRINT_KB overrides the estimate.
# Measurements are bounded (AIDEVOPS_WORKTREE_FOOTPRINT_TIMEOUT_SECONDS,
# default 15) and cached per repo for AIDEVOPS_WORKTREE_FOOTPRINT_CACHE_SECONDS
# (default 3600). Prints 0 when nothing can be measured; read-only.
aidevops_worktree_footprint_kb() {
	local repo_path="$1"
	local override="${AIDEVOPS_WORKTREE_FOOTPRINT_KB:-}"
	local ttl="${AIDEVOPS_WORKTREE_FOOTPRINT_CACHE_SECONDS:-3600}"
	local timeout_seconds="${AIDEVOPS_WORKTREE_FOOTPRINT_TIMEOUT_SECONDS:-15}"
	local state_dir="" cache_file="" key="" now="" cached_at="" cached_kb="" cached_path=""
	local tracked_kb=0 sample_kb=0 sample_path="" footprint_kb=0
	if [[ "$override" =~ ^[0-9]+$ && "$override" -gt 0 ]]; then
		printf '%s\n' "$override"
		return 0
	fi
	if [[ -z "$repo_path" || ! -d "$repo_path" ]]; then
		printf '0\n'
		return 0
	fi
	[[ "$ttl" =~ ^[0-9]+$ ]] || ttl=3600
	[[ "$timeout_seconds" =~ ^[1-9][0-9]*$ ]] || timeout_seconds=15
	state_dir=$(_aidevops_disk_state_dir)
	key=$(printf '%s' "$repo_path" | cksum | awk '{ print $1 }')
	cache_file="${state_dir}/footprint-${key}"
	now=$(date +%s 2>/dev/null) || now=0
	[[ "$now" =~ ^[0-9]+$ ]] || now=0
	if [[ -r "$cache_file" ]] && IFS=' ' read -r cached_at cached_kb cached_path <"$cache_file" &&
		[[ "$cached_path" == "$repo_path" && "$cached_at" =~ ^[0-9]+$ && "$cached_kb" =~ ^[0-9]+$ ]] &&
		[[ $((now - cached_at)) -ge 0 && $((now - cached_at)) -lt "$ttl" ]]; then
		printf '%s\n' "$cached_kb"
		return 0
	fi
	tracked_kb=$(_aidevops_disk_bounded "$timeout_seconds" git -C "$repo_path" ls-tree -r -l HEAD 2>/dev/null |
		awk '$4 ~ /^[0-9]+$/ { s += $4 } END { printf "%d\n", s / 1024 }') || tracked_kb=0
	[[ "$tracked_kb" =~ ^[0-9]+$ ]] || tracked_kb=0
	sample_path=$(_aidevops_disk_newest_linked_worktree "$repo_path")
	if [[ -n "$sample_path" ]]; then
		sample_kb=$(_aidevops_disk_bounded "$timeout_seconds" du -sk "$sample_path" 2>/dev/null | awk 'NR == 1 { print $1 }') || sample_kb=0
		[[ "$sample_kb" =~ ^[0-9]+$ ]] || sample_kb=0
	fi
	footprint_kb="$tracked_kb"
	[[ "$sample_kb" -le "$footprint_kb" ]] || footprint_kb="$sample_kb"
	if [[ "$footprint_kb" -gt 0 && "$now" -gt 0 ]] && mkdir -p "$state_dir" 2>/dev/null; then
		if ! { printf '%s %s %s\n' "$now" "$footprint_kb" "$repo_path" >"${cache_file}.$$" &&
			mv -f "${cache_file}.$$" "$cache_file"; } 2>/dev/null; then
			rm -f "${cache_file}.$$" 2>/dev/null || true
		fi
	fi
	printf '%s\n' "$footprint_kb"
	return 0
}

# GH#41726: host-wide reservation ledger for concurrent admissions. Pulse
# candidates run in parallel processes, so an in-memory counter cannot see
# sibling admissions; the ledger is a file of "<epoch> <signed-kb> <label>"
# lines shared by every pulse on the host. Entries expire after
# AIDEVOPS_DISK_RESERVATION_TTL_SECONDS (default 900), by which time the new
# worktree is visible in quota usage; until then it is counted twice, which
# errs towards refusing. A release appends a negative entry with the
# reservation's own epoch so both expire together.
_aidevops_disk_reservation_file() {
	printf '%s/reservations\n' "$(_aidevops_disk_state_dir)"
	return 0
}

# Print the KB currently reserved by unexpired ledger entries (never < 0).
# A missing ledger is a valid zero; an existing ledger that cannot be read
# prints 0 and returns 1, so admission can fail closed instead of ignoring
# reservations it cannot see.
aidevops_disk_reservation_total_kb() {
	local ledger="" now="" ttl="${AIDEVOPS_DISK_RESERVATION_TTL_SECONDS:-900}"
	ledger=$(_aidevops_disk_reservation_file)
	[[ "$ttl" =~ ^[0-9]+$ ]] || ttl=900
	if [[ ! -e "$ledger" ]]; then
		printf '0\n'
		return 0
	fi
	now=$(date +%s 2>/dev/null) || now=""
	if [[ ! -r "$ledger" || ! "$now" =~ ^[0-9]+$ ]]; then
		printf '0\n'
		return 1
	fi
	if ! awk -v now="$now" -v ttl="$ttl" '
		$1 ~ /^[0-9]+$/ && $2 ~ /^-?[0-9]+$/ && $1 + ttl > now && $1 <= now + 60 { s += $2 }
		END { if (s < 0) s = 0; printf "%d\n", s }' "$ledger" 2>/dev/null; then
		printf '0\n'
		return 1
	fi
	return 0
}

# Release a ledger lock taken by _aidevops_disk_reservation_lock.
_aidevops_disk_reservation_unlock() {
	local lock_dir="$1"
	rm -f "${lock_dir}/pid" 2>/dev/null || true
	rmdir "$lock_dir" 2>/dev/null || true
	return 0
}

# Break a lock whose holder is provably gone: the owner pid file names a dead
# process, or (no pid file) the directory is over a minute old. The directory
# is renamed away first and the observed owner re-verified in the renamed copy,
# so a replacement lock taken by another dispatch is restored, never deleted.
# Returns 0 when a stale lock was removed.
_aidevops_disk_reservation_break_stale() {
	local lock_dir="$1"
	local owner="" moved="" current=""
	owner=$(awk 'NR == 1 { print; exit }' "${lock_dir}/pid" 2>/dev/null) || owner=""
	if [[ "$owner" =~ ^[0-9]+$ ]]; then
		kill -0 "$owner" 2>/dev/null && return 1
	else
		[[ -n "$(find "$lock_dir" -maxdepth 0 -mmin +1 2>/dev/null)" ]] || return 1
		owner=""
	fi
	moved="${lock_dir}.stale.$$"
	mv "$lock_dir" "$moved" 2>/dev/null || return 1
	current=$(awk 'NR == 1 { print; exit }' "${moved}/pid" 2>/dev/null) || current=""
	if [[ "$current" != "$owner" ]]; then
		# Not the lock we inspected: put it back; if that fails the
		# replacement holder's lock is already gone, so fail the break.
		mv "$moved" "$lock_dir" 2>/dev/null || rm -rf "$moved" 2>/dev/null || true
		return 1
	fi
	rm -rf "$moved" 2>/dev/null || return 1
	return 0
}

# Bounded mkdir lock around the ledger with an owner pid file; stale locks are
# only broken by _aidevops_disk_reservation_break_stale (never by age alone).
_aidevops_disk_reservation_lock() {
	local lock_dir="$1"
	local attempt=0
	while ! mkdir "$lock_dir" 2>/dev/null; do
		if _aidevops_disk_reservation_break_stale "$lock_dir"; then
			continue
		fi
		attempt=$((attempt + 1))
		# 10s: covers a holder's bounded quota re-probe (default 5s).
		[[ "$attempt" -lt 100 ]] || return 1
		sleep 0.1
	done
	printf '%s\n' "$$" >"${lock_dir}/pid" 2>/dev/null || true
	return 0
}

# Drop expired entries once the ledger grows past 64 KiB (caller holds lock).
_aidevops_disk_reservation_prune() {
	local ledger="$1"
	local now="$2"
	local ttl="${AIDEVOPS_DISK_RESERVATION_TTL_SECONDS:-900}"
	local size=""
	[[ "$ttl" =~ ^[0-9]+$ ]] || ttl=900
	size=$(wc -c <"$ledger" 2>/dev/null | tr -d ' ') || return 0
	[[ "$size" =~ ^[0-9]+$ && "$size" -gt 65536 ]] || return 0
	if ! { awk -v now="$now" -v ttl="$ttl" '$1 ~ /^[0-9]+$/ && $1 + ttl > now' "$ledger" >"${ledger}.$$" &&
		mv -f "${ledger}.$$" "$ledger"; } 2>/dev/null; then
		rm -f "${ledger}.$$" 2>/dev/null || true
	fi
	return 0
}

# Re-read quota headroom under the ledger lock so admission reflects usage
# now (for example a failed candidate's leftover worktree), not the earlier
# capacity check. Returns 0 when the quota still admits, 1 when the fresh
# quota refuses (reason set) and 2 when it cannot be measured as limited.
_aidevops_disk_reservation_refresh_quota() {
	local mount_point="${AIDEVOPS_DISK_FILESYSTEM_MOUNT_POINT:-}"
	[[ -n "$mount_point" ]] || return 2
	aidevops_disk_quota_snapshot "$mount_point"
	_aidevops_disk_quota_admission_select
	case "$AIDEVOPS_DISK_QUOTA_STATE" in
	limited) ;;
	exhausted)
		AIDEVOPS_DISK_CAPACITY_REASON="quota-exhausted"
		return 1
		;;
	*) return 2 ;;
	esac
	if [[ "$AIDEVOPS_DISK_QUOTA_SOFT_EXCEEDED" -eq 1 && "$AIDEVOPS_DISK_QUOTA_SOFT_POLICY_EFFECTIVE" == block ]]; then
		AIDEVOPS_DISK_CAPACITY_REASON="$_AIDEVOPS_DISK_REASON_SOFT_EXCEEDED"
		return 1
	fi
	return 0
}

# GH#41726: atomically re-check and reserve the footprint measured by the
# last successful aidevops_worktree_capacity_check (with repo_path). Under the
# ledger lock it re-reads the quota, then refuses with
# "quota-below-footprint" when the fresh admission headroom minus every
# unexpired reservation no longer covers the footprint floor; otherwise it
# appends "+footprint". An unknown footprint (probe failed or timed out)
# reserves the floor instead, so concurrent candidates never share headroom.
# On success sets AIDEVOPS_DISK_RESERVATION_EPOCH and
# AIDEVOPS_DISK_RESERVATION_KB (pass both to
# aidevops_disk_reservation_release); the epoch stays empty when nothing
# needs reserving (quota-less hosts, or callers without repo_path). Call it
# directly, not in a subshell, so the refusal reason and epoch reach the
# caller. Returns 0 when admitted or nothing needs reserving, 1 when refused
# and 2 when the ledger or quota is unavailable (callers fail closed; the
# next cycle retries).
aidevops_disk_reservation_admit() {
	local label="${1:-dispatch}"
	local ledger="" lock_dir="" now="" reserved_kb=0 rc=0
	local reserve_kb="${AIDEVOPS_DISK_FOOTPRINT_KB:-0}"
	local floor_kb="${AIDEVOPS_DISK_FOOTPRINT_FLOOR_KB:-0}"
	AIDEVOPS_DISK_RESERVATION_EPOCH=""
	AIDEVOPS_DISK_RESERVATION_KB=0
	[[ "${AIDEVOPS_DISK_QUOTA_STATE:-}" == limited ]] || return 0
	[[ "$floor_kb" =~ ^[0-9]+$ ]] || floor_kb=0
	[[ "$reserve_kb" =~ ^[0-9]+$ && "$reserve_kb" -gt 0 ]] || reserve_kb="$floor_kb"
	[[ "$reserve_kb" -gt 0 ]] || return 0
	label=$(printf '%s' "$label" | tr -c 'A-Za-z0-9_.#/-' '_')
	ledger=$(_aidevops_disk_reservation_file)
	lock_dir="${ledger}.lock"
	mkdir -p "${ledger%/*}" 2>/dev/null || return 2
	_aidevops_disk_reservation_lock "$lock_dir" || return 2
	if ! reserved_kb=$(aidevops_disk_reservation_total_kb) || [[ ! "$reserved_kb" =~ ^[0-9]+$ ]]; then
		rc=2
	else
		AIDEVOPS_DISK_RESERVED_KB="$reserved_kb"
		_aidevops_disk_reservation_refresh_quota || rc=$?
	fi
	if [[ "$rc" -ne 0 ]]; then
		:
	elif [[ $((AIDEVOPS_DISK_QUOTA_ADMISSION_HEADROOM_KB - reserved_kb)) -lt "$floor_kb" ||
		$((AIDEVOPS_DISK_FILESYSTEM_AVAILABLE_KB - reserved_kb)) -lt "$floor_kb" ]]; then
		AIDEVOPS_DISK_CAPACITY_REASON="quota-below-footprint"
		rc=1
	else
		# Start the TTL when the entry is written, not before the lock wait.
		now=$(date +%s 2>/dev/null) || now=""
		if [[ "$now" =~ ^[0-9]+$ ]] &&
			printf '%s %s %s\n' "$now" "$reserve_kb" "$label" >>"$ledger" 2>/dev/null; then
			_aidevops_disk_reservation_prune "$ledger" "$now"
			AIDEVOPS_DISK_RESERVATION_EPOCH="$now"
			AIDEVOPS_DISK_RESERVATION_KB="$reserve_kb"
		else
			rc=2
		fi
	fi
	_aidevops_disk_reservation_unlock "$lock_dir"
	return "$rc"
}

# Release a reservation made by aidevops_disk_reservation_admit when the
# admitted dispatch did not launch. Takes the ledger lock so a concurrent
# prune cannot replace the file and drop this entry; if the lock cannot be
# taken it still appends (a lost release only expires with the TTL).
aidevops_disk_reservation_release() {
	local epoch="$1"
	local reserved_kb="$2"
	local label="${3:-dispatch}"
	local ledger="" lock_dir="" locked=0
	[[ "$epoch" =~ ^[0-9]+$ && "$reserved_kb" =~ ^[0-9]+$ && "$reserved_kb" -gt 0 ]] || return 0
	label=$(printf '%s' "$label" | tr -c 'A-Za-z0-9_.#/-' '_')
	ledger=$(_aidevops_disk_reservation_file)
	[[ -f "$ledger" ]] || return 0
	lock_dir="${ledger}.lock"
	_aidevops_disk_reservation_lock "$lock_dir" && locked=1
	printf '%s -%s %s\n' "$epoch" "$reserved_kb" "$label" >>"$ledger" 2>/dev/null || true
	[[ "$locked" -eq 0 ]] || _aidevops_disk_reservation_unlock "$lock_dir"
	return 0
}

# Evaluate the successful capacity snapshot without another filesystem probe.
aidevops_worktree_cleanup_headroom_low() {
	local minimum_kb="${AIDEVOPS_MIN_WORKTREE_FREE_KB:-5242880}"
	local cleanup_kb="${AIDEVOPS_WORKTREE_CLEANUP_FREE_KB:-}"
	local cleanup_percent="${AIDEVOPS_WORKTREE_CLEANUP_FREE_PERCENT:-15}"
	[[ "$minimum_kb" =~ ^[0-9]+$ ]] || minimum_kb=5242880
	[[ "$cleanup_kb" =~ ^[0-9]+$ ]] || cleanup_kb=$((minimum_kb * 4))
	[[ "$cleanup_percent" =~ ^[0-9]+$ && "$cleanup_percent" -le 100 ]] || cleanup_percent=15
	[[ "$AIDEVOPS_DISK_CAPACITY_REASON" == available ]] || return 1
	# GH#41726: an admitted-with-warning soft-quota overrun is still pressure.
	[[ "${AIDEVOPS_DISK_CAPACITY_WARNING:-}" == "$_AIDEVOPS_DISK_REASON_SOFT_EXCEEDED" ]] && return 0
	[[ "$AIDEVOPS_DISK_CAPACITY_AVAILABLE_KB" -lt "$cleanup_kb" ]] && return 0
	[[ $((AIDEVOPS_DISK_CAPACITY_AVAILABLE_KB * 100)) -lt $((AIDEVOPS_DISK_CAPACITY_TOTAL_KB * cleanup_percent)) ]] && return 0
	return 1
}

# GH#41728: idle-window mode for the finished-worktree reclaim pass, from the
# effective capacity (lower of df and quota headroom) at target_path. Sets
# AIDEVOPS_DISK_RECLAIM_IDLE_MODE and AIDEVOPS_DISK_RECLAIM_PRESSURE_REASON:
#   pressure - admission is blocked (quota exhausted, below the df or quota
#              floor, soft quota exceeded under "block"; reason = the capacity
#              reason), usage is above a soft quota limit under any policy
#              (quota-soft-exceeded), or cleanup headroom is low (headroom-low)
#   normal   - capacity was measured and none of the above holds (available)
#   unmeasured - capacity could not be measured (capacity-unknown)
# Callers must treat anything but "pressure" as the normal windows, so an
# unreadable signal never shortens them. Always returns 0.
# Usage: aidevops_worktree_reclaim_idle_mode [target_path]
aidevops_worktree_reclaim_idle_mode() {
	local target_path="${1:-${HOME:-/}}"
	local rc=0 mode="pressure" reason=""
	aidevops_worktree_capacity_check "$target_path" || rc=$?
	if [[ "$rc" -eq 1 ]]; then
		# Blocked admission names its own reason (quota-exhausted, below-minimum-kb, ...).
		reason="$AIDEVOPS_DISK_CAPACITY_REASON"
	elif [[ "$rc" -ne 0 ]]; then
		# capacity-unknown: never evidence of pressure.
		mode="unmeasured"
		reason="$AIDEVOPS_DISK_CAPACITY_REASON"
	elif [[ "$AIDEVOPS_DISK_QUOTA_SOFT_EXCEEDED" -eq 1 ]]; then
		reason="$_AIDEVOPS_DISK_REASON_SOFT_EXCEEDED"
	elif aidevops_worktree_cleanup_headroom_low; then
		reason="headroom-low"
	else
		mode="normal"
		reason="$AIDEVOPS_DISK_CAPACITY_REASON"
	fi
	AIDEVOPS_DISK_RECLAIM_IDLE_MODE="$mode"
	AIDEVOPS_DISK_RECLAIM_PRESSURE_REASON="$reason"
	return 0
}

# Per-repo registered-worktree admission cap. Disk thresholds above are the
# resource guard; this count cap is only a runaway backstop. GH#18987 used 200
# as an illustrative value, which throttled real work while merged worktrees
# waited for cleanup. Prefer cleanup over lowering this value.
AIDEVOPS_DEFAULT_MAX_WORKTREES=1000
AIDEVOPS_DEFAULT_WORKTREE_CLEANUP_THRESHOLD=150

aidevops_worktree_count_cap() {
	local cap="${AIDEVOPS_MAX_WORKTREES:-$AIDEVOPS_DEFAULT_MAX_WORKTREES}"
	[[ "$cap" =~ ^[1-9][0-9]*$ ]] || cap="$AIDEVOPS_DEFAULT_MAX_WORKTREES"
	printf '%s\n' "$cap"
	return 0
}

# Count at which pressure cleanup starts: the lower of 80% of the cap and an
# absolute threshold, so raising the cap never delays redundant-tree cleanup.
aidevops_worktree_cleanup_threshold() {
	local cap="${1:-}"
	local threshold="${AIDEVOPS_WORKTREE_CLEANUP_THRESHOLD:-$AIDEVOPS_DEFAULT_WORKTREE_CLEANUP_THRESHOLD}"
	local proportional=0
	[[ "$cap" =~ ^[1-9][0-9]*$ ]] || cap=$(aidevops_worktree_count_cap)
	[[ "$threshold" =~ ^[1-9][0-9]*$ ]] || threshold="$AIDEVOPS_DEFAULT_WORKTREE_CLEANUP_THRESHOLD"
	proportional=$(((cap * 80 + 99) / 100))
	[[ "$proportional" -ge "$threshold" ]] || threshold="$proportional"
	printf '%s\n' "$threshold"
	return 0
}
