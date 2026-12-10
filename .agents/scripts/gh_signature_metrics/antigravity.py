# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Antigravity App / Antigravity CLI (agy) / Antigravity IDE metrics collector."""

from __future__ import annotations

from pathlib import Path
from typing import Any

from gh_signature_metrics.antigravity_db import query_child_ids
from gh_signature_metrics.antigravity_locate import locate_antigravity, transcript_for
from gh_signature_metrics.common import (
    HarnessMetrics,
    in_window,
    iter_jsonl,
    parse_ts_ms,
    to_int,
    update_bounds,
)


def _step_tokens(event: dict[str, Any]) -> int:
    total = to_int(event.get("total_tokens"))
    parts_sum = (
        to_int(event.get("input_tokens"))
        + to_int(event.get("output_tokens"))
        + to_int(event.get("cache_read_tokens"))
        + to_int(event.get("cache_write_tokens"))
        + to_int(event.get("reasoning_tokens"))
    )
    return max(total, parts_sum)


def _parse_transcript(tr: Path, since_ms: int) -> tuple[str, int, int, int]:
    model_any = ""
    model_window = ""
    tokens = 0
    start_ms = 0
    latest_ms = 0
    for event in iter_jsonl(tr):
        ts = parse_ts_ms(event.get("created_at"))
        start_ms, latest_ms = update_bounds(start_ms, latest_ms, ts)
        if event.get("type") != "PLANNER_RESPONSE":
            continue
        ev_model = str(event.get("model") or "").strip()
        model_any = ev_model or model_any
        if in_window(ts, since_ms):
            model_window = ev_model or model_window
            tokens += _step_tokens(event)
    return (model_window or model_any, tokens, start_ms, latest_ms)


def collect_antigravity(
    harness: str, explicit_id: str, target_dirs: list[str], since_ms: int, now_ms: int,
) -> HarnessMetrics:
    located = locate_antigravity(harness, explicit_id, target_dirs, now_ms)
    if located is None:
        return HarnessMetrics()
    root, conv_id, tr = located
    model, tokens, start_ms, latest_ms = _parse_transcript(tr, since_ms)
    for child_id in query_child_ids(root, conv_id):
        child_tr = transcript_for(root, child_id)
        if child_tr is None:
            continue
        _cm, child_tok, _cs, child_latest = _parse_transcript(child_tr, since_ms)
        tokens += child_tok
        latest_ms = max(latest_ms, child_latest)
    return HarnessMetrics(
        session_id=f"agy_{conv_id}",
        model=model,
        tokens=tokens,
        session_start_ms=start_ms,
        latest_event_ms=latest_ms,
    )
