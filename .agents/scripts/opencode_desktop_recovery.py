#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Opt-in macOS OpenCode Desktop layout snapshots. Never writes a session DB."""

from __future__ import annotations

import argparse
from contextlib import closing
from datetime import datetime
import fcntl
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import sqlite3
import stat
import subprocess  # nosec B404 -- only absolute ps and launchctl with fixed operations, no shell
import sys
import tempfile

HOME = Path.home()
STORE = HOME / ".aidevops/desktop-recovery"
LIVE = HOME / "Library/Application Support/rune-opencode.stable/opencode.sqlite"
SERVICE = HOME / ".aidevops/runtimes/opencode-v2/state/opencode/service.json"
LABEL = "sh.aidevops.opencode-desktop-snapshot"
AGENT = HOME / "Library/LaunchAgents" / (LABEL + ".plist")
NAME = re.compile(r"(snap|undo|saved)-\d{8}-\d{6}-\d{6}\.sqlite")
KEYS = ("navigation.pins", "tabs", "tabs.info", "side", "side.rest", "sidebar.sections", "rune.layout")


def require(condition: object, reason: str) -> None:
    if not condition:
        raise ValueError(reason)


def private(path: Path) -> os.stat_result:
    info = path.lstat()
    require(stat.S_ISREG(info.st_mode) and info.st_uid == os.getuid() and info.st_nlink == 1
            and not info.st_mode & 0o077, f"Expected a private regular file: {path.name}")
    return info


def connect(path: Path, mode: str = "ro") -> sqlite3.Connection:
    # Saved backups are standalone. macOS system SQLite otherwise requires
    # writable WAL sidecars just to open a read-only WAL-format snapshot.
    if mode == "ro":
        require(path.parent == STORE and NAME.fullmatch(path.name), "Expected saved snapshot")
        require(not os.path.lexists(str(path) + "-wal"), "Unexpected snapshot WAL")
        mode = "ro&immutable=1"
    db = sqlite3.connect(f"{path.as_uri()}?mode={mode}", uri=True, timeout=1)
    db.execute("PRAGMA trusted_schema=OFF")
    return db


def layout(db: sqlite3.Connection) -> tuple[str, int, int]:
    require(db.execute("PRAGMA quick_check").fetchone() == ("ok",), "Desktop database check failed")
    require(not db.execute("SELECT 1 FROM outbox LIMIT 1").fetchone(), "Pending outbox; refusing snapshot/restore")
    rows = [(name, key, value) for name, key, value in db.execute(
        "SELECT name,key,value FROM state ORDER BY name,key") if key in KEYS]
    require(rows, "Unknown Desktop layout")
    pins = sum(len(json.loads(v)["items"]) for _, k, v in rows if k == "navigation.pins")
    tabs = sum(len(json.loads(v)) for _, k, v in rows if k == "tabs")
    return hashlib.sha256(repr(rows).encode()).hexdigest(), pins, tabs


def managed(db: sqlite3.Connection) -> bool:
    private(SERVICE)
    url = json.loads(SERVICE.read_bytes()).get("url", "")
    require(re.fullmatch(r"http://127\.0\.0\.1:\d+/?", url), "Expected managed loopback service")
    row = db.execute("SELECT value FROM state WHERE name='opencode.global.dat' "
                     "AND key='rune.outbox.sidecar_url'").fetchone()
    endpoints = json.loads(row[0]) if row else []
    return isinstance(endpoints, list) and url.rstrip("/") in endpoints


def fingerprint() -> list:
    result = []
    for path in (LIVE, Path(str(LIVE) + "-wal")):
        if path != LIVE and not os.path.lexists(path):
            continue
        info = private(path)
        result.append((path, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns))
    return result


def stop_if_busy(status: int, _remaining: int, _total: int) -> None:
    # Python's backup otherwise retries SQLITE_BUSY/LOCKED indefinitely.
    if status not in (sqlite3.SQLITE_OK, sqlite3.SQLITE_DONE):
        raise RuntimeError("Desktop database is busy; try again later")


def save(db: sqlite3.Connection, prefix: str) -> Path:
    name = datetime.now().strftime(prefix + "-%Y%m%d-%H%M%S-%f.sqlite")
    dest = STORE / name
    with tempfile.TemporaryDirectory(dir=STORE) as tmp:
        staged = Path(tmp) / name
        with closing(sqlite3.connect(staged)) as target:
            db.backup(target, progress=stop_if_busy)
            require(layout(db) == layout(target), "Layout changed during backup")
        staged.chmod(0o600)
        staged.replace(dest)
    print(name)
    return dest


def snapshots(prefix: str) -> list[Path]:
    return sorted((p for p in STORE.glob(prefix + "-*.sqlite") if NAME.fullmatch(p.name)), reverse=True)


def describe(path: Path) -> tuple[str, int, int]:
    private(path)
    with closing(connect(path)) as db:
        return layout(db)


def list_snapshots() -> None:
    for prefix in ("saved", "snap", "undo"):
        for path in snapshots(prefix):
            _, pins, tabs = describe(path)
            print(f"{path.name}: {pins} pins, {tabs} tabs")


def snapshot() -> None:
    # Rune can hold exclusive WAL locks. Recover only a stable private copy,
    # never attach to the live WAL or checkpoint it behind the client's back.
    before = fingerprint()
    stamp = STORE / ".last-copy"
    signature = hashlib.sha256(repr(before).encode()).hexdigest()
    if os.path.lexists(stamp):
        private(stamp)
        if stamp.read_text() == signature and snapshots("snap"):
            return
    with tempfile.TemporaryDirectory(dir=STORE) as tmp:
        for path, *_ in before:
            shutil.copyfile(path, Path(tmp) / path.name)
        require(before == fingerprint(), "Desktop wrote during copy; retry next interval")
        with closing(connect(Path(tmp) / LIVE.name, "rw")) as db:
            if not managed(db):
                print("Skipping non-managed layout")
                return
            current, pins, tabs = layout(db)
            previous = snapshots("snap")
            if not (pins or tabs):
                return
            if not previous or describe(previous[0])[0] != current:
                save(db, "snap")
            staged = Path(tmp) / "stamp"
            staged.write_text(signature)
            staged.chmod(0o600)
            staged.replace(stamp)
    # Keep recent changes plus one sample per day for the last seven sampled days.
    days = set()
    for index, path in enumerate(snapshots("snap")):
        day = path.name[5:13]
        keep = index < 12 or (day not in days and len(days) < 7)
        days.add(day)
        if not keep:
            private(path)
            path.unlink()


def require_closed() -> None:
    # macOS pgrep normally omits its ancestors, including the Desktop hosting
    # an integrated terminal. Enumerate executable names, never arguments.
    result = subprocess.run(  # nosec B603 -- absolute system binary and literal options only
        ["/bin/ps", "-axo", "uid=,comm="], capture_output=True,
        timeout=5, check=True, text=True, errors="replace")
    owned = [parts[1] for line in result.stdout.splitlines()
             if len(parts := line.split(None, 1)) == 2 and parts[0] == str(os.getuid())]
    require(owned, "Cannot verify Desktop is closed")
    require(not any(Path(exe).name == "OpenCode" for exe in owned),
            "Fully quit OpenCode Desktop (Command-Q) before restoring")


def restore(name: str) -> None:
    require(NAME.fullmatch(name), "Use the exact filename from recovery list")
    require_closed()
    path = STORE / name
    private(path)
    fingerprint()
    with closing(connect(path)) as src, closing(connect(LIVE, "rw")) as dst:
        expected = layout(src)
        require(name.startswith("undo-") or managed(src), "Not a managed Desktop snapshot")
        # Hold SQLite's own lock across the rollback copy and transactional
        # restore, including when a clean quit left nonempty WAL sidecars.
        dst.execute("PRAGMA locking_mode=EXCLUSIVE")
        dst.execute("BEGIN EXCLUSIVE")
        dst.commit()
        for query in ("PRAGMA user_version", "SELECT sql FROM sqlite_schema ORDER BY name",
                      "SELECT * FROM plugin_trust ORDER BY id", "SELECT * FROM plugin ORDER BY id"):
            require(src.execute(query).fetchall() == dst.execute(query).fetchall(),
                    "Desktop schema or plugin approvals changed; refusing to roll them back")
        layout(dst)
        print("Rollback copy:")
        save(dst, "undo")
        require_closed()
        src.backup(dst, progress=stop_if_busy)
        require(layout(dst) == expected, "Restored layout did not verify; use the rollback copy")
    print(f"Restored {expected[1]} pins, {expected[2]} tabs.")
    if name.startswith("undo-"):
        print("Rollback may belong to another service. Verify the original service before reopening Desktop.")


def schedule(enable: bool) -> None:
    # Install a self-contained copy: no worktree, versioned bundle, user
    # site-packages or ambient Python search path in the login job.
    script = STORE / "recovery.py"
    domain = f"gui/{os.getuid()}"
    service = domain + "/" + LABEL
    args = ["/usr/bin/python3", "-I", str(script), "snapshot"]
    definition = plistlib.dumps({"Label": LABEL, "ProgramArguments": args, "RunAtLoad": True,
                                 "StartInterval": 120, "Umask": 0o077, "ProcessType": "Background"})
    if os.path.lexists(AGENT):
        private(AGENT)
        require(AGENT.read_bytes() == definition, "Unmanaged LaunchAgent; leaving unchanged")
    elif not enable:
        return
    loaded = subprocess.run(  # nosec B603 -- fixed launchctl command, numeric uid and constant label
        ["/bin/launchctl", "print", service], capture_output=True, timeout=10, check=False).returncode == 0
    if not enable:
        if loaded:
            subprocess.run(  # nosec B603 -- verified owned agent, fixed domain and label
                ["/bin/launchctl", "bootout", service], timeout=15, check=True)
        AGENT.unlink()
        print("Local Desktop snapshots disabled")
        return
    source = Path(__file__).read_bytes()
    if os.path.lexists(script):
        private(script)
        installed = script.read_bytes()
        # v3.39.485 runs the same scheduled snapshot job. Leave that exact
        # copy in place; only the CLI restore instructions have changed.
        previous = "f9c45a30d89cefb1e0627bc00354dc6e2007c0bf6fde57e02e6625a2f9d5cad5"
        require(installed == source or hashlib.sha256(installed).hexdigest() == previous,
                "Existing recovery script differs; review it before replacing")
    else:
        with script.open("xb") as stream:
            stream.write(source)
    if not AGENT.exists():
        AGENT.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        with AGENT.open("xb") as stream:
            stream.write(definition)
    if not loaded:
        subprocess.run(  # nosec B603 -- only the generated or byte-matched user LaunchAgent, no shell
            ["/bin/launchctl", "bootstrap", domain, str(AGENT)], timeout=15, check=True)
    print("Local Desktop snapshots enabled")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="action", required=True)
    commands.add_parser("enable", help="Save private local UI snapshots, including drafts, every two minutes on change")
    commands.add_parser("disable", help="Stop scheduled snapshots; retain existing files")
    commands.add_parser("list", help="Show available layouts")
    commands.add_parser("snapshot", help="Save a changed managed layout now")
    commands.add_parser("restore", help="Replace closed Desktop UI state, preserving a rollback copy").add_argument("name")
    args = parser.parse_args()
    require(sys.platform == "darwin" and os.getuid() != 0, "Requires a macOS user session")
    os.umask(0o077)
    STORE.mkdir(mode=0o700, parents=True, exist_ok=True)
    info = STORE.lstat()
    require(stat.S_ISDIR(info.st_mode) and info.st_uid == os.getuid() and not info.st_mode & 0o077,
            "Unsafe snapshot directory")
    with os.fdopen(os.open(STORE / ".lock", os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600), "r+") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if args.action in ("enable", "disable"):
            schedule(args.action == "enable")
        elif args.action == "snapshot":
            snapshot()
        elif args.action == "restore":
            restore(args.name)
        else:
            list_snapshots()


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError, TypeError, RuntimeError, sqlite3.Error, subprocess.SubprocessError) as exc:
        sys.exit(f"Desktop recovery: {exc}")
