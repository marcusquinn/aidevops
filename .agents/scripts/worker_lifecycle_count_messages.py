#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Count OpenCode session messages within a time window.

Extracted from the inline heredocs in worker-lifecycle-common.sh
(_count_recent_opencode_messages, _count_worker_messages) to reduce
shell nesting depth (GH#17561).

Reads env vars:
    DB_PATH   - path to the OpenCode SQLite database
    MODE      - "recent" (match by title) or "session" (match by session ID)
    MATCH     - title fragment (MODE=recent) or session ID (MODE=session)
    WINDOW    - time window in seconds

Prints: integer message count to stdout.
"""

import contextlib
import os
import sqlite3
from pathlib import Path

db = os.environ["DB_PATH"]
mode = os.environ.get("MODE", "recent")
match = os.environ.get("MATCH", "")
window = int(os.environ.get("WINDOW", "180"))

# Read-only: avoids checkpoint-on-close exclusive lock convoy (GH#40415).
with contextlib.closing(
    sqlite3.connect(Path(db).resolve().as_uri() + "?mode=ro", uri=True, timeout=5)
) as conn:
    conn.execute("PRAGMA busy_timeout=5000")
    cur = conn.cursor()
    tables = {r[0] for r in cur.execute("SELECT name FROM sqlite_master WHERE type='table'")}
    count = 0

    if mode == "session":
        for msg_table in ("session_message", "message"):
            if msg_table not in tables:
                continue
            cur.execute(
                f"SELECT COUNT(*) FROM {msg_table} m"  # nosec B608 - constant table name
                " WHERE m.session_id = ?"
                " AND (CASE WHEN m.time_created > 20000000000"
                "      THEN m.time_created / 1000 ELSE m.time_created END)"
                " > strftime('%s', 'now') - ?",
                (match, window),
            )
            count = max(count, int(cur.fetchone()[0] or 0))
    else:
        for msg_table, sess_table in (("session_message", "session_v2"), ("message", "session")):
            if msg_table not in tables or sess_table not in tables:
                continue
            cur.execute(
                f"SELECT COUNT(*) FROM {msg_table} m JOIN {sess_table} s ON m.session_id = s.id"  # nosec B608
                " WHERE s.title LIKE ?"
                " AND (CASE WHEN m.time_created > 20000000000"
                "      THEN m.time_created / 1000 ELSE m.time_created END)"
                " >= strftime('%s', 'now') - ?",
                (f"%{match}%", window),
            )
            count = max(count, int(cur.fetchone()[0] or 0))
print(count)
