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

V2_SETTLE_MS = 2 * 3600 * 1000
V2_CHUNK_ROWS = 5000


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


def _archive_segments(directory: Path) -> list[Path]:
    pattern = str(directory / "opencode-archive-[0-9][0-9][0-9][0-9]-[0-1][0-9].db")
    candidates = [directory / "opencode-archive.db"]
    candidates.extend(Path(item) for item in sorted(glob.glob(pattern)))
    return [item for item in candidates if is_regular_file(item)]


def _resolve_v2_data_dir(home: Path) -> Path:
    v2_data_raw = os.environ.get("AIDEVOPS_OPENCODE_V2_DATA_HOME", "").strip()
    if v2_data_raw:
        cand = Path(v2_data_raw).expanduser()
        if path_within(cand, home):
            return cand
    v2_root_raw = os.environ.get("AIDEVOPS_OPENCODE_V2_ROOT", "").strip()
    if v2_root_raw:
        cand = Path(v2_root_raw).expanduser() / "data"
        if path_within(cand, home):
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


_V2_MSG_COLS = """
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
"""

_V2_MSG_SQL = f"SELECT {_V2_MSG_COLS} FROM session_message WHERE type = 'assistant'"
_V2_MSG_CHUNK_SQL = (
    f"SELECT rowid, {_V2_MSG_COLS} FROM session_message "
    "WHERE rowid > ? AND rowid <= ? AND type = 'assistant' ORDER BY rowid"
)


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


def _read_v2_session_ids(conn: sqlite3.Connection, tables: set[str]) -> set[str]:
    if "session_v2" not in tables:
        return set()
    return {str(sid) for (sid,) in conn.execute("SELECT id FROM session_v2") if sid}


def _max_rowid(conn: sqlite3.Connection, table: str) -> int:
    row = conn.execute(f"SELECT COALESCE(MAX(rowid), 0) FROM {table}").fetchone()  # nosec B608
    return int(row[0] or 0) if row else 0


def _read_v2_session_ids_range(
    conn: sqlite3.Connection, tables: set[str], lo: int, hi: int,
) -> set[str]:
    if "session_v2" not in tables or hi <= lo:
        return set()
    return {
        str(sid)
        for (sid,) in conn.execute("SELECT id FROM session_v2 WHERE rowid > ? AND rowid <= ?", (lo, hi))
        if sid
    }


def _split_chunk_rows(
    records: list[tuple[Any, ...]],
    hi: int,
    settled_rowid: int,
    cutoff_ms: int,
    hit_unsettled: bool,
) -> tuple[list[UsageRow], list[UsageRow], set[str], int, bool]:
    settled_rows: list[UsageRow] = []
    pending_rows: list[UsageRow] = []
    sids: set[str] = set()
    new_settled = settled_rowid
    unsettled = hit_unsettled
    for rec in records:
        rid = int(rec[0])
        ts_ms = parse_ts_ms(rec[2])
        if not unsettled and ts_ms > 0 and ts_ms >= cutoff_ms:
            unsettled = True
            new_settled = max(settled_rowid, rid - 1)
        row = _v2_usage_row_from_record(rec[1:], sids)
        if row is not None:
            (pending_rows if unsettled else settled_rows).append(row)
    if not unsettled:
        new_settled = max(settled_rowid, hi)
    return settled_rows, pending_rows, sids, new_settled, unsettled


def _initial_v2_cursors(
    conn: sqlite3.Connection, tables: set[str], state: dict[str, Any],
) -> tuple[int, int, int, int, bool]:
    max_msg = _max_rowid(conn, "session_message") if "session_message" in tables else 0
    max_sess = _max_rowid(conn, "session_v2") if "session_v2" in tables else 0
    prev_msg = int(state.get("msg_rowid") or 0)
    prev_sess = int(state.get("sess_rowid") or 0)
    need_reset = (not bool(state.get("v2_inc"))) or max_msg < prev_msg or max_sess < prev_sess
    if need_reset:
        return 0, 0, max_msg, max_sess, True
    return prev_msg, prev_sess, max_msg, max_sess, False


def sync_opencode_v2_db(
    db_path: Path,
    state: dict[str, Any],
    on_chunk: Callable[[V2SyncChunk], None],
    *,
    now_ms: int | None = None,
    chunk_rows: int = V2_CHUNK_ROWS,
    deadline: float | None = None,
) -> bool:
    """Incrementally read new ``rowid`` slices from one OpenCode 2 SQLite DB.

    Calls ``on_chunk`` after each bounded slice so callers can commit progress
    durably without pinning the source WAL or losing work on budget expiry.
    Returns ``True`` when the scan reached the DB head cleanly.
    """
    conn = readonly_sqlite(db_path, timeout=3.0)
    if conn is None:
        return False
    eff_now = int(time.time() * 1000) if now_ms is None else now_ms
    cutoff_ms = eff_now - V2_SETTLE_MS
    try:
        tables = {row[0] for row in conn.execute("SELECT name FROM sqlite_master WHERE type='table'")}
        prev_msg, prev_sess, max_msg, max_sess, need_reset = _initial_v2_cursors(conn, tables, state)
        new_sids = _read_v2_session_ids_range(conn, tables, prev_sess, max_sess)
        if "session_message" not in tables or prev_msg >= max_msg:
            on_chunk(V2SyncChunk([], new_sids, prev_msg, max_sess, need_reset, [], True))
            return True
        return _drain_v2_chunks(
            conn,
            (prev_msg, max_msg, max_sess, cutoff_ms, max(1, chunk_rows)),
            (new_sids, need_reset, deadline, on_chunk),
        )
    except sqlite3.Error:
        return False
    finally:
        conn.close()


def _drain_v2_chunks(
    conn: sqlite3.Connection,
    bounds: tuple[int, int, int, int, int],
    ctx: tuple[set[str], bool, float | None, Callable[[V2SyncChunk], None]],
) -> bool:
    prev_msg, max_msg, max_sess, cutoff_ms, chunk_rows = bounds
    new_sids, need_reset, deadline, on_chunk = ctx
    cursor = prev_msg
    settled_rowid = prev_msg
    hit_unsettled = False
    pending_all: list[UsageRow] = []
    pending_sids: set[str] = set()
    first_chunk = True
    while cursor < max_msg:
        if deadline is not None and time.monotonic() >= deadline:
            return False
        hi = min(max_msg, cursor + chunk_rows)
        records = conn.execute(_V2_MSG_CHUNK_SQL, (cursor, hi)).fetchall()
        settled, pending, sids, settled_rowid, hit_unsettled = _split_chunk_rows(
            records, hi, settled_rowid, cutoff_ms, hit_unsettled,
        )
        pending_all.extend(pending)
        if hi >= max_msg:
            all_sids = sids | pending_sids | (new_sids if first_chunk else set())
            on_chunk(
                V2SyncChunk(
                    settled_usage=collapse_usage_rows(settled),
                    known_sids=all_sids,
                    msg_rowid=settled_rowid,
                    sess_rowid=max_sess,
                    reset=need_reset and first_chunk,
                    pending_usage=collapse_usage_rows(pending_all),
                    reached_head=True,
                )
            )
            return True
        if (need_reset and first_chunk) or settled or (not hit_unsettled):
            chunk_sids = sids | (new_sids if first_chunk else set())
            on_chunk(
                V2SyncChunk(
                    settled_usage=collapse_usage_rows(settled),
                    known_sids=chunk_sids,
                    msg_rowid=settled_rowid,
                    sess_rowid=max_sess,
                    reset=need_reset and first_chunk,
                    pending_usage=None,
                    reached_head=False,
                )
            )
            first_chunk = False
            new_sids = set()
        else:
            pending_sids.update(sids)
        cursor = hi
    return True


def parse_opencode_v2_db(db_path: Path) -> tuple[list[UsageRow], set[str]]:
    """Return ``(usage_rows, all_v2_session_ids)`` from one OpenCode 2 SQLite DB."""
    conn = readonly_sqlite(db_path, timeout=3.0)
    if conn is None:
        return [], set()
    try:
        tables = {row[0] for row in conn.execute("SELECT name FROM sqlite_master WHERE type='table'")}
        session_ids = _read_v2_session_ids(conn, tables)
        if "session_message" not in tables:
            return [], session_ids
        usage_rows: list[UsageRow] = []
        for rec in conn.execute(_V2_MSG_SQL):
            row = _v2_usage_row_from_record(rec, session_ids)
            if row is not None:
                usage_rows.append(row)
        return collapse_usage_rows(usage_rows), session_ids
    except sqlite3.Error:
        return [], set()
    finally:
        conn.close()
