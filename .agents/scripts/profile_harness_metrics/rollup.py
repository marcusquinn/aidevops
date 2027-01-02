# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Combined model-usage and external-session rollup queries over cached harnesses."""

from __future__ import annotations

import datetime as dt
import sqlite3
from dataclasses import dataclass
from pathlib import Path
from typing import Any

from profile_harness_metrics.cache import (
    CACHE_STATUS_ERROR,
    CACHE_STATUS_INCOMPLETE,
    default_cache_db,
    refresh_cache_with_status,
)
from profile_harness_metrics.common import (
    HARNESS_LABELS,
    UTC,
    UsageRow,
    is_synthetic_model,
    normalize_model,
    readonly_sqlite,
    to_int,
)


@dataclass(frozen=True)
class UsageQueryOptions:
    """Optional overrides for combined multi-harness usage collection."""

    obs_rollup_db: Path | None = None
    cache_db: Path | None = None
    now_utc: dt.datetime | None = None
    exclude_opencode_v2: bool = False
    budget_s: float | None = None


def _empty_bucket() -> dict[str, Any]:
    return {
        "requests": 0,
        "input_tokens": 0,
        "output_tokens": 0,
        "cache_read_tokens": 0,
        "cache_write_tokens": 0,
        "duration_ms": 0.0,
        "duration_invalid": 0,
        "sessions": set(),
    }


def _add_to_bucket(bucket: dict[str, Any], row: UsageRow) -> None:
    bucket["requests"] += row.requests
    bucket["input_tokens"] += row.input_tokens
    bucket["output_tokens"] += row.output_tokens
    bucket["cache_read_tokens"] += row.cache_read_tokens
    bucket["cache_write_tokens"] += row.cache_write_tokens
    bucket["duration_ms"] += row.duration_ms
    bucket["duration_invalid"] += row.duration_invalid
    if row.session_id:
        bucket["sessions"].add(row.session_id)


def _finalize_model_rows(buckets: dict[str, dict[str, Any]]) -> list[dict[str, Any]]:
    all_sessions = {sid for b in buckets.values() for sid in b["sessions"]}
    total_sessions = len(all_sessions)
    result = [
        {
            "model": model,
            "requests": b["requests"],
            "input_tokens": b["input_tokens"],
            "output_tokens": b["output_tokens"],
            "cache_read_tokens": b["cache_read_tokens"],
            "cache_write_tokens": b["cache_write_tokens"],
            "session_count": len(b["sessions"]),
            "total_session_count": total_sessions,
            "session_hours": round(b["duration_ms"] / 3600000.0, 3) if b["duration_invalid"] == 0 else None,
            "cost_total": 0.0,
        }
        for model, b in buckets.items()
        if b["requests"] > 0
    ]
    result.sort(key=lambda item: (-item["requests"], item["model"]))
    return result


def _bucket_tokens(bucket: dict[str, Any]) -> int:
    return (
        bucket["input_tokens"]
        + bucket["output_tokens"]
        + bucket["cache_read_tokens"]
        + bucket["cache_write_tokens"]
    )


def _finalize_harness_rows(
    recent_by_h: dict[str, dict[str, Any]], all_by_h: dict[str, dict[str, Any]],
) -> list[dict[str, Any]]:
    rows = [
        {
            "harness": harness,
            "label": HARNESS_LABELS.get(harness, harness),
            "requests_30d": rec_b["requests"],
            "tokens_30d": _bucket_tokens(rec_b),
            "sessions_30d": len(rec_b["sessions"]),
            "requests_all": all_b["requests"],
            "tokens_all": _bucket_tokens(all_b),
            "sessions_all": len(all_b["sessions"]),
        }
        for harness, all_b in all_by_h.items()
        if all_b["requests"] > 0
        for rec_b in (recent_by_h.get(harness) or _empty_bucket(),)
    ]
    rows.sort(key=lambda item: (-item["requests_all"], item["harness"]))
    return rows


def _usage_row_from_db_tuple(
    harness: str, hour: Any, model: str, sid: str, metrics: tuple[Any, ...],
) -> UsageRow:
    return UsageRow(
        harness=harness,
        hour=str(hour or ""),
        model=model,
        session_id=sid,
        requests=to_int(metrics[0]),
        input_tokens=to_int(metrics[1]),
        output_tokens=to_int(metrics[2]),
        cache_read_tokens=to_int(metrics[3]),
        cache_write_tokens=to_int(metrics[4]),
        duration_ms=float(metrics[5] or 0.0),
        duration_invalid=to_int(metrics[6]),
    )


def _read_obs_rollup_rows(obs_rollup_db: Path | None, v2_sids: set[str]) -> tuple[list[UsageRow], set[str]]:
    conn = readonly_sqlite(obs_rollup_db, timeout=3.0) if obs_rollup_db is not None else None
    if conn is None:
        return [], set()
    rows: list[UsageRow] = []
    obs_sids: set[str] = set()
    query = (
        "SELECT hour, model_id, session_id, requests, tokens_input, tokens_output, "
        "tokens_cache_read, tokens_cache_write, duration_ms, duration_invalid "
        "FROM usage_rollup WHERE requests > 0"
    )
    try:
        for rec in conn.execute(query):
            model = normalize_model(str(rec[1] or ""), "opencode")
            if is_synthetic_model(model):
                continue
            sid = str(rec[2] or "")
            if sid:
                obs_sids.add(sid)
            harness = "opencode-v2" if sid in v2_sids else "opencode"
            rows.append(_usage_row_from_db_tuple(harness, rec[0], model, sid, rec[3:10]))
    except sqlite3.Error:
        return [], set()
    finally:
        conn.close()
    return rows, obs_sids


def _known_v2_session_ids(conn: sqlite3.Connection | None) -> set[str]:
    if conn is None:
        return set()
    return {
        str(row[0])
        for row in conn.execute(
            "SELECT DISTINCT session_id FROM harness_known_sessions WHERE harness = 'opencode-v2'"
        ).fetchall()
    }


def _is_v2_archive_source(source_path: str) -> bool:
    return Path(source_path).name.startswith("opencode-archive")


def _cache_usage_tables(conn: sqlite3.Connection) -> tuple[str, ...]:
    found = {
        row[0]
        for row in conn.execute(
            "SELECT name FROM sqlite_master WHERE type='table' "
            "AND name IN ('harness_usage', 'harness_usage_pending')"
        )
    }
    return tuple(tbl for tbl in ("harness_usage", "harness_usage_pending") if tbl in found)


_READ_USAGE_SQL: dict[str, str] = {
    "harness_usage": (
        "SELECT source_path, harness, hour, model_id, session_id, requests, "
        "tokens_input, tokens_output, tokens_cache_read, tokens_cache_write, "
        "duration_ms, duration_invalid FROM harness_usage"
    ),
    "harness_usage_pending": (
        "SELECT source_path, harness, hour, model_id, session_id, requests, "
        "tokens_input, tokens_output, tokens_cache_read, tokens_cache_write, "
        "duration_ms, duration_invalid FROM harness_usage_pending"
    ),
}


def _row_tokens(row: UsageRow) -> int:
    return row.input_tokens + row.output_tokens + row.cache_read_tokens + row.cache_write_tokens


def _dedupe_v2_session_sources(v2_entries: list[tuple[str, UsageRow]]) -> list[UsageRow]:
    totals: dict[tuple[str, str], list[int]] = {}
    for source_path, row in v2_entries:
        acc = totals.setdefault((row.session_id, source_path), [0, 0])
        acc[0] += row.requests
        acc[1] += _row_tokens(row)
    winners: dict[str, tuple[tuple[int, int, int], str]] = {}
    for (sid, source_path), (reqs, toks) in totals.items():
        score = (reqs, toks, 0 if _is_v2_archive_source(source_path) else 1)
        prev = winners.get(sid)
        if prev is None or score > prev[0]:
            winners[sid] = (score, source_path)
    return [row for source_path, row in v2_entries if winners[row.session_id][1] == source_path]


def _read_usage_table(
    conn: sqlite3.Connection,
    table: str,
    obs_sids: set[str],
    exclude_v2: bool,
) -> tuple[list[UsageRow], list[tuple[str, UsageRow]]]:
    other_rows: list[UsageRow] = []
    v2_entries: list[tuple[str, UsageRow]] = []
    for rec in conn.execute(_READ_USAGE_SQL[table]):
        source_path, harness, sid = str(rec[0] or ""), str(rec[1] or ""), str(rec[4] or "")
        if harness == "opencode-v2" and (exclude_v2 or sid in obs_sids):
            continue
        model = normalize_model(str(rec[3] or ""), harness)
        if is_synthetic_model(model):
            continue
        row = _usage_row_from_db_tuple(harness, rec[2], model, sid, rec[5:12])
        if harness == "opencode-v2":
            v2_entries.append((source_path, row))
        else:
            other_rows.append(row)
    return other_rows, v2_entries


def _read_cache_usage_rows(
    conn: sqlite3.Connection | None, obs_sids: set[str], exclude_opencode_v2: bool = False,
) -> list[UsageRow]:
    if conn is None:
        return []
    rows: list[UsageRow] = []
    v2_entries: list[tuple[str, UsageRow]] = []
    for table in _cache_usage_tables(conn):
        other_rows, table_v2 = _read_usage_table(conn, table, obs_sids, exclude_opencode_v2)
        rows.extend(other_rows)
        v2_entries.extend(table_v2)
    rows.extend(_dedupe_v2_session_sources(v2_entries))
    return rows


def _aggregate_usage_rows(rows: list[UsageRow], now: dt.datetime, cache_status: str) -> dict[str, Any]:
    cutoff_7d = (now - dt.timedelta(days=7)).strftime("%Y-%m-%dT%H")
    cutoff_30d = (now - dt.timedelta(days=30)).strftime("%Y-%m-%dT%H")
    models_7d: dict[str, dict[str, Any]] = {}
    models_30d: dict[str, dict[str, Any]] = {}
    models_all: dict[str, dict[str, Any]] = {}
    harnesses_30d: dict[str, dict[str, Any]] = {}
    harnesses_all: dict[str, dict[str, Any]] = {}
    for row in rows:
        _add_to_bucket(models_all.setdefault(row.model, _empty_bucket()), row)
        _add_to_bucket(harnesses_all.setdefault(row.harness, _empty_bucket()), row)
        if not row.hour or row.hour < cutoff_30d:
            continue
        _add_to_bucket(models_30d.setdefault(row.model, _empty_bucket()), row)
        _add_to_bucket(harnesses_30d.setdefault(row.harness, _empty_bucket()), row)
        if row.hour >= cutoff_7d:
            _add_to_bucket(models_7d.setdefault(row.model, _empty_bucket()), row)
    return {
        "status": "ok",
        "cache_status": cache_status,
        "week": _finalize_model_rows(models_7d),
        "recent": _finalize_model_rows(models_30d),
        "all": _finalize_model_rows(models_all),
        "harnesses": _finalize_harness_rows(harnesses_30d, harnesses_all),
    }


def collect_combined_usage_with_options(
    home: Path, options: UsageQueryOptions | None = None,
) -> dict[str, Any]:
    """Return merged ``{status, cache_status, week, recent, all, harnesses}``."""
    opts = options or UsageQueryOptions()
    conn, cache_status = refresh_cache_with_status(
        home,
        opts.cache_db or default_cache_db(home, opts.obs_rollup_db),
        include_opencode_v2=not opts.exclude_opencode_v2,
        budget_s=opts.budget_s,
    )
    try:
        if cache_status in (CACHE_STATUS_INCOMPLETE, CACHE_STATUS_ERROR):
            return {"status": "incomplete", "cache_status": cache_status, "week": [], "recent": [], "all": [], "harnesses": []}
        if conn is not None:
            conn.execute("BEGIN")
        v2_sids = _known_v2_session_ids(conn)
        obs_rows, obs_sids = _read_obs_rollup_rows(opts.obs_rollup_db, v2_sids)
        harness_rows = _read_cache_usage_rows(conn, obs_sids, exclude_opencode_v2=opts.exclude_opencode_v2)
    finally:
        if conn is not None:
            conn.rollback()
            conn.close()
    return _aggregate_usage_rows(obs_rows + harness_rows, opts.now_utc or dt.datetime.now(UTC), cache_status)


def collect_combined_usage(
    home: Path,
    obs_rollup_db: Path | None = None,
    cache_db: Path | None = None,
    now_utc: dt.datetime | None = None,
    exclude_opencode_v2: bool = False,
) -> dict[str, Any]:
    """Return merged ``{status, cache_status, week, recent, all, harnesses}`` across local harnesses."""
    return collect_combined_usage_with_options(
        home,
        UsageQueryOptions(
            obs_rollup_db=obs_rollup_db,
            cache_db=cache_db,
            now_utc=now_utc,
            exclude_opencode_v2=exclude_opencode_v2,
        ),
    )
