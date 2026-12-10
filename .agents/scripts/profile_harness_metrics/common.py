# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Shared read-only primitives and dataclasses for multi-harness profile metrics."""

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


def bounded_step(ts_ms: int, prev_ts_ms: int) -> int:
    if ts_ms > 0 and prev_ts_ms > 0 and 0 < ts_ms - prev_ts_ms <= STEP_DURATION_CAP_MS:
        return ts_ms - prev_ts_ms
    return 0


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
    if not cleaned or cleaned in _SYNTHETIC_EXACT:
        return True
    return cleaned.startswith("<") or cleaned.startswith("fake-") or cleaned.startswith("mock-")


def normalize_model(model: str, harness: str = "") -> str:
    cleaned = _DATE_SUFFIX_RE.sub("", str(model or "").strip())
    if not cleaned:
        return ""
    if harness in _ANTIGRAVITY_HARNESSES:
        cleaned = _ANTIGRAVITY_EFFORT_RE.sub("", cleaned) or cleaned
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


def _matches_file(dirpath: str, name: str, suffix: str, prefix: str) -> Path | None:
    if not name.endswith(suffix) or (prefix and not name.startswith(prefix)):
        return None
    candidate = Path(dirpath) / name
    return candidate if is_regular_file(candidate) else None


def walk_matching(base: Path, suffix: str, prefix: str = "") -> list[Path]:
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
