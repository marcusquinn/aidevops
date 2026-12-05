"""Read the launch admission path without changing registry state."""

from __future__ import annotations

import os
from pathlib import Path

from .admission import AdmissionClosed
from .storage import LifecycleRegistry


def admitted_path(store: LifecycleRegistry, worktree: Path) -> Path | None:
    """Match declared and resolved paths; never lose a reservation to a symlink."""
    path = Path(os.path.abspath(worktree))
    with store.connection() as connection:
        if connection.execute("PRAGMA user_version").fetchone()[0] == 1:
            if connection.execute(
                "SELECT 1 FROM sqlite_master WHERE name='generation_admissions'",
            ).fetchone():
                raise ValueError("schema-one-with-admission-state")
            return None
        query = (
            "SELECT path FROM generation_admissions "
            "WHERE path=? OR substr(?,1,length(path)+1)=path||'/' "
            "ORDER BY (state='closed') DESC,length(path) DESC LIMIT 1"
        )
        declared = connection.execute(query, (str(path), str(path))).fetchone()
        resolved = str(worktree.resolve(strict=True))
        row = connection.execute(query, (resolved, resolved)).fetchone()
        if declared and (row is None or declared["path"] != row["path"]):
            raise AdmissionClosed("declared-resource-resolution-changed")
        return Path(row["path"]) if row is not None else None
