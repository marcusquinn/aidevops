# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Opt-in retention rules for quiet OpenCode V2 roots (GH#43433)."""

from __future__ import annotations

import os
from pathlib import Path
import time

from lib.opencode_archive_api import session_id
from lib.opencode_archive_evidence import ArchiveEvidence
from lib.opencode_archive_family import family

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


def ended_worker(row: dict, evidence: ArchiveEvidence, recorded: int) -> str:
    if not recorded or recorded >= time.time() * 1000 - 7 * DAY:
        return ""
    if not row["time"].get("busy") or row.get("outcome") not in ("succeeded", "failed"):
        return ""
    # A persistent checkout is normal for scheduled jobs. Require both an
    # exact worker ledger match and independently ended lifecycle records.
    if not evidence.ended_run(Path(row["location"]["directory"])):
        return ""
    return "failed-worker" if row["outcome"] == "failed" else "ended-worker"


def retired_task(row: dict, evidence: ArchiveEvidence, total: int, users: int, links: str) -> str:
    if os.getenv("AIDEVOPS_HEADLESS_ARCHIVE_ON_COMPLETE") == "0":
        return ""
    path, outcome = Path(row["location"]["directory"]), row.get("outcome")
    stamp = row["time"]
    worker = evidence.recorded(row["id"])
    if worker is not None:
        return ended_worker(row, evidence, worker)
    if links != "standalone":
        return retired_research(row, evidence, users, links)
    if not total and not row.get("title") and not outcome and not stamp.get("busy"):
        return "empty" if evidence.retired(path, False) else ""
    single = users == 1 and outcome == "succeeded" and stamp.get("idle")
    return "single-prompt" if single and evidence.retired(path, True) else ""


def retired_research(row: dict, evidence: ArchiveEvidence, users: int, links: str) -> str:
    if links != "research" or users != 1 or not row["time"].get("idle"):
        return ""
    if row.get("outcome") not in ("succeeded", "failed", "interrupted"):
        return ""
    path = Path(row["location"]["directory"])
    return "research-task" if path.parent == evidence.worktrees and evidence.retired(path, True) else ""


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
    cutoff = now - 7 * DAY
    links = family(evidence, sid, cutoff)
    if quiet <= 7 * DAY or links == "protected":
        return ""
    if recovery or stamp.get("viewed"):
        conversation = links == "standalone" and evidence.recorded(sid) is None and users > 0
        return interactive(row, evidence, bool(recovery), quiet) if conversation else ""
    return retired_task(row, evidence, total, users, links)
