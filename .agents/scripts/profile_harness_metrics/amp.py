# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Read-only collector for Amp thread logs (~/.local/share/amp/threads/*.json).

Terminal multiplexers such as Herdr (herdrdev/herdr) run coding agents inside
their native harnesses (Claude Code, Codex, OpenCode/OpenCode 2, Pi, Amp) so
usage is attributed natively without double-counting.
"""

from __future__ import annotations

from dataclasses import dataclass, field
from pathlib import Path
from typing import Any
from urllib.parse import unquote, urlparse

from profile_harness_metrics.common import (
    ParsedSource,
    UsageRow,
    bounded_step,
    file_mtime_ms,
    is_regular_file,
    is_safe_dir,
    is_synthetic_model,
    normalize_model,
    read_json_dict,
    scoped_env_dir,
    to_int,
    utc_hour,
)
from profile_harness_metrics.intervals import (
    SessionMeta,
    build_session,
    collapse_usage_rows,
    parse_ts_ms,
)


def discover_amp_sources(home: Path) -> list[tuple[str, Path, dict[str, Any]]]:
    amp_dir = scoped_env_dir("AMP_DATA_DIR", home) or (home / ".local" / "share" / "amp")
    threads = amp_dir / "threads"
    if not is_safe_dir(threads):
        return []
    return [
        ("amp", entry, {})
        for entry in sorted(threads.iterdir())
        if entry.name.endswith(".json") and is_regular_file(entry)
    ]


def _amp_directory(data: dict[str, Any]) -> str:
    env = data.get("env")
    initial = env.get("initial") if isinstance(env, dict) else None
    trees = initial.get("trees") if isinstance(initial, dict) else None
    if isinstance(trees, list) and trees and isinstance(trees[0], dict):
        uri = str(trees[0].get("uri") or "").strip()
        return unquote(urlparse(uri).path) if uri.startswith("file://") else uri
    return ""


def _amp_ledger_maps(data: dict[str, Any]) -> tuple[dict[int, int], list[dict[str, Any]]]:
    ledger = data.get("usageLedger")
    events = ledger.get("events") if isinstance(ledger, dict) else None
    if not isinstance(events, list):
        return {}, []
    ts_by_msg: dict[int, int] = {}
    valid_events: list[dict[str, Any]] = []
    for ev in events:
        if not isinstance(ev, dict):
            continue
        valid_events.append(ev)
        to_id = ev.get("toMessageId")
        ts = parse_ts_ms(ev.get("timestamp"))
        if isinstance(to_id, int) and ts > 0:
            ts_by_msg[to_id] = ts
    return ts_by_msg, valid_events


@dataclass
class _AmpState:
    session_id: str
    created_ms: int
    ts_by_msg: dict[int, int]
    prev_ts: int
    covered_msg_ids: set[int] = field(default_factory=set)
    usage_rows: list[UsageRow] = field(default_factory=list)
    turns: list[tuple[str, int, int]] = field(default_factory=list)


def _amp_usage_row(session_id: str, eff_ts: int, dur: int, usage: dict[str, Any]) -> UsageRow | None:
    model = normalize_model(str(usage.get("model") or ""), "amp")
    if is_synthetic_model(model):
        return None
    return UsageRow(
        harness="amp",
        hour=utc_hour(eff_ts),
        model=model,
        session_id=session_id,
        requests=1,
        input_tokens=to_int(usage.get("inputTokens")),
        output_tokens=to_int(usage.get("outputTokens")),
        cache_read_tokens=to_int(usage.get("cacheReadInputTokens")),
        cache_write_tokens=to_int(usage.get("cacheCreationInputTokens")),
        duration_ms=float(dur),
    )


def _apply_amp_message(state: _AmpState, msg: dict[str, Any]) -> None:
    role = str(msg.get("role") or "")
    msg_id = msg.get("messageId")
    ts = state.ts_by_msg.get(msg_id, 0) if isinstance(msg_id, int) else 0
    if role == "user":
        if ts > 0:
            state.turns.append(("user", ts, ts))
            state.prev_ts = ts
        return
    usage = msg.get("usage") if role == "assistant" else None
    if not isinstance(usage, dict):
        return
    if isinstance(msg_id, int):
        state.covered_msg_ids.add(msg_id)
    eff_ts = ts or state.prev_ts or state.created_ms
    dur = bounded_step(eff_ts, state.prev_ts)
    if eff_ts > 0:
        state.turns.append(("assistant", eff_ts - dur if dur else eff_ts, eff_ts))
        state.prev_ts = eff_ts
    row = _amp_usage_row(state.session_id, eff_ts, dur, usage)
    if row is not None:
        state.usage_rows.append(row)


def _apply_amp_ledger_event(state: _AmpState, ev: dict[str, Any]) -> None:
    to_id = ev.get("toMessageId")
    if isinstance(to_id, int) and to_id in state.covered_msg_ids:
        return
    tok = ev.get("tokens")
    model = normalize_model(str(ev.get("model") or ""), "amp")
    if not isinstance(tok, dict) or is_synthetic_model(model):
        return
    in_tok, out_tok = to_int(tok.get("input")), to_int(tok.get("output"))
    if in_tok + out_tok == 0:
        return
    ev_ts = parse_ts_ms(ev.get("timestamp")) or state.created_ms
    state.usage_rows.append(UsageRow(
        harness="amp", hour=utc_hour(ev_ts), model=model, session_id=state.session_id,
        requests=1, input_tokens=in_tok, output_tokens=out_tok,
    ))


def parse_amp_source(path: Path) -> ParsedSource:
    data = read_json_dict(path)
    if data is None:
        return ParsedSource()
    session_id = f"amp_{str(data.get('id') or path.stem).strip()}"
    created_ms = parse_ts_ms(data.get("created")) or file_mtime_ms(path)
    ts_by_msg, ledger_events = _amp_ledger_maps(data)
    state = _AmpState(session_id=session_id, created_ms=created_ms, ts_by_msg=ts_by_msg, prev_ts=created_ms)

    for msg in data.get("messages") or []:
        if isinstance(msg, dict):
            _apply_amp_message(state, msg)
    for ev in ledger_events:
        _apply_amp_ledger_event(state, ev)

    meta = SessionMeta(
        session_id=session_id,
        harness="amp",
        title=str(data.get("title") or "").strip(),
        directory=_amp_directory(data),
    )
    return ParsedSource(usage=collapse_usage_rows(state.usage_rows), sessions=build_session(meta, state.turns))
