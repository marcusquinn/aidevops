#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Stage exact stable V2 packages and keep a single offline rollback slot."""

from __future__ import annotations

import argparse
import fcntl
from http.client import HTTPConnection, HTTPException, HTTPSConnection
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

SCRIPTS = Path(__file__).resolve().parent
ROOT = Path(os.environ.get("AIDEVOPS_OPENCODE_V2_ROOT") or Path.home() / ".aidevops/runtimes/opencode-v2")
LIVE = ROOT / "runtime"
PREVIOUS = ROOT / "runtime.previous"
STAGED = ROOT / "runtime.next"
HOLD = ROOT / "rollback.version"
BIN = Path("node_modules/.bin/opencode2")
VERSION = re.compile(r"2\.[0-9]+\.[0-9]+")


def latest():
    # Never use a project's .npmrc or pass a floating tag to the installer.
    result = subprocess.run(
        ["npm", "view", "@opencode/cli@latest", "version", "--fetch-retries=1", "--fetch-timeout=10000"],
        cwd=Path.home(), capture_output=True, text=True, timeout=35, check=True,
    )
    version = result.stdout.strip()
    if not VERSION.fullmatch(version):
        raise ValueError("npm latest is not a stable OpenCode 2 release")
    return version


def version_at(prefix):
    binary = prefix / BIN
    if not binary.is_file():
        return None
    if prefix.resolve() not in binary.resolve().parents:
        raise ValueError(f"refusing external executable in {prefix.name}")
    output = subprocess.check_output([binary, "--version"], text=True, timeout=15).strip()
    match = re.fullmatch(r"(?:opencode )?v?(2\.[0-9]+\.[0-9]+)", output, re.I)
    if not match:
        raise ValueError(f"invalid OpenCode 2 version in {prefix.name}")
    return match[1]


def prepare(target):
    if version_at(STAGED) == target:
        return
    # npm failure or an incorrect binary must not touch the active service.
    with tempfile.TemporaryDirectory(prefix=".stage-", dir=ROOT) as tmp:
        package = Path(tmp) / "prefix"
        package.mkdir()
        subprocess.run(
            ["npm", "install", "--no-audit", "--no-fund", "--prefix", package, f"@opencode/cli@{target}"],
            cwd=ROOT, timeout=180, check=True,
        )
        if version_at(package) != target:
            raise ValueError("candidate failed exact-version verification")
        if STAGED.exists():
            STAGED.rename(Path(tmp) / "obsolete")
        package.rename(STAGED)


def idle(service, expected_pid):
    """Query process-wide activity; a connected client is not itself work."""
    from urllib.parse import urlsplit
    from lib.opencode_v2_service_io import load_loopback_service, read_regular_json

    pid = (read_regular_json(service) or {}).get("pid")
    if type(pid) is not int or pid <= 1 or (expected_pid is not None and pid != expected_pid):
        return False
    endpoint = load_loopback_service(service)
    if not endpoint:
        return False
    url, headers = endpoint
    parsed = urlsplit(url)
    transport = HTTPSConnection if parsed.scheme == "https" else HTTPConnection
    # No proxies or redirects with the local service credential.
    def get(route):
        conn = transport(parsed.hostname, parsed.port, timeout=4)
        try:
            conn.request("GET", route, headers=headers)
            response = conn.getresponse()
            data = json.loads(response.read(1048576)) if response.status == 200 else None
            return data if isinstance(data, dict) else {}
        finally:
            conn.close()

    if get("/api/info").get("pid") != pid or get("/api/session/active").get("data") != {}:
        return False
    jobs = get("/api/experimental/job").get("data")
    return isinstance(jobs, list) and all(
        isinstance(job, dict) and job.get("status") in ("completed", "error", "cancelled") for job in jobs
    )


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
    guard = 'source "$1" && _opencode_v2_prepare_activation "$2" "$3"'
    rc = subprocess.run(["bash", "-c", guard, "opencode-v2", lib, installed, target]).returncode
    if rc not in (0, 3):  # 3 = this transaction stopped the service.
        return rc
    try:
        rotate(PREVIOUS if rollback else STAGED, installed, target)
    finally:
        if rc == 3:
            restart = 'source "$1" && _opencode_v2_restart_after_rotation'
            if subprocess.run(["bash", "-c", restart, "opencode-v2", lib]).returncode:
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
        prepare(target)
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
    args = parser.parse_args()
    if args.action == "idle":
        return 0 if args.service and idle(args.service, args.pid) else 2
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
        return maintain(args.action)


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, ValueError, RuntimeError, HTTPException, subprocess.SubprocessError) as error:
        sys.exit(f"OpenCode V2: {error}")
