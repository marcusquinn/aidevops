# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Read-only Linux AppArmor userns detection for Antigravity / agy status."""

from __future__ import annotations

from pathlib import Path
import re
import shutil
import sys

_APPARMOR_USERNS_SYSCTL = Path("/proc/sys/kernel/apparmor_restrict_unprivileged_userns")
_APPARMOR_PROFILES_DIR = Path("/etc/apparmor.d")
_MAX_APPARMOR_PROFILE_BYTES = 65_536
_USERNS_ALLOW_RE = re.compile(r"(?m)^\s*(?!deny\b)(?:allow\s+)?userns(?:\s+create)?\s*,")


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


def _list_profile_entries(profiles_dir: Path) -> list[Path]:
    """Return sorted entries in profiles_dir, or an empty list if unreadable."""
    try:
        return sorted(profiles_dir.iterdir())
    except OSError:
        return []


def _has_agy_apparmor_profile(raw_path: Path, resolved_path: Path, profiles_dir: Path) -> bool:
    """Best-effort static check for an agy AppArmor userns profile without root."""
    if not profiles_dir.is_dir():
        return False
    needles = _agy_profile_needles(raw_path, resolved_path)
    canonical = profiles_dir / "agy"
    return _canonical_profile_present(canonical, needles) or any(
        _entry_matches_agy(entry, needles) for entry in _list_profile_entries(profiles_dir) if entry != canonical
    )


def _is_userns_restricted(sysctl_path: Path) -> bool:
    """Return True when kernel.apparmor_restrict_unprivileged_userns equals 1."""
    try:
        return sysctl_path.read_text(encoding="utf-8").strip() == "1"
    except OSError:
        return False


def linux_apparmor_userns_advisory(
    platform: str | None = None,
    sysctl_path: Path = _APPARMOR_USERNS_SYSCTL,
    profiles_dir: Path = _APPARMOR_PROFILES_DIR,
    agy_bin: str | None = None,
) -> str | None:
    """Return a manual-fix advisory when Linux AppArmor blocks agy userns sandboxing."""
    active_platform = sys.platform if platform is None else platform
    raw_bin = shutil.which("agy") if agy_bin is None else agy_bin
    if not active_platform.startswith("linux") or not raw_bin or not _is_userns_restricted(sysctl_path):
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
