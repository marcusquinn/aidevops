#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Cached dual-window quota readers for Antigravity and OAuth pools."""

from __future__ import annotations

import os
from pathlib import Path
from typing import Any

from _pacing_io import (
    FLAT_SUBSCRIPTION_PROVIDERS,
    FRESH_RESET_EFFECTIVE_HOURS,
    FRESH_UNUSED_EFFECTIVE_HOURS,
    WEEK_HOURS,
    finite_float,
    home_dir,
    parse_iso_epoch,
    read_json_dict,
    to_epoch_seconds,
)


def _agy_cache_path() -> Path:
    for env_key in ("AIDEVOPS_AGY_CACHE_FILE", "AIDEVOPS_AGY_STATUS_CACHE"):
        raw = os.environ.get(env_key, "").strip()
        if raw:
            return Path(raw).expanduser()
    tmp_env = os.environ.get("AIDEVOPS_TEMP_DIR", "").strip()
    tmp_root = Path(tmp_env).expanduser() if tmp_env else (home_dir() / ".aidevops" / ".agent-workspace" / "tmp")
    return tmp_root / "agy-consultant-status.json"


def _bucket_remaining_pct(bucket: dict[str, Any]) -> float | None:
    pct = finite_float(bucket.get("remaining_pct"))
    if pct is not None:
        return pct
    frac = finite_float(bucket.get("remaining_fraction"))
    return round(frac * 100.0, 2) if frac is not None else None


def _resolve_agy_group_key(provider: str, groups: dict[str, Any]) -> str:
    if provider == "agy-3p":
        return "third_party"
    if provider in ("agy", "antigravity"):
        tp_rem = (groups.get("third_party") or {}).get("min_remaining_fraction")
        gm_rem = (groups.get("gemini") or {}).get("min_remaining_fraction")
        return "third_party" if (tp_rem or -1) >= (gm_rem or -1) else "gemini"
    return "gemini"


def _normalize_agy_window(bucket: dict[str, Any], now_s: float) -> tuple[float | None, float, bool]:
    pct = _bucket_remaining_pct(bucket)
    reset = parse_iso_epoch(bucket.get("reset_time"))
    if reset > 0 and reset <= now_s:
        return 100.0, 0.0, True
    return pct, reset, False


def _agy_effective_hours(w_pct: float | None, w_reset: float, freshly_reset: bool, now_s: float) -> float:
    if w_reset > now_s:
        return round(max(1.0, (w_reset - now_s) / 3600.0), 2)
    if freshly_reset:
        return FRESH_RESET_EFFECTIVE_HOURS
    if w_pct is not None and w_pct >= 99.0:
        return FRESH_UNUSED_EFFECTIVE_HOURS
    return WEEK_HOURS


def _agy_pool_quota(provider: str, now_s: float) -> dict[str, Any]:
    status = read_json_dict(_agy_cache_path())
    if not status.get("installed") or not status.get("authenticated"):
        return {"known": False, "source": "agy_missing", "active_seats": 1}
    groups = status.get("groups") or {}
    group_key = _resolve_agy_group_key(provider, groups)
    buckets = (groups.get(group_key) or {}).get("buckets") or {}
    w_pct, w_reset, freshly_reset = _normalize_agy_window(buckets.get("weekly") or {}, now_s)
    f_pct, f_reset, _ = _normalize_agy_window(buckets.get("5h") or {}, now_s)
    if w_pct is None and f_pct is None:
        return {"known": False, "source": "agy_no_buckets", "active_seats": 1}
    return {
        "known": True,
        "source": f"agy:{group_key}",
        "weekly_pct": w_pct if w_pct is not None else 100.0,
        "weekly_hours_left": _agy_effective_hours(w_pct, w_reset, freshly_reset, now_s),
        "weekly_reset_known": w_reset > now_s,
        "freshly_reset": freshly_reset,
        "five_h_pct": f_pct,
        "five_h_active": f_reset > now_s or (f_pct is not None and f_pct < 100.0),
        "active_seats": 1,
    }


def _seat_weekly_fields(seat: dict[str, Any]) -> tuple[float, float | None]:
    w_reset = to_epoch_seconds(seat.get("usage7dResetAt"))
    w_pct = finite_float(seat.get("usage7dRemainingPct"))
    if seat.get("usageWindow") != "five_hour":
        if not w_reset:
            w_reset = to_epoch_seconds(seat.get("usageResetAt"))
        if w_pct is None:
            w_pct = finite_float(seat.get("usageRemainingPct"))
    return w_reset, w_pct


def _evaluate_oauth_seat(seat: dict[str, Any], now_s: float) -> tuple[bool, tuple[int, float, float], dict[str, Any]]:
    w_reset, w_pct = _seat_weekly_fields(seat)
    f_reset = to_epoch_seconds(seat.get("usage5hResetAt"))
    f_pct = finite_float(seat.get("usage5hRemainingPct"))
    f_live = f_reset > now_s and f_pct is not None
    # Prefer unguarded seats over 5h-guarded seats so one burst-guarded seat
    # cannot shadow healthy capacity on another active seat in the same pool.
    unguarded = 0 if (f_live and f_pct is not None and f_pct <= 15.0) else 1

    if w_reset > 0 and w_reset <= now_s:
        cand = {
            "weekly_pct": 100.0,
            "weekly_hours_left": FRESH_RESET_EFFECTIVE_HOURS,
            "weekly_reset_known": False,
            "freshly_reset": True,
            "five_h_pct": f_pct if f_live else 100.0,
            "five_h_active": f_live,
        }
        return True, (unguarded, 100.0 / FRESH_RESET_EFFECTIVE_HOURS, 100.0), cand
    if w_reset > now_s:
        hrs = max(1.0, (w_reset - now_s) / 3600.0)
        pct_val = w_pct if w_pct is not None else 50.0
        cand = {
            "weekly_pct": pct_val,
            "weekly_hours_left": round(hrs, 2),
            "weekly_reset_known": True,
            "freshly_reset": False,
            "five_h_pct": f_pct if f_live else None,
            "five_h_active": f_live,
        }
        return True, (unguarded, pct_val / hrs, pct_val), cand
    half_week = WEEK_HOURS / 2.0
    cand = {
        "weekly_pct": 50.0,
        "weekly_hours_left": half_week,
        "weekly_reset_known": False,
        "freshly_reset": False,
        "five_h_pct": f_pct if f_live else None,
        "five_h_active": f_live,
    }
    rank = (unguarded, 50.0 / half_week, float(f_pct or 0.0)) if f_live else (unguarded, 0.0, 50.0)
    return f_live, rank, cand


def _oauth_eligible_seats(provider: str, now_ms: float) -> list[dict[str, Any]] | None:
    pool_env = os.environ.get("AIDEVOPS_OAUTH_POOL_FILE", "").strip()
    pool_path = Path(pool_env) if pool_env else (home_dir() / ".aidevops" / "oauth-pool.json")
    accounts = read_json_dict(pool_path).get(provider)
    if not isinstance(accounts, list) or not accounts:
        return None
    return [
        a for a in accounts
        if isinstance(a, dict)
        and a.get("status") != "auth-error"
        and (not a.get("cooldownUntil") or float(a.get("cooldownUntil") or 0) <= now_ms)
    ]


def _oauth_pool_quota(provider: str, now_s: float) -> dict[str, Any]:
    eligible = _oauth_eligible_seats(provider, now_s * 1000.0)
    if eligible is None:
        return {"known": False, "source": "no_pool", "active_seats": 1}
    if not eligible:
        return {
            "known": True, "source": "oauth_exhausted", "weekly_pct": 0.0,
            "weekly_hours_left": WEEK_HOURS, "weekly_reset_known": False,
            "freshly_reset": False, "five_h_pct": 0.0, "five_h_active": True,
            "active_seats": 0,
        }
    evaluated = [_evaluate_oauth_seat(seat, now_s) for seat in eligible]
    known_any = any(item[0] for item in evaluated)
    best = max(evaluated, key=lambda item: item[1])[2]
    return {
        "known": known_any,
        "source": "oauth_pool" if known_any else "oauth_pool_unmeasured",
        **best,
        "active_seats": len(eligible),
    }


def provider_quota_snapshot(provider: str, now_s: float) -> dict[str, Any]:
    if provider in ("agy", "antigravity", "agy-3p", "agy-gemini"):
        return _agy_pool_quota(provider, now_s)
    if provider in FLAT_SUBSCRIPTION_PROVIDERS:
        return {
            "known": True, "source": "flat_subscription", "weekly_pct": 100.0,
            "weekly_hours_left": WEEK_HOURS, "weekly_reset_known": False,
            "freshly_reset": False, "five_h_pct": None, "five_h_active": False,
            "active_seats": 1,
        }
    return _oauth_pool_quota(provider, now_s)
