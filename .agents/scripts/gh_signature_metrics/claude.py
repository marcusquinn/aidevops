# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Claude Code session metrics collector."""

from __future__ import annotations

from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

from gh_signature_metrics.claude_locate import encode_claude_project_dir, locate_claude
from gh_signature_metrics.common import (
    HarnessMetrics,
    UsageCounts,
    extract_semver,
    file_mtime_ms,
    has_any_key,
    in_window,
    iter_jsonl,
    parse_ts_ms,
    to_int,
    update_bounds,
    window_usage,
)

__all__ = ["collect_claude", "encode_claude_project_dir"]


def _usage_counts(usage: dict[str, Any]) -> UsageCounts:
    inp = to_int(usage.get("input_tokens"))
    out = to_int(usage.get("output_tokens"))
    cw = to_int(usage.get("cache_creation_input_tokens"))
    cr = to_int(usage.get("cache_read_input_tokens"))
    return UsageCounts(
        tokens=inp + out + cw + cr,
        cache_read=cr,
        cache_write=cw,
        prompt=inp + cr + cw,
        has_cache=has_any_key(usage, ("cache_read_input_tokens", "cache_creation_input_tokens")),
    )


def _cost_state_totals(record: dict[str, Any]) -> tuple[UsageCounts, str]:
    model_usage = record.get("modelUsage")
    if not isinstance(model_usage, dict):
        return (UsageCounts(), "")
    usage = UsageCounts()
    best_model = ""
    best_score = -1.0
    for model_name, stats in model_usage.items():
        if not isinstance(stats, dict):
            continue
        inp = to_int(stats.get("inputTokens"))
        out = to_int(stats.get("outputTokens"))
        cr = to_int(stats.get("cacheReadInputTokens"))
        cw = to_int(stats.get("cacheCreationInputTokens"))
        tok = inp + out + cr + cw
        usage = usage.add(UsageCounts(
            tokens=tok,
            cache_read=cr,
            cache_write=cw,
            prompt=inp + cr + cw,
            has_cache=has_any_key(stats, ("cacheReadInputTokens", "cacheCreationInputTokens")),
        ))
        score = float(stats.get("costUSD") or 0.0) * 1e9 + tok
        if model_name and not str(model_name).startswith("<") and score > best_score:
            best_score = score
            best_model = str(model_name)
    return (usage, best_model)


def _cost_state_window_usage(
    cost_states: list[tuple[int, UsageCounts, str]], since_ms: int,
) -> tuple[UsageCounts, str]:
    if not cost_states:
        return (UsageCounts(), "")
    latest_model = cost_states[-1][2]
    snapshots = [(ts, usage) for ts, usage, _m in cost_states]
    return (window_usage(snapshots, since_ms), latest_model)


@dataclass
class _ClaudeState:
    session_id: str
    since_ms: int
    path: Path
    start_ms: int = 0
    latest_ms: int = 0
    cli_version: str = ""
    model_any: str = ""
    model_window: str = ""
    asst_by_id: dict[str, tuple[int, UsageCounts]] = field(default_factory=dict)
    cost_states: list[tuple[int, UsageCounts, str]] = field(default_factory=list)


def _apply_assistant(state: _ClaudeState, record: dict[str, Any], ts: int, idx: int) -> None:
    msg = record.get("message")
    if not isinstance(msg, dict):
        return
    m_name = str(msg.get("model") or "").strip()
    if m_name and not m_name.startswith("<"):
        state.model_any = m_name
        if in_window(ts, state.since_ms):
            state.model_window = m_name
    usage_obj = msg.get("usage")
    if not isinstance(usage_obj, dict):
        return
    counts = _usage_counts(usage_obj)
    mid = str(msg.get("id") or record.get("uuid") or f"idx_{idx}")
    prev = state.asst_by_id.get(mid)
    if prev is None or counts.tokens >= prev[1].tokens:
        prev_ts = prev[0] if prev else 0
        state.asst_by_id[mid] = (ts or prev_ts, counts)


def _apply_cost_state(state: _ClaudeState, record: dict[str, Any], ts: int) -> None:
    cs_start = parse_ts_ms(record.get("startTime"))
    state.start_ms, state.latest_ms = update_bounds(state.start_ms, state.latest_ms, cs_start)
    cs_usage, cs_model = _cost_state_totals(record)
    fallback_ts = cs_start + to_int(record.get("totalDuration")) if cs_start > 0 else file_mtime_ms(state.path)
    cs_ts = ts or fallback_ts
    state.latest_ms = max(state.latest_ms, cs_ts)
    if cs_usage.tokens > 0 or cs_model:
        state.cost_states.append((cs_ts, cs_usage, cs_model))


def _apply_record(state: _ClaudeState, record: dict[str, Any], idx: int) -> None:
    if record.get("sessionId"):
        state.session_id = str(record["sessionId"]).strip()
    state.cli_version = extract_semver(record.get("version")) or state.cli_version
    ts = parse_ts_ms(record.get("timestamp"))
    state.start_ms, state.latest_ms = update_bounds(state.start_ms, state.latest_ms, ts)
    rec_type = record.get("type")
    if rec_type == "assistant":
        _apply_assistant(state, record, ts, idx)
    elif rec_type == "cost-state":
        _apply_cost_state(state, record, ts)


def collect_claude(explicit_id: str, target_dirs: list[str], since_ms: int, now_ms: int) -> HarnessMetrics:
    path = locate_claude(explicit_id, target_dirs, now_ms)
    if path is None:
        return HarnessMetrics()
    state = _ClaudeState(session_id=path.stem, since_ms=since_ms, path=path)
    for idx, record in enumerate(iter_jsonl(path)):
        _apply_record(state, record, idx)

    if state.asst_by_id:
        usage = UsageCounts()
        for msg_ts, counts in state.asst_by_id.values():
            if in_window(msg_ts, since_ms):
                usage = usage.add(counts)
        model = state.model_window or state.model_any
    else:
        usage, cs_model = _cost_state_window_usage(state.cost_states, since_ms)
        model = state.model_window or state.model_any or cs_model

    return HarnessMetrics(
        session_id=f"claude_{state.session_id}",
        model=model,
        tokens=usage.tokens,
        session_start_ms=state.start_ms,
        latest_event_ms=state.latest_ms,
        cli_version=state.cli_version,
        cache_read_tokens=usage.cache_read,
        cache_write_tokens=usage.cache_write,
        prompt_tokens=usage.prompt,
        has_cache_data=usage.has_cache,
    )
