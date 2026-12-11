# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Shared V1 OpenCode config path resolution and string-aware JSONC parsing (GH#42590)."""

from __future__ import annotations

import json
from pathlib import Path
import re
from typing import Any

_JSONC_COMMENT_RE = re.compile(r'(?P<str>"(?:\\.|[^"\\])*")|//[^\r\n]*|/\*[\s\S]*?\*/')
_JSONC_TRAILING_COMMA_RE = re.compile(r'(?P<str>"(?:\\.|[^"\\])*")|,(?=\s*[}\]])')


def strip_jsonc(text: str) -> str:
    """Convert JSONC text (comments and trailing commas) into strict JSON."""
    no_comments = _JSONC_COMMENT_RE.sub(lambda m: m.group("str") or "", text)
    return _JSONC_TRAILING_COMMA_RE.sub(lambda m: m.group("str") or "", no_comments)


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
        data = json.loads(strip_jsonc(path.read_text(encoding="utf-8")))
    except (OSError, ValueError):
        return None
    return data if isinstance(data, dict) else None
