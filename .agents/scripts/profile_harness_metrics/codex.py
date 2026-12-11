# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Read-only collector for Codex CLI/Desktop session transcripts (~/.codex)."""

from __future__ import annotations

from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

from profile_harness_metrics.common import (
    ParsedSource,
    UsageRow,
    bounded_step,
    file_mtime_ms,
    is_synthetic_model,
    iter_jsonl,
    normalize_model,
    scoped_env_dir,
    to_int,
    utc_hour,
    walk_matching,
)
from profile_harness_metrics.intervals import (
    SessionMeta,
    build_session,
    collapse_usage_rows,
    parse_ts_ms,
)


def discover_codex_sources(home: Path) -> list[tuple[str, Path, dict[str, Any]]]:
    codex_home = scoped_env_dir("CODEX_HOME", home) or (home / ".codex")
    found: list[tuple[str, Path, dict[str, Any]]] = []
    for sub in ("sessions", "archived_sessions"):
        for path in walk_matching(codex_home / sub, ".jsonl"):
            found.append(("codex", path, {}))
    return found


@dataclass
class _CodexParseState:
    thread_id: str
    fallback_ms: int
    directory: str = ""
    originator: str = ""
    source: str = ""
    current_model: str = ""
    prev_req_start_ts: int = 0
    prev_total_sig: tuple[int, int, int, int] | None = None
    tur_by_resp: dict[str, tuple[int, str, dict[str, Any], int]] = field(default_factory=dict)
    tc_events: list[tuple[int, str, dict[str, Any], int]] = field(default_factory=list)
    turns: list[tuple[str, int, int]] = field(default_factory=list)


def _usage_total_hint(usage: dict[str, Any]) -> int:
    return to_int(usage.get("total_tokens")) or to_int(usage.get("input_tokens"))


def _record_assistant_turn(state: _CodexParseState, ts: int, dur: int) -> None:
    if ts > 0:
        state.turns.append(("assistant", ts - dur if dur else ts, ts))
        state.prev_req_start_ts = ts


def _apply_codex_token_usage(state: _CodexParseState, pl: dict[str, Any], ts: int, idx: int) -> None:
    usage = pl.get("usage")
    if not isinstance(usage, dict):
        return
    dur = bounded_step(ts, state.prev_req_start_ts)
    resp_id = str(pl.get("response_id") or f"idx_{idx}")
    prev = state.tur_by_resp.get(resp_id)
    if prev is None or _usage_total_hint(usage) >= _usage_total_hint(prev[2]):
        state.tur_by_resp[resp_id] = (ts or state.fallback_ms, state.current_model, usage, dur)
    _record_assistant_turn(state, ts, dur)


def _codex_total_sig(ttu: dict[str, Any]) -> tuple[int, int, int, int]:
    return (
        to_int(ttu.get("input_tokens")),
        to_int(ttu.get("cached_input_tokens")),
        to_int(ttu.get("output_tokens")),
        to_int(ttu.get("total_tokens")),
    )


def _apply_codex_token_count(state: _CodexParseState, info: dict[str, Any], ts: int) -> None:
    ttu, ltu = info.get("total_token_usage"), info.get("last_token_usage")
    if not isinstance(ttu, dict):
        return
    sig = _codex_total_sig(ttu)
    if sig == state.prev_total_sig or not any(sig):
        return
    state.prev_total_sig = sig
    if not isinstance(ltu, dict):
        return
    dur = bounded_step(ts, state.prev_req_start_ts)
    state.tc_events.append((ts or state.fallback_ms, state.current_model, ltu, dur))
    if not state.tur_by_resp:
        _record_assistant_turn(state, ts, dur)


def _apply_codex_event_msg(state: _CodexParseState, pl: dict[str, Any], ts: int) -> None:
    ev_sub = pl.get("type")
    if ev_sub == "token_count" and isinstance(pl.get("info"), dict):
        _apply_codex_token_count(state, pl["info"], ts)
        return
    if ts <= 0:
        return
    if ev_sub in ("user_message", "task_started"):
        if ev_sub == "user_message":
            state.turns.append(("user", ts, ts))
        state.prev_req_start_ts = ts
    elif ev_sub in ("agent_message", "task_complete"):
        _record_assistant_turn(state, ts, bounded_step(ts, state.prev_req_start_ts))


def _apply_codex_response_item(state: _CodexParseState, pl: dict[str, Any], ts: int) -> None:
    if ts <= 0:
        return
    item_type = str(pl.get("type") or "")
    role = str(pl.get("role") or "")
    # Advance the request-start boundary only on inputs back into the model, not model outputs.
    if item_type == "message" and role == "user":
        state.turns.append(("user", ts, ts))
        state.prev_req_start_ts = ts
    elif item_type.endswith("_output"):
        state.prev_req_start_ts = ts


def _apply_codex_meta(state: _CodexParseState, pl: dict[str, Any]) -> None:
    if pl.get("id"):
        state.thread_id = str(pl["id"]).strip()
    state.directory = state.directory or str(pl.get("cwd") or "")
    state.originator = state.originator or str(pl.get("originator") or "")
    state.source = state.source or str(pl.get("source") or "")


def _apply_codex_record(state: _CodexParseState, record: dict[str, Any], idx: int) -> None:
    pl = record.get("payload")
    if not isinstance(pl, dict):
        return
    rec_type = record.get("type")
    if rec_type == "session_meta":
        _apply_codex_meta(state, pl)
    elif rec_type == "turn_context":
        state.current_model = str(pl.get("model") or state.current_model).strip()
        state.directory = state.directory or str(pl.get("cwd") or "")
    elif rec_type == "token_usage_record":
        _apply_codex_token_usage(state, pl, parse_ts_ms(record.get("timestamp")), idx)
    elif rec_type == "event_msg":
        _apply_codex_event_msg(state, pl, parse_ts_ms(record.get("timestamp")))
    elif rec_type == "response_item":
        _apply_codex_response_item(state, pl, parse_ts_ms(record.get("timestamp")))


def _codex_usage_row(
    session_id: str, fallback_ms: int, event: tuple[int, str, dict[str, Any], int],
) -> UsageRow | None:
    ts, model, usage, dur_ms = event
    norm_model = normalize_model(model, "codex")
    if is_synthetic_model(norm_model):
        return None
    cache_read = to_int(usage.get("cached_input_tokens"))
    cache_write = to_int(usage.get("cache_write_input_tokens"))
    # OpenAI/Codex input_tokens includes cached_input_tokens; store uncached input.
    uncached_in = max(0, to_int(usage.get("input_tokens")) - cache_read)
    out_tok = to_int(usage.get("output_tokens"))
    if uncached_in + out_tok + cache_read + cache_write == 0:
        return None
    return UsageRow(
        harness="codex",
        hour=utc_hour(ts or fallback_ms),
        model=norm_model,
        session_id=session_id,
        requests=1,
        input_tokens=uncached_in,
        output_tokens=out_tok,
        cache_read_tokens=cache_read,
        cache_write_tokens=cache_write,
        duration_ms=float(dur_ms),
    )


def _is_codex_worker(label: str) -> bool:
    lower = label.lower()
    return any(tok in lower for tok in ("exec", "headless", "acp"))


def parse_codex_source(path: Path) -> ParsedSource:
    state = _CodexParseState(thread_id=path.stem, fallback_ms=file_mtime_ms(path))
    for idx, record in enumerate(iter_jsonl(path)):
        _apply_codex_record(state, record, idx)

    session_id = f"codex_{state.thread_id}"
    source_events = list(state.tur_by_resp.values()) if state.tur_by_resp else state.tc_events
    usage_rows = [
        row
        for event in source_events
        if (row := _codex_usage_row(session_id, state.fallback_ms, event)) is not None
    ]
    meta = SessionMeta(
        session_id=session_id,
        harness="codex",
        directory=state.directory,
        is_worker=_is_codex_worker(f"{state.originator} {state.source}"),
    )
    sessions = build_session(meta, state.turns)
    return ParsedSource(usage=collapse_usage_rows(usage_rows), sessions=sessions)
