# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Read-only collectors for Amp, Pi (pi/pii), Hermes, and Gemini CLI.

Herdr (herdrdev/herdr) is a terminal multiplexer whose managed coding agents
(Claude Code, Codex, OpenCode/OpenCode 2, Pi, Amp) write to their native
session stores and are therefore captured automatically without double-counting.
"""

from __future__ import annotations

import os
import sqlite3
from pathlib import Path
from typing import Any
from urllib.parse import unquote, urlparse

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
    read_json_dict,
    readonly_sqlite,
    scoped_env_dir,
    to_int,
    utc_hour,
)


def _bounded_step(eff_ts: int, prev_ts: int) -> int:
    if eff_ts > 0 and prev_ts > 0 and 0 < eff_ts - prev_ts <= STEP_DURATION_CAP_MS:
        return eff_ts - prev_ts
    return 0


def _matches_file(dirpath: str, name: str, suffix: str, prefix: str) -> Path | None:
    if not name.endswith(suffix):
        return None
    if prefix and not name.startswith(prefix):
        return None
    candidate = Path(dirpath) / name
    return candidate if is_regular_file(candidate) else None


def _walk_matching(base: Path, suffix: str, prefix: str = "") -> list[Path]:
    if not is_safe_dir(base):
        return []
    found: list[Path] = []
    for dirpath, dirnames, filenames in os.walk(base, followlinks=False):
        dirnames[:] = sorted(d for d in dirnames if not (Path(dirpath) / d).is_symlink())
        for name in sorted(filenames):
            match = _matches_file(dirpath, name, suffix, prefix)
            if match is not None:
                found.append(match)
    return found


# =============================================================================
# Amp (~/.local/share/amp/threads/*.json)
# =============================================================================

def discover_amp_sources(home: Path) -> list[tuple[str, Path, dict[str, Any]]]:
    amp_dir = scoped_env_dir("AMP_DATA_DIR", home) or (home / ".local" / "share" / "amp")
    threads = amp_dir / "threads"
    if not is_safe_dir(threads):
        return []
    found: list[tuple[str, Path, dict[str, Any]]] = []
    for entry in sorted(threads.iterdir()):
        if entry.name.endswith(".json") and is_regular_file(entry):
            found.append(("amp", entry, {}))
    return found


def _amp_directory(data: dict[str, Any]) -> str:
    env = data.get("env")
    if not isinstance(env, dict):
        return ""
    initial = env.get("initial")
    trees = initial.get("trees") if isinstance(initial, dict) else None
    if isinstance(trees, list) and trees and isinstance(trees[0], dict):
        uri = str(trees[0].get("uri") or "").strip()
        if uri.startswith("file://"):
            return unquote(urlparse(uri).path)
        return uri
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


def _amp_message_usage(
    msg: dict[str, Any],
    session_id: str,
    created_ms: int,
    ts_by_msg: dict[int, int],
    covered_msg_ids: set[int],
    turns: list[tuple[str, int, int]],
    prev_ts: int,
) -> tuple[UsageRow | None, int]:
    role = str(msg.get("role") or "")
    msg_id = msg.get("messageId")
    ts = ts_by_msg.get(msg_id, 0) if isinstance(msg_id, int) else 0
    if role == "user":
        if ts > 0:
            turns.append(("user", ts, ts))
            return None, ts
        return None, prev_ts
    usage = msg.get("usage") if role == "assistant" else None
    if not isinstance(usage, dict):
        return None, prev_ts
    if isinstance(msg_id, int):
        covered_msg_ids.add(msg_id)
    eff_ts = ts or prev_ts or created_ms
    dur = _bounded_step(eff_ts, prev_ts)
    if eff_ts > 0:
        turns.append(("assistant", eff_ts - dur if dur else eff_ts, eff_ts))
    return _amp_usage_row(session_id, eff_ts, dur, usage), eff_ts or prev_ts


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
        duration_invalid=0,
    )


def _amp_ledger_row(
    ev: dict[str, Any], session_id: str, created_ms: int, covered_msg_ids: set[int],
) -> UsageRow | None:
    to_id = ev.get("toMessageId")
    if isinstance(to_id, int) and to_id in covered_msg_ids:
        return None
    tok = ev.get("tokens")
    model = normalize_model(str(ev.get("model") or ""), "amp")
    if not isinstance(tok, dict) or is_synthetic_model(model):
        return None
    in_tok, out_tok = to_int(tok.get("input")), to_int(tok.get("output"))
    if in_tok + out_tok == 0:
        return None
    ev_ts = parse_ts_ms(ev.get("timestamp")) or created_ms
    return UsageRow(
        harness="amp",
        hour=utc_hour(ev_ts),
        model=model,
        session_id=session_id,
        requests=1,
        input_tokens=in_tok,
        output_tokens=out_tok,
        duration_ms=0.0,
        duration_invalid=0,
    )


def _build_session(
    session_id: str,
    harness: str,
    turns: list[tuple[str, int, int]],
    title: str = "",
    directory: str = "",
    is_worker: bool = False,
) -> list[SessionTiming]:
    if not turns:
        return []
    human, machine, first_ms, last_ms = intervals_from_turns(turns)
    return [SessionTiming(
        session_id=session_id,
        harness=harness,
        title=title,
        directory=directory,
        is_worker=is_worker,
        human=[] if is_worker else human,
        machine=machine,
        first=first_ms,
        last=last_ms,
    )]


def parse_amp_source(path: Path) -> ParsedSource:
    data = read_json_dict(path)
    if data is None:
        return ParsedSource()
    session_id = f"amp_{str(data.get('id') or path.stem).strip()}"
    created_ms = parse_ts_ms(data.get("created")) or file_mtime_ms(path)
    ts_by_msg, ledger_events = _amp_ledger_maps(data)

    usage_rows: list[UsageRow] = []
    covered_msg_ids: set[int] = set()
    turns: list[tuple[str, int, int]] = []
    prev_ts = created_ms

    for msg in data.get("messages") or []:
        if not isinstance(msg, dict):
            continue
        row, prev_ts = _amp_message_usage(msg, session_id, created_ms, ts_by_msg, covered_msg_ids, turns, prev_ts)
        if row is not None:
            usage_rows.append(row)

    for ev in ledger_events:
        row = _amp_ledger_row(ev, session_id, created_ms, covered_msg_ids)
        if row is not None:
            usage_rows.append(row)

    sessions = _build_session(
        session_id, "amp", turns, title=str(data.get("title") or "").strip(), directory=_amp_directory(data),
    )
    return ParsedSource(usage=collapse_usage_rows(usage_rows), sessions=sessions)


# =============================================================================
# Pi (~/.pi/agent/sessions/**/*.jsonl)
# =============================================================================

def discover_pi_sources(home: Path) -> list[tuple[str, Path, dict[str, Any]]]:
    pi_agent = (
        scoped_env_dir("PI_CODING_AGENT_DIR", home)
        or scoped_env_dir("PI_AGENT_DIR", home)
        or (home / ".pi" / "agent")
    )
    return [("pi", path, {}) for path in _walk_matching(pi_agent / "sessions", ".jsonl")]


def _pi_usage_row(
    session_id: str, eff_ts: int, dur: int, msg: dict[str, Any], current_model: str,
) -> UsageRow | None:
    usage = msg.get("usage")
    model = normalize_model(str(msg.get("model") or current_model), "pi")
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
        session_id=session_id,
        requests=1,
        input_tokens=in_tok,
        output_tokens=out_tok,
        cache_read_tokens=cr_tok,
        cache_write_tokens=cw_tok,
        duration_ms=float(dur),
        duration_invalid=0,
    )


def _apply_pi_message(
    msg: dict[str, Any],
    ts: int,
    state: dict[str, Any],
    usage_rows: list[UsageRow],
    turns: list[tuple[str, int, int]],
) -> None:
    role = str(msg.get("role") or "")
    if role == "user":
        if ts > 0:
            turns.append(("user", ts, ts))
            state["prev_ts"] = ts
        return
    if role != "assistant":
        return
    eff_ts = ts or state["prev_ts"] or state["fallback_ms"]
    dur = _bounded_step(eff_ts, state["prev_ts"])
    if eff_ts > 0:
        turns.append(("assistant", eff_ts - dur if dur else eff_ts, eff_ts))
        state["prev_ts"] = eff_ts
    row = _pi_usage_row(f"pi_{state['raw_sid']}", eff_ts, dur, msg, state["model"])
    if row is not None:
        usage_rows.append(row)


def _apply_pi_record(
    record: dict[str, Any],
    state: dict[str, Any],
    usage_rows: list[UsageRow],
    turns: list[tuple[str, int, int]],
) -> None:
    rec_type = str(record.get("type") or "")
    ts = parse_ts_ms(record.get("timestamp"))
    if rec_type == "session":
        state["raw_sid"] = str(record.get("id") or state["raw_sid"]).strip()
        state["directory"] = state["directory"] or str(record.get("cwd") or "")
        state["prev_ts"] = ts or state["prev_ts"]
    elif rec_type == "model_change":
        state["model"] = str(record.get("modelId") or record.get("model") or state["model"]).strip()
    elif rec_type == "message" and isinstance(record.get("message"), dict):
        _apply_pi_message(record["message"], ts, state, usage_rows, turns)


def parse_pi_source(path: Path) -> ParsedSource:
    state: dict[str, Any] = {
        "raw_sid": path.stem,
        "fallback_ms": file_mtime_ms(path),
        "directory": "",
        "model": "",
        "prev_ts": 0,
    }
    usage_rows: list[UsageRow] = []
    turns: list[tuple[str, int, int]] = []
    for record in iter_jsonl(path):
        _apply_pi_record(record, state, usage_rows, turns)
    sessions = _build_session(f"pi_{state['raw_sid']}", "pi", turns, directory=state["directory"])
    return ParsedSource(usage=collapse_usage_rows(usage_rows), sessions=sessions)


# =============================================================================
# Hermes (~/.hermes/state.db & ~/.hermes/profiles/*/state.db)
# =============================================================================

_HERMES_WORKER_SOURCES = frozenset({"cron", "webhook", "github", "gateway-worker", "batch"})


def discover_hermes_sources(home: Path) -> list[tuple[str, Path, dict[str, Any]]]:
    hermes_home = scoped_env_dir("HERMES_HOME", home) or (home / ".hermes")
    if not is_safe_dir(hermes_home):
        return []
    found: list[tuple[str, Path, dict[str, Any]]] = []
    root_db = hermes_home / "state.db"
    if is_regular_file(root_db):
        found.append(("hermes", root_db, {}))
    profiles_dir = hermes_home / "profiles"
    if is_safe_dir(profiles_dir):
        for profile in sorted(profiles_dir.iterdir()):
            if is_safe_dir(profile):
                pdb = profile / "state.db"
                if is_regular_file(pdb):
                    found.append(("hermes", pdb, {"profile": profile.name}))
    return found


def _table_cols(conn: sqlite3.Connection, table: str) -> set[str]:
    return {row[1] for row in conn.execute(f"PRAGMA table_info({table})")}  # nosec B608 - constant table name


def _hermes_model_row(rec: tuple[Any, ...], fallback_ms: int, covered: set[str]) -> UsageRow | None:
    raw_sid = str(rec[0] or "").strip()
    model = normalize_model(str(rec[1] or ""), "hermes")
    if not raw_sid or is_synthetic_model(model):
        return None
    covered.add(raw_sid)
    in_tok = to_int(rec[3])
    out_tok = to_int(rec[4]) + to_int(rec[7])
    cr_tok, cw_tok = to_int(rec[5]), to_int(rec[6])
    if in_tok + out_tok + cr_tok + cw_tok == 0:
        return None
    first_ms = parse_ts_ms(rec[8])
    last_ms = parse_ts_ms(rec[9]) or first_ms or fallback_ms
    dur_ms = max(0, last_ms - first_ms) if (first_ms > 0 and last_ms >= first_ms) else 0
    return UsageRow(
        harness="hermes",
        hour=utc_hour(last_ms),
        model=model,
        session_id=f"hermes_{raw_sid}",
        requests=max(1, to_int(rec[2])),
        input_tokens=in_tok,
        output_tokens=out_tok,
        cache_read_tokens=cr_tok,
        cache_write_tokens=cw_tok,
        duration_ms=float(dur_ms),
        duration_invalid=0,
    )


def _hermes_usage_from_model_table(
    conn: sqlite3.Connection, fallback_ms: int,
) -> tuple[list[UsageRow], set[str]]:
    cols = _table_cols(conn, "session_model_usage")
    if not {"session_id", "model"} <= cols:
        return [], set()

    def col(name: str, default: str = "0") -> str:
        return name if name in cols else default

    call_col = "api_call_count" if "api_call_count" in cols else ("call_count" if "call_count" in cols else "1")
    query = (
        f"SELECT session_id, model, {call_col}, {col('input_tokens')}, "
        f"{col('output_tokens')}, {col('cache_read_tokens')}, {col('cache_write_tokens')}, "
        f"{col('reasoning_tokens')}, {col('first_seen')}, {col('last_seen')} "
        f"FROM session_model_usage"
    )  # nosec B608 - schema-verified constant column names
    rows: list[UsageRow] = []
    covered: set[str] = set()
    for rec in conn.execute(query):
        row = _hermes_model_row(rec, fallback_ms, covered)
        if row is not None:
            rows.append(row)
    return rows, covered


def _hermes_messages_by_session(conn: sqlite3.Connection) -> dict[str, list[tuple[str, int]]]:
    m_cols = _table_cols(conn, "messages")
    if not {"session_id", "role", "timestamp"} <= m_cols:
        return {}
    msgs: dict[str, list[tuple[str, int]]] = {}
    for sid, role, ts in conn.execute("SELECT session_id, role, timestamp FROM messages ORDER BY session_id, timestamp"):
        ms = parse_ts_ms(ts)
        if sid and ms > 0:
            msgs.setdefault(str(sid), []).append((str(role or "").lower(), ms))
    return msgs


def _hermes_fallback_usage_row(rec: tuple[Any, ...], raw_sid: str, start_ms: int, end_ms: int) -> UsageRow | None:
    model = normalize_model(str(rec[2] or ""), "hermes")
    if is_synthetic_model(model):
        return None
    in_tok, out_tok = to_int(rec[9]), to_int(rec[10])
    cr_tok, cw_tok = to_int(rec[11]), to_int(rec[12])
    if in_tok + out_tok + cr_tok + cw_tok == 0:
        return None
    dur_ms = max(0, end_ms - start_ms) if (start_ms > 0 and end_ms >= start_ms) else 0
    return UsageRow(
        harness="hermes",
        hour=utc_hour(end_ms),
        model=model,
        session_id=f"hermes_{raw_sid}",
        requests=max(1, to_int(rec[8]) // 2 or 1),
        input_tokens=in_tok,
        output_tokens=out_tok,
        cache_read_tokens=cr_tok,
        cache_write_tokens=cw_tok,
        duration_ms=float(dur_ms),
        duration_invalid=0,
    )


def _hermes_sessions_and_fallback_usage(
    conn: sqlite3.Connection, covered_usage_sids: set[str], fallback_ms: int,
) -> tuple[list[UsageRow], list[SessionTiming]]:
    s_cols = _table_cols(conn, "sessions")
    if "id" not in s_cols:
        return [], []

    def scol(name: str, default: str = "NULL") -> str:
        return name if name in s_cols else default

    empty = "''"
    s_query = (
        f"SELECT id, {scol('source', empty)}, {scol('model', empty)}, {scol('parent_session_id', empty)}, "
        f"{scol('started_at', '0')}, {scol('ended_at', '0')}, {scol('cwd', empty)}, {scol('title', empty)}, "
        f"{scol('message_count', '0')}, {scol('input_tokens', '0')}, {scol('output_tokens', '0')}, "
        f"{scol('cache_read_tokens', '0')}, {scol('cache_write_tokens', '0')} FROM sessions"
    )  # nosec B608 - schema-verified constant column names
    msgs_by_sid = _hermes_messages_by_session(conn)
    usage_rows: list[UsageRow] = []
    sessions: list[SessionTiming] = []
    for rec in conn.execute(s_query):
        raw_sid = str(rec[0] or "").strip()
        if not raw_sid:
            continue
        start_ms = parse_ts_ms(rec[4])
        end_ms = parse_ts_ms(rec[5]) or start_ms or fallback_ms
        if raw_sid not in covered_usage_sids:
            u_row = _hermes_fallback_usage_row(rec, raw_sid, start_ms, end_ms)
            if u_row is not None:
                usage_rows.append(u_row)
        turns = _hermes_turns(msgs_by_sid.get(raw_sid, []), start_ms, end_ms)
        is_worker = bool(str(rec[3] or "").strip()) or str(rec[1] or "").strip().lower() in _HERMES_WORKER_SOURCES
        sessions.extend(_build_session(
            f"hermes_{raw_sid}", "hermes", turns,
            title=str(rec[7] or "").strip(), directory=str(rec[6] or "").strip(), is_worker=is_worker,
        ))
    return usage_rows, sessions


def _hermes_turns(messages: list[tuple[str, int]], start_ms: int, end_ms: int) -> list[tuple[str, int, int]]:
    turns: list[tuple[str, int, int]] = []
    prev_ts = start_ms
    for role, ts in messages:
        if role == "user":
            turns.append(("user", ts, ts))
            prev_ts = ts
        elif role == "assistant":
            dur = _bounded_step(ts, prev_ts)
            turns.append(("assistant", ts - dur if dur else ts, ts))
            prev_ts = ts
    if not turns and start_ms > 0:
        turns.append(("assistant", start_ms, start_ms + min(STEP_DURATION_CAP_MS, max(0, end_ms - start_ms))))
    return turns


def parse_hermes_source(db_path: Path) -> ParsedSource:
    conn = readonly_sqlite(db_path, timeout=2.0)
    if conn is None:
        return ParsedSource()
    fallback_ms = file_mtime_ms(db_path)
    try:
        model_usage, covered = _hermes_usage_from_model_table(conn, fallback_ms)
        fallback_usage, sessions = _hermes_sessions_and_fallback_usage(conn, covered, fallback_ms)
        return ParsedSource(usage=collapse_usage_rows(model_usage + fallback_usage), sessions=sessions)
    except sqlite3.Error:
        return ParsedSource()
    finally:
        conn.close()


# =============================================================================
# Gemini CLI (~/.gemini/tmp/*/chats/session-*.json)
# =============================================================================

def discover_gemini_cli_sources(home: Path) -> list[tuple[str, Path, dict[str, Any]]]:
    gem_home = scoped_env_dir("GEMINI_CLI_HOME", home) or (home / ".gemini")
    return [("gemini-cli", path, {}) for path in _walk_matching(gem_home / "tmp", ".json", "session-")]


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
        cache_write_tokens=0,
        duration_ms=float(dur),
        duration_invalid=0,
    )


def _apply_gemini_message(
    msg: dict[str, Any],
    session_id: str,
    fallback_ms: int,
    turns: list[tuple[str, int, int]],
    prev_ts: int,
) -> tuple[UsageRow | None, int]:
    mtype = str(msg.get("type") or "").lower()
    ts = parse_ts_ms(msg.get("timestamp"))
    if mtype == "user":
        if ts > 0:
            turns.append(("user", ts, ts))
            return None, ts
        return None, prev_ts
    if mtype != "gemini":
        return None, prev_ts
    eff_ts = ts or prev_ts or fallback_ms
    dur = _bounded_step(eff_ts, prev_ts)
    if eff_ts > 0:
        turns.append(("assistant", eff_ts - dur if dur else eff_ts, eff_ts))
    return _gemini_usage_row(session_id, eff_ts, dur, msg), eff_ts or prev_ts


def parse_gemini_cli_source(path: Path) -> ParsedSource:
    data = read_json_dict(path)
    if data is None:
        return ParsedSource()
    session_id = f"gemini_{str(data.get('sessionId') or path.stem).strip()}"
    fallback_ms = parse_ts_ms(data.get("lastUpdated")) or parse_ts_ms(data.get("startTime")) or file_mtime_ms(path)
    usage_rows: list[UsageRow] = []
    turns: list[tuple[str, int, int]] = []
    prev_ts = parse_ts_ms(data.get("startTime"))

    for msg in data.get("messages") or []:
        if not isinstance(msg, dict):
            continue
        row, prev_ts = _apply_gemini_message(msg, session_id, fallback_ms, turns, prev_ts)
        if row is not None:
            usage_rows.append(row)

    sessions = _build_session(session_id, "gemini-cli", turns)
    return ParsedSource(usage=collapse_usage_rows(usage_rows), sessions=sessions)
