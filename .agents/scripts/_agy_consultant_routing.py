#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Dual-pool (`gemini` / `third_party`) tier resolution and quota-aware model selection."""

from __future__ import annotations

import os
from typing import Any

from _agy_consultant_io import CANONICAL_TIERS

_GEMINI_PREFERENCES: dict[str, tuple[str, ...]] = {
    "simple": (
        "gemini-helium-xhigh",
        "gemini-helium-high",
        "gemini-helium-medium",
        "gemini-4-hydrogen-medium",
        "gemini-4-hydrogen-low",
        "gemini-4-carbon-low",
        "gemini-3.8-flash-low",
        "gemini-3-flash-low",
    ),
    "standard": (
        "gemini-4-neon-medium",
        "gemini-4-carbon-high",
        "gemini-4-neon-high",
        "gemini-4-carbon-medium",
        "gemini-helium-xhigh",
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

_GEMINI_HEURISTICS: dict[str, tuple[str, ...]] = {
    "simple": ("helium-xhigh", "helium", "hydrogen", "flash", "-low"),
    "standard": ("neon-medium", "carbon", "neon", "-medium", "orchestrator"),
    "thinking": ("neon-xhigh", "neon-high", "neon", "-xhigh", "-high"),
}

_THIRD_PARTY_PREFERENCES: dict[str, tuple[str, ...]] = {
    "simple": ("claude-sonnet-5-5-low", "claude-opus-5-5-low", "claude-sonnet-5-5-medium"),
    "standard": ("claude-sonnet-5-5-high", "claude-sonnet-5-5-medium", "claude-opus-5-5-medium"),
    "thinking": ("claude-opus-5-5-high", "claude-opus-5-5-medium", "claude-sonnet-5-5-high"),
}

_THIRD_PARTY_HEURISTICS: dict[str, tuple[str, ...]] = {
    "simple": ("sonnet", "-low", "haiku", "mini"),
    "standard": ("sonnet", "-medium", "opus"),
    "thinking": ("opus-5-5-high", "opus", "-high", "sonnet"),
}


def _heuristic_tier_model(tier: str, pool: list[str], heuristics: dict[str, tuple[str, ...]]) -> str:
    if not pool:
        return ""
    tokens = heuristics.get(tier, heuristics["thinking"])
    return next((mid for tok in tokens for mid in pool if tok in mid), pool[0])


def resolve_group_tier_models(models: list[dict[str, str]], group: str = "gemini") -> dict[str, str]:
    """Map canonical tiers to live `agy` model slugs for *group* (`gemini` or `third_party`)."""
    ids = [entry["id"] for entry in models if entry.get("id")]
    is_tp = group == "third_party"
    pool = (
        [item for item in ids if item.lower().startswith(("claude-", "gpt-"))]
        if is_tp
        else ([item for item in ids if item.lower().startswith("gemini-")] or ids)
    )
    prefs = _THIRD_PARTY_PREFERENCES if is_tp else _GEMINI_PREFERENCES
    heuristics = _THIRD_PARTY_HEURISTICS if is_tp else _GEMINI_HEURISTICS
    env_prefix = "AIDEVOPS_AGY_3P_MODEL_" if is_tp else "AIDEVOPS_AGY_MODEL_"
    pool_set = set(pool)
    resolved: dict[str, str] = {}
    for tier in CANONICAL_TIERS:
        override = os.environ.get(f"{env_prefix}{tier.upper()}", "").strip()
        if override and (not ids or override in ids):
            resolved[tier] = override
        else:
            picked = next((cand for cand in prefs[tier] if cand in pool_set), "")
            resolved[tier] = picked or _heuristic_tier_model(tier, pool, heuristics)
    return resolved


def choose_provider_group(status: dict[str, Any], requested_group: str, mode: str) -> str:
    """Resolve effective quota pool (`gemini` or `third_party`) for tier-based model selection."""
    if requested_group in ("gemini", "third_party"):
        return requested_group
    by_group = status.get("tier_models_by_group") or {}
    if mode == "image" or not any((by_group.get("third_party") or {}).values()):
        return "gemini"
    groups = status.get("groups") or {}
    gem_rem = (groups.get("gemini") or {}).get("min_remaining_fraction")
    tp_rem = (groups.get("third_party") or {}).get("min_remaining_fraction")
    gem_val = float(gem_rem) if isinstance(gem_rem, (int, float)) else -1.0
    tp_val = float(tp_rem) if isinstance(tp_rem, (int, float)) else -1.0
    return "third_party" if tp_val > gem_val else "gemini"


def select_model(
    status: dict[str, Any],
    tier: str,
    explicit_model: str,
    provider_group: str = "gemini",
    mode: str = "consult",
) -> tuple[str, str]:
    """Resolve `(model_slug, effective_tier)` honoring explicit overrides and per-pool ceilings."""
    if explicit_model:
        return explicit_model, tier
    group = choose_provider_group(status, provider_group, mode)
    by_group = status.get("tier_models_by_group") or {}
    tier_models = (by_group.get(group) or {}) if group in by_group else (status.get("tier_models") or {})
    if group == "gemini" and not any(tier_models.values()):
        tier_models = status.get("tier_models") or {}
    group_info = (status.get("groups") or {}).get(group) or {}
    max_tier = str(group_info.get("recommended_max_tier") or status.get("recommended_max_tier") or "thinking")
    effective_tier = "standard" if (tier == "thinking" and max_tier == "standard") else tier
    model = str(tier_models.get(effective_tier) or "") or next((str(v) for v in tier_models.values() if v), "")
    return model, effective_tier
