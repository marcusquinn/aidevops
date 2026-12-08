#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Zero-token Antigravity (agy) quota, model discovery, and status probing."""

from __future__ import annotations

from datetime import datetime, timezone
import os
from pathlib import Path
import re
import subprocess  # nosec B404 -- TimeoutExpired exception class only; execution is via _agy_consultant_io.run_agy
import time
from typing import Any

import _agy_consultant_io as _io
from _agy_consultant_io import (
    ANSI_RE,
    CANONICAL_TIERS,
    DEFAULT_CACHE_TTL,
    DEFAULT_MIN_QUOTA,
    DEFAULT_STANDARD_QUOTA,
    atomic_write_json,
    compute_recommended_max_tier,
    default_cache_path,
    env_float,
    extract_json_object,
    read_cache,
)

MODEL_LINE_RE = re.compile(r"^([a-z0-9][a-z0-9._-]{2,80})\s+(.+?)\s*$")
SPINNER_RE = re.compile(r"^[\r\s⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏]+")

_TIER_PREFERENCES: dict[str, tuple[str, ...]] = {
    "simple": (
        "gemini-4-hydrogen-medium",
        "gemini-4-hydrogen-low",
        "gemini-4-carbon-low",
        "gemini-3.8-flash-low",
        "gemini-3-flash-low",
    ),
    "standard": (
        "gemini-4-carbon-high",
        "gemini-4-carbon-medium",
        "gemini-4-neon-medium",
        "gemini-4-hydrogen-high",
        "gemini-pro-orchestrator",
    ),
    "thinking": (
        "gemini-4-neon-xhigh",
        "gemini-4-neon-high",
        "gemini-pro-orchestrator-neon",
        "gemini-4-carbon-high",
    ),
}

_TIER_HEURISTICS: dict[str, tuple[str, ...]] = {
    "simple": ("hydrogen", "flash", "-low"),
    "standard": ("carbon", "-medium", "orchestrator"),
    "thinking": ("neon-xhigh", "neon-high", "neon", "-xhigh", "-high"),
}


def _parse_group_buckets(raw_buckets: Any) -> tuple[dict[str, dict[str, Any]], float | None]:
    buckets: dict[str, dict[str, Any]] = {}
    min_remaining: float | None = None
    if not isinstance(raw_buckets, list):
        return buckets, min_remaining
    for bucket in raw_buckets:
        if not isinstance(bucket, dict):
            continue
        fraction = bucket.get("remaining_fraction")
        if not isinstance(fraction, (int, float)):
            continue
        window = str(bucket.get("window") or bucket.get("id") or "").strip()
        clamped = max(0.0, min(1.0, float(fraction)))
        buckets[window] = {
            "id": str(bucket.get("id") or ""),
            "remaining_fraction": round(clamped, 4),
            "remaining_pct": round(clamped * 100, 1),
            "reset_time": str(bucket.get("reset_time") or ""),
        }
        min_remaining = clamped if min_remaining is None else min(min_remaining, clamped)
    return buckets, min_remaining


def parse_usage_payload(payload: dict[str, Any]) -> dict[str, dict[str, Any]]:
    """Extract normalized 5h/weekly quota buckets per model group from `agy usage --json`."""
    groups_raw = (payload.get("command") or {}).get("data", {}).get("groups", [])
    groups: dict[str, dict[str, Any]] = {}
    if not isinstance(groups_raw, list):
        return groups
    for group in groups_raw:
        if not isinstance(group, dict):
            continue
        name = str(group.get("name") or "").strip()
        key = "gemini" if "gemini" in name.lower() else "third_party"
        buckets, min_remaining = _parse_group_buckets(group.get("buckets"))
        groups[key] = {
            "name": name,
            "buckets": buckets,
            "min_remaining_fraction": round(min_remaining, 4) if min_remaining is not None else None,
        }
    return groups


def parse_models_output(raw: str) -> list[dict[str, str]]:
    """Parse `agy models` stdout into [{id, label}] entries, stripping spinner/ANSI noise."""
    cleaned = ANSI_RE.sub("", raw or "")
    models: list[dict[str, str]] = []
    seen: set[str] = set()
    for chunk in cleaned.replace("\r", "\n").splitlines():
        line = SPINNER_RE.sub("", chunk).strip()
        if not line or line.lower().startswith("fetching available models"):
            continue
        match = MODEL_LINE_RE.match(line)
        if match and match.group(1) not in seen:
            seen.add(match.group(1))
            models.append({"id": match.group(1), "label": match.group(2).strip()})
    return models


def _heuristic_tier_model(tier: str, ids: list[str]) -> str:
    pool = [item for item in ids if item.startswith("gemini-")] or ids
    if not pool:
        return ""
    for token in _TIER_HEURISTICS.get(tier, _TIER_HEURISTICS["thinking"]):
        found = next((model_id for model_id in pool if token in model_id), "")
        if found:
            return found
    return pool[0]


def resolve_tier_models(models: list[dict[str, str]]) -> dict[str, str]:
    """Map canonical aidevops tiers (simple/standard/thinking) to live `agy` model slugs."""
    ids = [entry["id"] for entry in models if entry.get("id")]
    id_set = set(ids)
    resolved: dict[str, str] = {}
    for tier in CANONICAL_TIERS:
        env_override = os.environ.get(f"AIDEVOPS_AGY_MODEL_{tier.upper()}", "").strip()
        if env_override and (not id_set or env_override in id_set):
            resolved[tier] = env_override
            continue
        picked = next((cand for cand in _TIER_PREFERENCES[tier] if cand in id_set), "")
        resolved[tier] = picked or _heuristic_tier_model(tier, ids)
    return resolved


def _unavailable_status(reason: str, installed: bool, binary: str, checked: tuple[str, int]) -> dict[str, Any]:
    payload: dict[str, Any] = {
        "available": False,
        "installed": installed,
        "authenticated": False,
        "reason": reason,
        "recommended_max_tier": "none",
        "tier_models": {tier: "" for tier in CANONICAL_TIERS},
        "groups": {},
        "models": [],
        "checked_at": checked[0],
        "checked_at_epoch": checked[1],
        "cached": False,
    }
    if binary:
        payload["agy_bin"] = binary
    return payload


def _probe_models(binary: str) -> list[dict[str, str]]:
    try:
        proc = _io.run_agy([binary, "models"], timeout=20)
        return parse_models_output(proc.stdout) if proc.returncode == 0 else []
    except (OSError, subprocess.TimeoutExpired):
        return []


def probe_status(
    refresh: bool = False,
    agy_bin: str = "",
    cache_path: Path | None = None,
    ttl_seconds: int | None = None,
) -> dict[str, Any]:
    """Return cached or freshly probed availability, quota, and live tier->model mapping."""
    resolved_cache = cache_path or default_cache_path()
    ttl = DEFAULT_CACHE_TTL if ttl_seconds is None else ttl_seconds
    if not refresh:
        cached = read_cache(resolved_cache, ttl)
        if cached is not None:
            return {**cached, "cached": True}

    checked = (datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"), int(time.time()))
    binary = _io.find_agy_bin(agy_bin)
    if not binary:
        return _unavailable_status("agy binary not found on PATH", False, "", checked)

    try:
        usage_proc = _io.run_agy([binary, "usage", "--json"], timeout=20)
    except (OSError, subprocess.TimeoutExpired) as exc:
        return _unavailable_status(f"agy usage probe failed: {exc}", True, binary, checked)

    usage_json = extract_json_object(usage_proc.stdout)
    if usage_proc.returncode != 0 or not usage_json or usage_json.get("status") != "SUCCESS":
        detail = (usage_proc.stderr or usage_proc.stdout or "").strip()[:240]
        reason = f"agy account not authenticated or usage failed: {detail or f'exit {usage_proc.returncode}'}"
        return _unavailable_status(reason, True, binary, checked)

    min_quota = env_float("AIDEVOPS_AGY_MIN_QUOTA", DEFAULT_MIN_QUOTA)
    standard_quota = max(min_quota, env_float("AIDEVOPS_AGY_STANDARD_QUOTA", DEFAULT_STANDARD_QUOTA))
    groups = parse_usage_payload(usage_json)
    models = _probe_models(binary)
    budget_ok, max_tier, budget_reason = compute_recommended_max_tier(
        (groups.get("gemini") or {}).get("min_remaining_fraction"),
        min_quota,
        standard_quota,
    )
    status: dict[str, Any] = {
        "available": budget_ok,
        "installed": True,
        "authenticated": True,
        "agy_bin": binary,
        "reason": budget_reason,
        "recommended_max_tier": max_tier,
        "min_quota_floor": min_quota,
        "standard_quota_threshold": standard_quota,
        "groups": groups,
        "tier_models": resolve_tier_models(models),
        "models": models,
        "checked_at": checked[0],
        "checked_at_epoch": checked[1],
        "cached": False,
    }
    try:
        atomic_write_json(resolved_cache, status)
    except OSError:
        pass
    return status
