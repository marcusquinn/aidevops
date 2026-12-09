#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Active-DB event expiry for every inactive session (GH#38491, GH#38630).
# Source only through opencode-db-archive.sh, which supplies configuration,
# SQLite helpers, output functions and the active-worker list. No work runs on
# import.
#
# Why: OpenCode re-serialises a message's full `summary.diffs` into every
# `message.updated` event. One worker that merged its base branch wrote 68
# events of ~152 MiB each (10 GiB); interactive sessions do the same. VACUUM and
# the full archive are blocked while TUIs hold the DB, so the event table grew to
# ~78 GB even after the worker-only pass. The transcript lives in message/part;
# events are expendable, so the events of ANY session idle longer than the window
# (default 60 min) are deleted. Sessions inside the window, running workers named
# in pulse logs, and session/message/part/todo/event_sequence are never touched.
#
# The pass is a series of short write transactions, tolerates SQLITE_BUSY (rc 2,
# retried next cycle) and does not require holders to be idle. Because holders
# may be live, each transaction is paced (GH#42246): batches shrink toward a
# lock-time target and every commit is followed by a yield, so OpenCode's own
# writes are never starved past its busy timeout.
#
# GH#41696: candidate sessions are selected in read-only rounds outside any
# write transaction; each delete names its sessions literally, so the write lock
# covers only index lookups and capped row deletes. Every timeout is clamped to
# the supervisor's absolute deadline, so a pass records its own outcome instead
# of being killed mid-batch (which left the batch-halving marker behind).
#
# OPENCODE_DB_EVENT_MAX_BYTES (default 2 GiB) is the payload ceiling shown by
# `opencode-db-maintenance-helper.sh report|notice`; when the table is above it
# the pass says so. Within each candidate round, idle sessions are expired least
# recently updated first.

[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail
[[ -n "${_OPENCODE_DB_ARCHIVE_WORKER_EVENTS_LOADED:-}" ]] && return 0
_OPENCODE_DB_ARCHIVE_WORKER_EVENTS_LOADED=1

readonly DEFAULT_WORKER_EVENT_EXPIRY_MINUTES=60
readonly DEFAULT_EVENT_MAX_BYTES=2147483648
# Sessions named per write batch; bounds the event-index lookups it performs.
readonly EVENT_EXPIRY_SESSIONS_PER_BATCH=20
# Sessions per read-only candidate round. The round has no table-wide ORDER BY,
# so its scan stops once this many idle sessions with events are found. The
# inner subquery's OFFSET 0 is an optimization barrier: without it SQLite
# flattens the subquery, reads and sorts every idle session, then applies the
# LIMIT (3.5 s vs 0.02 s on a ~106 GB default DB, same 1000 rows).
readonly EVENT_EXPIRY_CANDIDATE_LIMIT=1000
# Seconds kept free before the supervisor's deadline (OPENCODE_ARCHIVE_DEADLINE_EPOCH)
# so a timed-out statement can roll back and the pass can log its outcome.
readonly EVENT_EXPIRY_DEADLINE_MARGIN_SECONDS=5
# A batch that times out with less time than this was cut off by the pass
# deadline, not too large: it keeps the persisted limits instead of halving.
readonly EVENT_EXPIRY_MIN_HALVE_SECONDS=10
# Worker events range from bytes to hundreds of MiB, and a host can hold
# millions of them. Each transaction deletes at most this many rows and this
# many payload bytes (one oversized row is still allowed alone), so the write
# lock and the overflow-chain walk it performs stay short.
readonly DEFAULT_WORKER_EVENT_BATCH_SIZE=500
readonly DEFAULT_WORKER_EVENT_BATCH_BYTES=67108864
# GH#42246: OpenCode waits about 5 s for the write lock, and SQLite's busy handler
# polls at most every 100 ms. Back-to-back deletes of ~3.5 s each re-took the lock
# within ~100 ms of every commit, so a launching TUI's first write (the project
# upsert) timed out with "database is locked". Each committed batch is therefore
# kept under a lock-time target (limits halve above it and grow back when well
# under it), and every committed write is followed by a yield longer than the
# busy handler's poll interval. 0 disables either control.
readonly DEFAULT_EVENT_LOCK_TARGET_MS=1000
readonly DEFAULT_EVENT_YIELD_MS=250
readonly EVENT_EXPIRY_FLOOR_ROWS=10

# Payload size expression that does not read overflow pages. octet_length()
# (SQLite 3.43+) reads only the record header; older SQLite falls back to a
# row-count-only bound.
_archive_worker_event_size_expr() {
	if [[ "$(sqlite3 :memory: "SELECT octet_length('ab');" 2>/dev/null)" == "2" ]]; then
		printf 'octet_length(data)\n'
		return 0
	fi
	printf '0\n'
	return 0
}

# Print the SQL filter over `session` rows whose events may be expired: idle
# past the window and not a running worker. Needs no ledger and no holder idle.
_archive_worker_event_filter() {
	local minutes="$1"
	local cutoff_ms sid list=""
	cutoff_ms=$(($(date +%s) * 1000 - minutes * 60000))
	# Pulse logs name sessions of workers that are still running.
	while IFS= read -r sid; do
		[[ "$sid" =~ ^[A-Za-z0-9_-]{1,128}$ ]] || continue
		list="${list}${list:+,}'${sid}'"
	done < <(get_active_worker_sessions)
	printf 'time_updated < %s%s\n' "$cutoff_ms" "${list:+ AND id NOT IN (${list})}"
	return 0
}

# Run one statement against the active DB within a time bound.
# Exit 124 when the bound expires (SQLite rolls the batch back); exit 5 when the
# database stayed locked past the 5 s busy timeout (SQLITE_BUSY).
_archive_worker_event_sql() {
	local seconds="$1"
	local sql="$2"
	python3 -c 'import subprocess, sys
try:
    r = subprocess.run(["sqlite3", "-cmd", ".timeout 5000", sys.argv[2], sys.argv[3]],
                       timeout=int(sys.argv[1]), check=False, capture_output=True, text=True)
except subprocess.TimeoutExpired:
    sys.exit(124)
sys.stdout.write(r.stdout)
sys.stderr.write(r.stderr)
if r.returncode != 0 and ("locked" in r.stderr or "busy" in r.stderr.lower()):
    sys.exit(5)
sys.exit(r.returncode)' "$seconds" "$ACTIVE_DB" "$sql"
	return $?
}

_archive_worker_event_dry_run() {
	local filter="$1" minutes="$2" size_expr="$3"
	local sessions count bytes
	[[ "$size_expr" != "0" ]] || size_expr="LENGTH(CAST(data AS BLOB))"
	sessions=$(_archive_active_query "SELECT COUNT(*) FROM ${SESSION_TABLE_NAME} WHERE ${filter} AND id IN (SELECT aggregate_id FROM event);") || return 1
	count=$(_archive_active_query "SELECT COUNT(*) FROM event WHERE aggregate_id IN (SELECT id FROM ${SESSION_TABLE_NAME} WHERE ${filter});") || return 1
	bytes=$(_archive_active_query "SELECT COALESCE(SUM(${size_expr}), 0) FROM event WHERE aggregate_id IN (SELECT id FROM ${SESSION_TABLE_NAME} WHERE ${filter});") || return 1
	print_info "DRY RUN — would expire $count active-DB events of $sessions inactive session(s) (idle ${minutes}+ min), $(format_bytes "$bytes") payload; transcripts preserved"
	return 0
}

# _archive_worker_event_seconds_left <start_epoch> <budget_seconds>
# Print whole seconds left in this pass: the budget measured from <start>,
# clamped to the supervisor's absolute deadline minus a margin. Without the
# clamp, a pass whose setup used most of the outer budget gave its statement a
# timeout longer than the time left, so the outer kill always landed first.
_archive_worker_event_seconds_left() {
	local start="$1" budget="$2"
	local now left deadline="${OPENCODE_ARCHIVE_DEADLINE_EPOCH:-}"
	now=$(date +%s)
	left=$((budget - (now - start)))
	if [[ "$deadline" =~ ^[0-9]+$ ]] && ((deadline - EVENT_EXPIRY_DEADLINE_MARGIN_SECONDS - now < left)); then
		left=$((deadline - EVENT_EXPIRY_DEADLINE_MARGIN_SECONDS - now))
	fi
	printf '%s\n' "$left"
	return 0
}

# _archive_worker_event_select <seconds> <filter>
# Print one read-only candidate round, one validated session ID per line: idle
# sessions that still have events, least recently updated first within the
# round. Returns the statement rc: 0, 124 (timed out), 5 (busy) or a failure.
_archive_worker_event_select() {
	local seconds="$1" filter="$2"
	local out sid rc=0
	out=$(_archive_worker_event_sql "$seconds" "SELECT id FROM (SELECT id, time_updated FROM ${SESSION_TABLE_NAME} WHERE ${filter} AND EXISTS (SELECT 1 FROM event WHERE aggregate_id = ${SESSION_TABLE_NAME}.id) LIMIT ${EVENT_EXPIRY_CANDIDATE_LIMIT} OFFSET 0) ORDER BY time_updated, id;") || rc=$?
	((rc == 0)) || return "$rc"
	while IFS= read -r sid; do
		if [[ "$sid" =~ ^[A-Za-z0-9_-]{1,128}$ ]]; then
			printf '%s\n' "$sid"
		fi
	done <<<"$out"
	return 0
}

# One write batch over <ids> (a CSV of quoted, validated session IDs): their
# rows cut at the row cap and at the cumulative byte bound. The idle filter is
# re-checked, so a session resumed since selection keeps its events.
_archive_worker_event_batch_sql() {
	local filter="$1" size_expr="$2" row_cap="$3" byte_cap="$4" ids="$5"
	local picked
	picked="SELECT id FROM ${SESSION_TABLE_NAME} WHERE id IN (${ids}) AND ${filter}"
	printf 'DELETE FROM event WHERE rowid IN (SELECT r FROM (SELECT r, ROW_NUMBER() OVER (ORDER BY r) AS rn, SUM(b) OVER (ORDER BY r ROWS UNBOUNDED PRECEDING) AS cum FROM (SELECT rowid AS r, %s AS b FROM event WHERE aggregate_id IN (%s) LIMIT %s)) WHERE rn = 1 OR cum <= %s); SELECT changes();\n' \
		"$size_expr" "$picked" "$row_cap" "$byte_cap"
	return 0
}

# _archive_worker_event_report <start> <budget> <max_bytes> <size_expr> <total>
#   <minutes> <page_size> <free_before>
# After the batches: the informational totals warning (GH#41308) within the
# leftover time, then the pass summary.
_archive_worker_event_report() {
	local start="$1" budget="$2" max_bytes="$3" size_expr="$4" total="$5" minutes="$6" page_size="$7" free_before="$8"
	local left totals total_rows total_bytes free_after freed_pages=0
	left=$(_archive_worker_event_seconds_left "$start" "$budget")
	if ((max_bytes > 0 && left > 2)); then
		local totals_sql="SELECT COUNT(*) || ' ' || COALESCE(SUM(${size_expr/#0/LENGTH(CAST(data AS BLOB))}), 0) FROM event;"
		if totals=$(_archive_worker_event_sql "$((left < 15 ? left : 15))" "$totals_sql"); then
			read -r total_rows total_bytes <<<"$totals"
			if [[ "$total_bytes" =~ ^[0-9]+$ ]] && ((total_bytes > max_bytes)); then
				print_warning "Active-DB event payload $(format_bytes "$total_bytes") ($total_rows rows) still exceeds OPENCODE_DB_EVENT_MAX_BYTES $(format_bytes "$max_bytes"); next cycles continue expiring idle sessions"
			fi
		fi
	fi
	free_after=$(sqlite3 "$ACTIVE_DB" "PRAGMA freelist_count;") || free_after="$free_before"
	# Concurrent OpenCode writes may already reuse freed pages: a lower bound.
	((free_after <= free_before)) || freed_pages=$((free_after - free_before))
	print_info "Event expiry pass complete: expired $total active-DB events of inactive sessions (idle ${minutes}+ min); $(format_bytes "$((freed_pages * page_size))") freed for reuse ($freed_pages pages, lower bound); transcripts preserved"
	return 0
}

# Print "<rows> <bytes>" of the active-DB event table.
_archive_event_totals() {
	local size_expr="$1"
	[[ "$size_expr" != "0" ]] || size_expr="LENGTH(CAST(data AS BLOB))"
	_archive_active_query "SELECT COUNT(*) || ' ' || COALESCE(SUM(${size_expr}), 0) FROM event;"
	return $?
}

# _archive_worker_event_limits <size_expr>
# Set the calling _archive_expire_worker_events' batch_size, batch_bytes,
# default_size, default_bytes, max_bytes, lock_target_ms and yield_ms (Bash
# dynamic scope): configured caps, then the persisted adaptation. Returns 1 for
# invalid configuration.
_archive_worker_event_limits() {
	local size_expr="$1"
	batch_size="${OPENCODE_DB_ARCHIVE_WORKER_EVENT_BATCH_SIZE:-$DEFAULT_WORKER_EVENT_BATCH_SIZE}"
	batch_bytes="${OPENCODE_DB_ARCHIVE_WORKER_EVENT_BATCH_BYTES:-$DEFAULT_WORKER_EVENT_BATCH_BYTES}"
	_validate_nonnegative_integer "$batch_size" "OPENCODE_DB_ARCHIVE_WORKER_EVENT_BATCH_SIZE" || return 1
	_validate_nonnegative_integer "$batch_bytes" "OPENCODE_DB_ARCHIVE_WORKER_EVENT_BATCH_BYTES" || return 1
	((batch_size > 0 && batch_bytes > 0)) || return 1
	max_bytes="${OPENCODE_DB_EVENT_MAX_BYTES:-$DEFAULT_EVENT_MAX_BYTES}"
	_validate_nonnegative_integer "$max_bytes" "OPENCODE_DB_EVENT_MAX_BYTES" || return 1
	lock_target_ms="${OPENCODE_DB_ARCHIVE_EVENT_LOCK_TARGET_MS:-$DEFAULT_EVENT_LOCK_TARGET_MS}"
	yield_ms="${OPENCODE_DB_ARCHIVE_EVENT_YIELD_MS:-$DEFAULT_EVENT_YIELD_MS}"
	_validate_nonnegative_integer "$lock_target_ms" "OPENCODE_DB_ARCHIVE_EVENT_LOCK_TARGET_MS" || return 1
	_validate_nonnegative_integer "$yield_ms" "OPENCODE_DB_ARCHIVE_EVENT_YIELD_MS" || return 1
	# GH#41308: the full-table SUM(octet_length(data)) is informational and, on
	# a multi-GB event table, consumed the whole budget before any batch could
	# commit. It runs after the batches (_archive_worker_event_report).
	# Without a byte bound, keep the row-only batch as small as the held batch.
	if [[ "$size_expr" == "0" ]] && ((batch_size > ARCHIVE_HELD_BATCH_SIZE)); then
		batch_size="$ARCHIVE_HELD_BATCH_SIZE"
	fi
	# GH#38590: a leftover marker or an earlier timeout halved the persisted
	# limits; fast committed batches grow them back toward the defaults
	# (_archive_worker_event_pace).
	default_size="$batch_size"
	default_bytes="$batch_bytes"
	_archive_adapt_recover events "$EVENT_EXPIRY_FLOOR_ROWS"
	if ((_ARCHIVE_ADAPT_LIMIT > 0 && _ARCHIVE_ADAPT_LIMIT < batch_size)); then
		batch_size="$_ARCHIVE_ADAPT_LIMIT"
	fi
	if ((_ARCHIVE_ADAPT_BYTES > 0 && _ARCHIVE_ADAPT_BYTES < batch_bytes)); then
		batch_bytes="$_ARCHIVE_ADAPT_BYTES"
	fi
	return 0
}

# Millisecond wall clock: Bash 5 EPOCHREALTIME without forking; older shells
# fall back to whole seconds (pacing then only reacts to batches over 1 s).
_archive_worker_event_now_ms() {
	local realtime="${EPOCHREALTIME:-}"
	if [[ "$realtime" =~ ^([0-9]+)[.,]([0-9]{3}) ]]; then
		printf '%s\n' "$((BASH_REMATCH[1] * 1000 + 10#${BASH_REMATCH[2]}))"
		return 0
	fi
	printf '%s\n' "$(($(date +%s) * 1000))"
	return 0
}

# _archive_worker_event_pace <elapsed_ms>
# After a committed write (GH#42246): resize the calling loop's batch_size and
# batch_bytes (Bash dynamic scope) toward lock_target_ms, persist them as the
# next run's starting limits, then yield yield_ms so a waiting OpenCode writer
# can take the lock before the next batch. A batch over the target halves (to
# the row floor and ARCHIVE_MIN_BATCH_BYTES); one under a quarter of it doubles
# back toward default_size/default_bytes.
_archive_worker_event_pace() {
	local elapsed_ms="$1"
	if ((lock_target_ms == 0)); then
		# Target disabled: pre-GH#42246 persistence (double toward defaults).
		_archive_adapt_commit events "$batch_size" "$batch_bytes" "$default_size" "$default_bytes"
	else
		if ((elapsed_ms > lock_target_ms)); then
			# Halve to the floors, but never above the limits that were too slow
			# (recovered or configured limits may already sit below the floors).
			local prev_size="$batch_size" prev_bytes="$batch_bytes"
			batch_size=$((batch_size / 2))
			batch_bytes=$((batch_bytes / 2))
			((batch_size >= EVENT_EXPIRY_FLOOR_ROWS)) || batch_size="$EVENT_EXPIRY_FLOOR_ROWS"
			((batch_bytes >= ARCHIVE_MIN_BATCH_BYTES)) || batch_bytes="$ARCHIVE_MIN_BATCH_BYTES"
			((batch_size <= prev_size)) || batch_size="$prev_size"
			((batch_bytes <= prev_bytes)) || batch_bytes="$prev_bytes"
		elif ((elapsed_ms * 4 < lock_target_ms)); then
			batch_size=$((batch_size * 2))
			batch_bytes=$((batch_bytes * 2))
		fi
		((batch_size <= default_size)) || batch_size="$default_size"
		((batch_bytes <= default_bytes)) || batch_bytes="$default_bytes"
		_archive_adapt_clear events
		_archive_adapt_write events limits "$batch_size $batch_bytes"
	fi
	if ((yield_ms > 0)); then
		sleep "$((yield_ms / 1000)).$(printf '%03d' "$((yield_ms % 1000))")"
	fi
	return 0
}

# _archive_expire_worker_events <minutes> <dry_run> <budget_seconds>
# Delete event rows of every session idle past <minutes> from the active DB in
# small batches. Keeps session/message/part/todo and event_sequence (the same
# split as the archived event expiry). Freed pages are reused without VACUUM.
# Needs no holder-idle or WAL preflight: only the schema must be supported.
# Returns 2 when the DB stayed busy or the deadline left no time to commit any
# batch (retried next cycle, limits unchanged), 3 for an unsupported schema.
_archive_expire_worker_events() {
	local minutes="$1" dry_run="$2" budget="$3"
	local max_bytes filter size_expr batch_size batch_bytes start left rc count total=0
	local page_size free_before
	# The budget includes setup: the filter's pulse-log scan and the schema
	# checks run under background I/O and can use much of the outer budget.
	start=$(date +%s)
	((minutes > 0 && budget > 0)) || return 0
	_sqlite_has_table "$ACTIVE_DB" "$EVENT_TABLE_NAME" || return 0
	_archive_validate_active_schema || return 3
	_archive_resolve_session_table "$ACTIVE_DB"
	filter=$(_archive_worker_event_filter "$minutes") || return 1
	size_expr=$(_archive_worker_event_size_expr)
	if ((dry_run)); then
		_archive_worker_event_dry_run "$filter" "$minutes" "$size_expr"
		return $?
	fi
	local default_size default_bytes lock_target_ms yield_ms batch_t0 timed_out=0
	_archive_worker_event_limits "$size_expr" || return 1
	page_size=$(sqlite3 "$ACTIVE_DB" "PRAGMA page_size;") || return 1
	free_before=$(sqlite3 "$ACTIVE_DB" "PRAGMA freelist_count;") || return 1
	local ids=() pos=0 more=1 candidates chunk i deferred=0
	while true; do
		left=$(_archive_worker_event_seconds_left "$start" "$budget")
		if ((left <= 0)); then
			if ((total == 0)); then
				deferred=1
				print_warning "Event expiry deferred — the per-DB deadline left no time to commit a batch; limits unchanged, the rest resumes next cycle"
			fi
			break
		fi
		if ((pos >= ${#ids[@]})); then
			((more)) || break
			rc=0
			candidates=$(_archive_worker_event_select "$left" "$filter") || rc=$?
			if ((rc == 124)); then
				((total > 0)) || deferred=1
				print_warning "Event expiry deferred — candidate selection did not finish within ${left}s; ${total} committed, limits unchanged, the rest resumes next cycle"
				break
			fi
			if ((rc == 5)); then
				print_warning "Event expiry deferred — active DB busy; ${total} committed, the rest resumes next cycle"
				return 2
			fi
			((rc == 0)) || return 1
			ids=()
			pos=0
			[[ -z "$candidates" ]] || IFS=$'\n' read -r -d '' -a ids <<<"$candidates" || true
			((${#ids[@]} >= EVENT_EXPIRY_CANDIDATE_LIMIT)) || more=0
			((${#ids[@]} > 0)) || break
			continue
		fi
		((total == 0)) || _archive_held_gate_recheck || break
		chunk=""
		for ((i = pos; i < pos + EVENT_EXPIRY_SESSIONS_PER_BATCH && i < ${#ids[@]}; i++)); do
			chunk="${chunk}${chunk:+,}'${ids[i]}'"
		done
		rc=0
		_archive_adapt_mark events "$batch_size" "$batch_bytes"
		batch_t0=$(_archive_worker_event_now_ms)
		count=$(_archive_worker_event_sql "$left" "$(_archive_worker_event_batch_sql "$filter" "$size_expr" "$batch_size" "$batch_bytes" "$chunk")") || rc=$?
		if ((rc == 124 && left < EVENT_EXPIRY_MIN_HALVE_SECONDS)); then
			# Cut off by the pass deadline, not by its size: limits unchanged.
			_archive_adapt_clear events
			((total > 0)) || deferred=1
			print_warning "Event expiry batch cut off by the per-DB deadline (${left}s left); ${total} committed, limits unchanged, the rest resumes next cycle"
			break
		fi
		if ((rc == 124)); then
			timed_out=1
			_archive_adapt_halve events "$batch_size" "$batch_bytes" "$EVENT_EXPIRY_FLOOR_ROWS"
			break
		fi
		if ((rc == 5)); then
			_archive_adapt_clear events
			print_warning "Event expiry deferred — active DB busy; ${total} committed, the rest resumes next cycle"
			return 2
		fi
		((rc == 0)) || {
			_archive_adapt_clear events
			return 1
		}
		[[ "$count" =~ ^[0-9]+$ ]] || return 1
		if ((count == 0)); then
			# No rows left for this chunk (or its sessions resumed): next chunk.
			_archive_adapt_clear events
			pos=$((pos + EVENT_EXPIRY_SESSIONS_PER_BATCH))
			continue
		fi
		total=$((total + count))
		_archive_worker_event_pace "$(($(_archive_worker_event_now_ms) - batch_t0))"
	done
	((timed_out)) || _archive_adapt_clear events
	if ((timed_out)); then
		print_warning "Event expiry timed out after $(($(date +%s) - start))s; ${total} committed; next batch limit ${_ARCHIVE_ADAPT_LIMIT} row(s) / $(format_bytes "$_ARCHIVE_ADAPT_BYTES")"
	fi
	((deferred == 0)) || return 2
	_archive_worker_event_report "$start" "$budget" "$max_bytes" "$size_expr" "$total" "$minutes" "$page_size" "$free_before"
	return 0
}
