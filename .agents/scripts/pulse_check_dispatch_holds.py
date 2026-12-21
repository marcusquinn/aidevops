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

import os
import pathlib
from typing import Any, Optional

from pulse_check_local_holds import (
    FUTURE_SKEW_SECONDS,
    is_plain_int,
    load_active_footprint_defers,
    load_negative_cache_holds,
    read_schema_json,
)

__all__ = ["load", "load_active_footprint_defers"]

SCHEMA = "aidevops-dispatch-candidate-holds/v1"
REASONS = ("consolidation_hold", "checkpoint_cooldown", "capability_cooldown")
DEFAULT_MAX_AGE_SECONDS = 3600


def _holds_dir() -> pathlib.Path:
    configured = os.environ.get("PULSE_CHECK_DISPATCH_HOLDS_DIR", "")
    if configured:
        return pathlib.Path(configured)
    return pathlib.Path.home() / ".aidevops" / "logs" / "dispatch-candidate-holds"


def _max_age() -> int:
    try:
        return int(os.environ.get("PULSE_CHECK_DISPATCH_HOLD_MAX_AGE_SECONDS", ""))
    except ValueError:
        return DEFAULT_MAX_AGE_SECONDS


def _load_census_holds(slug: str, now_epoch: int) -> dict[int, str]:
    owner, _, repo = slug.partition("/")
    data = read_schema_json(_holds_dir() / f"{owner}--{repo}.json", SCHEMA)
    stored_at = data.get("stored_at")
    if not is_plain_int(stored_at):
        return {}
    age = now_epoch - stored_at
    if age < -FUTURE_SKEW_SECONDS or age > _max_age():
        return {}
    holds: dict[int, str] = {}
    for reason in REASONS:
        numbers = data.get(reason)
        if not isinstance(numbers, list):
            continue
        for number in numbers:
            if is_plain_int(number):
                holds.setdefault(number, reason)
    return holds


def load(
    slug: str,
    now_epoch: int,
    issues: Optional[list[dict[str, Any]]] = None,
    footprint_holds: Optional[dict[str, set[int]]] = None,
) -> dict[int, str]:
    """Map issue number to its dispatcher hold reason for an owner/repo slug."""
    holds = _load_census_holds(slug, now_epoch)
    fp_map = load_active_footprint_defers(now_epoch) if footprint_holds is None else footprint_holds
    for number in fp_map.get(slug, ()):
        holds.setdefault(number, "footprint_defer")
    if issues:
        for number, bucket in load_negative_cache_holds(slug, now_epoch, issues).items():
            holds.setdefault(number, bucket)
    return holds
