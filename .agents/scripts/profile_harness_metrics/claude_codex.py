# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Read-only collectors for Claude Code and Codex CLI/Desktop session transcripts."""

from __future__ import annotations

import os
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

from profile_harness_metrics.common import (
    STEP_DURATION_CAP_MS,
    ParsedSource,
    SessionTiming,
    UsageRow,
    collapse_usage_rows,
    file_mtime_ms,
    intervals_from_turns,
    is_regular_file,
    is_safe_dir,
    is_synthetic_model,
    iter_jsonl,
    normalize_model,
    parse_ts_ms,
    scoped_env_dir,
    to_int,
    utc_hour,
)


def _walk_jsonl(base: Path) -> list[Path]:
    if not is_safe_dir(base):
        return []
    found: list[Path] = []
    for dirpath, dirnames, filenames in os.walk(base, followlinks=False):
        dirnames[:] = sorted(d for d in dirnames if not (Path(dirpath) / d).is_symlink())
        for name in sorted(filenames):
            if name.endswith(".jsonl"):
                candidate = Path(dirpath) / name
                if is_regular_file(candidate):
                    found.append(candidate)
    return found


def _bounded_dur(ts: int, prev_ts: int) -> int:
    if ts > 0 and prev_ts > 0 and 0 < ts - prev_ts <= STEP_DURATION_CAP_MS:
        return ts - prev_ts
    return 0


# =============================================================================
# Claude Code (~/.claude/projects/**/*.jsonl)
# =============================================================================

def discover_claude_sources(home: Path) -> list[tuple[str, Path, dict[str, Any]]]:
    config_dir = scoped_env_dir("CLAUDE_CONFIG_DIR", home) or (home / ".claude")
    return [("claude-code", path, {}) for path in _walk_jsonl(config_dir / "projects")]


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


def _record_claude_asst_usage(
    state: _ClaudeParseState, mid: str, ts: int, model: str, usage: dict[str, Any], dur: int,
) -> None:
    prev = state.asst_by_id.get(mid)
    if prev is not None and to_int(usage.get("output_tokens")) < to_int(prev[2].get("output_tokens")):
        return
    eff_ts = ts or (prev[0] if prev else state.fallback_ms)
    eff_dur = dur or (prev[3] if prev else 0)
    state.asst_by_id[mid] = (eff_ts, model, usage, eff_dur)


def _apply_claude_assistant(
    state: _ClaudeParseState, record: dict[str, Any], msg: dict[str, Any], ts: int, idx: int,
) -> None:
    dur = _bounded_dur(ts, state.prev_req_start_ts)
    if ts > 0:
        state.turns.append(("assistant", ts - dur if dur else ts, ts))
        state.prev_req_start_ts = ts
    usage = msg.get("usage")
    model = normalize_model(str(msg.get("model") or ""), "claude-code")
    if not isinstance(usage, dict) or is_synthetic_model(model):
        return
    mid = str(msg.get("id") or record.get("uuid") or f"idx_{idx}")
    _record_claude_asst_usage(state, mid, ts, model, usage, dur)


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
        if in_tok + out_tok + cr_tok + cw_tok == 0:
            continue
        rows.append(UsageRow(
            harness="claude-code",
            hour=hour,
            model=model,
            session_id=session_id,
            requests=1,
            input_tokens=in_tok,
            output_tokens=out_tok,
            cache_read_tokens=cr_tok,
            cache_write_tokens=cw_tok,
            duration_ms=float(to_int(latest.get("totalAPIDuration"))),
            duration_invalid=0,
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
    usage_rows: list[UsageRow] = []
    if state.asst_by_id:
        for ts, model, usage, dur in state.asst_by_id.values():
            usage_rows.append(UsageRow(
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
                duration_invalid=0,
            ))
    else:
        usage_rows = _claude_cost_state_rows(state.cost_states, session_id, state.fallback_ms)

    sessions: list[SessionTiming] = []
    if state.turns:
        human, machine, first_ms, last_ms = intervals_from_turns(state.turns)
        sessions.append(SessionTiming(
            session_id=session_id,
            harness="claude-code",
            title=state.title,
            directory=state.directory,
            is_worker=state.is_sidechain,
            human=[] if state.is_sidechain else human,
            machine=machine,
            first=first_ms,
            last=last_ms,
        ))
    return ParsedSource(usage=collapse_usage_rows(usage_rows), sessions=sessions)


# =============================================================================
# Codex (~/.codex/sessions/**/*.jsonl & archived_sessions/**/*.jsonl)
# =============================================================================

def discover_codex_sources(home: Path) -> list[tuple[str, Path, dict[str, Any]]]:
    codex_home = scoped_env_dir("CODEX_HOME", home) or (home / ".codex")
    found: list[tuple[str, Path, dict[str, Any]]] = []
    for sub in ("sessions", "archived_sessions"):
        for path in _walk_jsonl(codex_home / sub):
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


def _record_codex_assistant_turn(state: _CodexParseState, ts: int, dur: int) -> None:
    if ts > 0:
        state.turns.append(("assistant", ts - dur if dur else ts, ts))
        state.prev_req_start_ts = ts


def _apply_codex_token_usage(state: _CodexParseState, pl: dict[str, Any], ts: int, idx: int) -> None:
    usage = pl.get("usage")
    if not isinstance(usage, dict):
        return
    dur = _bounded_dur(ts, state.prev_req_start_ts)
    resp_id = str(pl.get("response_id") or f"idx_{idx}")
    prev = state.tur_by_resp.get(resp_id)
    if prev is None or _usage_total_hint(usage) >= _usage_total_hint(prev[2]):
        state.tur_by_resp[resp_id] = (ts or state.fallback_ms, state.current_model, usage, dur)
    _record_codex_assistant_turn(state, ts, dur)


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
    dur = _bounded_dur(ts, state.prev_req_start_ts)
    state.tc_events.append((ts or state.fallback_ms, state.current_model, ltu, dur))
    if not state.tur_by_resp:
        _record_codex_assistant_turn(state, ts, dur)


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
        _record_codex_assistant_turn(state, ts, _bounded_dur(ts, state.prev_req_start_ts))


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


def _apply_codex_turn_context(state: _CodexParseState, pl: dict[str, Any]) -> None:
    if pl.get("model"):
        state.current_model = str(pl["model"]).strip()
    if pl.get("cwd") and not state.directory:
        state.directory = str(pl["cwd"])


def _apply_codex_record(state: _CodexParseState, record: dict[str, Any], idx: int) -> None:
    pl = record.get("payload")
    if not isinstance(pl, dict):
        return
    rec_type = record.get("type")
    if rec_type == "session_meta":
        _apply_codex_meta(state, pl)
    elif rec_type == "turn_context":
        _apply_codex_turn_context(state, pl)
    elif rec_type == "token_usage_record":
        _apply_codex_token_usage(state, pl, parse_ts_ms(record.get("timestamp")), idx)
    elif rec_type == "event_msg":
        _apply_codex_event_msg(state, pl, parse_ts_ms(record.get("timestamp")))
    elif rec_type == "response_item":
        _apply_codex_response_item(state, pl, parse_ts_ms(record.get("timestamp")))


def _codex_usage_row(
    session_id: str, ts: int, fallback_ms: int, model: str, usage: dict[str, Any], dur_ms: int,
) -> UsageRow | None:
    norm_model = normalize_model(model, "codex")
    if is_synthetic_model(norm_model):
        return None
    raw_in = to_int(usage.get("input_tokens"))
    cache_read = to_int(usage.get("cached_input_tokens"))
    cache_write = to_int(usage.get("cache_write_input_tokens"))
    # OpenAI/Codex input_tokens includes cached_input_tokens; store uncached input.
    uncached_in = max(0, raw_in - cache_read)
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
        duration_invalid=0,
    )


def _is_codex_worker(originator: str) -> bool:
    lower = originator.lower()
    return any(tok in lower for tok in ("exec", "headless", "acp"))


def parse_codex_source(path: Path) -> ParsedSource:
    state = _CodexParseState(thread_id=path.stem, fallback_ms=file_mtime_ms(path))
    for idx, record in enumerate(iter_jsonl(path)):
        _apply_codex_record(state, record, idx)

    session_id = f"codex_{state.thread_id}"
    usage_rows: list[UsageRow] = []
    source_events = list(state.tur_by_resp.values()) if state.tur_by_resp else state.tc_events
    for ts, model, usage, dur in source_events:
        row = _codex_usage_row(session_id, ts, state.fallback_ms, model, usage, dur)
        if row is not None:
            usage_rows.append(row)

    sessions: list[SessionTiming] = []
    if state.turns:
        human, machine, first_ms, last_ms = intervals_from_turns(state.turns)
        is_worker = _is_codex_worker(f"{state.originator} {state.source}")
        sessions.append(SessionTiming(
            session_id=session_id,
            harness="codex",
            title="",
            directory=state.directory,
            is_worker=is_worker,
            human=[] if is_worker else human,
            machine=machine,
            first=first_ms,
            last=last_ms,
        ))
    return ParsedSource(usage=collapse_usage_rows(usage_rows), sessions=sessions)
