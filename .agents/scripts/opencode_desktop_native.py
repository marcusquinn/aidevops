#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Manage a narrow OpenCode Desktop 2 login-shell integration on macOS."""

from __future__ import annotations

import argparse
import fcntl
import hashlib
import os
from pathlib import Path
import plistlib
import subprocess  # nosec B404 -- exception handling for signed staged updates only
import sys

from lib.opencode_desktop_profile import (
    HOME, ROOT, contents, eligible, prefers_managed, replace, set_preference, versions,
)

LOGIN = HOME / ".zlogin"
HOOK = ROOT / "desktop-login.sh"
DISABLED = ROOT / "desktop.disabled"
UPDATES = ROOT / "desktop.staged-updates"
FALLBACK = "For managed V2, use the fallback: aidevops opencode-desktop"
MARKER = b"# aidevops: OpenCode Desktop login probe"
HOOK_MARKER = b"# aidevops: desktop-login sha256="
BLOCK = b"""
# aidevops: OpenCode Desktop login probe
case "${ZSH_EXECUTION_STRING:-}" in
    *'__OPENCODE_%s__'*'SHELL_ENV_START'*'env -0'*'SHELL_ENV_END'*)
        if [[ -O "$HOME/.aidevops/runtimes/opencode-v2/desktop-login.sh" && ! -L "$HOME/.aidevops/runtimes/opencode-v2/desktop-login.sh" ]]; then
            source "$HOME/.aidevops/runtimes/opencode-v2/desktop-login.sh"
        fi ;;
esac
# end aidevops: OpenCode Desktop login probe
"""


def managed_hook(source: bytes) -> bytes:
    """Mark the deployed copy so an update never silently replaces a local edit."""
    return HOOK_MARKER + hashlib.sha256(source).hexdigest().encode() + b"\n" + source


def custom_login_paths() -> bool:
    """A status check can itself run inside the isolated managed service."""
    for name, standard, managed in (
        ("XDG_CONFIG_HOME", ".config", "config"),
        ("XDG_DATA_HOME", ".local/share", "data"),
        ("XDG_STATE_HOME", ".local/state", "state"),
        ("XDG_CACHE_HOME", ".cache", "cache"),
    ):
        value = os.getenv(name)
        if value and Path(value) not in (HOME / standard, ROOT / managed):
            return True
    return False


def report(version: str, target: str) -> None:
    enabled = updates_enabled()
    print("Stock Desktop staged updates: " + ("on" if enabled else "off"))
    if prefers_managed():
        print("Stock Desktop: managed V2 is the saved default for compatible launches")
    if version != target:
        print(f"Stock Desktop: version mismatch (Desktop {version}, opencode2 {target})")
        print(FALLBACK)
        if not enabled:
            print("To apply matching signed updates while Desktop is closed: aidevops opencode-desktop native-updates-on")
    elif custom_login_paths():
        print("Stock Desktop: custom XDG paths detected; native sign-in may be skipped")
        print(FALLBACK)
    else:
        print(f"Stock Desktop: login probe configured for {version}")
        print("Recommended: open /Applications/OpenCode.app from Finder or the Dock.")


def disabled_marker() -> bytes:
    """Check the managed root and opt-out before inspecting any login settings."""
    if ROOT.is_symlink() or not ROOT.is_dir() or ROOT.stat().st_uid != os.getuid() or ROOT.stat().st_mode & 0o022:
        raise ValueError("managed V2 root unavailable")
    disabled = contents(DISABLED)
    if os.path.lexists(DISABLED) and disabled != b"disabled\n":
        raise ValueError("unmanaged desktop.disabled")
    return disabled


def installation() -> tuple[bytes, bytes]:
    """Refuse partial markers and locally modified hook files, including on removal."""
    profile = contents(LOGIN)
    blocks = profile.count(BLOCK)
    if blocks > 1 or profile.count(MARKER) != blocks or profile.count(b"# end aidevops: OpenCode Desktop login probe") != blocks:
        raise ValueError("edited login block; leaving it unchanged")
    previous = contents(HOOK)
    if os.path.lexists(HOOK) and previous != managed_hook(previous.partition(b"\n")[2]):
        raise ValueError("edited or unmanaged desktop-login.sh")
    return profile, previous


def updates_enabled() -> bool:
    if not os.path.lexists(UPDATES):
        return False
    if contents(UPDATES) != b"enabled\n":
        raise ValueError("unmanaged Desktop updates preference")
    return True


def sync_bundle() -> None:
    """Caller holds the V2 channel lock. Desktop must never block CLI activation."""
    try:
        if not updates_enabled() or disabled_marker() or os.path.lexists(ROOT / "rollback.version") or not eligible():
            return
        profile, hook = installation()
        if BLOCK not in profile or not hook:
            return
        version, target = versions()
        if version != target:
            from lib.opencode_desktop_update import install

            install(ROOT, version, target)
    except (OSError, ValueError, plistlib.InvalidFileException, subprocess.SubprocessError) as error:
        print(f"Stock Desktop update skipped: {error}", file=sys.stderr)


def configure_login(action: str, disabled: bytes) -> None:
    profile, previous = installation()
    if action in ("prefer-managed", "disable"):
        set_preference(action == "prefer-managed")
    if action == "disable":
        replace(DISABLED, disabled, b"disabled\n")
        replace(LOGIN, profile, profile.replace(BLOCK, b""))
        replace(HOOK, previous, b"")
        print("Stock Desktop integration disabled")
        return
    replace(HOOK, previous, managed_hook(Path(__file__).with_name("opencode-desktop-login.sh").read_bytes()))
    if BLOCK not in profile:
        replace(LOGIN, profile, profile + BLOCK)
    if action in ("enable", "prefer-managed"):
        replace(DISABLED, disabled, b"")


def check_login(action: str) -> None:
    profile, hook = installation()
    if BLOCK not in profile or not hook:
        raise ValueError("not configured; use aidevops opencode-desktop native-enable")
    if action == "updates-on" and not updates_enabled():
        versions()
        replace(UPDATES, b"", b"enabled\n")


def reconcile(action: str) -> None:
    disabled = disabled_marker()
    if action == "updates-off":
        if updates_enabled():
            replace(UPDATES, b"enabled\n", b"")
        print("Stock Desktop staged updates: off")
        return
    if disabled and action not in ("enable", "prefer-managed", "disable"):
        if action == "updates-on":
            raise ValueError("enable native integration first with aidevops opencode-desktop native-enable")
        print("Stock Desktop integration disabled")
        if action == "status":
            print(FALLBACK)
        return
    if action == "disable":
        configure_login(action, disabled)
        return
    if not eligible():
        raise ValueError("requires official macOS Desktop 2, managed V2 and standard zsh login")
    if action in ("status", "updates-on"):
        check_login(action)
    else:
        configure_login(action, disabled)
    if action != "status":
        sync_bundle()
    version, target = versions()
    # Without a saved preference, versions() refuses either pre-existing stock
    # service file. Remember a compatible managed setup before a transient
    # fallback can create those files and divert every subsequent cold start.
    if action in ("sync", "enable") and version == target:
        set_preference(True)
    report(version, target)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=["sync", "enable", "prefer-managed", "disable", "status", "updates-on", "updates-off"])
    try:
        action = parser.parse_args().action
        if action == "status":
            reconcile(action)
        else:
            disabled_marker()
            with os.fdopen(os.open(ROOT / ".channel.lock", os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600), "r+") as lock:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                reconcile(action)
    except (OSError, ValueError, plistlib.InvalidFileException) as error:
        sys.exit(f"Stock Desktop: {error}")
