# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Read-only collector for NousResearch Hermes Agent (~/.hermes/state.db)."""

from __future__ import annotations

import sqlite3
from pathlib import Path
from typing import Any

from profile_harness_metrics.common import (
    STEP_DURATION_CAP_MS,
    ParsedSource,
    SessionTiming,
    UsageRow,
    bounded_step,
    file_mtime_ms,
    is_regular_file,
    is_safe_dir,
    is_synthetic_model,
    normalize_model,
    readonly_sqlite,
    scoped_env_dir,
    to_int,
    utc_hour,
)
from profile_harness_metrics.hermes_usage import (
    hermes_usage_from_model_table,
    row_val,
    table_cols,
)
from profile_harness_metrics.intervals import (
    SessionMeta,
    build_session,
    collapse_usage_rows,
    parse_ts_ms,
)

_HERMES_WORKER_SOURCES = frozenset({"cron", "webhook", "github", "gateway-worker", "batch"})


def discover_hermes_sources(home: Path) -> list[tuple[str, Path, dict[str, Any]]]:
    hermes_home = scoped_env_dir("HERMES_HOME", home) or (home / ".hermes")
    if not is_safe_dir(hermes_home):
        return []
    found: list[tuple[str, Path, dict[str, Any]]] = []
    root_db = hermes_home / "state.db"
    if is_regular_file(root_db):
        found.append(("hermes", root_db, {}))
    profiles_dir = hermes_home / "profiles"
    if is_safe_dir(profiles_dir):
        for profile in sorted(profiles_dir.iterdir()):
            pdb = profile / "state.db"
            if is_safe_dir(profile) and is_regular_file(pdb):
                found.append(("hermes", pdb, {"profile": profile.name}))
    return found


def _hermes_messages_by_session(conn: sqlite3.Connection) -> dict[str, list[tuple[str, int]]]:
    if not {"session_id", "role", "timestamp"} <= table_cols(conn, "messages"):
        return {}
    msgs: dict[str, list[tuple[str, int]]] = {}
    for rec in conn.execute("SELECT session_id, role, timestamp FROM messages ORDER BY session_id, timestamp"):
        ms = parse_ts_ms(rec[2])
        if rec[0] and ms > 0:
            msgs.setdefault(str(rec[0]), []).append((str(rec[1] or "").lower(), ms))
    return msgs


def _hermes_turns(messages: list[tuple[str, int]], start_ms: int, end_ms: int) -> list[tuple[str, int, int]]:
    turns: list[tuple[str, int, int]] = []
    prev_ts = start_ms
    for role, ts in messages:
        if role == "user":
            turns.append(("user", ts, ts))
            prev_ts = ts
        elif role == "assistant":
            dur = bounded_step(ts, prev_ts)
            turns.append(("assistant", ts - dur if dur else ts, ts))
            prev_ts = ts
    if not turns and start_ms > 0:
        turns.append(("assistant", start_ms, start_ms + min(STEP_DURATION_CAP_MS, max(0, end_ms - start_ms))))
    return turns


def _hermes_fallback_usage(
    rec: sqlite3.Row, cols: set[str], raw_sid: str, bounds: tuple[int, int],
) -> UsageRow | None:
    model = normalize_model(str(row_val(rec, cols, "model", "") or ""), "hermes")
    if is_synthetic_model(model):
        return None
    in_tok = to_int(row_val(rec, cols, "input_tokens"))
    out_tok = to_int(row_val(rec, cols, "output_tokens"))
    cr_tok = to_int(row_val(rec, cols, "cache_read_tokens"))
    cw_tok = to_int(row_val(rec, cols, "cache_write_tokens"))
    if in_tok + out_tok + cr_tok + cw_tok == 0:
        return None
    start_ms, end_ms = bounds
    dur_ms = max(0, end_ms - start_ms) if (start_ms > 0 and end_ms >= start_ms) else 0
    return UsageRow(
        harness="hermes",
        hour=utc_hour(end_ms),
        model=model,
        session_id=f"hermes_{raw_sid}",
        requests=max(1, to_int(row_val(rec, cols, "message_count")) // 2 or 1),
        input_tokens=in_tok,
        output_tokens=out_tok,
        cache_read_tokens=cr_tok,
        cache_write_tokens=cw_tok,
        duration_ms=float(dur_ms),
    )


def _hermes_sessions_and_fallback_usage(
    conn: sqlite3.Connection, covered_sids: set[str], fallback_ms: int,
) -> tuple[list[UsageRow], list[SessionTiming]]:
    cols = table_cols(conn, "sessions")
    if "id" not in cols:
        return [], []
    msgs_by_sid = _hermes_messages_by_session(conn)
    usage_rows: list[UsageRow] = []
    sessions: list[SessionTiming] = []
    for rec in conn.execute("SELECT * FROM sessions"):
        raw_sid = str(rec["id"] or "").strip()
        if not raw_sid:
            continue
        start_ms = parse_ts_ms(row_val(rec, cols, "started_at"))
        end_ms = parse_ts_ms(row_val(rec, cols, "ended_at")) or start_ms or fallback_ms
        if raw_sid not in covered_sids:
            u_row = _hermes_fallback_usage(rec, cols, raw_sid, (start_ms, end_ms))
            if u_row is not None:
                usage_rows.append(u_row)
        turns = _hermes_turns(msgs_by_sid.get(raw_sid, []), start_ms, end_ms)
        parent_sid = str(row_val(rec, cols, "parent_session_id", "") or "").strip()
        source = str(row_val(rec, cols, "source", "") or "").strip().lower()
        meta = SessionMeta(
            session_id=f"hermes_{raw_sid}",
            harness="hermes",
            title=str(row_val(rec, cols, "title", "") or "").strip(),
            directory=str(row_val(rec, cols, "cwd", "") or "").strip(),
            is_worker=bool(parent_sid) or source in _HERMES_WORKER_SOURCES,
        )
        sessions.extend(build_session(meta, turns))
    return usage_rows, sessions


def parse_hermes_source(db_path: Path) -> ParsedSource:
    conn = readonly_sqlite(db_path, timeout=2.0)
    if conn is None:
        return ParsedSource()
    conn.row_factory = sqlite3.Row
    fallback_ms = file_mtime_ms(db_path)
    try:
        model_usage, covered = hermes_usage_from_model_table(conn, fallback_ms)
        fallback_usage, sessions = _hermes_sessions_and_fallback_usage(conn, covered, fallback_ms)
        return ParsedSource(usage=collapse_usage_rows(model_usage + fallback_usage), sessions=sessions)
    except sqlite3.Error:
        return ParsedSource()
    finally:
        conn.close()
