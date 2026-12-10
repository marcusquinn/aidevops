# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Hermes state.db session_model_usage table reader."""

from __future__ import annotations

import sqlite3
from typing import Any

from profile_harness_metrics.common import (
    UsageRow,
    is_synthetic_model,
    normalize_model,
    to_int,
    utc_hour,
)
from profile_harness_metrics.intervals import parse_ts_ms


def table_cols(conn: sqlite3.Connection, table: str) -> set[str]:
    return {row[0] for row in conn.execute("SELECT name FROM pragma_table_info(?)", (table,))}


def row_val(row: sqlite3.Row, cols: set[str], name: str, default: Any = None) -> Any:
    return row[name] if name in cols else default


def _hermes_model_row(
    row: sqlite3.Row, cols: set[str], fallback_ms: int, covered: set[str],
) -> UsageRow | None:
    raw_sid = str(row_val(row, cols, "session_id", "") or "").strip()
    model = normalize_model(str(row_val(row, cols, "model", "") or ""), "hermes")
    if not raw_sid or is_synthetic_model(model):
        return None
    covered.add(raw_sid)
    in_tok = to_int(row_val(row, cols, "input_tokens"))
    out_tok = to_int(row_val(row, cols, "output_tokens")) + to_int(row_val(row, cols, "reasoning_tokens"))
    cr_tok = to_int(row_val(row, cols, "cache_read_tokens"))
    cw_tok = to_int(row_val(row, cols, "cache_write_tokens"))
    if in_tok + out_tok + cr_tok + cw_tok == 0:
        return None
    first_ms = parse_ts_ms(row_val(row, cols, "first_seen"))
    last_ms = parse_ts_ms(row_val(row, cols, "last_seen")) or first_ms or fallback_ms
    dur_ms = max(0, last_ms - first_ms) if (first_ms > 0 and last_ms >= first_ms) else 0
    raw_calls = row_val(row, cols, "api_call_count") or row_val(row, cols, "call_count")
    return UsageRow(
        harness="hermes",
        hour=utc_hour(last_ms),
        model=model,
        session_id=f"hermes_{raw_sid}",
        requests=max(1, to_int(raw_calls)),
        input_tokens=in_tok,
        output_tokens=out_tok,
        cache_read_tokens=cr_tok,
        cache_write_tokens=cw_tok,
        duration_ms=float(dur_ms),
    )


def hermes_usage_from_model_table(
    conn: sqlite3.Connection, fallback_ms: int,
) -> tuple[list[UsageRow], set[str]]:
    cols = table_cols(conn, "session_model_usage")
    if not {"session_id", "model"} <= cols:
        return [], set()
    rows: list[UsageRow] = []
    covered: set[str] = set()
    for rec in conn.execute("SELECT * FROM session_model_usage"):
        item = _hermes_model_row(rec, cols, fallback_ms, covered)
        if item is not None:
            rows.append(item)
    return rows, covered
