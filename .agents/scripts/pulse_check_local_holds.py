#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Runner-local footprint-defer and negative-cache hold readers (GH#43381).

Separated from pulse_check_dispatch_holds.py to keep each module focused and
low-complexity. Every reader fails open on missing, symlinked, malformed,
expired, stale-revision, or future-dated entries.
"""

from __future__ import annotations

import json
import os
import pathlib
from functools import lru_cache
from typing import Any, Optional

FOOTPRINT_SCHEMA = "aidevops-footprint-defer/v1"
FUTURE_SKEW_SECONDS = 60

# Map verified negative-cache hold reasons (pulse-dispatch-lib-negative-cache.sh)
# to (aggregate_hold_bucket, max_ttl_seconds).
NEGATIVE_CACHE_REASON_MAP: dict[str, tuple[str, int]] = {
    "worker_draft_checkpoint_cooldown": ("checkpoint_cooldown", 43200),
    "worker_draft_checkpoint_blocked": ("checkpoint_cooldown", 21600),
    "stale_draft_checkpoint": ("checkpoint_cooldown", 21600),
    "consolidation_child_in_flight": ("consolidation_hold", 21600),
    "consolidated": ("consolidation_hold", 21600),
    "dedup_pr_evidence": ("negative_cache", 21600),
    "dedup_active_claim": ("negative_cache", 3600),
    "dedup_active_claim_live_owner": ("negative_cache", 3600),
    "dedup_active_claim_durable_launch": ("negative_cache", 3600),
    "worktree_live_owner_refused": ("negative_cache", 3600),
    "terminal_blocker_circuit": ("negative_cache", 21600),
    "terminal_blocker_backoff": ("negative_cache", 3600),
    "zero_attempt_backoff": ("negative_cache", 3600),
    "terminal_blocker_fleet_hold": ("negative_cache", 3600),
    "terminal_blocker_session_cap_hold": ("negative_cache", 21600),
    "approval_signer_unverifiable": ("negative_cache", 21600),
    "permission_grant_unverified": ("negative_cache", 21600),
    "needs_maintainer_permissions": ("negative_cache", 21600),
    "cost_budget_exceeded": ("negative_cache", 21600),
    "comment_thread_too_large": ("negative_cache", 21600),
}


def is_plain_int(value: Any) -> bool:
    return isinstance(value, int) and not isinstance(value, bool)


def read_schema_json(path: pathlib.Path, expected_schema: str) -> dict[str, Any]:
    try:
        data = None if path.is_symlink() else json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        data = None
    return data if isinstance(data, dict) and data.get("schema") == expected_schema else {}


def _footprint_defers_dir() -> pathlib.Path:
    configured = (
        os.environ.get("PULSE_CHECK_FOOTPRINT_DEFERS_DIR", "")
        or os.environ.get("AIDEVOPS_FOOTPRINT_DEFER_STATE_DIR", "")
    )
    if configured:
        return pathlib.Path(configured)
    return pathlib.Path.home() / ".aidevops" / "cache" / "footprint-defers"


def _negative_cache_dir() -> pathlib.Path:
    configured = os.environ.get("PULSE_CHECK_NEGATIVE_CACHE_DIR", "")
    if configured:
        return pathlib.Path(configured)
    return pathlib.Path.home() / ".aidevops" / "logs" / "dispatch-negative-cache"


def _parse_active_footprint_entry(
    path: pathlib.Path,
    now_epoch: int,
) -> Optional[tuple[str, int]]:
    if path.suffix != ".json" or path.is_symlink() or not path.is_file():
        return None
    data = read_schema_json(path, FOOTPRINT_SCHEMA)
    if data.get("active") is not True:
        return None
    repo_slug = data.get("repo_slug")
    issue_num = data.get("candidate_issue")
    expires_at = data.get("expires_at")
    if not isinstance(repo_slug, str) or not repo_slug:
        return None
    if not is_plain_int(issue_num) or not is_plain_int(expires_at):
        return None
    return (repo_slug, issue_num) if expires_at > now_epoch else None


@lru_cache(maxsize=4)
def _load_active_footprint_defers_cached(
    directory_str: str,
    now_epoch: int,
) -> dict[str, set[int]]:
    directory = pathlib.Path(directory_str)
    active_by_repo: dict[str, set[int]] = {}
    if not directory.is_dir() or directory.is_symlink():
        return active_by_repo
    try:
        entries = list(directory.iterdir())
    except OSError:
        return active_by_repo
    for path in entries:
        parsed = _parse_active_footprint_entry(path, now_epoch)
        if parsed is not None:
            active_by_repo.setdefault(parsed[0], set()).add(parsed[1])
    return active_by_repo


def load_active_footprint_defers(now_epoch: int) -> dict[str, set[int]]:
    """Index active, unexpired footprint-defer issue numbers by repo slug (fail open)."""
    return _load_active_footprint_defers_cached(str(_footprint_defers_dir()), now_epoch)


def _read_first_cache_parts(path: pathlib.Path) -> Optional[list[str]]:
    if path.is_symlink() or not path.is_file():
        return None
    try:
        lines = path.read_text(encoding="utf-8", errors="replace").splitlines()
    except OSError:
        return None
    if not lines:
        return None
    parts = lines[0].split("\t")
    return parts if len(parts) >= 3 and parts[0].isdigit() else None


def _parse_negative_cache_bucket(
    path: pathlib.Path,
    now_epoch: int,
    issue_updated: str,
) -> Optional[str]:
    parts = _read_first_cache_parts(path)
    if parts is None:
        return None
    spec = NEGATIVE_CACHE_REASON_MAP.get(parts[2])
    if spec is None:
        return None
    bucket, ttl = spec
    age = now_epoch - int(parts[0])
    if age < -FUTURE_SKEW_SECONDS or age >= ttl:
        return None
    revision_mismatch = (
        parts[2] != "worktree_live_owner_refused"
        and bool(issue_updated)
        and parts[1] != issue_updated
    )
    return None if revision_mismatch else bucket


def load_negative_cache_holds(
    slug: str,
    now_epoch: int,
    issues: list[dict[str, Any]],
) -> dict[int, str]:
    """Read active runner-local negative-cache holds for candidate issues (fail open)."""
    directory = _negative_cache_dir()
    holds: dict[int, str] = {}
    owner, _, repo = slug.partition("/")
    if not issues or not owner or not repo:
        return holds
    if not directory.is_dir() or directory.is_symlink():
        return holds
    for issue in issues:
        num = issue.get("number")
        if not is_plain_int(num):
            continue
        bucket = _parse_negative_cache_bucket(
            directory / f"{owner}--{repo}--{num}",
            now_epoch,
            str(issue.get("updatedAt") or ""),
        )
        if bucket is not None:
            holds[num] = bucket
    return holds
