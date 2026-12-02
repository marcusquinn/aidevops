#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Dispatcher pre-ranking holds for pulse-check queue eligibility (GH#41025).

pulse-dispatch-lib-candidates.sh (_dispatch_candidate_holds_record) publishes
one runner-local snapshot per repository. A missing, malformed, symlinked,
future-dated or stale snapshot holds nothing, so every candidate stays
eligible (fail open).
"""

import json
import os
import pathlib

SCHEMA = "aidevops-dispatch-candidate-holds/v1"
REASONS = ("consolidation_hold", "checkpoint_cooldown", "capability_cooldown")
DEFAULT_MAX_AGE_SECONDS = 3600
FUTURE_SKEW_SECONDS = 60


def _holds_dir():
    configured = os.environ.get("PULSE_CHECK_DISPATCH_HOLDS_DIR", "")
    if configured:
        return pathlib.Path(configured)
    return pathlib.Path.home() / ".aidevops" / "logs" / "dispatch-candidate-holds"


def _max_age():
    try:
        return int(os.environ.get("PULSE_CHECK_DISPATCH_HOLD_MAX_AGE_SECONDS", ""))
    except ValueError:
        return DEFAULT_MAX_AGE_SECONDS


def _read_snapshot(path):
    try:
        data = None if path.is_symlink() else json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        data = None
    return data if isinstance(data, dict) and data.get("schema") == SCHEMA else {}


def _is_int(value):
    return isinstance(value, int) and not isinstance(value, bool)


def load(slug, now_epoch):
    """Map issue number to its dispatcher hold reason for an owner/repo slug."""
    owner, _, repo = slug.partition("/")
    data = _read_snapshot(_holds_dir() / f"{owner}--{repo}.json")
    stored_at = data.get("stored_at")
    age = now_epoch - stored_at if _is_int(stored_at) else None
    holds = {}
    if age is None or age < -FUTURE_SKEW_SECONDS or age > _max_age():
        return holds
    for reason in REASONS:
        numbers = data.get(reason)
        for number in numbers if isinstance(numbers, list) else ():
            if _is_int(number):
                holds.setdefault(number, reason)
    return holds
