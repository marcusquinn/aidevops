# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Shared read-only filesystem and dataclass helpers for harness metrics."""

from __future__ import annotations

import argparse
import json
import os
import tempfile
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Iterator

from gh_signature_metrics.parsing import extract_semver, parse_ts_ms, to_int

__all__ = [
    "RECENT_WINDOW_SECONDS",
    "HarnessMetrics",
    "dir_candidates",
    "extract_semver",
    "file_mtime_ms",
    "in_window",
    "is_regular_file",
    "is_safe_id",
    "iter_jsonl",
    "norm_dir",
    "parse_ts_ms",
    "read_json_dict",
    "sanitize_field",
    "strip_prefix",
    "to_int",
    "update_bounds",
]

RECENT_WINDOW_SECONDS = 600
_EXCLUDED_DIRS = frozenset({
    os.sep,
    tempfile.gettempdir().rstrip(os.sep),
    os.path.join(os.sep, "tmp"),
    os.path.join(os.sep, "private", "tmp"),
    os.path.join(os.sep, "var", "tmp"),
})


@dataclass
class HarnessMetrics:
    session_id: str = ""
    model: str = ""
    tokens: int = 0
    session_start_ms: int = 0
    latest_event_ms: int = 0
    cli_version: str = ""
    session_type: str = ""


def norm_dir(raw: str) -> str:
    if not raw:
        return ""
    try:
        return os.path.realpath(raw)
    except OSError:
        return os.path.normpath(raw)


def dir_candidates(args: argparse.Namespace) -> list[str]:
    result: list[str] = []
    seen: set[str] = set()
    for item in (args.cwd, args.repo_root, args.main_worktree):
        if not item:
            continue
        for variant in (item.rstrip("/"), norm_dir(item).rstrip("/")):
            if variant and variant not in _EXCLUDED_DIRS and variant not in seen:
                seen.add(variant)
                result.append(variant)
    return result


def is_regular_file(path: Path) -> bool:
    try:
        return path.is_file() and not path.is_symlink()
    except OSError:
        return False


def file_mtime_ms(path: Path) -> int:
    try:
        return int(path.stat().st_mtime * 1000)
    except OSError:
        return 0


def read_json_dict(path: Path) -> dict[str, Any] | None:
    if not is_regular_file(path):
        return None
    try:
        data = json.loads(path.read_text(encoding="utf-8", errors="replace"))
        return data if isinstance(data, dict) else None
    except (OSError, ValueError):
        return None


def iter_jsonl(path: Path) -> Iterator[dict[str, Any]]:
    if not is_regular_file(path):
        return
    try:
        with path.open("r", encoding="utf-8", errors="replace") as handle:
            for line in handle:
                obj = _parse_jsonl_line(line)
                if obj is not None:
                    yield obj
    except OSError:
        return


def _parse_jsonl_line(line: str) -> dict[str, Any] | None:
    if not line.strip():
        return None
    try:
        obj = json.loads(line)
        return obj if isinstance(obj, dict) else None
    except ValueError:
        return None


def strip_prefix(value: str, prefixes: tuple[str, ...]) -> str:
    for prefix in prefixes:
        if value.startswith(prefix):
            return value[len(prefix):]
    return value


def sanitize_field(value: Any) -> str:
    return str(value or "").replace("\r", " ").replace("\n", " ").strip()


def update_bounds(start_ms: int, latest_ms: int, ts: int) -> tuple[int, int]:
    if ts <= 0:
        return (start_ms, latest_ms)
    new_start = ts if (start_ms == 0 or ts < start_ms) else start_ms
    new_latest = ts if ts > latest_ms else latest_ms
    return (new_start, new_latest)


def in_window(ts: int, since_ms: int) -> bool:
    return since_ms <= 0 or ts <= 0 or ts >= since_ms


def is_safe_id(value: str) -> bool:
    return bool(value) and "/" not in value and "\\" not in value and value not in (".", "..")
