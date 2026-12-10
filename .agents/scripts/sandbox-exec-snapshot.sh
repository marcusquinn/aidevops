#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# Sandbox Exec -- Process Snapshots
# =============================================================================
# Descendant process snapshots (/proc and ps) and shared ps-table handling.
# Split verbatim from sandbox-exec-helper.sh (GH#42444).
#
# Usage: source "${SCRIPT_DIR}/sandbox-exec-snapshot.sh"
#
# Dependencies:
#   - shared-constants.sh, process-safety-lib.sh and the constants defined in
#     sandbox-exec-helper.sh (sourced by the orchestrator)
#
# Part of aidevops framework: https://aidevops.sh

# Include guard
[[ -n "${_SANDBOX_SNAPSHOT_LIB_LOADED:-}" ]] && return 0
_SANDBOX_SNAPSHOT_LIB_LOADED=1

# Identities already appended to the current snapshot file
# (" pid:pgid:start "), so each descendant is written once per process group
# it is observed in instead of once per poll tick.
_SANDBOX_SNAPSHOT_SEEN=" "
_SANDBOX_SNAPSHOT_SEEN_FILE=""
# Fields set by _sandbox_read_proc_stat and _sandbox_child_state.
_SANDBOX_STAT_STATE=""
_SANDBOX_STAT_PGID=""
_SANDBOX_STAT_START=""
_SANDBOX_CHILD_STATE=""

# Read /proc/<pid>/stat with shell builtins only (no fork). Sets
# _SANDBOX_STAT_STATE, _SANDBOX_STAT_PGID and _SANDBOX_STAT_START (field 22,
# the same identity value _sandbox_get_proc_starttime returns on Linux).
# Returns 1 when the process is gone or its stat is unreadable.
# Arguments: $1 - PID
_sandbox_read_proc_stat() {
	local rps_pid="${1:-}"
	local rps_line=""
	local -a rps_fields=()

	_SANDBOX_STAT_STATE=""
	_SANDBOX_STAT_PGID=""
	_SANDBOX_STAT_START=""
	{ IFS= read -r rps_line <"/proc/${rps_pid}/stat"; } 2>/dev/null || return 1
	# comm (field 2) may contain spaces and parentheses; drop through the last ") ".
	read -r -a rps_fields <<<"${rps_line##*) }"
	_SANDBOX_STAT_STATE="${rps_fields[0]:-}"
	_SANDBOX_STAT_PGID="${rps_fields[2]:-}"
	_SANDBOX_STAT_START="${rps_fields[19]:-}"
	[[ -n "$_SANDBOX_STAT_STATE" ]] || return 1
	return 0
}

# Set _SANDBOX_CHILD_STATE to the process state, or empty when it is gone.
# Linux reads /proc without forking; other platforms use ps.
# Arguments: $1 - PID
_sandbox_child_state() {
	local cs_pid="${1:-}"

	_SANDBOX_CHILD_STATE=""
	if [[ -d /proc/self ]]; then
		_sandbox_read_proc_stat "$cs_pid" && _SANDBOX_CHILD_STATE="$_SANDBOX_STAT_STATE"
		return 0
	fi
	# Strip whitespace with an expansion: a `tr` fork per poll per worker is
	# measurable on a saturated macOS runner (GH#38858).
	_SANDBOX_CHILD_STATE="$(ps -o stat= -p "$cs_pid" 2>/dev/null)" || true
	_SANDBOX_CHILD_STATE="${_SANDBOX_CHILD_STATE//[[:space:]]/}"
	return 0
}

# Append one descendant identity unless it is already in the snapshot.
# The PGID is part of the key: a descendant first seen between fork() and its
# own setsid()/setpgid() must get a second row once it has escaped, or cleanup
# only holds the stale PGID, fails revalidation and leaves the escaped group
# running (GH#38858). Cleanup skips rows whose PGID no longer matches.
# Arguments: $1 - snapshot file, $2 - PID, $3 - PGID, $4 - start identity
_sandbox_snapshot_record() {
	local rec_file="$1"
	local rec_pid="$2"
	local rec_pgid="$3"
	local rec_start="$4"

	[[ -n "$rec_start" ]] || return 0
	case "$_SANDBOX_SNAPSHOT_SEEN" in
	*" ${rec_pid}:${rec_pgid}:${rec_start} "*) return 0 ;;
	esac
	_SANDBOX_SNAPSHOT_SEEN="${_SANDBOX_SNAPSHOT_SEEN}${rec_pid}:${rec_pgid}:${rec_start} "
	printf '%s\t%s\t%s\n' "$rec_pid" "$rec_pgid" "$rec_start" >>"$rec_file"
	return 0
}

# Linux: walk only the root's subtree through /proc/<pid>/task/<tid>/children
# (CONFIG_PROC_CHILDREN) using builtins. The cost depends on the subtree, not
# on how many processes run on the host (GH#36843).
# Arguments: $1 - root PID, $2 - snapshot file
_sandbox_snapshot_descendants_proc() {
	local sp_file="$2"
	local sp_queue="$1"
	local sp_next=""
	local sp_pid=""
	local sp_child=""
	local sp_children_file=""
	local sp_line=""
	local sp_depth=0

	while [[ -n "$sp_queue" && "$sp_depth" -lt 64 ]]; do
		sp_next=""
		for sp_pid in $sp_queue; do
			for sp_children_file in "/proc/${sp_pid}/task/"*/children; do
				sp_line=""
				{ IFS= read -r sp_line <"$sp_children_file"; } 2>/dev/null || true
				[[ -n "$sp_line" ]] && sp_next="${sp_next} ${sp_line}"
			done
		done
		sp_queue=""
		for sp_child in $sp_next; do
			[[ "$sp_child" =~ ^[0-9]+$ ]] || continue
			_sandbox_read_proc_stat "$sp_child" || continue
			[[ "$_SANDBOX_STAT_STATE" == "Z" ]] && continue
			_sandbox_snapshot_record "$sp_file" "$sp_child" "$_SANDBOX_STAT_PGID" "$_SANDBOX_STAT_START"
			sp_queue="${sp_queue} ${sp_child}"
		done
		sp_depth=$((sp_depth + 1))
	done
	return 0
}

# Fallback (macOS, or no CONFIG_PROC_CHILDREN): one process-table read and one
# awk pass per snapshot (GH#38858). The previous bash walk re-scanned every row
# once per tree level and forked `ps -o stat=`/`ps -o lstart=` (plus `tr`) for
# every descendant on every 0.5 s poll, which saturated macOS runners. Start
# identities now come from the same read as the parent links, joined with
# single spaces so they stay byte-identical to _sandbox_get_proc_starttime's
# `ps -o lstart= | tr -s ' '` + trim, which cleanup revalidates against.
# Zombies and rows without a start time are skipped, as before.
# Both lstart readers use the POSIX zone string TZ=UTC0: macOS libc reloads a
# zone file (local or TZ=UTC) for every row, which made a ~1,000-row read cost
# ~195 ms CPU and ~0.6 s wall versus ~22 ms CPU with TZ=UTC0.
# awk function shared by the descendant walk and the cleanup sanitizer
# (GH#41029). start_key() maps a start identity to a string that sorts in start
# order: a Linux /proc tick count ("N" + zero-padded digits) or a TZ=UTC0
# lstart "Www Mmm d hh:mm:ss yyyy" ("L" + yyyymmddhhmmss). Anything else, such
# as a row spliced from two process-table reads, maps to "" (invalid).
_SANDBOX_AWK_START_KEY='
	function start_key(s,   f, t, n, mon) {
		if (s ~ /^[0-9]+$/) {
			while (length(s) < 20) s = "0" s
			return "N" s
		}
		n = split(s, f, " ")
		if (n != 5) return ""
		if (f[1] !~ /^(Mon|Tue|Wed|Thu|Fri|Sat|Sun)$/) return ""
		mon = index("JanFebMarAprMayJunJulAugSepOctNovDec", f[2])
		if (length(f[2]) != 3 || mon == 0 || (mon - 1) % 3 != 0) return ""
		if (f[3] !~ /^[0-9][0-9]?$/ || f[5] !~ /^[0-9][0-9][0-9][0-9]$/) return ""
		if (f[4] !~ /^[0-9][0-9]:[0-9][0-9]:[0-9][0-9]$/) return ""
		split(f[4], t, ":")
		# Field ranges only; ps never prints a real row outside them.
		if (f[3] + 0 < 1 || f[3] + 0 > 31 || t[1] + 0 > 23 || t[2] + 0 > 59 || t[3] + 0 > 60) return ""
		return sprintf("L%04d%02d%02d%02d%02d%02d", f[5], (mon + 2) / 3, f[3], t[1], t[2], t[3])
	}
'

# Read `ps -axo pid=,ppid=,pgid=,stat=,lstart=` rows (stdin, or the files
# given) and print the root's live descendants as PID, PGID, start tab rows.
# Rows are only indexed by parent; the cost per host process stays small on a
# ~1,500-process runner (GH#40332).
#
# #aidevops:trust-boundary (GH#41029): a torn shared-table row such as
# `1 3763 S Tue Dec 1 16:27:02 2026` (PID 1, PGID "S") once made launchd a
# "descendant", so cleanup TERMed every app on the host. The table is now
# trusted only when every row is a well-formed 9-column row with a unique PID;
# otherwise the whole read is rejected (exit 3) and this poll records nothing.
# The root's own row must exist (and match $2 when given). A descendant that
# started before the root, or has PID <= 1 or PGID <= 1, cannot be real: the
# walk is rejected (exit 5) rather than trusted around it. A walk that yields
# more than AIDEVOPS_SANDBOX_MAX_DESCENDANTS (default 1024) live descendants
# is treated as corrupt (exit 4). Only the `#ts=` header line is ignored.
# Arguments: $1 - root PID, $2 - root start identity (may be empty),
#   $3.. - optional input files
_sandbox_descendant_rows() {
	local rows_root_pid="$1"
	local rows_root_start="${2:-}"
	local rows_cap="${AIDEVOPS_SANDBOX_MAX_DESCENDANTS:-1024}"
	shift 2 || shift $#
	[[ "$rows_cap" =~ ^[1-9][0-9]*$ ]] || rows_cap=1024
	awk -v root="$rows_root_pid" -v root_start="$rows_root_start" -v cap="$rows_cap" -v errf=/dev/stderr "${_SANDBOX_AWK_START_KEY}"'
		/^#ts=[0-9]+$/ && FNR == 1 { next }
		NF == 0 { next }
		{
			if (NF != 9 || $1 !~ /^[0-9]+$/ || $2 !~ /^[0-9]+$/ || $3 !~ /^[0-9]+$/ || $4 !~ /^[^0-9:]+$/) { bad++; next }
			start = $5 " " $6 " " $7 " " $8 " " $9
			key = start_key(start)
			if (key == "") { bad++; next }
			if ($1 in at) { dup++; next }
			n++; at[$1] = n; pid[n] = $1; pgid[n] = $3; stat[n] = $4; st[n] = start; sk[n] = key
			kids[$2] = kids[$2] " " n
		}
		END {
			if (bad > 0 || dup > 0) {
				printf "sandbox-exec: rejected corrupt process table (%d malformed, %d duplicate rows)\n", bad, dup > errf
				exit 3
			}
			if (!(root in at)) exit 0
			r = at[root]
			# A /proc tick token (Linux) is not comparable with lstart rows.
			if (root_start != "" && root_start !~ /^[0-9]+$/ && st[r] != root_start) exit 0
			floor = sk[r]
			seen[root] = 1
			queue = kids[root]
			while (queue != "") {
				m = split(queue, idx, " ")
				queue = ""
				for (k = 1; k <= m; k++) {
					i = idx[k]
					if (pid[i] in seen) continue
					seen[pid[i]] = 1
					if (pid[i] + 0 <= 1 || pgid[i] + 0 <= 1 || sk[i] < floor) { rejected++; continue }
					wanted[i] = 1
					if (stat[i] !~ /Z/) live++
					if (pid[i] in kids) queue = queue kids[pid[i]]
				}
			}
			if (rejected > 0) {
				printf "sandbox-exec: rejected process table with %d impossible descendant rows of %s\n", rejected, root > errf
				exit 5
			}
			if (live > cap) {
				printf "sandbox-exec: %d descendants of %s exceed cap %d; snapshot rejected\n", live, root, cap > errf
				exit 4
			}
			for (i = 1; i <= n; i++) {
				if (!(i in wanted) || stat[i] ~ /Z/) continue
				printf "%s\t%s\t%s\n", pid[i], pgid[i], st[i]
			}
		}' "$@"
	return $?
}

# Circuit breaker before any signal is sent (GH#41029). A snapshot row that
# cannot be a descendant of the sandbox child (malformed, PID or PGID <= 1, or
# started before the child's start token when known) proves the snapshot was
# built from a corrupt process table. In the incident such a table also put
# every host process started after the worker into the snapshot, so filtering
# the impossible rows alone is not enough: the whole snapshot is discarded and
# cleanup falls back to the owned process group. Loud by design.
# #aidevops:trust-boundary (GH#41029)
# Arguments: $1 - snapshot file, $2 - child start token (may be empty)
# Returns 0 when the snapshot may be used (or is absent), 1 when it was
# rejected. Rejection does not depend on removing the file: the caller must
# drop the path, so a file that survives a failed `rm` is never read.
_sandbox_snapshot_sanitize() {
	local san_file="$1"
	local san_floor="${2:-}"
	local san_rejected=""

	[[ -n "$san_file" && -f "$san_file" ]] || return 0
	if [[ ! -L "$san_file" ]]; then
		san_rejected="$(awk -F'\t' -v floor_start="$san_floor" "${_SANDBOX_AWK_START_KEY}"'
			BEGIN { floor = start_key(floor_start) }
			NF == 0 { next }
			{
				key = start_key($3)
				ok = (NF == 3 && $1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ && $1 + 0 > 1 && $2 + 0 > 1 && key != "")
				if (ok && floor != "" && substr(key, 1, 1) == substr(floor, 1, 1) && key < floor) ok = 0
				if (!ok) rejected++
			}
			END { print rejected + 0 }' "$san_file" 2>/dev/null)" || san_rejected=""
	fi
	[[ "$san_rejected" == "0" ]] && return 0
	log_sandbox "WARN" "GH#41029: descendant snapshot failed validation (${san_rejected:-unreadable} impossible rows: malformed, PID/PGID <= 1, or started before the sandbox child); signalling no snapshot PIDs"
	rm -f "$san_file" 2>/dev/null || true
	return 1
}

# Set _SANDBOX_PS_TABLE_AGE_US to the age in microseconds of a table file's
# `#ts=` header, or -1 when it is unreadable, malformed or stamped in the future.
# Arguments: $1 - table file, $2 - now in microseconds
_sandbox_ps_table_age() {
	local age_file="$1"
	local age_now_us="$2"
	local age_header=""
	local age_stamp_us=""

	_SANDBOX_PS_TABLE_AGE_US=-1
	{ IFS= read -r age_header <"$age_file"; } 2>/dev/null || return 0
	age_stamp_us="${age_header#\#ts=}"
	[[ "$age_stamp_us" =~ ^[0-9]+$ ]] && ((age_stamp_us <= age_now_us)) || return 0
	_SANDBOX_PS_TABLE_AGE_US=$((age_now_us - age_stamp_us))
	return 0
}

# Exclusively create a file holding only a `#ts=` header (noclobber, no fork).
# Arguments: $1 - file, $2 - now in microseconds
_sandbox_ps_table_create() {
	local create_file="$1"
	local create_now_us="$2"
	local create_restore_noclobber=1
	local create_status=1

	[[ "$-" == *C* ]] && create_restore_noclobber=0
	set -C
	{ printf '#ts=%s\n' "$create_now_us" >"$create_file"; } 2>/dev/null && create_status=0
	((create_restore_noclobber == 0)) || set +C
	return "$create_status"
}

# Claim the refresh lock (a `#ts=` stamped file). The lock only deduplicates
# refreshes; it is never a write target, so reclaiming a lock whose writer
# stalled for two seconds can at worst allow a second concurrent read, never
# two writers sharing one file (GH#41029).
# Arguments: $1 - lock file, $2 - now in microseconds
_sandbox_ps_table_claim() {
	local claim_file="$1"
	local claim_now_us="$2"
	local claim_attempt=""

	for claim_attempt in first retry; do
		_sandbox_ps_table_create "$claim_file" "$claim_now_us" && return 0
		[[ "$claim_attempt" == "first" && -f "$claim_file" && -O "$claim_file" && ! -L "$claim_file" ]] || break
		_sandbox_ps_table_age "$claim_file" "$claim_now_us"
		((_SANDBOX_PS_TABLE_AGE_US < 0 || _SANDBOX_PS_TABLE_AGE_US >= 2000000)) || break
		rm -f "$claim_file" 2>/dev/null || break
	done
	return 1
}

# Release the refresh lock only while it still carries this writer's stamp, so
# a slow writer never drops a lock another writer reclaimed.
# Arguments: $1 - lock file, $2 - this writer's stamp (microseconds)
_sandbox_ps_table_release() {
	local release_file="$1"
	local release_now_us="$2"
	local release_header=""

	{ IFS= read -r release_header <"$release_file"; } 2>/dev/null || return 0
	[[ "$release_header" == "#ts=${release_now_us}" ]] || return 0
	rm -f "$release_file" 2>/dev/null || true
	return 0
}

# Host-wide process table shared by concurrent wait loops (GH#40332). A
# full-table ps costs ~45 ms CPU per ~1,500 processes whatever the columns,
# and every worker's loop read it every 0.5 s, so the watchers' cost grew with
# workers x host processes (~1.3 cores for 16 workers on a saturated runner).
# A table younger than the TTL (default 500 ms = one poll interval, so sampling
# density is unchanged) is reused. Otherwise one loop claims the refresh lock,
# writes a full-table read into its own exclusively created file and renames
# that into place; loops that find a refresh in progress reuse a table up to
# four TTLs old rather than duplicating the read. Writers never share a write
# target: GH#41029 traced host-wide SIGTERMs to two `ps` outputs appended to
# one reclaimed staging file, whose spliced rows made PID 1 look like a
# descendant. The header records the time before ps ran, so the age
# is never understated. Same-user writers could forge rows, but cleanup
# revalidates every PID's PGID and start token live, and such a writer can
# already signal those processes directly. Bash without EPOCHREALTIME, a TTL
# of 0, or a path not owned by this user falls back to direct reads.
# Prints the path of a table the caller should read, or nothing.
_sandbox_shared_ps_table() {
	local table_ttl_ms="${AIDEVOPS_SANDBOX_PS_TABLE_TTL_MS:-500}"
	local table_dir="${AIDEVOPS_SANDBOX_PS_TABLE_DIR:-$SANDBOX_DIR}"
	# Versioned name (GH#41029): long-running workers still on the old
	# shared-staging writer keep publishing `ps-table`; never read theirs.
	local table_file="${table_dir}/ps-table-v2"
	local table_lock="${table_file}.lock"
	local table_now_us="${EPOCHREALTIME:-}"
	local table_tmp=""
	local table_ttl_us=0
	local table_age_us=-1

	[[ "$table_ttl_ms" =~ ^[0-9]+$ ]] && ((table_ttl_ms > 0)) || return 0
	table_ttl_us=$((table_ttl_ms * 1000))
	table_now_us="${table_now_us//[!0-9]/}"
	[[ -n "$table_now_us" ]] || return 0
	table_tmp="${table_file}.tmp.${BASHPID:-$$}.${table_now_us}"
	[[ -d "$table_dir" && -O "$table_dir" && ! -L "$table_dir" ]] || return 0
	if [[ -e "$table_file" || -L "$table_file" ]]; then
		[[ -f "$table_file" && -O "$table_file" && ! -L "$table_file" ]] || return 0
		_sandbox_ps_table_age "$table_file" "$table_now_us"
		table_age_us="$_SANDBOX_PS_TABLE_AGE_US"
		if ((table_age_us >= 0 && table_age_us < table_ttl_us)); then
			printf '%s\n' "$table_file"
			return 0
		fi
	fi
	if ! _sandbox_ps_table_claim "$table_lock" "$table_now_us"; then
		if ((table_age_us >= 0 && table_age_us < table_ttl_us * 4)); then
			printf '%s\n' "$table_file"
		fi
		return 0
	fi
	# Never remove a temp path this call did not create.
	if ! _sandbox_ps_table_create "$table_tmp" "$table_now_us"; then
		_sandbox_ps_table_release "$table_lock" "$table_now_us"
		return 0
	fi
	if TZ=UTC0 LC_ALL=C ps -axo pid=,ppid=,pgid=,stat=,lstart= >>"$table_tmp" 2>/dev/null &&
		mv -f "$table_tmp" "$table_file" 2>/dev/null; then
		_sandbox_ps_table_release "$table_lock" "$table_now_us"
		printf '%s\n' "$table_file"
		return 0
	fi
	rm -f "$table_tmp" 2>/dev/null || true
	_sandbox_ps_table_release "$table_lock" "$table_now_us"
	return 0
}

# Arguments: $1 - root PID, $2 - snapshot file, $3 - "fresh" bypasses the
# shared table (cleanup's last look before signalling must not be stale),
# $4 - root start identity (may be empty)
# A rejected (corrupt or over-cap) read records nothing for this sample; its
# reason goes to stderr (GH#41029).
_sandbox_snapshot_descendants_ps() {
	local ps_root_pid="$1"
	local ps_file="$2"
	local ps_mode="${3:-shared}"
	local ps_root_start="${4:-}"
	local ps_rows=""
	local ps_pid=""
	local ps_pgid=""
	local ps_start=""
	local ps_table=""

	[[ "$ps_mode" == "fresh" ]] || ps_table="$(_sandbox_shared_ps_table)"
	if [[ -n "$ps_table" ]]; then
		ps_rows="$(_sandbox_descendant_rows "$ps_root_pid" "$ps_root_start" "$ps_table")" || return 0
	else
		ps_rows="$(TZ=UTC0 LC_ALL=C ps -axo pid=,ppid=,pgid=,stat=,lstart= 2>/dev/null |
			_sandbox_descendant_rows "$ps_root_pid" "$ps_root_start")" || return 0
	fi
	[[ -n "$ps_rows" ]] || return 0
	while IFS=$'\t' read -r ps_pid ps_pgid ps_start; do
		_sandbox_snapshot_record "$ps_file" "$ps_pid" "$ps_pgid" "$ps_start"
	done <<<"$ps_rows"
	return 0
}

# Record descendant identities while the original parent still owns them.
# Entries are append-only because a detached descendant may be reparented before
# the next sample. Cleanup revalidates every PID against its start token.
# Arguments: $1 - root PID, $2 - snapshot file, $3 - optional "fresh" (the
# macOS fallback then skips the shared process table), $4 - optional root
# start identity (the ps fallback then ignores a table whose root row is a
# different process, GH#41029)
_sandbox_snapshot_descendants() {
	local snapshot_root_pid="${1:-}"
	local snapshot_file="${2:-}"
	local snapshot_mode="${3:-shared}"
	local snapshot_root_start="${4:-}"

	# #aidevops:trust-boundary (GH#40830): a root of 0/1 or this shell would
	# record every launchd/init child (or our own ancestry) as "descendants".
	[[ "$snapshot_root_pid" =~ ^[1-9][0-9]*$ && "$snapshot_root_pid" != "1" && -n "$snapshot_file" ]] || return 0
	[[ "$snapshot_root_pid" != "$$" && "$snapshot_root_pid" != "${BASHPID:-$$}" ]] || return 0
	if [[ "$_SANDBOX_SNAPSHOT_SEEN_FILE" != "$snapshot_file" ]]; then
		_SANDBOX_SNAPSHOT_SEEN=" "
		_SANDBOX_SNAPSHOT_SEEN_FILE="$snapshot_file"
	fi
	if [[ -r "/proc/$$/task/$$/children" ]]; then
		_sandbox_snapshot_descendants_proc "$snapshot_root_pid" "$snapshot_file"
		return 0
	fi
	_sandbox_snapshot_descendants_ps "$snapshot_root_pid" "$snapshot_file" "$snapshot_mode" "$snapshot_root_start"
	return 0
}

_sandbox_snapshot_identity_matches() {
	local identity_pid="${1:-}"
	local identity_pgid="${2:-}"
	local identity_token="${3:-}"
	local identity_current_pgid=""
	local identity_current_token=""
	local identity_stat_content=""
	local identity_after_comm=""
	local -a identity_fields=()

	[[ "$identity_pid" =~ ^[1-9][0-9]*$ && "$identity_pid" != "1" && -n "$identity_token" ]] || return 1
	[[ "$identity_pgid" =~ ^[1-9][0-9]*$ && "$identity_pgid" != "1" ]] || return 1
	if [[ -f "/proc/${identity_pid}/stat" ]]; then
		IFS= read -r identity_stat_content <"/proc/${identity_pid}/stat" || return 1
		identity_after_comm="${identity_stat_content##*) }"
		read -r -a identity_fields <<<"$identity_after_comm"
		[[ "${identity_fields[2]:-}" == "$identity_pgid" && "${identity_fields[19]:-}" == "$identity_token" ]] || return 1
	else
		identity_current_token="$(_sandbox_get_proc_starttime "$identity_pid")"
		[[ -n "$identity_current_token" && "$identity_current_token" == "$identity_token" ]] || return 1
		identity_current_pgid="$(ps -o pgid= -p "$identity_pid" 2>/dev/null | tr -d '[:space:]')" || return 1
		[[ -n "$identity_current_pgid" && "$identity_current_pgid" == "$identity_pgid" ]] || return 1
	fi
	return 0
}

# Return 0 when a snapshot row in process group $1 still matches its recorded
# identity, proving the group is the one this sandbox spawned (GH#40830).
# Arguments: $1 - PGID, $2 - descendant identity snapshot file
_sandbox_group_has_verified_member() {
	local member_pgid="${1:-}"
	local member_file="${2:-}"
	local member_pid="" member_row_pgid="" member_token=""
	[[ -n "$member_pgid" && -n "$member_file" && -f "$member_file" ]] || return 1
	while IFS=$'\t' read -r member_pid member_row_pgid member_token; do
		[[ "$member_row_pgid" == "$member_pgid" ]] || continue
		_sandbox_snapshot_identity_matches "$member_pid" "$member_row_pgid" "$member_token" && return 0
	done <"$member_file"
	return 1
}
