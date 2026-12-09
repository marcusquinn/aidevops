#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Resolve OpenCode session ID from a session title.

Extracted from the inline heredoc in worker-lifecycle-common.sh
(_resolve_session_id_from_cmd) to reduce shell nesting depth (GH#17561).

Reads env vars:
    DB_PATH  - path to the OpenCode SQLite database
    TITLE    - session title to look up (exact match first, then LIKE)

Prints: session ID to stdout, or empty string if not found.
"""

import contextlib
import os
import sqlite3
from pathlib import Path

db = os.environ["DB_PATH"]
title = os.environ["TITLE"]
# Read-only: a read-write last connection checkpoints the WAL on close under an
# exclusive lock, which can block all other readers for minutes (GH#40415).
with contextlib.closing(
    sqlite3.connect(Path(db).resolve().as_uri() + "?mode=ro", uri=True, timeout=5)
) as conn:
    conn.execute("PRAGMA busy_timeout=5000")
    cur = conn.cursor()
    tables = {r[0] for r in cur.execute("SELECT name FROM sqlite_master WHERE type='table'")}
    row = None
    for sess_table in ("session_v2", "session"):
        if sess_table not in tables:
            continue
        cur.execute(
            f"SELECT id FROM {sess_table} WHERE title = ? ORDER BY time_created DESC LIMIT 1",  # nosec B608
            (title,),
        )
        row = cur.fetchone()
        if row:
            break
    if not row:
        for sess_table in ("session_v2", "session"):
            if sess_table not in tables:
                continue
            cur.execute(
                f"SELECT id FROM {sess_table} WHERE title LIKE ? ORDER BY time_created DESC LIMIT 1",  # nosec B608
                (f"%{title}%",),
            )
            row = cur.fetchone()
            if row:
                break
print(row[0] if row else "")
