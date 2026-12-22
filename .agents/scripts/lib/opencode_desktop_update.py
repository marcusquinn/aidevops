# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Apply only an already staged, matching stable macOS Desktop release."""

from __future__ import annotations

import ctypes
import os
from pathlib import Path
import platform
import pwd
import re
import shutil
import subprocess
import tempfile

from lib.opencode_desktop_profile import bundle_info
from lib.opencode_v2_service_io import read_regular_json

APP = Path("/Applications/OpenCode.app")
CACHE = Path.home() / "Library/Caches/ai.opencode.desktop/Updates"
REQUIREMENT = ('anchor apple generic and identifier "ai.opencode.desktop" '
               'and certificate leaf[subject.OU] = "5NZ4Q7NXJ4"')


def owned(path: Path) -> os.stat_result:
    info = path.lstat()
    if path.resolve() != path or info.st_uid != os.getuid() or info.st_mode & 0o022:
        raise ValueError("unsafe Desktop update path")
    return info


def staged(target: str) -> Path | None:
    """Cache metadata is only a locator, never the authority to execute a bundle."""
    if any(CACHE.glob("failed-apply.json*")):
        return None
    receipt = CACHE / "staged-bundle.json"
    data = read_regular_json(receipt) or {}
    if data.get("channel") != "stable" or data.get("version") != target:
        return None
    owned(receipt)
    name = data.get("dir")
    match = re.fullmatch(r"ready-([0-9a-f]{64})-\d+-\d+", str(name))
    if not match or match[1] != data.get("sha256"):
        return None
    source = CACHE / match[0] / "unpacked/OpenCode.app"
    app, exe = owned(source), owned(source / "Contents/MacOS/OpenCode")
    if (app.st_dev, app.st_ino, exe.st_dev, exe.st_ino, exe.st_size) != tuple(
        data.get(k) for k in ("app_dev", "app_ino", "exe_dev", "exe_ino", "exe_size")
    ):
        return None
    return source


def run(tool: str, *args: str | Path) -> None:
    if tool not in ("/usr/bin/codesign", "/usr/sbin/spctl", "/usr/bin/lipo", "/usr/bin/ditto"):
        raise ValueError("unexpected Desktop update utility")
    subprocess.run(  # nosec B603 -- allowlisted macOS binaries, no shell, fixed options and absolute paths
        [tool, *args], check=True, timeout=45, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE
    )


def verify(bundle: Path) -> str:
    # #aidevops:trust-boundary: check the actual private copy, not just the cache.
    owned(bundle)
    owned(bundle / "Contents/MacOS/OpenCode")
    run("/usr/bin/codesign", "--verify", "--deep", "--strict", "-R=" + REQUIREMENT, bundle)
    run("/usr/sbin/spctl", "--assess", "--type", "execute", bundle)
    run("/usr/bin/lipo", bundle / "Contents/MacOS/OpenCode", "-verify_arch", os.uname().machine)
    info = bundle_info(bundle / "Contents/Info.plist")
    minimum = str(info.get("LSMinimumSystemVersion", "0"))
    if tuple(map(int, minimum.split("."))) > tuple(map(int, platform.mac_ver()[0].split("."))) + (0, 0):
        raise ValueError("Desktop requires a newer macOS")
    version = (bundle / "Contents/Resources/opencode-cli.version").read_text().strip()
    if (info.get("CFBundleIdentifier") != "ai.opencode.desktop" or info.get("CFBundleExecutable") != "OpenCode"
            or version != info.get("CFBundleShortVersionString") or not re.fullmatch(r"2\.\d+\.\d+", version)):
        raise ValueError("unexpected Desktop bundle or bundled CLI version")
    return version


def closed() -> bool:
    # Only pgrep's explicit "no matches" is safe. Never quit a client for an update.
    result = subprocess.run(  # nosec B603 -- fixed system binary and literal process name, no shell
        ["/usr/bin/pgrep", "-x", "OpenCode"], stdout=subprocess.DEVNULL, timeout=5
    )
    return result.returncode == 1


def swap(left: Path, right: Path) -> None:
    # Darwin RENAME_SWAP: no missing-app window, no copy/delete fallback across volumes.
    rename = ctypes.CDLL(None, use_errno=True).renamex_np
    rename.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint]
    if rename(os.fsencode(left), os.fsencode(right), 0x00000002):
        raise OSError(ctypes.get_errno(), "atomic Desktop exchange failed")


def install(root: Path, current: str, target: str) -> None:
    if Path.home() != Path(pwd.getpwuid(os.getuid()).pw_dir) or not os.getuid():
        return
    owned(root)
    if not all(re.fullmatch(r"2\.\d+\.\d+", v) for v in (current, target)):
        return
    if tuple(map(int, target.split("."))) <= tuple(map(int, current.split("."))):
        return
    source = staged(target)
    if not source or not closed():
        print(f"Stock Desktop: {current} → {target} pending; quit Desktop after it downloads the matching update")
        return
    before = owned(APP)
    if root.stat().st_dev != before.st_dev or not os.access(APP.parent, os.W_OK):
        raise ValueError("Desktop requires a writable same-volume installation")
    if verify(APP) != current or verify(source) != target:
        raise ValueError("unexpected installed or staged version")
    promote(root, source, target, before, current)


def check_exchange(displaced: Path, before: os.stat_result, current: str, installed: os.stat_result) -> None:
    # pgrep and the exchange cannot be atomic. Only undo our own exchange,
    # never replace a third party's subsequent installation.
    try:
        if not os.path.samestat(before, owned(displaced)) or verify(displaced) != current:
            raise ValueError("unexpected displaced Desktop bundle")
    except (OSError, ValueError, subprocess.SubprocessError):
        if os.path.samestat(installed, owned(APP)):
            swap(APP, displaced)
        raise


def retain_previous(candidate: Path, backup: Path, previous: os.stat_result | None) -> bool:
    try:
        if previous:
            swap(candidate, backup)
            if not os.path.samestat(previous, owned(candidate)):
                raise ValueError("rollback slot changed during exchange")
        else:
            candidate.rename(backup)
    except (OSError, ValueError) as error:
        print(f"Stock Desktop: installed, but rollback placement failed: {error}")
        return False
    return True


def promote(root: Path, source: Path, target: str, before: os.stat_result, current: str) -> None:
    backup = root / "desktop.previous/OpenCode.app"
    backup.parent.mkdir(mode=0o700, exist_ok=True)
    owned(backup.parent)
    previous = owned(backup) if os.path.lexists(backup) else None
    if previous:
        verify(backup)
    # Never consume or edit the app's own staged copy or its updater receipts.
    work = Path(tempfile.mkdtemp(prefix=".desktop-", dir=root))
    candidate = work / "OpenCode.app"
    preserve = False
    try:
        run("/usr/bin/ditto", source, candidate)
        if verify(candidate) != target or staged(target) != source:
            raise ValueError("staged Desktop changed during update")
        if previous and not os.path.samestat(previous, owned(backup)):
            raise ValueError("Desktop rollback slot changed")
        installed = owned(candidate)
        if not closed() or not os.path.samestat(before, owned(APP)):
            raise ValueError("Desktop changed or opened during update")
        swap(APP, candidate)
        preserve = True
        check_exchange(candidate, before, current, installed)
        if not retain_previous(candidate, backup, previous):
            return
        preserve = False
        print(f"Stock Desktop: updated to {target}; previous bundle retained in {backup.parent}")
    finally:
        if preserve:
            print(f"Stock Desktop: recovery bundle retained in {work}")
        else:
            shutil.rmtree(work)
