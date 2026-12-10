# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Read-only Linux AppArmor userns detection for Antigravity / agy status."""

from __future__ import annotations

import os
from pathlib import Path
import re
import shutil
import sys

_APPARMOR_USERNS_SYSCTL = Path("/proc/sys/kernel/apparmor_restrict_unprivileged_userns")
_APPARMOR_PROFILES_DIR = Path("/etc/apparmor.d")
_MAX_APPARMOR_PROFILE_BYTES = 65_536
_USERNS_ALLOW_RE = re.compile(r"(?m)^\s*(?!deny\b)(?:allow\s+)?userns(?:\s+create)?\s*,")
_PROFILE_BLOCK_RE = re.compile(
    r'(?ms)^[ \t]*(?:profile[ \t]+(?:"[^"]+"|[^\s/{][^\s{]*)[ \t]+|profile[ \t]+)?'
    r'("[^"]+"|(?:@\{[^}]+\}|/)[^\s{]*)[ \t]*(?:flags=\([^)]*\)[ \t]*)?\{([^{}]*)\}'
)
_IGNORED_PROFILE_SUFFIXES = (
    ".dpkg-new",
    ".dpkg-old",
    ".dpkg-dist",
    ".dpkg-bak",
    ".dpkg-remove",
    ".pacsave",
    ".pacnew",
    ".rpmnew",
    ".rpmsave",
    ".orig",
    ".rej",
    ".bak",
    "~",
)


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
    """Return True when a profile block attached to agy grants userns."""
    active = "\n".join(line.split("#", 1)[0] for line in text.splitlines())
    return any(
        match.group(1).strip('"') in needles and bool(_USERNS_ALLOW_RE.search(match.group(2)))
        for match in _PROFILE_BLOCK_RE.finditer(active)
    )


def _is_candidate_profile(entry: Path, profiles_dir: Path) -> bool:
    """Return True for non-backup, non-disabled profile filenames."""
    name = entry.name
    return (
        not name.startswith(".")
        and not name.endswith(_IGNORED_PROFILE_SUFFIXES)
        and not os.path.lexists(profiles_dir / "disable" / name)
    )


def _read_bounded_profile(path: Path) -> str | None:
    """Read a regular AppArmor profile file up to _MAX_APPARMOR_PROFILE_BYTES."""
    if not path.is_file() or path.stat().st_size > _MAX_APPARMOR_PROFILE_BYTES:
        return None
    return path.read_text(encoding="utf-8", errors="ignore")


def _entry_matches_agy(entry: Path, needles: set[str]) -> bool:
    """Return True when one readable AppArmor profile file grants userns to agy."""
    try:
        text = _read_bounded_profile(entry)
    except OSError:
        return False
    return text is not None and _profile_matches_agy(text, needles)


def _list_profile_entries(profiles_dir: Path) -> list[Path]:
    """Return sorted candidate entries in profiles_dir, or [] if unreadable."""
    try:
        return [entry for entry in sorted(profiles_dir.iterdir()) if _is_candidate_profile(entry, profiles_dir)]
    except OSError:
        return []


def _canonical_profile_status(canonical: Path, profiles_dir: Path, needles: set[str]) -> str:
    """Return 'present', 'unreadable', or 'missing' for /etc/apparmor.d/agy."""
    if not _is_candidate_profile(canonical, profiles_dir):
        return "missing"
    try:
        text = _read_bounded_profile(canonical)
    except PermissionError:
        return "unreadable"
    except OSError:
        text = None
    return "present" if text is not None and _profile_matches_agy(text, needles) else "missing"


def _detect_agy_profile_state(raw_path: Path, resolved_path: Path, profiles_dir: Path) -> str:
    """Classify local AppArmor policy state for agy without root privileges."""
    if not profiles_dir.is_dir():
        return "missing"
    needles = _agy_profile_needles(raw_path, resolved_path)
    canonical = profiles_dir / "agy"
    canonical_state = _canonical_profile_status(canonical, profiles_dir, needles)
    has_other = canonical_state != "present" and any(
        _entry_matches_agy(entry, needles) for entry in _list_profile_entries(profiles_dir) if entry != canonical
    )
    return "present" if canonical_state == "present" or has_other else canonical_state


def _is_userns_restricted(sysctl_path: Path) -> bool:
    """Return True when kernel.apparmor_restrict_unprivileged_userns equals 1."""
    try:
        return sysctl_path.read_text(encoding="utf-8").strip() == "1"
    except OSError:
        return False


def _format_advisory(state: str, resolved_path: Path, profiles_dir: Path) -> str:
    """Render the manual-fix advisory text for missing or unreadable profiles."""
    if state == "unreadable":
        return (
            "Advisory: Linux AppArmor restricts unprivileged user namespaces "
            "(kernel.apparmor_restrict_unprivileged_userns=1); "
            f"{profiles_dir / 'agy'} exists but is not readable without root, so a userns grant "
            f"for {resolved_path} could not be verified.\n"
            "  Verify manually with 'sudo aa-status' or inspect /etc/apparmor.d/agy.\n"
            "  Guide & undo steps: ~/.aidevops/agents/tools/ai-assistants/antigravity.md"
        )
    return (
        "Advisory: Linux AppArmor restricts unprivileged user namespaces "
        "(kernel.apparmor_restrict_unprivileged_userns=1) and no active agy profile "
        f"was detected in {profiles_dir}; agy terminal sandbox/auto mode may be unavailable.\n"
        f"  Resolved agy binary: {resolved_path}\n"
        "  One-time fix (manual, requires sudo): add an AppArmor profile at /etc/apparmor.d/agy "
        "and run 'sudo apparmor_parser -r /etc/apparmor.d/agy'.\n"
        "  Guide & undo steps: ~/.aidevops/agents/tools/ai-assistants/antigravity.md"
    )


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
    state = _detect_agy_profile_state(raw_path, resolved_path, profiles_dir)
    return None if state == "present" else _format_advisory(state, resolved_path, profiles_dir)
