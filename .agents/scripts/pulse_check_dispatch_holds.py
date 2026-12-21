#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Dispatcher holds for pulse-check queue eligibility (GH#41025, GH#43381).

Combines three runner-local read-only dispatcher hold sources:
1. Pre-ranking census snapshots (`dispatch-candidate-holds/<owner>--<repo>.json`).
2. Active footprint-overlap defers (`footprint-defers/*.json`, schema
   `aidevops-footprint-defer/v1`).
3. Active dispatch negative-cache holds (`dispatch-negative-cache/<owner>--<repo>--<num>`).

Every source fails open: missing, malformed, symlinked, expired, stale, or
future-dated records hold nothing so runnable candidates stay visible.
"""

from __future__ import annotations

import json
import os
import pathlib
from typing import Any, Optional

SCHEMA = "aidevops-dispatch-candidate-holds/v1"
FOOTPRINT_SCHEMA = "aidevops-footprint-defer/v1"
REASONS = ("consolidation_hold", "checkpoint_cooldown", "capability_cooldown")
DEFAULT_MAX_AGE_SECONDS = 3600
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


def _holds_dir() -> pathlib.Path:
    configured = os.environ.get("PULSE_CHECK_DISPATCH_HOLDS_DIR", "")
    if configured:
        return pathlib.Path(configured)
    return pathlib.Path.home() / ".aidevops" / "logs" / "dispatch-candidate-holds"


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


def _max_age() -> int:
    try:
        return int(os.environ.get("PULSE_CHECK_DISPATCH_HOLD_MAX_AGE_SECONDS", ""))
    except ValueError:
        return DEFAULT_MAX_AGE_SECONDS


def _read_json_file(path: pathlib.Path, expected_schema: str) -> dict[str, Any]:
    try:
        data = None if path.is_symlink() else json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        data = None
    return data if isinstance(data, dict) and data.get("schema") == expected_schema else {}


def _is_int(value: Any) -> bool:
    return isinstance(value, int) and not isinstance(value, bool)


def load_active_footprint_defers(now_epoch: int) -> dict[str, set[int]]:
    """Index active, unexpired footprint-defer issue numbers by repo slug (fail open)."""
    directory = _footprint_defers_dir()
    active_by_repo: dict[str, set[int]] = {}
    if not directory.is_dir() or directory.is_symlink():
        return active_by_repo
    try:
        entries = list(directory.iterdir())
    except OSError:
        return active_by_repo
    for path in entries:
        if path.suffix != ".json" or path.is_symlink() or not path.is_file():
            continue
        data = _read_json_file(path, FOOTPRINT_SCHEMA)
        if not data or data.get("active") is not True:
            continue
        repo_slug = data.get("repo_slug")
        issue_num = data.get("candidate_issue")
        expires_at = data.get("expires_at")
        if (
            isinstance(repo_slug, str)
            and repo_slug
            and _is_int(issue_num)
            and _is_int(expires_at)
            and expires_at > now_epoch
        ):
            active_by_repo.setdefault(repo_slug, set()).add(issue_num)
    return active_by_repo


def _load_negative_cache_holds(
    slug: str,
    now_epoch: int,
    issues: list[dict[str, Any]],
) -> dict[int, str]:
    """Read active runner-local negative-cache holds for candidate issues (fail open)."""
    directory = _negative_cache_dir()
    holds: dict[int, str] = {}
    if not issues or not directory.is_dir() or directory.is_symlink():
        return holds
    owner, _, repo = slug.partition("/")
    if not owner or not repo:
        return holds
    for issue in issues:
        num = issue.get("number")
        if not _is_int(num):
            continue
        path = directory / f"{owner}--{repo}--{num}"
        if path.is_symlink() or not path.is_file():
            continue
        try:
            first_line = path.read_text(encoding="utf-8", errors="replace").splitlines()[:1]
        except OSError:
            continue
        if not first_line:
            continue
        parts = first_line[0].split("\t")
        if len(parts) < 3 or not parts[0].isdigit():
            continue
        stamp = int(parts[0])
        cached_updated = parts[1]
        reason = parts[2]
        spec = NEGATIVE_CACHE_REASON_MAP.get(reason)
        if spec is None:
            continue
        bucket, ttl = spec
        age = now_epoch - stamp
        if age < -FUTURE_SKEW_SECONDS or age >= ttl:
            continue
        issue_updated = str(issue.get("updatedAt") or "")
        if reason != "worktree_live_owner_refused" and issue_updated and cached_updated != issue_updated:
            continue
        holds[num] = bucket
    return holds


def load(
    slug: str,
    now_epoch: int,
    issues: Optional[list[dict[str, Any]]] = None,
    footprint_holds: Optional[dict[str, set[int]]] = None,
) -> dict[int, str]:
    """Map issue number to its dispatcher hold reason for an owner/repo slug."""
    owner, _, repo = slug.partition("/")
    data = _read_json_file(_holds_dir() / f"{owner}--{repo}.json", SCHEMA)
    stored_at = data.get("stored_at")
    age = now_epoch - stored_at if _is_int(stored_at) else None
    holds: dict[int, str] = {}
    if age is not None and -FUTURE_SKEW_SECONDS <= age <= _max_age():
        for reason in REASONS:
            numbers = data.get(reason)
            for number in numbers if isinstance(numbers, list) else ():
                if _is_int(number):
                    holds.setdefault(number, reason)

    fp_map = load_active_footprint_defers(now_epoch) if footprint_holds is None else footprint_holds
    for number in fp_map.get(slug, ()):
        holds.setdefault(number, "footprint_defer")

    if issues:
        for number, bucket in _load_negative_cache_holds(slug, now_epoch, issues).items():
            holds.setdefault(number, bucket)

    return holds
