#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Prune expired `refs/aidevops/wip-base/<operation>` pins (GH#42539).

A pin is deleted only when nothing can still need it, and the pass fails
closed: an unreadable archive root or registry deletes zero refs. Deletion is
a compare-and-swap `update-ref -d <ref> <oid>`, so a pin recreated after the
scan is never removed.

Usage: worktree_wip_base_prune.py REPO ARCHIVE_ROOT STATE_DIR dry-run|apply
"""

import json
from pathlib import Path
import shutil
import sqlite3
import subprocess
import sys

PREFIX = "refs/aidevops/wip-base/"
RETIRED_TYPES = ("worktree-retired", "foreign-worktree-retired")
GIT_TIMEOUT = 60


class Unreadable(Exception):
    """Retention state could not be read; nothing may be deleted."""


def git(repo, *arguments):
    """Run git in REPO and return the completed process."""
    binary = shutil.which("git")
    if binary is None:
        raise Unreadable("git unavailable")
    return subprocess.run(  # nosec B603 -- resolved Git, internal subcommands, argv-only paths and refs
        [binary, "-C", str(repo), *arguments], capture_output=True,
        text=True, timeout=GIT_TIMEOUT, check=False)


def pins(repo):
    """Map each wip-base ref to its object id."""
    result = git(repo, "for-each-ref", "--format=%(refname) %(objectname)", PREFIX)
    if result.returncode:
        raise Unreadable("ref listing failed")
    found = {}
    for line in result.stdout.splitlines():
        reference, _, oid = line.partition(" ")
        if reference.startswith(PREFIX) and oid:
            found[reference] = oid
    return found


def archive_bases(root):
    """Base commits of every archive still present under the archive root."""
    if not root.is_dir():
        raise Unreadable("archive root unreadable")
    bases = set()
    try:
        for manifest in root.glob("*/*/*/manifest.json"):
            base = json.loads(manifest.read_bytes()).get("base_sha")
            if isinstance(base, str):
                bases.add(base)
    except (OSError, ValueError, AttributeError) as error:
        raise Unreadable(f"archive manifest unreadable: {error}") from error
    return bases


def registry_state(state_dir):
    """Return the wip-base refs named by receipts of generations not yet retired."""
    database = state_dir / "registry.sqlite3"
    if not database.is_file():
        raise Unreadable("registry unavailable")
    receipts, retired = [], set()
    try:
        connection = sqlite3.connect(f"file:{database}?mode=ro", uri=True, timeout=10)
        try:
            for (payload,) in connection.execute("SELECT payload FROM events"):
                event = json.loads(payload)
                if not isinstance(event, dict):
                    continue
                if event.get("type") == "wip-preserved":
                    receipts.append((event.get("base_ref"), event.get("generation_id")))
                elif event.get("type") in RETIRED_TYPES:
                    retired.add(event.get("generation_id"))
        finally:
            connection.close()
    except (sqlite3.Error, ValueError) as error:
        raise Unreadable(f"registry unreadable: {error}") from error
    return {reference for reference, generation in receipts if generation not in retired}


def prune(repo, root, state_dir, mode):
    """Print one line per pin; return 0 on success, 1 when failing closed."""
    try:
        found = pins(repo)
        bases = archive_bases(root)
        live = registry_state(state_dir)
    except (Unreadable, subprocess.TimeoutExpired) as error:
        print(f"kept-all\t{error}", file=sys.stderr)
        return 1
    failed = False
    for reference, oid in sorted(found.items()):
        if oid in bases:
            print(f"kept\t{reference}\tarchive-present")
        elif reference in live:
            print(f"kept\t{reference}\tunretired-generation")
        elif mode == "dry-run":
            print(f"would-delete\t{reference}")
        else:
            result = git(repo, "update-ref", "-d", reference, oid)
            if result.returncode:
                print(f"kept\t{reference}\tcas-failed", file=sys.stderr)
                failed = True
            else:
                print(f"deleted\t{reference}")
    return int(failed)


def main():
    """Validate arguments and run the prune pass."""
    if len(sys.argv) != 5 or sys.argv[4] not in ("dry-run", "apply"):
        raise SystemExit(__doc__)
    repo = Path(sys.argv[1])
    if not repo.is_dir():
        print("kept-all\trepository unreadable", file=sys.stderr)
        return 1
    return prune(repo, Path(sys.argv[2]), Path(sys.argv[3]), sys.argv[4])


if __name__ == "__main__":
    sys.exit(main())
