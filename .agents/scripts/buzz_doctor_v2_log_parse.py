# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Bounded OpenCode V2 log parser and plugin session-open timeout reader (GH#43457)."""

from __future__ import annotations

from datetime import datetime, timezone
import json
import os
from pathlib import Path
import re
from typing import Any

from buzz_doctor_worktrees import expand_path
from opencode_db_compat import v2_data_dir

DEFAULT_SESSION_OPEN_BOUND_MS = 60_000
WARN_BOUND_RATIO = 0.5
MAX_LOG_READ_BYTES = 8 * 1024 * 1024

_RELEVANT_MESSAGES = frozenset(
    {"cli starting", "location services booted", "mcp connected", "shutdown started"}
)
_TIMESTAMP_RE = re.compile(r"\btimestamp=(\S+)")
_RUN_RE = re.compile(r"\brun=([A-Za-z0-9._-]+)")
_MESSAGE_RE = re.compile(r'\b(?:message|msg)=("(?:[^"\\]|\\.)*"|\S+)')
_ARGS_RE = re.compile(r'\bargs=("\[(?:[^"\\]|\\.)*\]"|\[[^\s\]]*\])')
_SERVER_RE = re.compile(r"\bserver=([A-Za-z0-9._-]+)")
_DIRECTORY_RE = re.compile(r'\bdirectory=("\S+"|\S+)')
_CONST_MS_RE = re.compile(r"\bconst\s+([A-Z][A-Z0-9_]*_TIMEOUT_MS)\s*=\s*([0-9_]+)\s*;")
_SESSION_NEW_TIMEOUT_RE = re.compile(
    r'"session/new"[\s\S]{0,600}?\b([A-Z][A-Z0-9_]*_TIMEOUT_MS)\b'
)


def empty_v2_cold_start_summary(
    bound_ms: int = DEFAULT_SESSION_OPEN_BOUND_MS,
) -> dict[str, Any]:
    return {
        "log_scanned": False,
        "session_open_bound_ms": bound_ms,
        "warn_threshold_ms": int(bound_ms * WARN_BOUND_RATIO),
        "acp_starts": 0,
        "connected_starts": 0,
        "missing_mcp_starts": 0,
        "agents": {},
    }


def _canonical_path(raw: str) -> str:
    try:
        return os.path.realpath(raw)
    except OSError:
        return raw


def build_worktree_matcher(
    worktrees: list[str], member_by_worktree: dict[str, str] | None
) -> list[tuple[str, str]]:
    mapping = member_by_worktree or {}
    entries = {
        _canonical_path(wt): mapping.get(_canonical_path(wt)) or mapping.get(wt) or Path(wt).name
        for wt in worktrees
        if wt
    }
    return sorted(entries.items(), key=lambda item: len(item[0]), reverse=True)


def match_worktree_member(directory: str, matchers: list[tuple[str, str]]) -> str | None:
    if not directory:
        return None
    real_dir = _canonical_path(directory)
    for real_wt, member in matchers:
        if real_dir == real_wt or real_dir.startswith(real_wt + os.sep):
            return member
    return None


def v2_log_path(home: Path) -> Path:
    configured = os.environ.get("AIDEVOPS_OPENCODE_V2_LOG", "").strip()
    return expand_path(configured) if configured else v2_data_dir(home) / "opencode" / "log" / "opencode.log"


def read_regular_text(path: Path, max_bytes: int = 0) -> str | None:
    try:
        if path.is_symlink() or not path.is_file():
            return None
        if max_bytes <= 0:
            return path.read_text(encoding="utf-8", errors="replace")
        size = path.stat().st_size
        with path.open("rb") as handle:
            if size > max_bytes:
                handle.seek(size - max_bytes)
                handle.readline()
            return handle.read().decode("utf-8", errors="replace")
    except OSError:
        return None


def _timeout_from_plugin_text(text: str) -> int | None:
    constants = {
        name: int(raw_val.replace("_", ""))
        for name, raw_val in _CONST_MS_RE.findall(text)
        if raw_val.replace("_", "").isdigit()
    }
    session_match = _SESSION_NEW_TIMEOUT_RE.search(text)
    chosen = session_match.group(1) if session_match else "REQUEST_TIMEOUT_MS"
    value = constants.get(chosen) or constants.get("REQUEST_TIMEOUT_MS")
    return max(1_000, value) if value is not None else None


def load_session_open_bound_ms(home: Path, agents_dir: Path | None = None) -> int:
    candidates = [home / ".aidevops" / "plugins" / "buzz-aidevops" / "plugin.js"]
    if agents_dir is not None:
        candidates.insert(0, agents_dir / "plugins" / "buzz-aidevops" / "plugin.js")
    for plugin_path in candidates:
        text = read_regular_text(plugin_path)
        bound = _timeout_from_plugin_text(text) if text else None
        if bound is not None:
            return bound
    return DEFAULT_SESSION_OPEN_BOUND_MS


def _parse_timestamp_ms(line: str) -> int | None:
    match = _TIMESTAMP_RE.search(line)
    if not match:
        return None
    raw = match.group(1).strip()
    raw = raw[:-1] + "+00:00" if raw.endswith("Z") else raw
    try:
        dt = datetime.fromisoformat(raw)
    except ValueError:
        return None
    dt = dt.replace(tzinfo=timezone.utc) if dt.tzinfo is None else dt
    return int(dt.timestamp() * 1000)


def _unquote(raw: str) -> str:
    if len(raw) >= 2 and raw[0] == '"' and raw[-1] == '"':
        try:
            decoded = json.loads(raw)
            return decoded if isinstance(decoded, str) else raw[1:-1]
        except ValueError:
            return raw[1:-1]
    return raw


def _field(pattern: re.Pattern[str], line: str) -> str:
    match = pattern.search(line)
    return _unquote(match.group(1)) if match else ""


def _extract_args(line: str) -> list[str]:
    raw = _field(_ARGS_RE, line)
    if not raw:
        return []
    try:
        parsed = json.loads(raw)
    except ValueError:
        return []
    return [str(item) for item in parsed] if isinstance(parsed, list) else []


def parse_v2_log_event(line: str, scan_floor_ms: int) -> dict[str, Any] | None:
    if "timestamp=" not in line:
        return None
    ts_ms = _parse_timestamp_ms(line)
    if ts_ms is None or ts_ms < scan_floor_ms:
        return None
    msg = _field(_MESSAGE_RE, line)
    if msg not in _RELEVANT_MESSAGES:
        return None
    return {
        "ts_ms": ts_ms,
        "msg": msg,
        "run_id": _field(_RUN_RE, line),
        "args": _extract_args(line) if msg == "cli starting" else [],
        "server": _field(_SERVER_RE, line) if msg == "mcp connected" else "",
        "directory": _field(_DIRECTORY_RE, line) if msg in {"location services booted", "mcp connected"} else "",
    }
