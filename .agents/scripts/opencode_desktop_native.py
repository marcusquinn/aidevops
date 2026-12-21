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
import pwd
import re
import stat
import subprocess
import sys
import tempfile

from lib.opencode_v2_service_io import read_regular_json

HOME = Path.home()
ROOT = HOME / ".aidevops/runtimes/opencode-v2"
APP = Path("/Applications/OpenCode.app/Contents")
LOGIN = HOME / ".zlogin"
HOOK = ROOT / "desktop-login.sh"
DISABLED = ROOT / "desktop.disabled"
UPDATES = ROOT / "desktop.staged-updates"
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


def contents(path: Path) -> bytes:
    try:
        info = path.lstat()
    except FileNotFoundError:
        return b""
    if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or info.st_uid != os.getuid() or info.st_mode & 0o022:
        raise ValueError(f"not a private regular file: {path.name}")
    return path.read_bytes()


def replace(path: Path, before: bytes, after: bytes) -> None:
    if before == after:
        return
    with tempfile.TemporaryDirectory(dir=path.parent) as tmp:
        staged = Path(tmp) / path.name
        staged.write_bytes(after)
        staged.chmod(stat.S_IMODE(path.stat().st_mode) if path.exists() else 0o600)
        if contents(path) != before:
            raise ValueError(f"{path.name} changed concurrently")
        if after:
            staged.replace(path)
        else:
            path.unlink()


def managed_hook(source: bytes) -> bytes:
    """Mark the deployed copy so an update never silently replaces a local edit."""
    return HOOK_MARKER + hashlib.sha256(source).hexdigest().encode() + b"\n" + source


def eligible() -> bool:
    if sys.platform != "darwin" or os.getuid() == 0 or pwd.getpwuid(os.getuid()).pw_shell.split("/")[-1] != "zsh":
        return False
    if os.getenv("AIDEVOPS_OPENCODE_PROFILE", "v2") != "v2" or os.getenv("AIDEVOPS_OPENCODE_DESKTOP_AUTO_CONNECT", "1") != "1":
        return False
    if Path(os.getenv("AIDEVOPS_OPENCODE_V2_ROOT") or ROOT) != ROOT:
        return False
    if Path(os.getenv("ZDOTDIR") or HOME) != HOME or not (ROOT / "runtime/node_modules/.bin/opencode2").is_file():
        return False
    with (APP / "Info.plist").open("rb") as stream:
        app = plistlib.load(stream)
    return app.get("CFBundleIdentifier") == "ai.opencode.desktop" and str(app.get("CFBundleShortVersionString")).startswith("2.")


def versions() -> tuple[str, str]:
    version = (APP / "Resources/opencode-cli.version").read_text().strip()
    package = read_regular_json(ROOT / "runtime/node_modules/@opencode/cli/package.json") or {}
    target = str(package.get("version", ""))
    path = ROOT / "state/opencode/service.json"
    registration = read_regular_json(path) or {}
    if not all(re.fullmatch(r"2\.\d+\.\d+", v) for v in (version, target)):
        raise ValueError("unknown Desktop or managed CLI version")
    if os.path.lexists(path) and (registration.get("version") != target or not re.fullmatch(
            r"http://127\.0\.0\.1:\d+/?", str(registration.get("url")))):
        raise ValueError("service registration does not match the managed CLI; check opencode2 service status")
    if not read_regular_json(ROOT / "config/opencode/service.json"):
        raise ValueError("managed service configuration unavailable; use OpenCode AIDevOps")
    if any(os.path.lexists(HOME / base / "opencode/service.json") for base in (".config", ".local/state")):
        raise ValueError("separate service registration preserved; use OpenCode AIDevOps")
    return version, target


def report() -> None:
    enabled = updates_enabled()
    print("Stock Desktop staged updates: " + ("on" if enabled else "off"))
    version, target = versions()
    if version != target:
        print(f"Stock Desktop: version mismatch (Desktop {version}, opencode2 {target}); use OpenCode AIDevOps")
        if not enabled:
            print("To apply matching signed updates while Desktop is closed: aidevops opencode-desktop native-updates-on")
    else:
        print(f"Stock Desktop: login probe configured for {version}; open /Applications/OpenCode.app")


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


def reconcile(action: str) -> None:
    disabled = disabled_marker()
    if action == "updates-off":
        if updates_enabled():
            replace(UPDATES, b"enabled\n", b"")
        print("Stock Desktop staged updates: off")
        return
    if disabled and action == "updates-on":
        raise ValueError("enable native integration first with aidevops opencode-desktop native-enable")
    if disabled and action in ("sync", "status"):
        print("Stock Desktop integration disabled")
        return
    if action != "disable" and not eligible():
        raise ValueError("requires official macOS Desktop 2, managed V2 and standard zsh login")
    profile, previous = installation()
    if action == "disable":
        replace(DISABLED, disabled, b"disabled\n")
        replace(LOGIN, profile, profile.replace(BLOCK, b""))
        replace(HOOK, previous, b"")
        print("Stock Desktop integration disabled")
        return
    if action in ("status", "updates-on"):
        if BLOCK not in profile or not previous:
            if action == "updates-on":
                raise ValueError("enable native integration first with aidevops opencode-desktop native-enable")
            print("Stock Desktop: not configured; use aidevops opencode-desktop native-enable")
            return
        if action == "updates-on" and not updates_enabled():
            versions()
            replace(UPDATES, b"", b"enabled\n")
    else:
        replace(HOOK, previous, managed_hook(Path(__file__).with_name("opencode-desktop-login.sh").read_bytes()))
        if BLOCK not in profile:
            replace(LOGIN, profile, profile + BLOCK)
        if action == "enable":
            replace(DISABLED, disabled, b"")
    if action != "status" and updates_enabled():
        sync_bundle()
    report()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=["sync", "enable", "disable", "status", "updates-on", "updates-off"])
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
