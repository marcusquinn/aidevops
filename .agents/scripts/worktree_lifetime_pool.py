# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Warm worktree pool membership and per-issue generation rotation (GH#41530).

A pooled worktree keeps one directory but gets a NEW managed-lifetime generation
for every issue. Rotation is the only way a sealed generation's path is reused:
the old generation is sealed first (terminal, never reopened) and only then
replaced by a fresh `created` generation with a new UUID, an empty launch
history and the new issue's task identity. Nothing here grants deletion or
reuse authority by itself; callers must also prove preservation of the previous
work and lifecycle-registry eligibility. Callers inject `require`, which raises
the module's ValueError, so this module stays free of registry imports.
"""

import re
import time
import uuid

NAME = re.compile(r"[A-Za-z0-9._-]{1,64}")
SLOT = re.compile(r"[1-9][0-9]{0,2}")
MAX_HISTORY = 8


def identity(require, pool_class: str, slot: str) -> None:
    require(NAME.fullmatch(pool_class) is not None and SLOT.fullmatch(slot) is not None, "invalid pool identity")


def mark(record: dict, pool_class: str, slot: str, require) -> None:
    """Make a freshly enrolled, never-launched generation a pool member."""
    identity(require, pool_class, slot)
    require(record.get("manager") == "pulse", "only pulse-managed worktrees can join a pool")
    require(record.get("state") == "created" and not record.get("launches"), "only an unlaunched generation can join a pool")
    require("pool" not in record, "worktree already belongs to a pool")
    record["pool"] = {"class": pool_class, "slot": slot, "rotations": 0}


def member(record: dict) -> dict:
    pool = record.get("pool")
    if not isinstance(pool, dict):
        raise LookupError("worktree is not a pool member")
    return pool


def rotate(record: dict, key: tuple, fresh_context: dict, require) -> None:
    """Replace a SEALED pooled generation with a new one, in place.

    `key` is (pool class, slot); `fresh_context` carries `provenance`, the new `task`
    identity and an optional `now` timestamp.
    """
    pool_class, slot = key
    provenance, task, now = fresh_context.get("provenance"), fresh_context.get("task"), fresh_context.get("now")
    identity(require, pool_class, slot)
    require(task is not None, "pool rotation requires the new task identity")
    pool = member(record)
    require(pool.get("class") == pool_class and pool.get("slot") == slot, "pool identity mismatch")
    require(record.get("manager") == "pulse", "owner-observed worktree cannot rotate")
    require(record.get("state") == "sealed", "generation must be sealed before rotation")
    require("archive_operation" not in record and "creation_pending" not in record, "retirement or creation in progress")
    launches = record.get("launches") or []
    require(all(item.get("quiescence") or item.get("admission_cancelled") for item in launches),
            "unresolved earlier launch")
    previous = {"generation": record.get("generation"), "task": record.get("task"),
                "sealed_at": record.get("sealed_at"), "attempts": len(launches)}
    history = (list(record.get("pool_history") or []) + [previous])[-MAX_HISTORY:]
    fresh = {"schema": 1, "manager": "pulse", "generation": uuid.uuid4().hex, "identity": record["identity"],
             "state": "created", "launches": [], "created_at": now if now is not None else time.time(),
             "created_by": provenance, "task": task,
             "pool": {"class": pool_class, "slot": slot, "rotations": int(pool.get("rotations", 0)) + 1},
             "pool_history": history}
    if record.get("identity_rebinds"):
        fresh["identity_rebinds"] = record["identity_rebinds"]
    record.clear()
    record.update(fresh)


def summary(record: dict) -> dict:
    """Read-only status for the launcher: membership, state and current task."""
    pool = member(record)
    task = record.get("task") if isinstance(record.get("task"), dict) else {}
    return {"class": pool.get("class"), "slot": pool.get("slot"), "rotations": pool.get("rotations", 0),
            "state": record.get("state"), "generation": record.get("generation"), "task_issue": task.get("issue"),
            "created_at": record.get("created_at")}
