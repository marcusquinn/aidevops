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
    UsageCounts,
    has_any_key,
    in_window,
    iter_jsonl,
    parse_ts_ms,
    to_int,
    update_bounds,
)


def _step_usage(event: dict[str, Any]) -> UsageCounts:
    inp = to_int(event.get("input_tokens"))
    out = to_int(event.get("output_tokens"))
    cr = to_int(event.get("cache_read_tokens"))
    cw = to_int(event.get("cache_write_tokens"))
    reas = to_int(event.get("reasoning_tokens"))
    total = max(to_int(event.get("total_tokens")), inp + out + cr + cw + reas)
    return UsageCounts(
        tokens=total,
        cache_read=cr,
        cache_write=cw,
        prompt=inp + cr + cw,
        has_cache=has_any_key(event, ("cache_read_tokens", "cache_write_tokens")),
    )


def _parse_transcript(tr: Path, since_ms: int) -> tuple[str, UsageCounts, int, int]:
    model_any = ""
    model_window = ""
    usage = UsageCounts()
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
            usage = usage.add(_step_usage(event))
    return (model_window or model_any, usage, start_ms, latest_ms)


def collect_antigravity(
    harness: str, explicit_id: str, target_dirs: list[str], since_ms: int, now_ms: int,
) -> HarnessMetrics:
    located = locate_antigravity(harness, explicit_id, target_dirs, now_ms)
    if located is None:
        return HarnessMetrics()
    root, conv_id, tr = located
    model, usage, start_ms, latest_ms = _parse_transcript(tr, since_ms)
    for child_id in query_child_ids(root, conv_id):
        child_tr = transcript_for(root, child_id)
        if child_tr is None:
            continue
        _cm, child_usage, _cs, child_latest = _parse_transcript(child_tr, since_ms)
        usage = usage.add(child_usage)
        latest_ms = max(latest_ms, child_latest)
    return HarnessMetrics(
        session_id=f"agy_{conv_id}",
        model=model,
        tokens=usage.tokens,
        session_start_ms=start_ms,
        latest_event_ms=latest_ms,
        cache_read_tokens=usage.cache_read,
        cache_write_tokens=usage.cache_write,
        prompt_tokens=usage.prompt,
        has_cache_data=usage.has_cache,
    )
