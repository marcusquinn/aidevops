#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Resolve creation registrations used by archive restoration proofs."""

import json


MANAGED_TABLE = "worktree_managed_lifetimes"
LEGACY_TABLE = "worktree_creation_backends"
NOT_ENROLLED = "restore-proof:verification-copy-not-enrolled"
# Static SQL per registration table; only values are bound as parameters.
REGISTRATION_SQL = {
    MANAGED_TABLE: ("SELECT record FROM worktree_managed_lifetimes WHERE path = ?",
                    "DELETE FROM worktree_managed_lifetimes WHERE path = ?"),
    LEGACY_TABLE: ("SELECT record FROM worktree_creation_backends WHERE path = ?",
                   "DELETE FROM worktree_creation_backends WHERE path = ?"),
}


def registration_table(registered):
    """The registry table that owns a sealed creation registration."""
    if registered.get("backend") == "legacy-guards" and "manager" not in registered:
        return LEGACY_TABLE
    return MANAGED_TABLE


def legacy_registration(connection, target):
    """Return the legacy-guards creation record for target, or None."""
    from worktree_lifetime_archive import require
    if connection.execute("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?",
                          (LEGACY_TABLE,)).fetchone() is None:
        return None
    row = connection.execute(REGISTRATION_SQL[LEGACY_TABLE][0], (str(target),)).fetchone()
    if row is None:
        return None
    registered = json.loads(row[0])
    invalid = "restore-proof:invalid-creation-backend"
    require(registered.get("schema") == 1, invalid)
    require(registration_table(registered) == LEGACY_TABLE, invalid)
    require(registered.get("identity", {}).get("path") == str(target), invalid)
    require(registered.get("generation"), invalid)
    return registered


def creation_registration(connection, target):
    """GH#35957: resolve the verification copy's creation registration.

    A managed-lifetime row wins. macOS and AIDEVOPS_WORKTREE_MANAGER=legacy-guards
    creation deliberately records only a worktree_creation_backends entry and never
    a synthetic managed receipt (worktree_lifetime_owner.register), so the proof
    binds that record's identity and generation instead.
    """
    from worktree_lifetime_archive import managed_module, require
    managed = managed_module()
    try:
        registered = managed.load(connection, str(target))
    except managed.NotEnrolled:
        registered = legacy_registration(connection, target)
        require(registered is not None, NOT_ENROLLED)
    managed.verify_identity(registered, target)
    return registered


def _git_worktree_paths(common):
    """Paths Git lists for common, or None when that cannot be proven (fail closed)."""
    import os
    import shutil
    import subprocess  # nosec B404 -- fixed Git executable, argv only
    if _proven_absent(common):
        return set()  # The repository is gone, so Git cannot list anything.
    git = shutil.which("git")
    if git is None:
        return None
    environment = {key: value for key, value in os.environ.items() if not key.startswith("GIT_")}
    environment.update(GIT_OPTIONAL_LOCKS="0", GIT_NO_LAZY_FETCH="1")
    try:
        result = subprocess.run(  # nosec B603 -- resolved Git, fixed subcommands, argv-only path
            [git, "-C", common, "worktree", "list", "--porcelain", "-z"],
            env=environment, capture_output=True, timeout=20, check=False)
    except (OSError, subprocess.SubprocessError):
        return None
    if result.returncode != 0:
        return None
    return {os.fsdecode(entry[9:]) for entry in result.stdout.split(b"\0") if entry.startswith(b"worktree ")}


def _proven_absent(path):
    """True only when the OS reports ENOENT; permission errors are unknown, not absent."""
    import os
    try:
        os.lstat(path)
    except FileNotFoundError:
        return True
    except OSError:
        return False
    return False


def _is_restore_slot(path):
    from pathlib import Path
    parts = Path(path).parts
    return ".producer-transactions" in parts and any(part.startswith(".restore-") for part in parts)


def prune_legacy(connection, max_seconds=20, batch=1000):
    """GH#41680: delete legacy creation rows whose worktree is provably gone.

    Runs inside the caller's registry transaction. A row is kept unless its path
    is absent, has no worktree_owners row, is not a restore-proof slot, and Git
    (or the removal of the record's common dir) shows it is no longer registered.
    Rows are read in keyset-ordered batches (no full materialisation) and the
    pass stops at the time bound; deferred rows are those after the stop point.
    """
    import time
    counts = {"pruned": 0, "retained": 0, "deferred": 0}
    if not _table_exists(connection, LEGACY_TABLE):
        return counts
    has_owners = _table_exists(connection, "worktree_owners")
    deadline = time.monotonic() + max_seconds
    listings = {}
    last = ""
    while True:
        rows = connection.execute("SELECT path, record FROM worktree_creation_backends "
                                  "WHERE path > ? ORDER BY path LIMIT ?", (last, batch)).fetchall()
        if not rows:
            return counts
        for path, raw in rows:
            if time.monotonic() > deadline:
                counts["deferred"] = connection.execute(
                    "SELECT COUNT(*) FROM worktree_creation_backends WHERE path >= ?", (path,)).fetchone()[0]
                return counts
            last = path
            if _removable(connection, path, raw, has_owners, listings):
                connection.execute(REGISTRATION_SQL[LEGACY_TABLE][1], (path,))
                counts["pruned"] += 1
            else:
                counts["retained"] += 1


def _table_exists(connection, name):
    return connection.execute("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?",
                              (name,)).fetchone() is not None


def _record_common(raw):
    """The record's absolute git common dir, or None when it is not provable."""
    import os
    try:
        common = json.loads(raw)["identity"]["common"]
    except (ValueError, KeyError, TypeError):
        return None
    return common if isinstance(common, str) and os.path.isabs(common) else None


def _removable(connection, path, raw, has_owners, listings):
    """True only when every prune condition holds; any doubt keeps the row."""
    import os
    if not _proven_absent(path) or _is_restore_slot(path):
        return False
    if has_owners and connection.execute("SELECT 1 FROM worktree_owners WHERE worktree_path = ?",
                                         (path,)).fetchone() is not None:
        return False
    common = _record_common(raw)
    if common is None:
        return False
    if common not in listings:
        listings[common] = _git_worktree_paths(common)
    listed = listings[common]
    return listed is not None and path not in listed and os.path.normpath(path) not in listed


def main(argv):
    """CLI: prune-legacy [max_seconds] runs one bounded fail-closed registry transaction."""
    from worktree_lifetime_archive import transaction
    if not argv or argv[0] != "prune-legacy":
        print("usage: worktree_archive_registration.py prune-legacy [max_seconds]")
        return 1
    seconds = int(argv[1]) if len(argv) > 1 else 20
    with transaction() as connection:
        counts = prune_legacy(connection, max_seconds=seconds)
    print("legacy creation rows: pruned=%(pruned)d retained=%(retained)d deferred=%(deferred)d" % counts)
    return 0


if __name__ == "__main__":
    import sys
    sys.exit(main(sys.argv[1:]))
