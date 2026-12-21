# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Opt-in retention rules for quiet OpenCode V2 roots (GH#43433)."""

from __future__ import annotations

import os
from pathlib import Path
import time

from lib.opencode_archive_api import session_id
from lib.opencode_archive_evidence import ArchiveEvidence

DAY = 86_400_000


def idle_root(row: dict) -> bool:
    stamp = row["time"]
    if row.get("parentID") or not stamp.get("created") or not stamp.get("updated"):
        return False
    if stamp.get("archived") or stamp.get("suspended") or stamp.get("compacting"):
        return False
    return not stamp.get("busy") or stamp.get("idle", 0) > stamp["busy"]


def interactive(row: dict, evidence: ArchiveEvidence, tabby: bool, quiet: float) -> str:
    path = Path(row["location"]["directory"])
    finished_tab = tabby and row.get("outcome") == "succeeded" and path.parent == evidence.worktrees
    if finished_tab and evidence.retired(path, False):
        return "retired-tabby"
    return "interactive-30d" if quiet > 30 * DAY else ""


def retired_task(row: dict, evidence: ArchiveEvidence, total: int, users: int, worker: int | None) -> str:
    if os.getenv("AIDEVOPS_HEADLESS_ARCHIVE_ON_COMPLETE") == "0":
        return ""
    path, outcome = Path(row["location"]["directory"]), row.get("outcome")
    stamp = row["time"]
    if worker is not None:
        old = worker and worker < time.time() * 1000 - 7 * DAY
        failed = outcome == "failed" and stamp.get("busy")
        return "failed-worker" if old and failed and evidence.retired(path, True) else ""
    if not total and not row.get("title") and not outcome and not stamp.get("busy"):
        return "empty" if evidence.retired(path, False) else ""
    if users == 1 and outcome == "succeeded" and stamp.get("idle") and evidence.retired(path, True):
        return "single-prompt"
    return ""


def retention_reason(row: dict, evidence: ArchiveEvidence) -> str:
    sid, stamp = session_id(row["id"]), row["time"]
    now = time.time() * 1000
    if not idle_root(row) or max(stamp.values()) >= now - 7 * DAY or evidence.protected(sid):
        return ""
    recovery = evidence.recovery_time(sid)
    counts = evidence.history_counts(row)
    if recovery is None or counts is None:
        return ""
    total, users, latest = counts
    quiet = now - max(max(stamp.values()), recovery, latest)
    if quiet <= 7 * DAY:
        return ""
    worker = evidence.recorded(sid)
    if recovery or stamp.get("viewed"):
        conversation = worker is None and users > 0
        return interactive(row, evidence, bool(recovery), quiet) if conversation else ""
    return retired_task(row, evidence, total, users, worker)
