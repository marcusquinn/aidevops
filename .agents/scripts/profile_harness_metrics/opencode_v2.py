# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Read-only OpenCode 2 (opencode-v2) usage collector for unlogged V2 sessions.

OpenCode 2 logs most sessions into ``llm-requests.db`` via the opencode-aidevops
plugin, while sessions run before adapter wiring or without plugin hooks only
exist in ``opencode-v2/data/opencode/opencode.db`` (``session_v2`` +
``session_message``). This module reads V2 databases read-only so callers can:
  1. Supplement unlogged V2 sessions into model usage without double-counting.
  2. Attribute all V2 ``session_id``s accurately to ``OpenCode 2`` in harness stats.
"""

from __future__ import annotations

import glob
import os
import sqlite3
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Callable

from profile_harness_metrics.common import (
    UsageRow,
    is_regular_file,
    is_synthetic_model,
    normalize_model,
    path_within,
    readonly_sqlite,
    to_int,
    utc_hour,
)
from profile_harness_metrics.intervals import collapse_usage_rows, parse_ts_ms
from profile_harness_metrics.opencode_v2_cursor import V2Cursors, initial_v2_cursors, row_anchor

V2_SETTLE_MS = 2 * 3600 * 1000
V2_CHUNK_ROWS = 5000

_V2_MSG_CHUNK_SQL = """
SELECT
    rowid,
    session_id,
    time_created,
    COALESCE(json_extract(data, '$.model.id'), json_extract(data, '$.modelID')) AS model,
    COALESCE(json_extract(data, '$.tokens.input'), 0),
    COALESCE(json_extract(data, '$.tokens.output'), 0),
    COALESCE(json_extract(data, '$.tokens.cache.read'), 0),
    COALESCE(json_extract(data, '$.tokens.cache.write'), 0),
    CASE
        WHEN json_type(data, '$.time.created') IN ('integer', 'real')
         AND json_type(data, '$.time.completed') IN ('integer', 'real')
         AND json_extract(data, '$.time.completed') >= json_extract(data, '$.time.created')
        THEN json_extract(data, '$.time.completed') - json_extract(data, '$.time.created')
        ELSE NULL
    END AS duration_ms
FROM session_message
WHERE rowid > ? AND rowid <= ? AND type = 'assistant'
ORDER BY rowid
"""


@dataclass(frozen=True)
class V2SyncOptions:
    """Bounded incremental scan parameters for OpenCode 2 SQLite reads."""

    now_ms: int | None = None
    chunk_rows: int = V2_CHUNK_ROWS
    deadline: float | None = None


@dataclass(frozen=True)
class V2SyncChunk:
    """One committed incremental slice from an OpenCode 2 SQLite DB."""

    settled_usage: list[UsageRow]
    known_sids: set[str]
    msg_rowid: int
    sess_rowid: int
    reset: bool
    pending_usage: list[UsageRow] | None
    reached_head: bool
    msg_anchor_rowid: int = 0
    msg_anchor_id: str = ""
    msg_min_rowid: int = 0
    sess_anchor_id: str = ""


def _archive_segments(directory: Path) -> list[Path]:
    pattern = str(directory / "opencode-archive-[0-9][0-9][0-9][0-9]-[0-1][0-9].db")
    candidates = [directory / "opencode-archive.db"]
    candidates.extend(Path(item) for item in sorted(glob.glob(pattern)))
    return [item for item in candidates if is_regular_file(item)]


def _resolve_v2_data_dir(home: Path) -> Path:
    for var_name, suffix in (("AIDEVOPS_OPENCODE_V2_DATA_HOME", ""), ("AIDEVOPS_OPENCODE_V2_ROOT", "data")):
        raw = os.environ.get(var_name, "").strip()
        if raw and path_within(cand := Path(raw).expanduser() / suffix, home):
            return cand
    return home / ".aidevops" / "runtimes" / "opencode-v2" / "data"


def discover_opencode_v2_dbs(home: Path) -> list[Path]:
    """Return active + archive SQLite DB paths for the isolated OpenCode 2 runtime."""
    explicit = os.environ.get("PROFILE_HARNESS_OPENCODE_V2_DB", "").strip()
    if explicit:
        cand = Path(explicit).expanduser()
        return [cand] if is_regular_file(cand) else []
    oc_dir = _resolve_v2_data_dir(home) / "opencode"
    primary = oc_dir / "opencode.db"
    found: list[Path] = [primary] if is_regular_file(primary) else []
    found.extend(_archive_segments(oc_dir))
    return found


def _v2_usage_row_from_record(rec: tuple[Any, ...], session_ids: set[str]) -> UsageRow | None:
    sid = str(rec[0] or "").strip()
    if not sid:
        return None
    session_ids.add(sid)
    model = normalize_model(str(rec[2] or ""), "opencode-v2")
    if is_synthetic_model(model):
        return None
    dur_raw: Any = rec[7]
    dur_valid = isinstance(dur_raw, (int, float)) and not isinstance(dur_raw, bool) and dur_raw >= 0
    return UsageRow(
        harness="opencode-v2",
        hour=utc_hour(parse_ts_ms(rec[1])),
        model=model,
        session_id=sid,
        requests=1,
        input_tokens=to_int(rec[3]),
        output_tokens=to_int(rec[4]),
        cache_read_tokens=to_int(rec[5]),
        cache_write_tokens=to_int(rec[6]),
        duration_ms=float(dur_raw) if dur_valid else 0.0,
        duration_invalid=0 if dur_valid else 1,
    )


def _read_v2_session_ids_range(conn: sqlite3.Connection, tables: set[str], lo: int, hi: int) -> set[str]:
    if "session_v2" not in tables or hi <= lo:
        return set()
    return {
        str(sid)
        for (sid,) in conn.execute("SELECT id FROM session_v2 WHERE rowid > ? AND rowid <= ?", (lo, hi))
        if sid
    }


def _split_chunk_rows(
    records: list[tuple[Any, ...]], hi: int, settled_rowid: int, cutoff_ms: int, hit_unsettled: bool,
) -> tuple[list[UsageRow], list[UsageRow], set[str], int, bool]:
    settled_rows: list[UsageRow] = []
    pending_rows: list[UsageRow] = []
    sids: set[str] = set()
    new_settled, unsettled = settled_rowid, hit_unsettled
    for rec in records:
        ts_ms = parse_ts_ms(rec[2])
        if not unsettled and ts_ms >= cutoff_ms > 0:
            unsettled = True
            new_settled = max(settled_rowid, int(rec[0]) - 1)
        row = _v2_usage_row_from_record(rec[1:], sids)
        if row is not None:
            (pending_rows if unsettled else settled_rows).append(row)
    return settled_rows, pending_rows, sids, (new_settled if unsettled else max(settled_rowid, hi)), unsettled


def _drain_v2_chunks(
    conn: sqlite3.Connection,
    tables: set[str],
    cursors: V2Cursors,
    scan_cfg: tuple[int, int, str],
    ctx: tuple[set[str], float | None, Callable[[V2SyncChunk], None]],
) -> bool:
    cutoff_ms, chunk_rows, sess_anchor_id = scan_cfg
    carry_sids, deadline, on_chunk = ctx
    cursor = settled_rowid = cursors.prev_msg
    reset_next = cursors.need_reset
    hit_unsettled = False
    pending_all: list[UsageRow] = []
    pending_sids: set[str] = set()
    while cursor < cursors.max_msg:
        if deadline is not None and time.monotonic() >= deadline:
            return False
        hi = min(cursors.max_msg, cursor + chunk_rows)
        records = conn.execute(_V2_MSG_CHUNK_SQL, (cursor, hi)).fetchall()
        settled, pending, sids, settled_rowid, hit_unsettled = _split_chunk_rows(
            records, hi, settled_rowid, cutoff_ms, hit_unsettled,
        )
        pending_all.extend(pending)
        pending_sids.update(sids)
        is_final = hi >= cursors.max_msg
        if is_final or reset_next or settled or not hit_unsettled:
            anchor_rowid, anchor_id = row_anchor(conn, tables, "session_message", settled_rowid)
            on_chunk(
                V2SyncChunk(
                    collapse_usage_rows(settled),
                    pending_sids | carry_sids,
                    settled_rowid,
                    cursors.max_sess,
                    reset_next,
                    collapse_usage_rows(pending_all) if is_final else None,
                    is_final,
                    msg_anchor_rowid=anchor_rowid,
                    msg_anchor_id=anchor_id,
                    msg_min_rowid=cursors.min_msg,
                    sess_anchor_id=sess_anchor_id,
                )
            )
            reset_next = False
            carry_sids = set()
            pending_sids = set()
        cursor = hi
    return True


def sync_opencode_v2_db(
    db_path: Path,
    state: dict[str, Any],
    on_chunk: Callable[[V2SyncChunk], None],
    options: V2SyncOptions | None = None,
) -> bool:
    """Incrementally read new ``rowid`` slices from one OpenCode 2 SQLite DB."""
    conn = readonly_sqlite(db_path, timeout=3.0)
    if conn is None:
        return False
    opts = options or V2SyncOptions()
    eff_now = int(time.time() * 1000) if opts.now_ms is None else opts.now_ms
    try:
        tables = {row[0] for row in conn.execute("SELECT name FROM sqlite_master WHERE type='table'")}
        cursors = initial_v2_cursors(conn, tables, state)
        new_sids = _read_v2_session_ids_range(conn, tables, cursors.prev_sess, cursors.max_sess)
        _, sess_anchor_id = row_anchor(conn, tables, "session_v2", cursors.max_sess)
        if "session_message" not in tables or cursors.prev_msg >= cursors.max_msg:
            anchor_rowid, anchor_id = row_anchor(conn, tables, "session_message", cursors.prev_msg)
            on_chunk(
                V2SyncChunk(
                    [],
                    new_sids,
                    cursors.prev_msg,
                    cursors.max_sess,
                    cursors.need_reset,
                    [],
                    True,
                    msg_anchor_rowid=anchor_rowid,
                    msg_anchor_id=anchor_id,
                    msg_min_rowid=cursors.min_msg,
                    sess_anchor_id=sess_anchor_id,
                )
            )
            return True
        return _drain_v2_chunks(
            conn,
            tables,
            cursors,
            (eff_now - V2_SETTLE_MS, max(1, opts.chunk_rows), sess_anchor_id),
            (new_sids, opts.deadline, on_chunk),
        )
    except sqlite3.Error:
        return False
    finally:
        conn.close()


def parse_opencode_v2_db(db_path: Path) -> tuple[list[UsageRow], set[str]]:
    """Return ``(usage_rows, all_v2_session_ids)`` from one OpenCode 2 SQLite DB."""
    rows: list[UsageRow] = []
    sids: set[str] = set()

    def _collect(chunk: V2SyncChunk) -> None:
        rows.extend(chunk.settled_usage)
        if chunk.pending_usage:
            rows.extend(chunk.pending_usage)
        sids.update(chunk.known_sids)

    if not sync_opencode_v2_db(db_path, {}, _collect):
        return [], set()
    return collapse_usage_rows(rows), sids
