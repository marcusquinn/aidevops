# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Codex CLI session metrics collector."""

from __future__ import annotations

from dataclasses import dataclass, field
from typing import Any

from gh_signature_metrics.codex_locate import locate_codex
from gh_signature_metrics.common import (
    HarnessMetrics,
    extract_semver,
    in_window,
    iter_jsonl,
    parse_ts_ms,
    to_int,
    update_bounds,
)


def _usage_tokens(usage: dict[str, Any]) -> int:
    total = to_int(usage.get("total_tokens"))
    fallback = (
        to_int(usage.get("input_tokens"))
        + to_int(usage.get("output_tokens"))
        + to_int(usage.get("cache_write_input_tokens"))
    )
    return max(total, fallback)


def _originator_session_type(originator: str) -> str:
    lower = originator.lower()
    if not lower:
        return ""
    return "worker" if ("exec" in lower or "headless" in lower) else "interactive"


def _token_count_window(snapshots: list[tuple[int, int]], since_ms: int) -> int:
    if not snapshots:
        return 0
    latest_ts, latest_total = snapshots[-1]
    if since_ms <= 0:
        return latest_total
    before = [total for ts, total in snapshots if 0 < ts < since_ms]
    if before:
        return max(latest_total - before[-1], 0)
    return 0 if 0 < latest_ts < since_ms else latest_total


@dataclass
class _CodexState:
    thread_id: str
    since_ms: int
    start_ms: int = 0
    latest_ms: int = 0
    cli_version: str = ""
    session_type: str = ""
    model_any: str = ""
    model_window: str = ""
    usage_by_resp: dict[str, tuple[int, int]] = field(default_factory=dict)
    tc_snapshots: list[tuple[int, int]] = field(default_factory=list)


def _apply_session_meta(state: _CodexState, pl: dict[str, Any]) -> None:
    if pl.get("id"):
        state.thread_id = str(pl["id"]).strip()
    meta_ts = parse_ts_ms(pl.get("timestamp"))
    state.start_ms, state.latest_ms = update_bounds(state.start_ms, state.latest_ms, meta_ts)
    state.cli_version = extract_semver(pl.get("cli_version")) or state.cli_version
    state.session_type = _originator_session_type(str(pl.get("originator") or "")) or state.session_type


def _apply_token_usage(state: _CodexState, pl: dict[str, Any], ts: int, idx: int) -> None:
    usage = pl.get("usage")
    if not isinstance(usage, dict):
        return
    tok = _usage_tokens(usage)
    resp_id = str(pl.get("response_id") or f"idx_{idx}")
    prev = state.usage_by_resp.get(resp_id)
    if prev is None or tok >= prev[1]:
        prev_ts = prev[0] if prev else 0
        state.usage_by_resp[resp_id] = (ts or prev_ts, tok)


def _apply_event_msg(state: _CodexState, pl: dict[str, Any], ts: int) -> None:
    if pl.get("type") != "token_count" or not isinstance(pl.get("info"), dict):
        return
    ttu = pl["info"].get("total_token_usage")
    if isinstance(ttu, dict):
        state.tc_snapshots.append((ts, _usage_tokens(ttu)))


def _apply_record(state: _CodexState, record: dict[str, Any], idx: int) -> None:
    ts = parse_ts_ms(record.get("timestamp"))
    state.start_ms, state.latest_ms = update_bounds(state.start_ms, state.latest_ms, ts)
    pl = record.get("payload")
    if not isinstance(pl, dict):
        return
    rec_type = record.get("type")
    if rec_type == "session_meta":
        _apply_session_meta(state, pl)
    elif rec_type == "turn_context" and pl.get("model"):
        m_name = str(pl["model"]).strip()
        state.model_any = m_name
        if in_window(ts, state.since_ms):
            state.model_window = m_name
    elif rec_type == "token_usage_record":
        _apply_token_usage(state, pl, ts, idx)
    elif rec_type == "event_msg":
        _apply_event_msg(state, pl, ts)


def collect_codex(explicit_id: str, target_dirs: list[str], since_ms: int, now_ms: int) -> HarnessMetrics:
    path = locate_codex(explicit_id, target_dirs, now_ms)
    if path is None:
        return HarnessMetrics()
    state = _CodexState(thread_id=path.stem, since_ms=since_ms)
    for idx, record in enumerate(iter_jsonl(path)):
        _apply_record(state, record, idx)

    if state.usage_by_resp:
        tokens = sum(tok for msg_ts, tok in state.usage_by_resp.values() if in_window(msg_ts, since_ms))
    else:
        tokens = _token_count_window(state.tc_snapshots, since_ms)

    return HarnessMetrics(
        session_id=f"codex_{state.thread_id}",
        model=state.model_window or state.model_any,
        tokens=tokens,
        session_start_ms=state.start_ms,
        latest_event_ms=state.latest_ms,
        cli_version=state.cli_version,
        session_type=state.session_type,
    )
