# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Atomic filesystem and source discovery helpers for Antigravity plugin sync."""

from __future__ import annotations

import os
from pathlib import Path
import re
import shutil
import sys
import tempfile

VALID_SLUG_RE = re.compile(r"^[a-z0-9-]+$")
_APPARMOR_USERNS_SYSCTL = Path("/proc/sys/kernel/apparmor_restrict_unprivileged_userns")
_APPARMOR_PROFILES_DIR = Path("/etc/apparmor.d")
_MAX_APPARMOR_PROFILE_BYTES = 65_536
_USERNS_ALLOW_RE = re.compile(r"(?m)^\s*(?!deny\b)(?:allow\s+)?userns(?:\s+create)?\s*,")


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


def _agy_profile_needles(raw_path: Path, resolved_path: Path) -> set[str]:
    """Return candidate AppArmor attachment paths that match an agy binary."""
    needles = {str(raw_path), str(resolved_path)}
    for candidate in (raw_path, resolved_path):
        if candidate.parts[-3:] == (".local", "bin", "agy"):
            needles.add("@{HOME}/.local/bin/agy")
            if len(candidate.parents) > 3:
                needles.add(str(candidate.parents[3] / "*" / ".local/bin/agy"))
    return needles


def _profile_matches_agy(text: str, needles: set[str]) -> bool:
    """Return True when active (non-comment) profile text grants userns to agy."""
    active = "\n".join(line.split("#", 1)[0] for line in text.splitlines())
    return bool(_USERNS_ALLOW_RE.search(active)) and any(needle in active for needle in needles)


def _read_bounded_profile(path: Path) -> str | None:
    """Read a regular AppArmor profile file up to _MAX_APPARMOR_PROFILE_BYTES."""
    if not path.is_file() or path.stat().st_size > _MAX_APPARMOR_PROFILE_BYTES:
        return None
    return path.read_text(encoding="utf-8", errors="ignore")


def _canonical_profile_present(canonical: Path, needles: set[str]) -> bool:
    """Return True when /etc/apparmor.d/agy matches or exists with root-only permissions."""
    try:
        if not canonical.is_file():
            return False
    except OSError:
        return False
    try:
        text = _read_bounded_profile(canonical)
    except PermissionError:
        return True
    except OSError:
        return False
    return text is not None and _profile_matches_agy(text, needles)


def _entry_matches_agy(entry: Path, needles: set[str]) -> bool:
    """Return True when one readable AppArmor profile file grants userns to agy."""
    try:
        text = _read_bounded_profile(entry)
    except OSError:
        return False
    return text is not None and _profile_matches_agy(text, needles)


def _has_agy_apparmor_profile(raw_path: Path, resolved_path: Path, profiles_dir: Path) -> bool:
    """Best-effort static check for an agy AppArmor userns profile without root."""
    if not profiles_dir.is_dir():
        return False
    needles = _agy_profile_needles(raw_path, resolved_path)
    canonical = profiles_dir / "agy"
    if _canonical_profile_present(canonical, needles):
        return True
    try:
        entries = sorted(profiles_dir.iterdir())
    except OSError:
        return False
    return any(_entry_matches_agy(entry, needles) for entry in entries if entry != canonical)


def linux_apparmor_userns_advisory(
    platform: str | None = None,
    sysctl_path: Path = _APPARMOR_USERNS_SYSCTL,
    profiles_dir: Path = _APPARMOR_PROFILES_DIR,
    agy_bin: str | None = None,
) -> str | None:
    """Return a manual-fix advisory when Linux AppArmor blocks agy userns sandboxing."""
    active_platform = sys.platform if platform is None else platform
    if not active_platform.startswith("linux"):
        return None
    try:
        restricted = sysctl_path.read_text(encoding="utf-8").strip()
    except OSError:
        return None
    if restricted != "1":
        return None
    raw_bin = shutil.which("agy") if agy_bin is None else agy_bin
    if not raw_bin:
        return None
    raw_path = Path(raw_bin)
    resolved_path = raw_path.resolve()
    if _has_agy_apparmor_profile(raw_path, resolved_path, profiles_dir):
        return None
    return (
        "Advisory: Linux AppArmor restricts unprivileged user namespaces "
        "(kernel.apparmor_restrict_unprivileged_userns=1) and no agy profile "
        f"was detected in {profiles_dir}; agy terminal sandbox/auto mode may be unavailable.\n"
        f"  Resolved agy binary: {resolved_path}\n"
        "  One-time fix (manual, requires sudo): add an AppArmor profile at /etc/apparmor.d/agy "
        "and run 'sudo apparmor_parser -r /etc/apparmor.d/agy'.\n"
        "  Guide & undo steps: ~/.aidevops/agents/tools/ai-assistants/antigravity.md"
    )
