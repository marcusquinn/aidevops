# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Backward-compatible re-export of the shared trash executor (GH#42504).

The trash and its reaper moved to `worker_lifecycle.trash` so registry
retirement and reclaim share one executor. This shim keeps old imports working
until phase 4e of GH#41982 removes `reclaim/`.
"""

from __future__ import annotations

from ..trash import (  # noqa: F401 -- re-exported names.
    DEFAULT_GRACE_SECONDS, GRACE_ENVIRONMENT, ORPHAN_QUARANTINE_NAME, REAPER_NICENESS,
    RESERVED_NAMES, SCHEMA, TRASH_NAME, grace_from_environment, is_trash, main,
    move_to_trash, reap, trash_entry, trash_root,
)

__all__ = [
    "DEFAULT_GRACE_SECONDS", "GRACE_ENVIRONMENT", "ORPHAN_QUARANTINE_NAME",
    "REAPER_NICENESS", "RESERVED_NAMES", "SCHEMA", "TRASH_NAME",
    "grace_from_environment", "is_trash", "main", "move_to_trash", "reap",
    "trash_entry", "trash_root",
]
