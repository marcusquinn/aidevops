#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Preview or reversibly archive finished managed V2 sessions (GH#43417)."""

from __future__ import annotations

import argparse
from collections import Counter
from contextlib import ExitStack
import fcntl
from http.client import HTTPException
import os
import sqlite3
import sys

from lib.opencode_archive_api import ArchiveAPI, deferral_reason_code
from lib.opencode_archive_evidence import ArchiveEvidence
from lib.opencode_archive_policy import ENABLED, ROOT, STATE, deliberate_exit, owned, record_archive, workers
from lib.opencode_archive_receipts import completed, generation_lock
from lib.opencode_archive_retention import retention_reason

EXTENDED = STATE / "extended"


def setup_defaults() -> None:
    # Older --disable removed the enabled flag but left the state directory.
    # Never re-enable it, even on upgrade. Exclusive creation also preserves a
    # concurrent explicit choice and keeps any existing extended policy intact.
    try:
        STATE.mkdir(mode=0o700)
    except FileExistsError:
        return
    # A concurrent --disable also creates .lock. Never override that choice.
    try:
        with (STATE / ".lock").open("x") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            with ENABLED.open("x") as stream:
                stream.write("enabled\n")
    except FileExistsError:
        return
    print("Managed OpenCode: automatic worker and deliberate exit cleanup enabled")


def classify(row: dict, ledger: dict[str, int], evidence: ArchiveEvidence | None) -> str:
    if deliberate_exit(row):
        return "tabby"
    if os.path.lexists(STATE / f"{row['id']}.worker"):
        # Never fall through from an invalidated generation to historical rules.
        return "worker" if row["id"] in ledger and completed(row) else ""
    return retention_reason(row, evidence) if evidence else ""


def sync(apply: bool, limit: int, evidence: ArchiveEvidence | None) -> None:
    api = ArchiveAPI(ROOT / "state/opencode/service.json")
    ledger = workers()
    protected = api.protected()
    candidates = {}
    for row in api.roots():
        kind = classify(row, ledger, evidence)
        if kind and row["id"] not in protected:
            candidates[row["id"]] = kind
    counts = Counter(candidates.values())
    print(f"Eligible: workers={counts['worker']} tabby={counts['tabby']} protected={len(protected)}")
    if evidence:
        print("Extended:", " ".join(f"{k}={counts[k]}" for k in (
            "failed-worker", "ended-worker", "research-task", "single-prompt",
            "empty", "retired-tabby", "interactive-30d"
        )))
    if not apply:
        return
    archived = 0
    for sid, kind in list(candidates.items())[:limit]:
        if sid in api.protected():
            continue
        with generation_lock():
            if classify(api.session(sid), ledger, evidence) == kind:
                api.archive(sid)
                record_archive(sid, kind)
                archived += 1
    print(f"Confirmed archived={archived}; remaining or skipped={len(candidates) - archived}")


def run_sync(apply: bool, limit: int, extended: bool) -> None:
    with ExitStack() as stack:
        sync(apply, limit, ArchiveEvidence(stack) if extended else None)


def extended_enabled() -> bool:
    return EXTENDED.is_file() and owned(EXTENDED) and EXTENDED.read_bytes() == b"extended\n"


def enable(extended: bool) -> None:
    if not extended:
        EXTENDED.unlink(missing_ok=True)
    elif not extended_enabled():
        with EXTENDED.open("x") as stream:
            stream.write("extended\n")
    if not os.path.lexists(ENABLED):
        with ENABLED.open("x") as stream:
            stream.write("enabled\n")
    print("Scheduled sync: on")
    print("Extended policy:", "on" if extended_enabled() else "off")


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    group = parser.add_mutually_exclusive_group()
    group.add_argument("--setup", action="store_true", help=argparse.SUPPRESS)
    for flag in ("apply", "enable", "disable", "scheduled"):
        group.add_argument("--" + flag, action="store_true")
    parser.add_argument("--extended", action="store_true",
                        help="include retired tasks after 7 days and idle interactive roots after 30 days")
    parser.add_argument("--limit", type=int, default=40)
    args = parser.parse_args()
    if args.extended and (args.disable or args.scheduled or args.setup):
        parser.error("use --extended with preview, --apply or --enable")
    return args


def main() -> None:
    args = parse_args()
    if args.scheduled and not ENABLED.is_file():
        return
    if not 1 <= args.limit <= 1000 or not owned(ROOT):
        raise ValueError("expected managed root and limit 1..1000")
    if args.setup:
        setup_defaults()
        return
    if not (args.enable or args.disable or args.scheduled or args.apply):
        print("Scheduled sync:", "on" if ENABLED.is_file() else "off")
        print("Extended policy:", "on" if extended_enabled() else "off")
        run_sync(False, args.limit, args.extended or extended_enabled())
        return
    STATE.mkdir(mode=0o700, exist_ok=True)
    if not owned(STATE):
        raise ValueError("unsafe archive state directory")
    with os.fdopen(os.open(STATE / ".lock", os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600), "r+") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        if args.disable:
            ENABLED.unlink(missing_ok=True)
            EXTENDED.unlink(missing_ok=True)
            print("Scheduled sync: off")
        elif args.enable:
            enable(args.extended)
        elif args.apply or (ENABLED.is_file() and owned(ENABLED) and ENABLED.read_bytes() == b"enabled\n"):
            run_sync(True, args.limit, args.extended or extended_enabled())


def _format_deferral(error: Exception) -> str:
    code = deferral_reason_code(error)
    suffix = f" ({code})" if code else ""
    return f"Archive sync deferred: {type(error).__name__}{suffix}; check managed V2 service and worker ledger"


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, TypeError, KeyError, HTTPException, sqlite3.Error) as error:
        sys.exit(_format_deferral(error))
