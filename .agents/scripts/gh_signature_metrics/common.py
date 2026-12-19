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
    "UsageCounts",
    "dir_candidates",
    "extract_semver",
    "file_mtime_ms",
    "has_any_key",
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
    "window_usage",
]

RECENT_WINDOW_SECONDS = 600
_EXCLUDED_DIRS = frozenset({
    os.sep,
    tempfile.gettempdir().rstrip(os.sep),
    os.path.join(os.sep, "tmp"),
    os.path.join(os.sep, "private", "tmp"),
    os.path.join(os.sep, "var", "tmp"),
})


@dataclass(frozen=True)
class UsageCounts:
    tokens: int = 0
    cache_read: int = 0
    cache_write: int = 0
    prompt: int = 0
    has_cache: bool = False

    def add(self, other: UsageCounts) -> UsageCounts:
        return UsageCounts(
            tokens=self.tokens + other.tokens,
            cache_read=self.cache_read + other.cache_read,
            cache_write=self.cache_write + other.cache_write,
            prompt=self.prompt + other.prompt,
            has_cache=self.has_cache or other.has_cache,
        )

    def delta(self, prev: UsageCounts) -> UsageCounts:
        prompt = max(self.prompt - prev.prompt, 0)
        cache_read = min(max(self.cache_read - prev.cache_read, 0), prompt)
        cache_write = max(self.cache_write - prev.cache_write, 0)
        return UsageCounts(
            tokens=max(self.tokens - prev.tokens, 0),
            cache_read=cache_read,
            cache_write=cache_write,
            prompt=prompt,
            has_cache=(self.has_cache or prev.has_cache) and prompt > 0,
        )


@dataclass
class HarnessMetrics:
    session_id: str = ""
    model: str = ""
    tokens: int = 0
    session_start_ms: int = 0
    latest_event_ms: int = 0
    cli_version: str = ""
    session_type: str = ""
    cache_read_tokens: int = 0
    cache_write_tokens: int = 0
    prompt_tokens: int = 0
    has_cache_data: bool = False


def has_any_key(mapping: dict[str, Any], keys: tuple[str, ...]) -> bool:
    for key in keys:
        val = mapping.get(key)
        if val is not None and not isinstance(val, bool):
            return True
    return False


def window_usage(snapshots: list[tuple[int, UsageCounts]], since_ms: int) -> UsageCounts:
    if not snapshots:
        return UsageCounts()
    latest_ts, latest = snapshots[-1]
    if since_ms <= 0:
        return latest
    before = [usage for ts, usage in snapshots if 0 < ts < since_ms]
    if before:
        return latest.delta(before[-1])
    return UsageCounts() if 0 < latest_ts < since_ms else latest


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
