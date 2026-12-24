#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Stage exact stable V2 packages and keep a single offline rollback slot."""

from __future__ import annotations

import argparse
import fcntl
from http.client import HTTPException
import os
from pathlib import Path
import subprocess
import sys
import tempfile

from lib.opencode_v2_packages import BIN, latest, prepare, version_at
from lib.opencode_v2_service_io import service_idle
from trusted_executable import trusted_executable

SCRIPTS = Path(__file__).resolve().parent
ROOT = Path(os.environ.get("AIDEVOPS_OPENCODE_V2_ROOT") or Path.home() / ".aidevops/runtimes/opencode-v2")
LIVE = ROOT / "runtime"
PREVIOUS = ROOT / "runtime.previous"
STAGED = ROOT / "runtime.next"
HOLD = ROOT / "rollback.version"


def rotate(candidate, installed, target):
    """Only called under lock, after the shell service and SQLite guards."""
    sys.path.insert(0, str(SCRIPTS / "setup"))
    from _opencode_v2_seed import seed_subagent_join

    if version_at(LIVE) != installed or version_at(candidate) != target:
        raise ValueError("runtime changed during upgrade")
    config_home = Path(os.environ.get("AIDEVOPS_OPENCODE_V2_CONFIG_HOME") or ROOT / "config")
    config = config_home / "opencode/opencode.json"
    # Keep the previous prefix outside npm's reach. Never rewind user data.
    saved = ROOT / "runtime.recovery"
    if saved.exists() or saved.is_symlink():
        raise ValueError("interrupted rotation: check runtime.recovery before continuing")
    LIVE.rename(saved)
    try:
        candidate.rename(LIVE)
        if version_at(LIVE) != target:
            raise ValueError("activated runtime failed verification")
        if not seed_subagent_join(config, target):
            raise OSError("could not seed subagent_join")
        if candidate == PREVIOUS:
            HOLD.write_text(target + "\n", encoding="utf-8")
        with tempfile.TemporaryDirectory(prefix=".rotate-", dir=ROOT) as tmp:
            if PREVIOUS.exists():
                PREVIOUS.rename(Path(tmp) / "obsolete")
            saved.rename(PREVIOUS)
    except BaseException:
        if saved.exists():
            if LIVE.exists():
                LIVE.rename(candidate)
            saved.rename(LIVE)
            if candidate == PREVIOUS:
                HOLD.unlink(missing_ok=True)
        raise


def activate(installed, target, rollback):
    lib = SCRIPTS / "opencode-v2-runtime-upgrade-lib.sh"
    # Root-controlled bash from PATH (plus the platform default path): some
    # hosts have no /bin/bash. Fail before any service or rotation step.
    bash = trusted_executable("bash")
    if bash is None:
        raise FileNotFoundError("activation requires a root-controlled bash on PATH")
    guard = 'source "$1" && _opencode_v2_prepare_activation "$2" "$3"'
    rc = subprocess.run(  # nosec B603 -- fixed shell program, versions passed as positional arguments
        [bash, "-c", guard, "opencode-v2", lib, installed, target]
    ).returncode
    if rc not in (0, 3):  # 3 = this transaction stopped the service.
        return rc
    try:
        rotate(PREVIOUS if rollback else STAGED, installed, target)
    finally:
        if rc == 3:
            restart = 'source "$1" && _opencode_v2_restart_after_rotation'
            result = subprocess.run(  # nosec B603 -- fixed shell program and bundled service helper
                [bash, "-c", restart, "opencode-v2", lib]
            )
            if result.returncode:
                raise RuntimeError("service start failed; check opencode2 service status and aidevops opencode-runtime status")
    state = Path(os.environ.get("AIDEVOPS_OPENCODE_V2_STATE_HOME") or ROOT / "state")
    deferred = state / "opencode/upgrade-deferral.json"
    if not deferred.is_symlink():
        deferred.unlink(missing_ok=True)
    print(f"OpenCode V2: {installed} -> {target}; previous package retained for offline rollback")
    return 0


def maintain(action):
    installed = version_at(LIVE)
    if action == "status":
        print(f"OpenCode V2: installed={installed or 'absent'} previous={version_at(PREVIOUS) or 'none'} "
              f"staged={version_at(STAGED) or 'none'} channel={'rollback' if HOLD.exists() else 'latest'}")
        return 0
    if not installed:
        raise ValueError("no managed OpenCode V2 installation")
    if action == "resume":
        HOLD.unlink(missing_ok=True)
    rollback = action == "rollback"
    if HOLD.exists() and not rollback:
        print("OpenCode V2 rollback held; use aidevops opencode-runtime resume to follow latest")
        return 0
    target = version_at(PREVIOUS) if rollback else latest()
    if not target:
        raise ValueError("no previous runtime available")
    if not rollback:
        if tuple(map(int, target.split("."))) <= tuple(map(int, installed.split("."))):
            return 0
        prepare(STAGED, target)
    elif HOLD.exists():
        raise ValueError("already rolled back; use resume")
    # Keep the lock across safety checks, stop, rotation and restart. Return
    # the activation result, not the status of a successful npm download.
    return activate(installed, target, rollback)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=["target", "status", "update", "scheduled", "rollback", "resume", "idle"])
    parser.add_argument("--service", type=Path)
    parser.add_argument("--pid", type=int)
    parser.add_argument("--exclude-session", default="")
    args = parser.parse_args()
    if args.action == "idle":
        return 0 if args.service and service_idle(args.service, args.pid, exclude_session=args.exclude_session or None) else 2
    if args.action == "target":
        print(latest())
        return 0
    if args.action == "scheduled" and not (LIVE / BIN).is_file():
        return 0
    if any(p.is_symlink() for p in (ROOT, LIVE, STAGED, PREVIOUS, HOLD)):
        raise ValueError("unsafe managed runtime path")
    if not ROOT.is_dir():
        raise ValueError("no isolated runtime directory")
    with os.fdopen(os.open(ROOT / ".channel.lock", os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600), "r+") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        result = maintain(args.action)
        # Desktop may finish staging after the CLI has already caught up.
        if (not result and args.action in ("scheduled", "update", "resume")
                and sys.platform == "darwin" and (ROOT / "desktop.staged-updates").is_file()):
            from opencode_desktop_native import sync_bundle

            sync_bundle()
        return result


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, ValueError, RuntimeError, HTTPException, subprocess.SubprocessError) as error:
        sys.exit(f"OpenCode V2: {error}")
