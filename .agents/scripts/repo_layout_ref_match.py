# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Path matching and target discovery for out-of-repo layout migration references."""

from __future__ import annotations

import os
from pathlib import Path
import re
from urllib.parse import unquote, urlsplit

from repo_layout_common import expand_path

_PATH_BEFORE = r"(?:^|[\s\"'`=:(,]|file://)"
_PATH_AFTER = r"(?=$|[/\s\"'`:;,)\]}])"


def match_path_value(
    raw: str,
    ordered_mappings: list[tuple[str, str]],
    home: Path,
) -> tuple[str, str] | None:
    """Match a structured path or file:// URI against planned moves (exact or subpath)."""
    value = raw.strip()
    if not value:
        return None
    if value.startswith("file://"):
        parsed = urlsplit(value)
        if parsed.netloc not in ("", "localhost"):
            return None
        value = unquote(parsed.path)
    elif value.startswith("~/"):
        value = str(home / value[2:])
    elif not value.startswith("/"):
        return None
    normalized = os.path.normpath(value)
    for source, destination in ordered_mappings:
        if normalized == source or normalized.startswith(source + "/"):
            return source, destination
    return None


def compile_text_patterns(
    ordered_mappings: list[tuple[str, str]],
    home: Path,
) -> list[tuple[re.Pattern[str], str, str]]:
    """Build boundary-aware regexes for absolute and ~/ forms of moved paths."""
    home_prefix = str(home).rstrip("/") + "/"
    compiled: list[tuple[re.Pattern[str], str, str]] = []
    for source, destination in ordered_mappings:
        variants = [re.escape(source)]
        if source.startswith(home_prefix):
            variants.append(re.escape("~/" + source[len(home_prefix) :]))
        pattern = re.compile(_PATH_BEFORE + "(?:" + "|".join(variants) + ")" + _PATH_AFTER)
        compiled.append((pattern, source, destination))
    return compiled


def opencode_config_candidates(explicit: list[str] | None, home: Path) -> list[Path]:
    """Return existing non-symlink OpenCode V1 and V2 config files to inspect."""
    if explicit:
        raw = [expand_path(item) for item in explicit]
    else:
        raw = [
            home / ".config/opencode/opencode.json",
            home / ".config/opencode/opencode.jsonc",
            home / ".aidevops/runtimes/opencode-v2/config/opencode/opencode.json",
            home / ".aidevops/runtimes/opencode-v2/config/opencode/opencode.jsonc",
        ]
    return [path for path in dict.fromkeys(raw) if path.is_file() and not path.is_symlink()]


def buzz_app_data_dirs(explicit: list[str] | None, home: Path) -> list[Path]:
    """Return existing non-symlink Buzz Desktop app-data directories to inspect."""
    if explicit:
        candidates = [expand_path(item) for item in explicit]
    else:
        candidates = []
        for parent in (home / "Library/Application Support", home / ".local/share"):
            if not parent.is_dir() or parent.is_symlink():
                continue
            try:
                children = sorted(parent.iterdir(), key=lambda entry: entry.name)
            except OSError:
                continue
            candidates.extend(
                entry for entry in children if entry.name.startswith("xyz.block.buzz.")
            )
    return [path for path in dict.fromkeys(candidates) if path.is_dir() and not path.is_symlink()]


def custom_agent_dir(explicit: str | None, home: Path) -> Path | None:
    """Return the personal custom/ agent tier directory when present."""
    candidate = expand_path(explicit) if explicit else home / ".aidevops/agents/custom"
    return candidate if candidate.is_dir() else None


def scheduler_dirs(explicit: str | None, home: Path) -> list[Path]:
    """Return user launchd / systemd directories to inspect."""
    if explicit:
        raw = [expand_path(explicit)]
    else:
        raw = [home / "Library/LaunchAgents", home / ".config/systemd/user"]
    return [path for path in dict.fromkeys(raw) if path.is_dir() and not path.is_symlink()]
