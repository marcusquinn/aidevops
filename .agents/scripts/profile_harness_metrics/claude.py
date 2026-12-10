# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Read-only collector for Claude Code session transcripts (~/.claude/projects)."""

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


def discover_claude_sources(home: Path) -> list[tuple[str, Path, dict[str, Any]]]:
    config_dir = scoped_env_dir("CLAUDE_CONFIG_DIR", home) or (home / ".claude")
    return [("claude-code", path, {}) for path in walk_matching(config_dir / "projects", ".jsonl")]


def _has_text_block(content: list[Any]) -> bool:
    for block in content:
        if isinstance(block, dict) and block.get("type") == "text" and str(block.get("text") or "").strip():
            return True
    return False


def _is_human_claude_user(record: dict[str, Any], message: dict[str, Any]) -> bool:
    if record.get("isMeta") or record.get("isSidechain"):
        return False
    content = message.get("content")
    if isinstance(content, str):
        return bool(content.strip())
    return isinstance(content, list) and _has_text_block(content)


@dataclass
class _ClaudeParseState:
    raw_sid: str
    fallback_ms: int
    is_sidechain: bool = False
    directory: str = ""
    title: str = ""
    prev_req_start_ts: int = 0
    asst_by_id: dict[str, tuple[int, str, dict[str, Any], int]] = field(default_factory=dict)
    cost_states: list[tuple[int, dict[str, Any]]] = field(default_factory=list)
    turns: list[tuple[str, int, int]] = field(default_factory=list)


def _record_asst_entry(
    state: _ClaudeParseState, mid: str, candidate: tuple[int, str, dict[str, Any], int],
) -> None:
    ts, model, usage, dur = candidate
    prev = state.asst_by_id.get(mid)
    if prev is not None and to_int(usage.get("output_tokens")) < to_int(prev[2].get("output_tokens")):
        return
    eff_ts = ts or (prev[0] if prev else state.fallback_ms)
    eff_dur = dur or (prev[3] if prev else 0)
    state.asst_by_id[mid] = (eff_ts, model, usage, eff_dur)


def _apply_claude_assistant(
    state: _ClaudeParseState, record: dict[str, Any], msg: dict[str, Any], ts: int, idx: int,
) -> None:
    dur = bounded_step(ts, state.prev_req_start_ts)
    if ts > 0:
        state.turns.append(("assistant", ts - dur if dur else ts, ts))
        state.prev_req_start_ts = ts
    usage = msg.get("usage")
    model = normalize_model(str(msg.get("model") or ""), "claude-code")
    if not isinstance(usage, dict) or is_synthetic_model(model):
        return
    mid = str(msg.get("id") or record.get("uuid") or f"idx_{idx}")
    _record_asst_entry(state, mid, (ts, model, usage, dur))


def _update_claude_meta(state: _ClaudeParseState, record: dict[str, Any]) -> None:
    if record.get("sessionId"):
        state.raw_sid = str(record["sessionId"]).strip()
    if record.get("cwd") and not state.directory:
        state.directory = str(record["cwd"])
    if record.get("isSidechain"):
        state.is_sidechain = True


def _apply_claude_user(state: _ClaudeParseState, record: dict[str, Any], msg: dict[str, Any], ts: int) -> None:
    if ts <= 0:
        return
    if _is_human_claude_user(record, msg):
        state.turns.append(("user", ts, ts))
    state.prev_req_start_ts = ts


def _apply_claude_record(state: _ClaudeParseState, record: dict[str, Any], idx: int) -> None:
    _update_claude_meta(state, record)
    rec_type = record.get("type")
    ts = parse_ts_ms(record.get("timestamp"))
    if rec_type == "summary" and not state.title:
        state.title = str(record.get("summary") or "").strip()
        return
    if rec_type == "cost-state":
        cs_ts = ts or parse_ts_ms(record.get("startTime")) or state.fallback_ms
        state.cost_states.append((cs_ts, record))
        return
    msg = record.get("message")
    if not isinstance(msg, dict):
        return
    if rec_type == "user":
        _apply_claude_user(state, record, msg, ts)
    elif rec_type == "assistant":
        _apply_claude_assistant(state, record, msg, ts, idx)


def _claude_cost_state_rows(
    cost_states: list[tuple[int, dict[str, Any]]], session_id: str, fallback_ms: int,
) -> list[UsageRow]:
    if not cost_states:
        return []
    ts, latest = cost_states[-1]
    model_usage = latest.get("modelUsage")
    if not isinstance(model_usage, dict):
        return []
    hour = utc_hour(ts or fallback_ms)
    api_dur = float(to_int(latest.get("totalAPIDuration")))
    rows: list[UsageRow] = []
    for raw_model, stats in model_usage.items():
        if not isinstance(stats, dict):
            continue
        model = normalize_model(str(raw_model), "claude-code")
        if is_synthetic_model(model):
            continue
        in_tok = to_int(stats.get("inputTokens"))
        out_tok = to_int(stats.get("outputTokens"))
        cr_tok = to_int(stats.get("cacheReadInputTokens"))
        cw_tok = to_int(stats.get("cacheCreationInputTokens"))
        if in_tok + out_tok + cr_tok + cw_tok > 0:
            rows.append(UsageRow(
                harness="claude-code", hour=hour, model=model, session_id=session_id,
                requests=1, input_tokens=in_tok, output_tokens=out_tok,
                cache_read_tokens=cr_tok, cache_write_tokens=cw_tok, duration_ms=api_dur,
            ))
    return rows


def parse_claude_source(path: Path) -> ParsedSource:
    state = _ClaudeParseState(
        raw_sid=path.stem,
        fallback_ms=file_mtime_ms(path),
        is_sidechain="subagents" in path.parts,
    )
    for idx, record in enumerate(iter_jsonl(path)):
        _apply_claude_record(state, record, idx)

    session_id = f"claude_{state.raw_sid}"
    if state.asst_by_id:
        usage_rows = [
            UsageRow(
                harness="claude-code",
                hour=utc_hour(ts or state.fallback_ms),
                model=model,
                session_id=session_id,
                requests=1,
                input_tokens=to_int(usage.get("input_tokens")),
                output_tokens=to_int(usage.get("output_tokens")),
                cache_read_tokens=to_int(usage.get("cache_read_input_tokens")),
                cache_write_tokens=to_int(usage.get("cache_creation_input_tokens")),
                duration_ms=float(dur),
            )
            for ts, model, usage, dur in state.asst_by_id.values()
        ]
    else:
        usage_rows = _claude_cost_state_rows(state.cost_states, session_id, state.fallback_ms)

    meta = SessionMeta(
        session_id=session_id,
        harness="claude-code",
        title=state.title,
        directory=state.directory,
        is_worker=state.is_sidechain,
    )
    sessions = build_session(meta, state.turns)
    return ParsedSource(usage=collapse_usage_rows(usage_rows), sessions=sessions)
