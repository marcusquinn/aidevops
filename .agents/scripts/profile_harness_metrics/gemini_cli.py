# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Read-only collector for Gemini CLI sessions (~/.gemini/tmp/*/chats/session-*.json)."""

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
    normalize_model,
    read_json_dict,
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


def discover_gemini_cli_sources(home: Path) -> list[tuple[str, Path, dict[str, Any]]]:
    gem_home = scoped_env_dir("GEMINI_CLI_HOME", home) or (home / ".gemini")
    return [("gemini-cli", path, {}) for path in walk_matching(gem_home / "tmp", ".json", "session-")]


@dataclass
class _GeminiState:
    session_id: str
    fallback_ms: int
    prev_ts: int
    usage_rows: list[UsageRow] = field(default_factory=list)
    turns: list[tuple[str, int, int]] = field(default_factory=list)


def _gemini_usage_row(session_id: str, eff_ts: int, dur: int, msg: dict[str, Any]) -> UsageRow | None:
    tok = msg.get("tokens")
    model = normalize_model(str(msg.get("model") or ""), "gemini-cli")
    if not isinstance(tok, dict) or is_synthetic_model(model):
        return None
    cached = to_int(tok.get("cached"))
    # Gemini CLI input includes cached tokens; thoughts are separate from output.
    uncached_in = max(0, to_int(tok.get("input")) - cached)
    out_tok = to_int(tok.get("output")) + to_int(tok.get("thoughts"))
    if uncached_in + out_tok + cached == 0:
        return None
    return UsageRow(
        harness="gemini-cli",
        hour=utc_hour(eff_ts),
        model=model,
        session_id=session_id,
        requests=1,
        input_tokens=uncached_in,
        output_tokens=out_tok,
        cache_read_tokens=cached,
        duration_ms=float(dur),
    )


def _apply_gemini_message(state: _GeminiState, msg: dict[str, Any]) -> None:
    mtype = str(msg.get("type") or "").lower()
    ts = parse_ts_ms(msg.get("timestamp"))
    if mtype == "user":
        if ts > 0:
            state.turns.append(("user", ts, ts))
            state.prev_ts = ts
        return
    if mtype != "gemini":
        return
    eff_ts = ts or state.prev_ts or state.fallback_ms
    dur = bounded_step(eff_ts, state.prev_ts)
    if eff_ts > 0:
        state.turns.append(("assistant", eff_ts - dur if dur else eff_ts, eff_ts))
        state.prev_ts = eff_ts
    row = _gemini_usage_row(state.session_id, eff_ts, dur, msg)
    if row is not None:
        state.usage_rows.append(row)


def parse_gemini_cli_source(path: Path) -> ParsedSource:
    data = read_json_dict(path)
    if data is None:
        return ParsedSource()
    session_id = f"gemini_{str(data.get('sessionId') or path.stem).strip()}"
    start_ts = parse_ts_ms(data.get("startTime"))
    fallback_ms = parse_ts_ms(data.get("lastUpdated")) or start_ts or file_mtime_ms(path)
    state = _GeminiState(session_id=session_id, fallback_ms=fallback_ms, prev_ts=start_ts)

    for msg in data.get("messages") or []:
        if isinstance(msg, dict):
            _apply_gemini_message(state, msg)

    meta = SessionMeta(session_id=session_id, harness="gemini-cli")
    return ParsedSource(usage=collapse_usage_rows(state.usage_rows), sessions=build_session(meta, state.turns))
