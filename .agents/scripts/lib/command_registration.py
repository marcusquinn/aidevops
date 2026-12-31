#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Read-only registration parity, sharing the installed adapters' renderers."""

import importlib
from pathlib import Path
import sys

from codex_skill_orphans import antigravity_orphans, has_codex_marker
from runtime_command_formats import render_for_runtime
from runtime_command_verify import bare_alias_allowed, is_non_regular_entry


def matches(path: Path, expected: bytes) -> bool:
    """Treat unreadable or partial output as incomplete, never as a cache hit."""
    try:
        return path.read_bytes() == expected
    except OSError:
        return False


def alias_matches(name: str, main_dir: Path, rendered: tuple[str, bytes], hardcoded: set[str]) -> bool:
    """Respect the generator's ownership exclusions for a bare alias."""
    alias = Path(rendered[0]).with_name(name + ".md")
    if not bare_alias_allowed(name, str(main_dir), hardcoded) or is_non_regular_entry(str(alias)):
        return True
    if matches(alias, rendered[1]):
        return True
    print(f"Incomplete bare alias: {name}")
    return False


def commands_match(agents: Path, runtime: str, destination: Path, hardcoded: set[str]) -> bool:
    """Verify source-backed aliases without claiming unrelated custom commands."""
    for folder, prefix in ((agents / "commands", ""), (agents / "scripts/commands", "aidevops-")):
        for source in sorted(folder.glob("*.md")):
            if not source.is_file() or source.stem == "SKILL":
                continue
            rendered = render_for_runtime(runtime, str(source), str(destination), prefix + source.stem)
            if rendered is None or not matches(Path(rendered[0]), rendered[1]):
                print(f"Incomplete {runtime} command: {prefix}{source.stem}")
                return False
            if prefix and runtime in ("opencode", "claude-code") and not alias_matches(
                source.stem, agents / "commands", rendered, hardcoded
            ):
                return False
    return True


def _codex_orphans_clean(agents: Path) -> bool:
    """Return False when ~/.agents/skills holds marker-owned orphaned pointers."""
    adapter = importlib.import_module("codex-setup")
    orphans = adapter.orphaned_skills(Path.home() / ".agents/skills", agents)
    for orphan in orphans:
        print(f"Orphaned codex skill: {orphan.name}")
    return not orphans


def _is_personal_codex_skill(target: Path) -> bool:
    """Return True when a Codex skill destination is user-owned."""
    return target.is_symlink() or (target.is_file() and not has_codex_marker(target))


def _orphans_clean(agents: Path, runtime: str, destination: Path, sources: dict[str, Path]) -> bool:
    """Report orphaned generated skills for runtime and return True when none exist."""
    if runtime == "codex":
        return _codex_orphans_clean(agents)
    expected = {name for name, source in sources.items() if source.is_file()}
    extra = antigravity_orphans(destination, expected)
    for name in extra:
        print(f"Orphaned antigravity skill: {name}")
    return not extra


def skills_match(agents: Path, runtime: str) -> bool:
    """Check every enabled skill, preserving the Codex personal-skill override."""
    if runtime == "antigravity":
        adapter = importlib.import_module("antigravity-setup")
        destination = adapter.default_plugin_dir() / "skills"
        sources = adapter.collect_command_sources(agents)
        renderer = adapter.render_skill_file
    else:
        adapter = importlib.import_module("codex-setup")
        destination = Path.home() / ".agents/skills"
        sources = adapter.command_sources(agents)
        renderer = adapter.skill_text
    for name, source in sources.items():
        if not source.is_file() or (runtime == "codex" and not adapter.SKILL_NAME_RE.fullmatch(name)):
            continue
        target = destination / name / "SKILL.md"
        if runtime == "codex" and _is_personal_codex_skill(target):
            continue
        if not matches(target, renderer(name, source, agents).encode()):
            print(f"Incomplete {runtime} skill: {name}")
            return False
    return _orphans_clean(agents, runtime, destination, sources)


def main() -> int:
    """Verify one runtime selected by the active registry and its feature flags."""
    agents, runtime, destination, hardcoded = sys.argv[1:]
    root = Path(agents)
    sys.path.insert(0, str(root / "scripts"))
    if runtime == "codex-orphans":
        return 0 if _codex_orphans_clean(root) else 1
    if runtime == "antigravity":
        return 0 if skills_match(root, runtime) else 1
    if not commands_match(root, runtime, Path(destination), set(hardcoded.split())):
        return 1
    return 0 if runtime != "codex" or skills_match(root, runtime) else 1


if __name__ == "__main__":
    sys.exit(main())
