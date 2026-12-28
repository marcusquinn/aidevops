# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Guarded macOS Desktop profile files and managed service eligibility checks."""

from __future__ import annotations

import os
from pathlib import Path
import plistlib
import pwd
import re
import stat
import sys
import tempfile
from xml.parsers.expat import ExpatError

from lib.opencode_v2_service_io import read_regular_json

HOME = Path.home()
ROOT = HOME / ".aidevops/runtimes/opencode-v2"
APP = Path("/Applications/OpenCode.app/Contents")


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


def bundle_info(path: Path) -> dict:
    try:
        with path.open("rb") as stream:
            info = plistlib.load(stream)
    except (ExpatError, plistlib.InvalidFileException) as error:
        raise ValueError("invalid Desktop Info.plist") from error
    if not isinstance(info, dict):
        raise ValueError("expected a Desktop property dictionary")
    return info


def login_overrides() -> bool:
    """Check visible probe blockers without exposing any environment values."""
    server_keys = ("RUNE_DIRS_ROOT", "OPENCODE_SERVER_URL", "OPENCODE_SERVER_PASSWORD", "OPENCODE_DESKTOP_SERVER_CHANNEL")
    if any(os.getenv(key) for key in server_keys):
        return True
    # Status can run inside the managed service itself. Only recognize its
    # config overrides when the caller also uses the managed config root.
    config = ROOT / "config/opencode"
    managed = os.getenv("XDG_CONFIG_HOME") == str(ROOT / "config")
    allowed = {
        "XDG_CONFIG_HOME": (HOME / ".config", ROOT / "config"),
        "XDG_DATA_HOME": (HOME / ".local/share", ROOT / "data"),
        "XDG_STATE_HOME": (HOME / ".local/state", ROOT / "state"),
        "XDG_CACHE_HOME": (HOME / ".cache", ROOT / "cache"),
        "OPENCODE_CONFIG_DIR": (config,) if managed else (),
        "OPENCODE_CONFIG": (config / "opencode.json",) if managed else (),
    }
    return any(os.getenv(key) and Path(os.environ[key]) not in paths for key, paths in allowed.items())


def eligible() -> bool:
    if sys.platform != "darwin" or os.getuid() == 0 or pwd.getpwuid(os.getuid()).pw_shell.split("/")[-1] != "zsh":
        return False
    if os.getenv("AIDEVOPS_OPENCODE_PROFILE", "v2") != "v2" or os.getenv("AIDEVOPS_OPENCODE_DESKTOP_AUTO_CONNECT", "1") != "1":
        return False
    if Path(os.getenv("AIDEVOPS_OPENCODE_V2_ROOT") or ROOT) != ROOT:
        return False
    if Path(os.getenv("ZDOTDIR") or HOME) != HOME or not (ROOT / "runtime/node_modules/.bin/opencode2").is_file():
        return False
    app = bundle_info(APP / "Info.plist")
    return app.get("CFBundleIdentifier") == "ai.opencode.desktop" and str(app.get("CFBundleShortVersionString")).startswith("2.")


def compatible_registration(registration: dict, target: str) -> bool:
    """A stopped older service is not a reason to switch session databases."""
    if not re.fullmatch(r"http://127\.0\.0\.1:\d+/?", str(registration.get("url"))):
        return False
    version = registration.get("version")
    if version == target:
        return True
    pid = registration.get("pid")
    if not re.fullmatch(r"2\.\d+\.\d+", str(version)) or not isinstance(pid, int) or not 1 < pid <= 99999:
        return False
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return True
    except OSError:
        pass
    return False


def prefers_managed() -> bool:
    marker = ROOT / "desktop.prefer-managed"
    if not os.path.lexists(marker):
        return False
    if contents(marker) != b"managed\n":
        raise ValueError("invalid Desktop preference")
    return True


def set_preference(enabled: bool) -> None:
    current = b"managed\n" if prefers_managed() else b""
    replace(ROOT / "desktop.prefer-managed", current, b"managed\n" if enabled else b"")


def versions() -> tuple[str, str]:
    version = (APP / "Resources/opencode-cli.version").read_text().strip()
    package = read_regular_json(ROOT / "runtime/node_modules/@opencode/cli/package.json") or {}
    target = str(package.get("version", ""))
    path = ROOT / "state/opencode/service.json"
    registration = read_regular_json(path) or {}
    if not all(re.fullmatch(r"2\.\d+\.\d+", v) for v in (version, target)):
        raise ValueError("unknown Desktop or managed CLI version")
    if os.path.lexists(path) and not compatible_registration(registration, target):
        raise ValueError("service registration does not match the managed CLI; check opencode2 service status")
    if not read_regular_json(ROOT / "config/opencode/service.json"):
        raise ValueError("managed service configuration unavailable; use OpenCode AIDevOps")
    if not prefers_managed() and any(os.path.lexists(HOME / base / "opencode/service.json")
                                     for base in (".config", ".local/state")):
        raise ValueError("separate service preserved; use OpenCode AIDevOps or opt in with native-prefer-managed")
    return version, target
