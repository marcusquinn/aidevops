# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Detect and archive orphaned Codex-managed aidevops-* workflow skills."""

from __future__ import annotations

from datetime import datetime, timezone
import os
from pathlib import Path
import re
import shutil

START = "<!-- aidevops:codex:start -->"
SKILL_NAME_RE = re.compile(r"[a-z0-9-]+")


def has_codex_marker(path: Path) -> bool:
    """Return True when path is a readable non-symlink file carrying our marker."""
    if path.is_symlink() or not path.is_file():
        return False
    try:
        return START in path.read_text(encoding="utf-8")
    except (OSError, UnicodeDecodeError):
        return False


def active_skill_names(sources: dict[str, Path]) -> set[str]:
    """Return valid active aidevops-* skill slugs from command sources."""
    return {
        name for name, source in sources.items()
        if source.is_file() and SKILL_NAME_RE.fullmatch(name)
    }


def is_personal_skill(target: Path) -> bool:
    """Return True when target is a symlink or existing file without our marker."""
    return target.is_symlink() or (target.exists() and not has_codex_marker(target))


def _is_orphan_candidate(entry: Path, active: set[str]) -> bool:
    """Return True when entry is a marker-owned aidevops-* dir outside active."""
    if entry.is_symlink() or not entry.is_dir():
        return False
    name = entry.name
    if not name.startswith("aidevops-") or name in active:
        return False
    return bool(SKILL_NAME_RE.fullmatch(name)) and has_codex_marker(entry / "SKILL.md")


def orphaned_skills(home: Path, active_names: set[str]) -> list[Path]:
    """Return generated aidevops-* skill directories with no matching source command."""
    if not home.is_dir() or home.is_symlink():
        return []
    try:
        entries = sorted(home.iterdir(), key=lambda entry: entry.name)
    except OSError:
        return []
    return [entry for entry in entries if _is_orphan_candidate(entry, active_names)]


def antigravity_orphans(destination: Path, expected_names: set[str]) -> list[str]:
    """Return extraneous aidevops-* skill directories inside the managed plugin bundle."""
    if not destination.is_dir() or destination.is_symlink():
        return []
    try:
        entries = sorted(destination.iterdir(), key=lambda entry: entry.name)
    except OSError:
        return []
    return [
        entry.name
        for entry in entries
        if entry.is_dir()
        and not entry.is_symlink()
        and entry.name.startswith("aidevops-")
        and entry.name not in expected_names
    ]


def _retired_skills_archive_dir() -> Path:
    """Return the archive directory for retired generated workflow skills."""
    override = os.environ.get("AIDEVOPS_RETIRED_SKILLS_ARCHIVE_DIR", "").strip()
    if override:
        return Path(override).expanduser()
    return Path.home() / ".aidevops/.agent-workspace/backups/retired-skills"


def _unique_archive_target(archive_root: Path, name: str) -> Path:
    """Return a non-colliding timestamped archive destination for name."""
    stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    candidate = archive_root / f"{name}.{stamp}"
    suffix = 1
    while candidate.exists() or candidate.is_symlink():
        candidate = archive_root / f"{name}.{stamp}-{suffix}"
        suffix += 1
    return candidate


def archive_orphaned_skills(
    home: Path,
    active_names: set[str],
    archive_dir: Path | None = None,
) -> list[Path]:
    """Archive generated aidevops-* pointer skills whose source command was removed."""
    orphans = orphaned_skills(home, active_names)
    if not orphans:
        return []
    archive_root = archive_dir if archive_dir is not None else _retired_skills_archive_dir()
    archive_root.mkdir(parents=True, exist_ok=True)
    os.chmod(archive_root, 0o700)
    archived: list[Path] = []
    for entry in orphans:
        destination = _unique_archive_target(archive_root, entry.name)
        shutil.move(str(entry), str(destination))
        print(f"Codex: archived orphaned skill {entry.name} -> {destination}")
        archived.append(destination)
    return archived
