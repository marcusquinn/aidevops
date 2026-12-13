# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Atomic filesystem and source discovery helpers for Antigravity plugin sync."""

from __future__ import annotations

import json
import os
from pathlib import Path
import re
import shutil
import sys
import tempfile

VALID_SLUG_RE = re.compile(r"^[a-z0-9-]+$")
CODEX_SKILL_MARKER = "<!-- aidevops:codex:start -->"
_CODEX_EXCLUDE_PREFIX = "/.agents/skills/"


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


def prune_stale_files(plugin_dir: Path, expected: set[Path]) -> None:
    """Remove stale generated files inside our managed plugin directory."""
    for subdir_name in ("rules", "agents", "skills"):
        subdir = plugin_dir / subdir_name
        if not subdir.is_dir():
            continue
        for item in sorted(subdir.rglob("*"), reverse=True):
            if item.is_file() and item not in expected and not item.name.startswith(".aidevops-"):
                item.unlink()
            elif item.is_dir() and not any(item.iterdir()):
                shutil.rmtree(item, ignore_errors=True)


def _has_codex_marker(skill_md: Path) -> bool:
    """Return True when *skill_md* is a readable aidevops Codex-managed pointer skill."""
    try:
        return skill_md.is_file() and CODEX_SKILL_MARKER in skill_md.read_text(encoding="utf-8")
    except OSError:
        return False


def _collect_managed_codex_skills(codex_skills_dir: Path) -> set[str]:
    """Return aidevops-* skill slugs in *codex_skills_dir* owned by codex-setup.py."""
    if not codex_skills_dir.is_dir():
        return set()
    managed: set[str] = set()
    try:
        entries = sorted(codex_skills_dir.iterdir())
    except OSError:
        return set()
    for entry in entries:
        name = entry.name
        if not entry.is_dir() or not name.startswith("aidevops-") or not VALID_SLUG_RE.fullmatch(name):
            continue
        if _has_codex_marker(entry / "SKILL.md"):
            managed.add(name)
    return managed


def _is_managed_codex_exclude(pattern: str, codex_skills_dir: Path, managed_names: set[str]) -> bool:
    """Return True when *pattern* is a Codex aidevops exclude managed by antigravity-setup.py."""
    if not pattern.startswith(_CODEX_EXCLUDE_PREFIX):
        return False
    slug = pattern[len(_CODEX_EXCLUDE_PREFIX):]
    if not slug.startswith("aidevops-") or not VALID_SLUG_RE.fullmatch(slug):
        return False
    if slug in managed_names:
        return True
    skill_md = codex_skills_dir / slug / "SKILL.md"
    # Preserve user-authored excludes on personal unmarked skills; prune only stale absent entries.
    return not skill_md.exists() or _has_codex_marker(skill_md)


def _load_skills_manifest(skills_json: Path) -> dict[str, object] | None:
    """Load an existing Antigravity skills.json dict, or return None when unsafe to modify."""
    try:
        parsed = json.loads(skills_json.read_text(encoding="utf-8"))
    except (ValueError, OSError):
        return None
    if not isinstance(parsed, dict):
        return None
    if "exclude" in parsed and not isinstance(parsed["exclude"], list):
        return None
    return parsed


def reconcile_codex_skill_excludes(config_dir: Path, codex_skills_dir: Path, *, enabled: bool) -> int:
    """Hide Codex-managed ~/.agents/skills/aidevops-* duplicates from Antigravity via skills.json.

    Preserves user entries, inherits, custom excludes, and personal unmarked skills.
    Does not create skills.json when no Codex-managed aidevops skills are present.
    """
    skills_json = config_dir / "skills.json"
    if skills_json.is_symlink():
        print("Antigravity: skills.json is a symlink; skipping Codex duplicate exclusion.", file=sys.stderr)
        return 0

    managed_names = _collect_managed_codex_skills(codex_skills_dir)
    desired = sorted(f"{_CODEX_EXCLUDE_PREFIX}{name}" for name in managed_names) if enabled else []

    if not skills_json.exists():
        if not desired:
            return 0
        write_changed(skills_json, json.dumps({"exclude": desired}, indent=2) + "\n")
        return len(desired)

    data = _load_skills_manifest(skills_json)
    if data is None:
        print("Antigravity: could not safely update skills.json; file preserved.", file=sys.stderr)
        return 0

    existing_exclude = data.get("exclude", [])
    if not isinstance(existing_exclude, list):
        return 0
    preserved = [
        item for item in existing_exclude
        if not (isinstance(item, str) and _is_managed_codex_exclude(item, codex_skills_dir, managed_names))
    ]
    had_managed = len(preserved) != len(existing_exclude)
    merged = preserved + [item for item in desired if item not in preserved]

    if merged:
        data["exclude"] = merged
    else:
        data.pop("exclude", None)

    if not data and had_managed:
        skills_json.unlink()
        return 0
    if had_managed or desired:
        write_changed(skills_json, json.dumps(data, indent=2) + "\n")
    return len(desired)
