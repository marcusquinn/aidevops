# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Atomic filesystem and source discovery helpers for Antigravity plugin sync."""

from __future__ import annotations

import os
from pathlib import Path
import re
import shutil
import tempfile

VALID_SLUG_RE = re.compile(r"^[a-z0-9-]+$")


def write_changed(path: Path, text: str) -> None:
    """Atomically write *text* to *path* only when contents differ."""
    encoded = text.encode("utf-8")
    original = path.read_bytes() if path.exists() else None
    if original == encoded:
        return
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, temporary = tempfile.mkstemp(prefix=".aidevops-", dir=path.parent)
    try:
        with os.fdopen(fd, "wb") as output:
            output.write(encoded)
            os.fchmod(output.fileno(), path.stat().st_mode & 0o777 if path.exists() else 0o600)
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


def read_version(agents: Path, explicit: str) -> str:
    """Resolve semantic version from explicit arg or deployed VERSION file."""
    if explicit:
        return explicit.strip()
    for candidate in (agents / "VERSION", agents.parent / "VERSION"):
        if candidate.is_file():
            value = candidate.read_text(encoding="utf-8").strip()
            if value:
                return value
    return "1.0.0"


def _command_skill_name(source: Path) -> str:
    """Normalize a command markdown filename to an aidevops skill slug."""
    if not source.is_file() or source.stem == "SKILL":
        return ""
    name = source.stem.lower()
    if not name.startswith("aidevops-"):
        name = "aidevops-" + name
    return name if VALID_SLUG_RE.fullmatch(name) else ""


def collect_command_sources(agents: Path) -> dict[str, Path]:
    """Collect canonical command markdown sources for workflow skills."""
    sources: dict[str, Path] = {}
    for directory in (agents / "commands", agents / "scripts/commands"):
        if not directory.is_dir():
            continue
        for source in sorted(directory.glob("*.md")):
            name = _command_skill_name(source)
            if name:
                sources[name] = source
    build_plus = agents / "build-plus.md"
    if build_plus.is_file():
        sources.setdefault("aidevops-build-plus", build_plus)
    return sources


def prune_stale_files(
    plugin_dir: Path,
    expected: set[Path],
    *,
    subdirs: tuple[str, ...] = ("rules", "agents", "skills"),
) -> None:
    """Remove stale generated files inside our managed plugin directory."""
    for subdir_name in subdirs:
        subdir = plugin_dir / subdir_name
        if not subdir.is_dir():
            continue
        for item in sorted(subdir.rglob("*"), reverse=True):
            if item.is_file() and item not in expected and not item.name.startswith(".aidevops-"):
                item.unlink()
            elif item.is_dir() and not any(item.iterdir()):
                shutil.rmtree(item, ignore_errors=True)
