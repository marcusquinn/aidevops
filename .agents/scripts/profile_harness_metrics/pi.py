# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Read-only collector for Pi (pi/pii) coding agent sessions (~/.pi/agent/sessions)."""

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


def discover_pi_sources(home: Path) -> list[tuple[str, Path, dict[str, Any]]]:
    pi_agent = (
        scoped_env_dir("PI_CODING_AGENT_DIR", home)
        or scoped_env_dir("PI_AGENT_DIR", home)
        or (home / ".pi" / "agent")
    )
    return [("pi", path, {}) for path in walk_matching(pi_agent / "sessions", ".jsonl")]


@dataclass
class _PiState:
    raw_sid: str
    fallback_ms: int
    directory: str = ""
    model: str = ""
    prev_ts: int = 0
    usage_rows: list[UsageRow] = field(default_factory=list)
    turns: list[tuple[str, int, int]] = field(default_factory=list)


def _pi_usage_row(state: _PiState, eff_ts: int, dur: int, msg: dict[str, Any]) -> UsageRow | None:
    usage = msg.get("usage")
    model = normalize_model(str(msg.get("model") or state.model), "pi")
    if not isinstance(usage, dict) or is_synthetic_model(model):
        return None
    in_tok = to_int(usage.get("input")) or to_int(usage.get("input_tokens"))
    out_tok = to_int(usage.get("output")) or to_int(usage.get("output_tokens"))
    cr_tok = to_int(usage.get("cacheRead")) or to_int(usage.get("cache_read_tokens"))
    cw_tok = to_int(usage.get("cacheWrite")) or to_int(usage.get("cache_write_tokens"))
    if in_tok + out_tok + cr_tok + cw_tok == 0:
        return None
    return UsageRow(
        harness="pi",
        hour=utc_hour(eff_ts),
        model=model,
        session_id=f"pi_{state.raw_sid}",
        requests=1,
        input_tokens=in_tok,
        output_tokens=out_tok,
        cache_read_tokens=cr_tok,
        cache_write_tokens=cw_tok,
        duration_ms=float(dur),
    )


def _apply_pi_message(state: _PiState, msg: dict[str, Any], ts: int) -> None:
    role = str(msg.get("role") or "")
    if role == "user":
        if ts > 0:
            state.turns.append(("user", ts, ts))
            state.prev_ts = ts
        return
    if role != "assistant":
        return
    eff_ts = ts or state.prev_ts or state.fallback_ms
    dur = bounded_step(eff_ts, state.prev_ts)
    if eff_ts > 0:
        state.turns.append(("assistant", eff_ts - dur if dur else eff_ts, eff_ts))
        state.prev_ts = eff_ts
    row = _pi_usage_row(state, eff_ts, dur, msg)
    if row is not None:
        state.usage_rows.append(row)


def _apply_pi_record(state: _PiState, record: dict[str, Any]) -> None:
    rec_type = str(record.get("type") or "")
    ts = parse_ts_ms(record.get("timestamp"))
    if rec_type == "session":
        state.raw_sid = str(record.get("id") or state.raw_sid).strip()
        state.directory = state.directory or str(record.get("cwd") or "")
        state.prev_ts = ts or state.prev_ts
    elif rec_type == "model_change":
        state.model = str(record.get("modelId") or record.get("model") or state.model).strip()
    elif rec_type == "message" and isinstance(record.get("message"), dict):
        _apply_pi_message(state, record["message"], ts)


def parse_pi_source(path: Path) -> ParsedSource:
    state = _PiState(raw_sid=path.stem, fallback_ms=file_mtime_ms(path))
    for record in iter_jsonl(path):
        _apply_pi_record(state, record)
    meta = SessionMeta(session_id=f"pi_{state.raw_sid}", harness="pi", directory=state.directory)
    return ParsedSource(usage=collapse_usage_rows(state.usage_rows), sessions=build_session(meta, state.turns))
