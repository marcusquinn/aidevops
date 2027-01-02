# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Read-only transcript parser for Antigravity App, CLI (agy), and IDE."""

from __future__ import annotations

from pathlib import Path
from typing import Any

from profile_harness_metrics.antigravity_discover import discover_sources, load_summaries_for_ids
from profile_harness_metrics.common import (
    STEP_DURATION_CAP_MS,
    ParsedSource,
    UsageRow,
    file_mtime_ms,
    is_synthetic_model,
    iter_jsonl,
    normalize_model,
    to_int,
    utc_hour,
)
from profile_harness_metrics.intervals import (
    SessionMeta,
    build_session,
    collapse_usage_rows,
    parse_ts_ms,
)

__all__ = ["discover_sources", "enrich_changed_meta", "parse_source"]

_ANTIGRAVITY_HARNESSES = frozenset({"antigravity", "agy", "antigravity-ide"})


def enrich_changed_meta(
    changed: list[tuple[str, Path, dict[str, Any], tuple[int, int]]],
) -> None:
    """Attach conversation-summary metadata only for changed Antigravity sources."""
    by_root: dict[str, list[tuple[str, dict[str, Any]]]] = {}
    for harness, _, meta, _ in changed:
        if harness not in _ANTIGRAVITY_HARNESSES:
            continue
        root_str, conv_id = str(meta.get("root") or ""), str(meta.get("conv_id") or "")
        if root_str and conv_id:
            by_root.setdefault(root_str, []).append((conv_id, meta))
    for root_str, entries in by_root.items():
        summaries = load_summaries_for_ids(Path(root_str), [cid for cid, _ in entries])
        for cid, meta in entries:
            if cid in summaries:
                meta.update(summaries[cid])


def _estimate_step_duration(
    events: list[tuple[int, str, dict[str, Any]]], idx: int, ts: int,
) -> int:
    """Estimate duration of PLANNER_RESPONSE at ``idx`` from adjacent step timestamps."""
    if ts <= 0:
        return 0
    if idx + 1 < len(events):
        next_ts, next_type, _ = events[idx + 1]
        if next_type != "USER_INPUT" and 0 < next_ts - ts <= STEP_DURATION_CAP_MS:
            return next_ts - ts
    if idx > 0:
        prev_ts, prev_type, _ = events[idx - 1]
        if prev_type != "USER_INPUT" and 0 < ts - prev_ts <= STEP_DURATION_CAP_MS:
            return ts - prev_ts
    return 0


def _planner_usage_row(
    harness: str, session_id: str, eff_ts: int, dur_ms: int, event: dict[str, Any],
) -> UsageRow | None:
    model = normalize_model(str(event.get("model") or ""), harness)
    if is_synthetic_model(model):
        return None
    in_tok = to_int(event.get("input_tokens"))
    out_tok = to_int(event.get("output_tokens")) + to_int(event.get("reasoning_tokens"))
    cr_tok = to_int(event.get("cache_read_tokens"))
    cw_tok = to_int(event.get("cache_write_tokens"))
    if in_tok + out_tok + cr_tok + cw_tok == 0:
        in_tok = to_int(event.get("total_tokens"))
    return UsageRow(
        harness=harness,
        hour=utc_hour(eff_ts),
        model=model,
        session_id=session_id,
        requests=1,
        input_tokens=in_tok,
        output_tokens=out_tok,
        cache_read_tokens=cr_tok,
        cache_write_tokens=cw_tok,
        duration_ms=float(dur_ms),
        duration_invalid=0,
    )


def parse_source(harness: str, transcript_path: Path, meta: dict[str, Any]) -> ParsedSource:
    """Parse one Antigravity ``transcript.jsonl`` into usage rows and session timing."""
    conv_id = str(meta.get("conv_id") or transcript_path.parents[2].name)
    prefix = {"agy": "agy_cli", "antigravity-ide": "agy_ide"}.get(harness, "agy_app")
    session_id = f"{prefix}_{conv_id}"
    fallback_ms = file_mtime_ms(transcript_path)

    events = [
        (parse_ts_ms(ev.get("created_at")), str(ev.get("type") or ""), ev)
        for ev in iter_jsonl(transcript_path)
    ]
    if not events:
        return ParsedSource()

    usage_rows: list[UsageRow] = []
    turns: list[tuple[str, int, int]] = []
    has_user_input = False

    for idx, (ts, ev_type, event) in enumerate(events):
        eff_ts = ts or fallback_ms
        if ev_type == "USER_INPUT":
            has_user_input = True
            turns.append(("user", eff_ts, eff_ts))
        elif ev_type == "PLANNER_RESPONSE":
            dur_ms = _estimate_step_duration(events, idx, ts)
            turns.append(("assistant", eff_ts, eff_ts + dur_ms))
            row = _planner_usage_row(harness, session_id, eff_ts, dur_ms, event)
            if row is not None:
                usage_rows.append(row)

    is_child = bool(meta.get("parent_id") or meta.get("agent_name"))
    is_worker = is_child or (harness == "agy" and not has_user_input)
    sess_meta = SessionMeta(
        session_id=session_id,
        harness=harness,
        title=str(meta.get("title") or ""),
        directory=str(meta.get("directory") or ""),
        is_worker=is_worker,
    )
    sessions = build_session(sess_meta, turns, drop_human=is_child)
    return ParsedSource(usage=collapse_usage_rows(usage_rows), sessions=sessions)
