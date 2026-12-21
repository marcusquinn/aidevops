# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Distinguish completed automation from live or ambiguous family links (GH#43452)."""

from __future__ import annotations

import sqlite3

from lib.opencode_archive_api import session_id
from lib.opencode_archive_evidence import ArchiveEvidence


def finished_child(evidence: ArchiveEvidence, sid: str, cutoff: float) -> bool:
    if evidence.protected(sid) or evidence.recovery_time(sid) != 0:
        return False
    # Only terminal, unviewed research leaves. Do not mutate child history.
    result = evidence.history.execute(
        """SELECT 1 FROM session_v2 WHERE id=? AND agent='research-only'
           AND idle_outcome IN ('succeeded','failed') AND time_idle > time_busy
           AND MAX(time_created,time_updated,time_busy,time_idle) < ?
           AND time_viewed IS NULL AND time_archived IS NULL AND time_suspended IS NULL
           AND time_compacting IS NULL AND share_url IS NULL AND revert IS NULL
           AND fork_session_id IS NULL
           AND NOT EXISTS (SELECT 1 FROM session_v2 WHERE parent_id=? OR fork_session_id=?)
           AND NOT EXISTS (SELECT 1 FROM session_inbox WHERE session_id=?)
           AND NOT EXISTS (SELECT 1 FROM session_message WHERE session_id=?
                           AND MAX(time_created,time_updated) >= ?)""",
        (sid, cutoff, sid, sid, sid, sid, cutoff),
    ).fetchone()
    return result is not None


def terminal_notices(db: sqlite3.Connection, sid: str, children: set[str], cutoff: float) -> bool:
    # Read only structured metadata, never notification text. An unknown,
    # wakeable or recent notification is still work, not evidence of closure.
    notices = db.execute(
        """SELECT type, delivery, wake_on_restart, time_created,
                  json_extract(payload,'$.metadata.source'), json_extract(payload,'$.metadata.state'),
                  json_extract(payload,'$.metadata.childID'), json_extract(payload,'$.metadata.jobID')
           FROM session_inbox WHERE session_id=?""", (sid,),
    )
    for kind, delivery, wake, created, source, state, child, job in notices:
        if (kind, delivery, wake) != ("synthetic", "steer", 0) or not 0 < created < cutoff:
            return False
        if source == "shell" and state == "cancelled" and job:
            continue
        if source != "subagent" or state not in ("completed", "error") or child not in children:
            return False
    return True


def family(evidence: ArchiveEvidence, sid: str, cutoff: float) -> str:
    db = evidence.history
    children = {session_id(i) for i, in db.execute("SELECT id FROM session_v2 WHERE parent_id=?", (sid,))}
    if not children and not db.execute("SELECT 1 FROM session_inbox WHERE session_id=?", (sid,)).fetchone():
        return "standalone"
    if not all(finished_child(evidence, child, cutoff) for child in children):
        return "protected"
    if not terminal_notices(db, sid, children, cutoff):
        return "protected"
    return "research" if children else "notice"
