# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Gemini CLI session metrics collector."""

from __future__ import annotations

import hashlib
import os
from pathlib import Path
from typing import Any

from gh_signature_metrics.common import (
    RECENT_WINDOW_SECONDS,
    HarnessMetrics,
    UsageCounts,
    file_mtime_ms,
    has_any_key,
    in_window,
    is_regular_file,
    parse_ts_ms,
    read_json_dict,
    strip_prefix,
    to_int,
    update_bounds,
)


def _tmp_root() -> Path | None:
    gem_home = os.environ.get("GEMINI_CLI_HOME", "").strip()
    root = (Path(gem_home).expanduser() if gem_home else Path.home() / ".gemini") / "tmp"
    return root if root.is_dir() and not root.is_symlink() else None


def _iter_sessions(base: Path) -> list[Path]:
    if not base.is_dir() or base.is_symlink():
        return []
    found: list[Path] = []
    for dirpath, _dirnames, filenames in os.walk(base, followlinks=False):
        for name in filenames:
            if name.startswith("session-") and name.endswith(".json"):
                p = Path(dirpath) / name
                if is_regular_file(p):
                    found.append(p)
    found.sort(key=file_mtime_ms, reverse=True)
    return found


def _find_by_id(candidates: list[Path], sid: str) -> tuple[Path, dict[str, Any]] | None:
    for path in candidates:
        data = read_json_dict(path)
        if data is not None and str(data.get("sessionId") or "") == sid:
            return (path, data)
    return None


def _find_by_dirs(root: Path, target_dirs: list[str]) -> tuple[Path, dict[str, Any]] | None:
    for d in target_dirs:
        digest = hashlib.sha256(d.encode("utf-8")).hexdigest()
        scoped = _iter_sessions(root / digest / "chats")
        data = read_json_dict(scoped[0]) if scoped else None
        if data is not None:
            return (scoped[0], data)
    return None


def _locate(explicit_id: str, target_dirs: list[str], now_ms: int) -> tuple[Path, dict[str, Any]] | None:
    root = _tmp_root()
    if root is None:
        return None
    raw_id = explicit_id or os.environ.get("GEMINI_SESSION_ID", "")
    sid = strip_prefix(raw_id.strip(), ("gemini_",))
    all_sessions = _iter_sessions(root) if sid else []
    found = _find_by_id(all_sessions, sid) if sid else None
    if found is None:
        found = _find_by_dirs(root, target_dirs)
    if found is None:
        sessions = all_sessions or _iter_sessions(root)
        cutoff_ms = now_ms - (RECENT_WINDOW_SECONDS * 1000)
        if sessions and file_mtime_ms(sessions[0]) >= cutoff_ms:
            data = read_json_dict(sessions[0])
            found = (sessions[0], data) if data is not None else None
    return found


def _msg_usage(msg: dict[str, Any]) -> UsageCounts:
    tok_obj = msg.get("tokens")
    if not isinstance(tok_obj, dict):
        return UsageCounts()
    raw_in = to_int(tok_obj.get("input"))
    out = to_int(tok_obj.get("output"))
    cached = to_int(tok_obj.get("cached"))
    thoughts = to_int(tok_obj.get("thoughts"))
    tool = to_int(tok_obj.get("tool"))
    raw_total = to_int(tok_obj.get("total"))
    inclusive_sum = raw_in + out + thoughts + tool
    disjoint_sum = inclusive_sum + cached
    # Real Gemini CLI input includes cached tokens (total == inclusive_sum);
    # keep disjoint fixtures (total == disjoint_sum) accurate without double-counting.
    if raw_total > 0 and cached > 0 and raw_total == disjoint_sum:
        prompt = raw_in + cached
        total = raw_total
    else:
        prompt = max(raw_in, cached)
        total = max(raw_total, prompt + out + thoughts + tool)
    return UsageCounts(
        tokens=total,
        cache_read=cached,
        cache_write=0,
        prompt=prompt,
        has_cache=has_any_key(tok_obj, ("cached",)),
    )


def collect_gemini(explicit_id: str, target_dirs: list[str], since_ms: int, now_ms: int) -> HarnessMetrics:
    located = _locate(explicit_id, target_dirs, now_ms)
    if located is None:
        return HarnessMetrics()
    path, data = located
    sid = str(data.get("sessionId") or path.stem).strip()
    start_ms = parse_ts_ms(data.get("startTime"))
    latest_ms = parse_ts_ms(data.get("lastUpdated"))
    model_any = ""
    model_window = ""
    usage = UsageCounts()
    messages = data.get("messages")
    for msg in messages if isinstance(messages, list) else []:
        if not isinstance(msg, dict):
            continue
        ts = parse_ts_ms(msg.get("timestamp"))
        start_ms, latest_ms = update_bounds(start_ms, latest_ms, ts)
        m_name = str(msg.get("model") or "").strip()
        model_any = m_name or model_any
        if in_window(ts, since_ms):
            model_window = m_name or model_window
            usage = usage.add(_msg_usage(msg))
    return HarnessMetrics(
        session_id=f"gemini_{sid}",
        model=model_window or model_any,
        tokens=usage.tokens,
        session_start_ms=start_ms,
        latest_event_ms=latest_ms,
        cache_read_tokens=usage.cache_read,
        cache_write_tokens=usage.cache_write,
        prompt_tokens=usage.prompt,
        has_cache_data=usage.has_cache,
    )
