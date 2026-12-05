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
_aidevops_disk_quota_reset() {
	AIDEVOPS_DISK_QUOTA_STATE="unavailable"
	AIDEVOPS_DISK_QUOTA_HEADROOM_KB=0
	AIDEVOPS_DISK_QUOTA_LIMIT_KB=0
	return 0
}
_aidevops_disk_quota_reset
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
			lim = ((v[2] + 0) > 0) ? v[2] + 0 : v[1] + 0
			if (lim > 0) {
				room = lim - v[0]
				if (room < 0) room = 0
				if (best_lim == 0 || room < best) { best = room; best_lim = lim }
			}
		}
		END {
			if (exhausted) print "exhausted", 0, best_lim + 0
			else if (best_lim > 0) print "limited", best + 0, best_lim
			else if (rows > 0) print "none", 0, 0
			else print "empty", 0, 0
		}') || return 0
	read -r state headroom limit <<<"$parsed"
	[[ "$headroom" =~ ^[0-9]+$ && "$limit" =~ ^[0-9]+$ ]] || return 0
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
	if [[ "$AIDEVOPS_DISK_QUOTA_STATE" == exhausted ]]; then
		AIDEVOPS_DISK_CAPACITY_SOURCE="quota"
		available_kb=0
		if [[ "$AIDEVOPS_DISK_QUOTA_LIMIT_KB" -gt 0 ]]; then
			total_kb="$AIDEVOPS_DISK_QUOTA_LIMIT_KB"
		fi
	elif [[ "$AIDEVOPS_DISK_QUOTA_STATE" == limited && "$AIDEVOPS_DISK_QUOTA_HEADROOM_KB" -lt "$available_kb" ]]; then
		# The account can write no more than its quota headroom on this mount.
		AIDEVOPS_DISK_CAPACITY_SOURCE="quota"
		available_kb="$AIDEVOPS_DISK_QUOTA_HEADROOM_KB"
		total_kb="$AIDEVOPS_DISK_QUOTA_LIMIT_KB"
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

# GH#38026: read-only advisory for a blocked capacity check. Prints the
# Darwin snapshot line below, then the toolchain-cache line (GH#41417), one
# advisory per line. Never changes the gate decision.
aidevops_disk_capacity_reclaim_hint() {
	case "${AIDEVOPS_DISK_CAPACITY_REASON:-}" in
	below-minimum-kb | below-minimum-percent) ;;
	*) return 0 ;;
	esac
	_aidevops_disk_snapshot_hint
	_aidevops_disk_toolchain_cache_hint "${AIDEVOPS_DISK_FILESYSTEM_MOUNT_POINT:-}"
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
aidevops_worktree_capacity_check() {
	local target_path="${1:-${HOME:-/}}"
	local minimum_kb="${AIDEVOPS_MIN_WORKTREE_FREE_KB:-5242880}"
	local minimum_percent="${AIDEVOPS_MIN_WORKTREE_FREE_PERCENT:-5}"

	[[ "$minimum_kb" =~ ^[0-9]+$ ]] || minimum_kb=5242880
	[[ "$minimum_percent" =~ ^[0-9]+$ && "$minimum_percent" -le 100 ]] || minimum_percent=5
	AIDEVOPS_DISK_PERCENT_FLOOR_KB=0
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
	if [[ "$AIDEVOPS_DISK_CAPACITY_SOURCE" == quota && "$AIDEVOPS_DISK_CAPACITY_AVAILABLE_KB" -lt "$minimum_kb" ]]; then
		AIDEVOPS_DISK_CAPACITY_REASON="quota-below-minimum-kb"
		return 1
	fi
	AIDEVOPS_DISK_CAPACITY_REASON="available"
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
	[[ "$AIDEVOPS_DISK_CAPACITY_AVAILABLE_KB" -lt "$cleanup_kb" ]] && return 0
	[[ $((AIDEVOPS_DISK_CAPACITY_AVAILABLE_KB * 100)) -lt $((AIDEVOPS_DISK_CAPACITY_TOTAL_KB * cleanup_percent)) ]] && return 0
	return 1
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
