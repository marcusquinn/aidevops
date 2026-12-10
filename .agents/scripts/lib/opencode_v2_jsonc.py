# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Shared V1 OpenCode config path resolution and string-aware JSONC parsing (GH#42590)."""

from __future__ import annotations

import json
from pathlib import Path
from typing import Any


def _strip_jsonc_comments(text: str) -> str:
    """Strip // and /* */ comments while preserving string literals and newlines."""
    out: list[str] = []
    i = 0
    n = len(text)
    in_string = False
    while i < n:
        ch = text[i]
        if in_string:
            out.append(ch)
            if ch == "\\" and i + 1 < n:
                out.append(text[i + 1])
                i += 2
                continue
            if ch == '"':
                in_string = False
            i += 1
            continue
        if ch == '"':
            in_string = True
            out.append(ch)
            i += 1
            continue
        nxt = text[i + 1] if i + 1 < n else ""
        if ch == "/" and nxt == "/":
            i += 2
            while i < n and text[i] != "\n":
                i += 1
            continue
        if ch == "/" and nxt == "*":
            i += 2
            while i + 1 < n and not (text[i] == "*" and text[i + 1] == "/"):
                if text[i] == "\n":
                    out.append("\n")
                i += 1
            i = min(i + 2, n)
            continue
        out.append(ch)
        i += 1
    return "".join(out)


def _strip_trailing_commas(text: str) -> str:
    """Remove trailing commas before } or ] outside JSON string literals."""
    out: list[str] = []
    i = 0
    n = len(text)
    in_string = False
    while i < n:
        ch = text[i]
        if in_string:
            out.append(ch)
            if ch == "\\" and i + 1 < n:
                out.append(text[i + 1])
                i += 2
                continue
            if ch == '"':
                in_string = False
            i += 1
            continue
        if ch == '"':
            in_string = True
            out.append(ch)
            i += 1
            continue
        if ch == ",":
            j = i + 1
            while j < n and text[j] in " \t\r\n":
                j += 1
            if j < n and text[j] in "}]":
                i += 1
                continue
        out.append(ch)
        i += 1
    return "".join(out)


def strip_jsonc(text: str) -> str:
    """Convert JSONC text (comments and trailing commas) into strict JSON."""
    return _strip_trailing_commas(_strip_jsonc_comments(text))


def resolve_v1_opencode_config(explicit: str = "", config_dir: Path | None = None) -> Path:
    """Resolve V1 OpenCode config path: explicit override, else opencode.json then opencode.jsonc."""
    if explicit:
        return Path(explicit).expanduser()
    base = config_dir if config_dir is not None else (Path.home() / ".config" / "opencode")
    json_path = base / "opencode.json"
    if json_path.exists() or json_path.is_symlink():
        return json_path
    jsonc_path = base / "opencode.jsonc"
    if jsonc_path.exists() or jsonc_path.is_symlink():
        return jsonc_path
    return json_path


def read_regular_jsonc(path: Path) -> dict[str, Any] | None:
    """Read a non-symlink regular JSON or JSONC object file; return None if missing/invalid."""
    # #aidevops:trust-boundary: refuse symlinks on OpenCode config files.
    if path.is_symlink() or not path.is_file():
        return None
    try:
        raw = path.read_text(encoding="utf-8")
        data = json.loads(strip_jsonc(raw))
    except (OSError, ValueError):
        return None
    return data if isinstance(data, dict) else None
