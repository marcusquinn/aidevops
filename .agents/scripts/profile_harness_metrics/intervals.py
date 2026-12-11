# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Timestamp parsing, usage-row collapsing, and session-interval helpers."""

from __future__ import annotations

import datetime as dt
from dataclasses import dataclass
from typing import Any

from profile_harness_metrics.common import (
    HUMAN_GAP_CAP_MS,
    UTC,
    SessionTiming,
    UsageRow,
    is_synthetic_model,
)


def _numeric_to_ms(value: float) -> int:
    if value <= 0:
        return 0
    return int(value * 1000) if value < 1e11 else int(value)


def _iso_to_ms(text: str) -> int:
    try:
        parsed = dt.datetime.fromisoformat(text.replace("Z", "+00:00"))
        if parsed.tzinfo is None:
            parsed = parsed.replace(tzinfo=UTC)
        return max(0, int(parsed.timestamp() * 1000))
    except (OSError, OverflowError, TypeError, ValueError):
        return 0


def parse_ts_ms(value: Any) -> int:
    """Parse an ISO-8601 string or epoch s/ms number into epoch milliseconds."""
    if isinstance(value, bool) or value is None:
        return 0
    if isinstance(value, (int, float)):
        return _numeric_to_ms(float(value))
    text = str(value).strip()
    if not text:
        return 0
    try:
        return _numeric_to_ms(float(text))
    except ValueError:
        return _iso_to_ms(text)


def collapse_usage_rows(rows: list[UsageRow]) -> list[UsageRow]:
    """Sum usage rows sharing ``(harness, hour, model, session_id)``."""
    grouped: dict[tuple[str, str, str, str], UsageRow] = {}
    for row in rows:
        if row.requests <= 0 or is_synthetic_model(row.model):
            continue
        key = (row.harness, row.hour, row.model, row.session_id)
        existing = grouped.get(key)
        if existing is None:
            grouped[key] = UsageRow(
                harness=row.harness,
                hour=row.hour,
                model=row.model,
                session_id=row.session_id,
                requests=row.requests,
                input_tokens=row.input_tokens,
                output_tokens=row.output_tokens,
                cache_read_tokens=row.cache_read_tokens,
                cache_write_tokens=row.cache_write_tokens,
                duration_ms=row.duration_ms,
                duration_invalid=row.duration_invalid,
            )
            continue
        existing.requests += row.requests
        existing.input_tokens += row.input_tokens
        existing.output_tokens += row.output_tokens
        existing.cache_read_tokens += row.cache_read_tokens
        existing.cache_write_tokens += row.cache_write_tokens
        existing.duration_ms += row.duration_ms
        existing.duration_invalid += row.duration_invalid
    return list(grouped.values())


@dataclass
class _IntervalAcc:
    human: list[list[int]]
    machine: list[list[int]]
    prev_role: str = ""
    prev_end: int = 0
    first_ms: int = 0
    last_ms: int = 0


def _apply_turn(acc: _IntervalAcc, role: str, start_ms: int, end_ms: int) -> None:
    end_eff = max(start_ms, end_ms)
    acc.first_ms = start_ms if acc.first_ms == 0 else min(acc.first_ms, start_ms)
    acc.last_ms = max(acc.last_ms, end_eff)
    if role == "user" and acc.prev_role == "assistant" and acc.prev_end > 0:
        if 0 < start_ms - acc.prev_end <= HUMAN_GAP_CAP_MS:
            acc.human.append([acc.prev_end, start_ms])
    elif role == "assistant" and end_eff > start_ms:
        acc.machine.append([start_ms, end_eff])
    acc.prev_role = role
    acc.prev_end = end_eff


def intervals_from_turns(
    turns: list[tuple[str, int, int]],
) -> tuple[list[list[int]], list[list[int]], int, int]:
    """Build ``(human, machine, first_ms, last_ms)`` from ordered ``(role, start, end)`` turns."""
    acc = _IntervalAcc(human=[], machine=[])
    for role, start_ms, end_ms in sorted(turns, key=lambda item: (item[1], item[2])):
        if start_ms > 0:
            _apply_turn(acc, role, start_ms, end_ms)
    return acc.human, acc.machine, acc.first_ms, acc.last_ms


@dataclass(frozen=True)
class SessionMeta:
    session_id: str
    harness: str
    title: str = ""
    directory: str = ""
    is_worker: bool = False


def build_session(
    meta: SessionMeta, turns: list[tuple[str, int, int]], drop_human: bool = False,
) -> list[SessionTiming]:
    if not turns:
        return []
    human, machine, first_ms, last_ms = intervals_from_turns(turns)
    return [SessionTiming(
        session_id=meta.session_id,
        harness=meta.harness,
        title=meta.title,
        directory=meta.directory,
        is_worker=meta.is_worker,
        human=[] if (meta.is_worker or drop_human) else human,
        machine=machine,
        first=first_ms,
        last=last_ms,
    )]
