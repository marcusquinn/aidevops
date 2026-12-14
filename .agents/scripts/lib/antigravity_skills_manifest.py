# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Reconcile Antigravity global skills.json exclusions for Codex aidevops duplicates."""

from __future__ import annotations

import json
from pathlib import Path
import sys

from lib.antigravity_plugin_fs import VALID_SLUG_RE, write_changed

CODEX_SKILL_MARKER = "<!-- aidevops:codex:start -->"
_CODEX_EXCLUDE_PREFIX = "/.agents/skills/"


def _has_codex_marker(skill_md: Path) -> bool:
    """Return True when *skill_md* is a readable aidevops Codex-managed pointer skill."""
    try:
        return skill_md.is_file() and CODEX_SKILL_MARKER in skill_md.read_text(encoding="utf-8")
    except OSError:
        return False


def _collect_managed_codex_skills(codex_skills_dir: Path) -> set[str]:
    """Return aidevops-* skill slugs in *codex_skills_dir* owned by codex-setup.py."""
    managed: set[str] = set()
    if codex_skills_dir.is_dir():
        try:
            entries = sorted(codex_skills_dir.iterdir())
        except OSError:
            entries = []
        for entry in entries:
            name = entry.name
            is_candidate = entry.is_dir() and name.startswith("aidevops-") and VALID_SLUG_RE.fullmatch(name)
            if is_candidate and _has_codex_marker(entry / "SKILL.md"):
                managed.add(name)
    return managed


def _is_managed_codex_exclude(pattern: str, codex_skills_dir: Path, managed_names: set[str]) -> bool:
    """Return True when *pattern* is a Codex aidevops exclude managed by antigravity-setup.py."""
    if not pattern.startswith(_CODEX_EXCLUDE_PREFIX):
        return False
    slug = pattern[len(_CODEX_EXCLUDE_PREFIX):]
    if not slug.startswith("aidevops-") or not VALID_SLUG_RE.fullmatch(slug):
        return False
    skill_md = codex_skills_dir / slug / "SKILL.md"
    # Preserve user-authored excludes on personal unmarked skills; prune only stale absent entries.
    return slug in managed_names or not skill_md.exists() or _has_codex_marker(skill_md)


def _load_skills_manifest(skills_json: Path) -> dict[str, object] | None:
    """Load an existing Antigravity skills.json dict, or return None when unsafe to modify."""
    try:
        parsed = json.loads(skills_json.read_text(encoding="utf-8"))
    except (ValueError, OSError):
        return None
    valid = isinstance(parsed, dict) and ("exclude" not in parsed or isinstance(parsed["exclude"], list))
    return parsed if valid else None


def _apply_exclude_update(
    skills_json: Path,
    data: dict[str, object],
    desired: list[str],
    codex_skills_dir: Path,
    managed_names: set[str],
) -> int:
    """Merge *desired* exclusions into *data* while preserving user keys and custom excludes."""
    existing_raw = data.get("exclude", [])
    existing_exclude = existing_raw if isinstance(existing_raw, list) else []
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
    elif had_managed or desired:
        write_changed(skills_json, json.dumps(data, indent=2) + "\n")
    return len(desired)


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
        if desired:
            write_changed(skills_json, json.dumps({"exclude": desired}, indent=2) + "\n")
        return len(desired)

    data = _load_skills_manifest(skills_json)
    if data is None:
        print("Antigravity: could not safely update skills.json; file preserved.", file=sys.stderr)
        result = 0
    else:
        result = _apply_exclude_update(skills_json, data, desired, codex_skills_dir, managed_names)
    return result
