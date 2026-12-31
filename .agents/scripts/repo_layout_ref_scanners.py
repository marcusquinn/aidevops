# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Bounded read-only file scanners for out-of-repo layout migration references."""

from __future__ import annotations

import json
import os
from pathlib import Path
import plistlib
from typing import Any

from repo_layout_ref_match import compile_text_patterns, match_path_value

_MAX_JSON_BYTES = 2 * 1024 * 1024
_MAX_TEXT_BYTES = 512 * 1024
_SKIP_DIRS = frozenset({".git", "node_modules", "__pycache__", ".venv"})
_SENSITIVE_KEYS = frozenset(
    {
        "private_key_nsec",
        "auth_tag",
        "password",
        "secret",
        "token",
        "api_key",
        "apikey",
        "authorization",
    }
)
_PLIST_PATH_KEYS = (
    "WorkingDirectory",
    "Program",
    "ProgramArguments",
    "StandardOutPath",
    "StandardErrorPath",
    "EnvironmentVariables",
)


def make_reference_record(
    category: str,
    path: Path,
    location: str,
    source: str,
    destination: str,
) -> dict[str, str]:
    """Build one sanitized external-reference record without leaking file content."""
    return {
        "category": category,
        "disposition": "manual-follow-up",
        "location": location,
        "matched_source": source,
        "path": str(path),
        "suggested_destination": destination,
    }


def _walk_dict(
    mapping: dict[Any, Any],
    location: str,
    ordered_mappings: list[tuple[str, str]],
    home: Path,
    hits: list[tuple[str, str, str]],
) -> None:
    for key, item in mapping.items():
        if isinstance(key, str) and key.lower() not in _SENSITIVE_KEYS:
            child = f"{location}.{key}" if location else key
            walk_structured(item, child, ordered_mappings, home, hits)


def walk_structured(
    value: Any,
    location: str,
    ordered_mappings: list[tuple[str, str]],
    home: Path,
    hits: list[tuple[str, str, str]],
) -> None:
    """Recursively find moved-path strings in decoded JSON/plist objects."""
    if isinstance(value, str):
        matched = match_path_value(value, ordered_mappings, home)
        if matched:
            hits.append((location, matched[0], matched[1]))
        return
    if isinstance(value, list):
        for index, item in enumerate(value):
            walk_structured(item, f"{location}[{index}]", ordered_mappings, home, hits)
        return
    if isinstance(value, dict):
        _walk_dict(value, location, ordered_mappings, home, hits)


def read_bounded_json(path: Path) -> Any | None:
    """Load one bounded non-symlink regular JSON file, returning None on error."""
    if path.is_symlink() or not path.is_file():
        return None
    try:
        if path.stat().st_size > _MAX_JSON_BYTES:
            return None
        return json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None


def scan_text_file(
    path: Path,
    category: str,
    patterns: list[tuple[Any, str, str]],
) -> list[dict[str, str]]:
    """Find line-numbered moved-path matches in one bounded non-binary UTF-8 file."""
    if path.is_symlink() or not path.is_file():
        return []
    try:
        if path.stat().st_size > _MAX_TEXT_BYTES:
            return []
        raw = path.read_bytes()
    except OSError:
        return []
    if b"\x00" in raw:
        return []
    found: list[dict[str, str]] = []
    for lineno, line in enumerate(raw.decode("utf-8", errors="ignore").splitlines(), 1):
        for pattern, source, destination in patterns:
            if pattern.search(line):
                found.append(make_reference_record(category, path, f"line:{lineno}", source, destination))
                break
    return found


def scan_custom_dir(
    root: Path | None,
    ordered_mappings: list[tuple[str, str]],
    home: Path,
) -> list[dict[str, str]]:
    """Scan the personal ~/.aidevops/agents/custom tier for hard-coded moved roots."""
    if root is None:
        return []
    patterns = compile_text_patterns(ordered_mappings, home)
    found: list[dict[str, str]] = []
    for current, dirnames, filenames in os.walk(root, followlinks=False):
        dirnames[:] = sorted(name for name in dirnames if name not in _SKIP_DIRS)
        base = Path(current)
        for filename in sorted(filenames):
            found.extend(scan_text_file(base / filename, "custom-script", patterns))
    return found


def scan_plist(
    path: Path,
    ordered_mappings: list[tuple[str, str]],
    home: Path,
) -> list[dict[str, str]]:
    """Inspect known path-bearing keys of a launchd plist without leaking values."""
    if path.is_symlink() or not path.is_file():
        return []
    try:
        if path.stat().st_size > _MAX_JSON_BYTES:
            return []
        payload = plistlib.loads(path.read_bytes())
    except (OSError, plistlib.InvalidFileException, ValueError):
        return []
    if not isinstance(payload, dict):
        return []
    hits: list[tuple[str, str, str]] = []
    for key in _PLIST_PATH_KEYS:
        if key in payload:
            walk_structured(payload[key], key, ordered_mappings, home, hits)
    return [make_reference_record("scheduler-unit", path, loc, src, dst) for loc, src, dst in hits]
