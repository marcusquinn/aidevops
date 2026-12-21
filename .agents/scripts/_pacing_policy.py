#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Provider priority, weight, and allowlist policy helpers for budget-paced routing."""

from __future__ import annotations

import os
from pathlib import Path
from typing import Any

from _pacing_io import (
    extract_provider,
    finite_float,
    read_json_dict,
    routing_table_paths,
)


def _parse_fallback_only(raw: Any) -> frozenset[str] | None:
    if not isinstance(raw, list):
        return None
    return frozenset(item.strip() for item in raw if isinstance(item, str) and item.strip())


def _parse_provider_weights(raw: Any) -> dict[str, float] | None:
    if not isinstance(raw, dict):
        return None
    weights: dict[str, float] = {}
    for key, value in raw.items():
        if not isinstance(key, str) or not key.strip():
            continue
        weight = finite_float(value)
        if weight is not None and weight > 0.0:
            weights[key.strip()] = weight
    return weights


def load_pacing_provider_policy(
    routing_table_path: Path | None = None,
) -> tuple[frozenset[str], dict[str, float]]:
    """Resolve fallback_only_providers and provider_weights across routing-table precedence."""
    fallback_only: frozenset[str] | None = None
    weights: dict[str, float] | None = None
    for path in routing_table_paths(routing_table_path):
        raw = (read_json_dict(path).get("settings") or {}).get("pacing")
        if not isinstance(raw, dict):
            continue
        if fallback_only is None and "fallback_only_providers" in raw:
            fallback_only = _parse_fallback_only(raw.get("fallback_only_providers"))
        if weights is None and "provider_weights" in raw:
            weights = _parse_provider_weights(raw.get("provider_weights"))
        if fallback_only is not None and weights is not None:
            break
    return fallback_only or frozenset(), weights or {}


def parse_provider_allowlist(raw: str | None = None) -> set[str]:
    text = os.environ.get("AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST", "") if raw is None else raw
    return {item.strip() for item in text.split(",") if item.strip()}


def filter_candidates_by_allowlist(
    candidates: list[str],
    allowlist: set[str] | None = None,
) -> list[str]:
    allowed = parse_provider_allowlist() if allowlist is None else allowlist
    if not allowed:
        return list(candidates)
    return [c for c in candidates if extract_provider(c) in allowed]
