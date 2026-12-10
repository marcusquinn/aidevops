# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Read-only collector for Antigravity App, Antigravity CLI (agy), and Antigravity IDE."""

from __future__ import annotations

import json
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
    readonly_sqlite,
    scoped_env_dir,
    to_int,
    utc_hour,
)


def _decode_first_workspace(raw_uris: str) -> str:
    try:
        items = json.loads(raw_uris) if raw_uris else []
    except ValueError:
        return ""
    if not isinstance(items, list):
        return ""
    for item in items:
        if isinstance(item, str) and item.strip():
            return unquote(urlparse(item).path) if item.startswith("file://") else item.strip()
    return ""


def _harness_for_root(root: Path) -> str:
    lower = root.name.lower()
    if "cli" in lower:
        return "agy"
    if "ide" in lower:
        return "antigravity-ide"
    return "antigravity"


def _explicit_roots(raw_value: str) -> list[tuple[str, Path]]:
    found: list[tuple[str, Path]] = []
    for raw in raw_value.split(":"):
        cand = Path(raw.strip()).expanduser() if raw.strip() else None
        if cand is not None and is_safe_dir(cand):
            found.append((_harness_for_root(cand), cand))
    return found


def _dedupe_roots(candidates: list[tuple[str, Path]]) -> list[tuple[str, Path]]:
    roots: list[tuple[str, Path]] = []
    seen: set[Path] = set()
    for harness, path in candidates:
        if not is_safe_dir(path):
            continue
        try:
            resolved = path.resolve()
        except OSError:
            continue
        if resolved not in seen:
            seen.add(resolved)
            roots.append((harness, path))
    return roots


def _root_candidates(home: Path) -> list[tuple[str, Path]]:
    explicit = os.environ.get("PROFILE_HARNESS_ANTIGRAVITY_ROOTS", "").strip()
    if explicit:
        return _explicit_roots(explicit)
    defaults = [
        ("antigravity", home / ".gemini" / "antigravity"),
        ("agy", home / ".gemini" / "antigravity-cli"),
        ("antigravity-ide", home / ".gemini" / "antigravity-ide"),
    ]
    env_dir = scoped_env_dir("ANTIGRAVITY_APP_DATA_DIR", home)
    if env_dir is not None:
        defaults.insert(0, (_harness_for_root(env_dir), env_dir))
    return _dedupe_roots(defaults)


def _summary_entry(row: tuple[Any, ...]) -> tuple[str, dict[str, Any]] | None:
    cid = str(row[0] or "").strip()
    if not cid:
        return None
    return cid, {
        "title": str(row[1] or "").strip(),
        "directory": _decode_first_workspace(str(row[2] or "")),
        "parent_id": str(row[3] or "").strip(),
        "agent_name": str(row[4] or "").strip(),
        "source": str(row[5] or "").strip(),
    }


def _load_summaries(root: Path) -> dict[str, dict[str, Any]]:
    conn = readonly_sqlite(root / "conversation_summaries.db", timeout=2.0)
    if conn is None:
        return {}
    try:
        cols = {row[1] for row in conn.execute("PRAGMA table_info(conversation_summaries)")}
        if "conversation_id" not in cols:
            return {}
        opt = ("title", "workspace_uris", "parent_conversation_id", "agent_name", "source")
        select_cols = ["conversation_id"] + [c if c in cols else "''" for c in opt]
        query = f"SELECT {', '.join(select_cols)} FROM conversation_summaries"  # nosec B608 - constant allowlist
        summaries: dict[str, dict[str, Any]] = {}
        for row in conn.execute(query):
            entry = _summary_entry(row)
            if entry is not None:
                summaries[entry[0]] = entry[1]
        return summaries
    except sqlite3.Error:
        return {}
    finally:
        conn.close()


def discover_sources(home: Path) -> list[tuple[str, Path, dict[str, Any]]]:
    """Return ``(harness, transcript_path, metadata)`` entries across Antigravity roots."""
    sources: list[tuple[str, Path, dict[str, Any]]] = []
    for harness, root in _root_candidates(home):
        brain = root / "brain"
        if not is_safe_dir(brain):
            continue
        summaries = _load_summaries(root)
        try:
            conv_dirs = sorted(brain.iterdir())
        except OSError:
            continue
        for conv_dir in conv_dirs:
            if not is_safe_dir(conv_dir):
                continue
            tr = conv_dir / ".system_generated" / "logs" / "transcript.jsonl"
            if is_regular_file(tr):
                meta = dict(summaries.get(conv_dir.name) or {})
                meta["conv_id"] = conv_dir.name
                sources.append((harness, tr, meta))
    return sources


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


def _build_antigravity_session(
    harness: str,
    session_id: str,
    meta: dict[str, Any],
    turns: list[tuple[str, int, int]],
    has_user_input: bool,
) -> SessionTiming:
    human, machine, first_ms, last_ms = intervals_from_turns(turns)
    is_child = bool(meta.get("parent_id") or meta.get("agent_name"))
    is_worker = is_child or (harness == "agy" and not has_user_input)
    return SessionTiming(
        session_id=session_id,
        harness=harness,
        title=str(meta.get("title") or ""),
        directory=str(meta.get("directory") or ""),
        is_worker=is_worker,
        human=[] if is_child else human,
        machine=machine,
        first=first_ms,
        last=last_ms,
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

    sessions = [_build_antigravity_session(harness, session_id, meta, turns, has_user_input)] if turns else []
    return ParsedSource(usage=collapse_usage_rows(usage_rows), sessions=sessions)
