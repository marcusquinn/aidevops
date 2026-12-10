# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Shared read-only primitives for multi-harness profile metrics collection."""

from __future__ import annotations

import datetime as dt
import json
import os
import re
import sqlite3
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Iterator

UTC = dt.timezone.utc
HUMAN_GAP_CAP_MS = 3_600_000
STEP_DURATION_CAP_MS = 600_000

HARNESS_LABELS: dict[str, str] = {
    "opencode": "OpenCode",
    "opencode-v2": "OpenCode 2",
    "antigravity": "Antigravity",
    "agy": "Antigravity CLI (agy)",
    "antigravity-ide": "Antigravity IDE",
    "claude-code": "Claude Code",
    "codex": "Codex",
    "amp": "Amp",
    "hermes": "Hermes",
    "pi": "Pi",
    "gemini-cli": "Gemini CLI",
}

_ANTIGRAVITY_HARNESSES = frozenset({"antigravity", "agy", "antigravity-ide"})
_ANTIGRAVITY_EFFORT_RE = re.compile(r"-(?:tiered-)?(?:minimal|low|medium|high|xhigh)$")
_DATE_SUFFIX_RE = re.compile(r"-\d{8}$")
_SYNTHETIC_EXACT = frozenset({"fake-model", "test-model", "mock-model"})


@dataclass
class UsageRow:
    harness: str
    hour: str
    model: str
    session_id: str
    requests: int = 0
    input_tokens: int = 0
    output_tokens: int = 0
    cache_read_tokens: int = 0
    cache_write_tokens: int = 0
    duration_ms: float = 0.0
    duration_invalid: int = 0


@dataclass
class SessionTiming:
    session_id: str
    harness: str
    title: str = ""
    directory: str = ""
    is_worker: bool = False
    human: list[list[int]] = field(default_factory=list)
    machine: list[list[int]] = field(default_factory=list)
    first: int = 0
    last: int = 0

    def to_dict(self) -> dict[str, Any]:
        return {
            "session_id": self.session_id,
            "harness": self.harness,
            "title": self.title,
            "directory": self.directory,
            "is_worker": self.is_worker,
            "human": self.human,
            "machine": self.machine,
            "first": self.first,
            "last": self.last,
        }


@dataclass
class ParsedSource:
    usage: list[UsageRow] = field(default_factory=list)
    sessions: list[SessionTiming] = field(default_factory=list)


def is_regular_file(path: Path) -> bool:
    try:
        return path.is_file() and not path.is_symlink()
    except OSError:
        return False


def is_safe_dir(path: Path) -> bool:
    try:
        return path.is_dir() and not path.is_symlink()
    except OSError:
        return False


def path_within(candidate: Path, parent: Path) -> bool:
    try:
        candidate.resolve().relative_to(parent.resolve())
        return True
    except (OSError, ValueError):
        return False


def scoped_env_dir(var_name: str, home: Path) -> Path | None:
    """Return expanded env dir only when it resides within ``home``."""
    raw = os.environ.get(var_name, "").strip()
    if not raw:
        return None
    candidate = Path(raw).expanduser()
    if not is_safe_dir(candidate) or not path_within(candidate, home):
        return None
    return candidate


def to_int(value: Any) -> int:
    if isinstance(value, bool) or value is None:
        return 0
    try:
        parsed = int(float(value))
    except (TypeError, ValueError, OverflowError):
        return 0
    return parsed if parsed > 0 else 0


def _numeric_to_ms(value: float) -> int:
    if value <= 0:
        return 0
    return int(value * 1000) if value < 1e11 else int(value)


def _iso_to_ms(text: str) -> int:
    try:
        parsed = dt.datetime.fromisoformat(text.replace("Z", "+00:00"))
        if parsed.tzinfo is None:
            parsed = parsed.replace(tzinfo=UTC)
        return max(0, int(parsed.timestamp() * 1000))
    except (OSError, OverflowError, TypeError, ValueError):
        return 0


def parse_ts_ms(value: Any) -> int:
    """Parse an ISO-8601 string or epoch s/ms number into epoch milliseconds."""
    if isinstance(value, bool) or value is None:
        return 0
    if isinstance(value, (int, float)):
        return _numeric_to_ms(float(value))
    text = str(value).strip()
    if not text:
        return 0
    try:
        return _numeric_to_ms(float(text))
    except ValueError:
        return _iso_to_ms(text)


def file_mtime_ms(path: Path) -> int:
    try:
        return int(path.stat().st_mtime * 1000)
    except OSError:
        return 0


def utc_hour(ts_ms: int) -> str:
    if ts_ms <= 0:
        return ""
    try:
        seconds = min(253402300799.0, max(0.0, ts_ms / 1000.0))
        return dt.datetime.fromtimestamp(seconds, UTC).strftime("%Y-%m-%dT%H")
    except (OSError, OverflowError, ValueError):
        return ""


def is_synthetic_model(model: str) -> bool:
    cleaned = str(model or "").strip().lower()
    if not cleaned:
        return True
    if cleaned in _SYNTHETIC_EXACT:
        return True
    return cleaned.startswith("<") or cleaned.startswith("fake-") or cleaned.startswith("mock-")


def normalize_model(model: str, harness: str = "") -> str:
    cleaned = str(model or "").strip()
    if not cleaned:
        return ""
    cleaned = _DATE_SUFFIX_RE.sub("", cleaned)
    if harness in _ANTIGRAVITY_HARNESSES:
        stripped = _ANTIGRAVITY_EFFORT_RE.sub("", cleaned)
        if stripped:
            cleaned = stripped
    return cleaned


def iter_jsonl(path: Path) -> Iterator[dict[str, Any]]:
    if not is_regular_file(path):
        return
    try:
        with path.open("r", encoding="utf-8", errors="replace") as handle:
            for line in handle:
                if not line.strip():
                    continue
                try:
                    obj = json.loads(line)
                except ValueError:
                    continue
                if isinstance(obj, dict):
                    yield obj
    except OSError:
        return


def read_json_dict(path: Path) -> dict[str, Any] | None:
    if not is_regular_file(path):
        return None
    try:
        data = json.loads(path.read_text(encoding="utf-8", errors="replace"))
        return data if isinstance(data, dict) else None
    except (OSError, ValueError):
        return None


def readonly_sqlite(db_path: Path, timeout: float = 2.0) -> sqlite3.Connection | None:
    if not is_regular_file(db_path):
        return None
    try:
        uri = db_path.resolve().as_uri() + "?mode=ro"
        return sqlite3.connect(uri, uri=True, timeout=timeout)
    except (OSError, sqlite3.Error):
        return None


def collapse_usage_rows(rows: list[UsageRow]) -> list[UsageRow]:
    """Sum usage rows sharing ``(harness, hour, model, session_id)``."""
    grouped: dict[tuple[str, str, str, str], UsageRow] = {}
    for row in rows:
        if row.requests <= 0 or is_synthetic_model(row.model):
            continue
        key = (row.harness, row.hour, row.model, row.session_id)
        existing = grouped.get(key)
        if existing is None:
            grouped[key] = UsageRow(
                harness=row.harness,
                hour=row.hour,
                model=row.model,
                session_id=row.session_id,
                requests=row.requests,
                input_tokens=row.input_tokens,
                output_tokens=row.output_tokens,
                cache_read_tokens=row.cache_read_tokens,
                cache_write_tokens=row.cache_write_tokens,
                duration_ms=row.duration_ms,
                duration_invalid=row.duration_invalid,
            )
            continue
        existing.requests += row.requests
        existing.input_tokens += row.input_tokens
        existing.output_tokens += row.output_tokens
        existing.cache_read_tokens += row.cache_read_tokens
        existing.cache_write_tokens += row.cache_write_tokens
        existing.duration_ms += row.duration_ms
        existing.duration_invalid += row.duration_invalid
    return list(grouped.values())


def _record_turn_interval(
    role: str,
    start_ms: int,
    end_eff: int,
    prev_role: str,
    prev_end: int,
    human: list[list[int]],
    machine: list[list[int]],
) -> None:
    if role == "user" and prev_role == "assistant" and prev_end > 0:
        if 0 < start_ms - prev_end <= HUMAN_GAP_CAP_MS:
            human.append([prev_end, start_ms])
    elif role == "assistant" and end_eff > start_ms:
        machine.append([start_ms, end_eff])


def intervals_from_turns(
    turns: list[tuple[str, int, int]],
) -> tuple[list[list[int]], list[list[int]], int, int]:
    """Build ``(human, machine, first_ms, last_ms)`` from ordered ``(role, start, end)`` turns."""
    human: list[list[int]] = []
    machine: list[list[int]] = []
    first_ms = 0
    last_ms = 0
    prev_role = ""
    prev_end = 0
    for role, start_ms, end_ms in sorted(turns, key=lambda item: (item[1], item[2])):
        if start_ms <= 0:
            continue
        end_eff = max(start_ms, end_ms)
        first_ms = start_ms if first_ms == 0 else min(first_ms, start_ms)
        last_ms = max(last_ms, end_eff)
        _record_turn_interval(role, start_ms, end_eff, prev_role, prev_end, human, machine)
        prev_role, prev_end = role, end_eff
    return human, machine, first_ms, last_ms
