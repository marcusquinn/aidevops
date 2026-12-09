#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Query OpenCode session DB and classify the session tail.

Extracted from the inline heredoc in worker-lifecycle-common.sh
(_run_session_tail_python) to reduce function complexity and enable
independent testing.

Reads env vars:
    SESSION_TAIL_DB_PATH   - path to the OpenCode SQLite database
    SESSION_TAIL_TITLE     - session title fragment to match
    SESSION_TAIL_TIMEOUT   - recent-activity window in seconds
    SESSION_TAIL_LIMIT     - max number of 'part' rows to inspect

Prints: "classification|summary" to stdout.
"""

import contextlib
import json
import os
import re
import sqlite3
import subprocess
import sys
import time
from pathlib import Path

from opencode_db_compat import (
    detect_session_tables,
    extract_v2_text_parts,
    extract_v2_tool_calls,
    parse_json_dict,
    table_columns,
)

PROVIDER_MARKERS = (
    "rate limit",
    "rate-limit",
    "429",
    "backoff",
    "retrying",
    "retry after",
    "overloaded",
    "temporarily unavailable",
    "connection reset",
    "timed out",
    "timeout",
    "econnreset",
    "etimedout",
    "service unavailable",
)

SCRIPT_DIR = Path(__file__).resolve().parent
VAULT_HISTORY_HELPER = SCRIPT_DIR / "vault-managed-session-history-helper.sh"


def resolve_managed_db_path(db_path):
    """Return a Vault-gated OpenCode DB path when managed history is enabled."""
    if "AIDEVOPS_VAULT_MANAGED_SESSION_HISTORY" not in os.environ:
        return db_path
    if not VAULT_HISTORY_HELPER.exists():
        return db_path
    # The command is a repo-controlled helper path plus literal arguments; no
    # user input reaches the argv vector. Keep the explicit annotation so
    # external Bandit/CodeFactor B603 checks do not block safe Vault gating.
    result = subprocess.run(  # nosec B603
        [str(VAULT_HISTORY_HELPER), "require-read", "opencode"],
        check=False,
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    if result.returncode != 0:
        detail = result.stderr.strip() or "managed session/history read denied"
        print(f"vault-locked|{collapse(detail)}")
        raise SystemExit(result.returncode)
    return result.stdout.strip()


def collapse(value, limit=120):
    """Collapse whitespace and truncate a string for log-safe display."""
    value = re.sub(r"\s+", " ", value or "").strip()
    if len(value) > limit:
        value = value[: limit - 3] + "..."
    return value.replace("|", "/")


def find_session(cursor, session_title):
    """Find the most recent session matching *session_title* across V2 and V1.

    Returns (session_id, resolved_title) or None.
    """
    best = None
    best_created = -1
    for table in detect_session_tables(cursor.connection):
        row = cursor.execute(
            f"""
            SELECT id, title, time_created
            FROM {table}
            WHERE title LIKE ?
            ORDER BY time_created DESC
            LIMIT 1
            """,  # nosec B608 - validated constant table name
            (f"%{session_title}%",),
        ).fetchone()
        if row is None:
            continue
        created = int(row[2] or 0)
        if best is None or created > best_created:
            best = (row[0], row[1])
            best_created = created
    return best


def count_recent_messages(cursor, session_id, timeout_seconds):
    """Count messages created within the recent-activity window (V2 + V1)."""
    conn = cursor.connection
    total = 0
    for table in ("session_message", "message"):
        if not table_columns(conn, table):
            continue
        cursor.execute(
            f"""
            SELECT COUNT(*)
            FROM {table}
            WHERE session_id = ?
              AND (CASE WHEN time_created > 20000000000
                   THEN time_created / 1000
                   ELSE time_created END)
                  > strftime('%s', 'now') - ?
            """,  # nosec B608 - constant table name
            (session_id, timeout_seconds),
        )
        count = int(cursor.fetchone()[0] or 0)
        if count > 0:
            total = max(total, count)
    return total


def _v2_message_to_synthetic_parts(msg_id, msg_type, raw_data, msg_time):
    """Convert one V2 session_message row into V1-compatible (json, time) parts."""
    data = parse_json_dict(raw_data)
    if data is None:
        return []
    parts = []
    if msg_type == "user":
        for text in extract_v2_text_parts(msg_type, data):
            parts.append((json.dumps({"type": "text", "text": text}), msg_time))
    elif msg_type == "assistant":
        content = data.get("content")
        if isinstance(content, list):
            for item in content:
                if not isinstance(item, dict):
                    continue
                item_type = item.get("type", "unknown")
                if item_type == "text":
                    parts.append((json.dumps({"type": "text", "text": item.get("text", "")}), msg_time))
                elif item_type == "reasoning":
                    parts.append((json.dumps({"type": "reasoning"}), msg_time))
                elif item_type == "tool":
                    state = item.get("state") if isinstance(item.get("state"), dict) else {}
                    parts.append((json.dumps({
                        "type": "tool",
                        "tool": item.get("name") or item.get("tool") or "tool",
                        "state": state,
                    }), msg_time))
                else:
                    parts.append((json.dumps({"type": item_type}), msg_time))
        finish = data.get("finish")
        if finish:
            parts.append((json.dumps({"type": "step-finish", "reason": finish}), msg_time))
    elif msg_type in ("compaction", "idle"):
        reason = data.get("outcome") or data.get("status") or msg_type
        parts.append((json.dumps({"type": msg_type, "reason": reason}), msg_time))
    else:
        for call in extract_v2_tool_calls(data, str(msg_id), int(msg_time or 0)):
            parts.append((json.dumps({"type": "tool", "tool": call["tool"], "state": {"status": call["status"], "input": call["input"]}}), call["time_created"]))
    return parts


def fetch_recent_parts(cursor, session_id, part_limit):
    """Fetch the most recent *part_limit* parts, oldest-first (V1 part or V2 session_message)."""
    conn = cursor.connection
    if table_columns(conn, "part"):
        cursor.execute(
            """
            SELECT data, time_created
            FROM part
            WHERE session_id = ?
            ORDER BY time_created DESC
            LIMIT ?
            """,
            (session_id, part_limit),
        )
        rows = list(reversed(cursor.fetchall()))
        if rows:
            return rows
    if table_columns(conn, "session_message"):
        cursor.execute(
            """
            SELECT id, type, data, time_created
            FROM session_message
            WHERE session_id = ?
            ORDER BY time_created DESC, seq DESC
            LIMIT ?
            """,
            (session_id, part_limit),
        )
        v2_rows = list(reversed(cursor.fetchall()))
        parts = []
        for msg_id, msg_type, raw_data, msg_time in v2_rows:
            parts.extend(_v2_message_to_synthetic_parts(msg_id, msg_type, raw_data, msg_time))
        return parts[-part_limit:] if part_limit > 0 else parts
    return []


def parse_parts(part_rows):
    """Parse raw part rows into display entries and a search blob.

    Returns (entries, search_blob, newest_part_time).
    """
    entries = []
    search_blob = []
    newest_part_time = 0

    for raw_data, part_time in part_rows:
        ts = int(part_time or 0)
        if ts > 20000000000:
            ts //= 1000
        newest_part_time = max(newest_part_time, ts)
        data = json.loads(raw_data)
        part_type = data.get("type", "unknown")

        if part_type == "text":
            preview = collapse(data.get("text", ""))
            if preview:
                entries.append(f'text:"{preview}"')
                search_blob.append(preview.lower())
        elif part_type == "tool":
            state = data.get("state", {})
            status = collapse(str(state.get("status", "unknown")), 24)
            tool_input = state.get("input") if isinstance(state.get("input"), dict) else {}
            description = collapse(str(tool_input.get("description", "")))
            tool_name = collapse(str(data.get("tool") or data.get("name") or "tool"), 32)
            if description:
                entries.append(f'tool:{tool_name}({status}) "{description}"')
                search_blob.append(description.lower())
            else:
                entries.append(f"tool:{tool_name}({status})")
            err = state.get("error")
            if err:
                err_text = collapse(str(err.get("message") if isinstance(err, dict) else err))
                if err_text:
                    search_blob.append(err_text.lower())
        elif part_type == "step-finish":
            reason = collapse(str(data.get("reason", "done")), 32)
            entries.append(f"step-finish:{reason}")
        elif part_type == "step-start":
            entries.append("step-start")
        elif part_type == "reasoning":
            entries.append("reasoning")
        else:
            entries.append(collapse(part_type, 32))

    if not entries:
        entries.append("no-parts")

    return entries, search_blob, newest_part_time


def classify_session(recent_count, search_blob):
    """Classify session state as active, provider-waiting, or stalled."""
    joined_blob = " ".join(search_blob)
    if recent_count > 0:
        return "active"
    if any(marker in joined_blob for marker in PROVIDER_MARKERS):
        return "provider-waiting"
    return "stalled"


def format_summary(classification, resolved_title, recent_count,
                   newest_part_time, entries):
    """Build the final 'classification|summary' output line."""
    age_seconds = (
        max(0, int(time.time()) - newest_part_time)
        if newest_part_time
        else -1
    )
    tail_summary = " > ".join(entries[-5:])
    summary = (
        f'session="{collapse(resolved_title, 80)}"; '
        f"recent_messages={recent_count}; "
        f"newest_part_age={age_seconds}s; "
        f"tail={tail_summary}"
    )
    return f"{classification}|{summary}"


def main():
    """Entry point: read env vars, query DB, print classification."""
    db_path = resolve_managed_db_path(os.environ["SESSION_TAIL_DB_PATH"])
    session_title = os.environ["SESSION_TAIL_TITLE"]
    timeout_seconds = int(os.environ["SESSION_TAIL_TIMEOUT"])
    part_limit = int(os.environ["SESSION_TAIL_LIMIT"])

    try:
        # Read-only: avoids checkpoint-on-close exclusive lock (GH#40415).
        with contextlib.closing(
            sqlite3.connect(
                Path(db_path).resolve().as_uri() + "?mode=ro",
                uri=True,
                timeout=5,
            )
        ) as conn:
            conn.execute("PRAGMA busy_timeout=5000")
            cursor = conn.cursor()

            session_row = find_session(cursor, session_title)
            if not session_row:
                print("none|No OpenCode session found")
                return

            session_id, resolved_title = session_row
            recent_count = count_recent_messages(
                cursor, session_id, timeout_seconds
            )
            part_rows = fetch_recent_parts(cursor, session_id, part_limit)
    except sqlite3.Error as exc:
        print(
            f"none|Session evidence query failed: "
            f"{collapse(str(exc), 120)}"
        )
        return

    entries, search_blob, newest_part_time = parse_parts(part_rows)
    classification = classify_session(recent_count, search_blob)
    print(
        format_summary(
            classification, resolved_title, recent_count,
            newest_part_time, entries,
        )
    )


if __name__ == "__main__":
    main()
