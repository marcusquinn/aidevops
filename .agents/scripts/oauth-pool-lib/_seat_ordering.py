#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Dual-window, budget-paced OAuth seat ordering; mirrors oauth-pool-ordering.mjs."""

from __future__ import annotations

USAGE_REMAINING_FLOOR_PCT = 5
USAGE_5H_GUARD_FLOOR_PCT = 15
USAGE_MAX_AGE_MS = 8 * 24 * 60 * 60 * 1000
FRESHLY_RESET_PACE = 100.0 / 24.0


def _to_ms(value: object) -> int:
    try:
        n = float(value)  # type: ignore[arg-type]
    except (TypeError, ValueError):
        return 0
    if n != n or n <= 0:
        return 0
    return int(n * 1000) if n < 1e12 else int(n)


def _finite_pct(value: object) -> float | None:
    if isinstance(value, (int, float)) and not isinstance(value, bool) and value == value:
        return float(value)
    return None


def _five_hour_state(account: dict, now_ms: int) -> tuple[int, float | None, bool, bool]:
    reset = _to_ms(account.get("usage5hResetAt"))
    pct = _finite_pct(account.get("usage5hRemainingPct"))
    active = reset > now_ms and pct is not None
    return reset, pct, active, active and float(pct) <= USAGE_5H_GUARD_FLOOR_PCT  # type: ignore[arg-type]


def _weekly_reset(account: dict) -> int:
    direct = _to_ms(account.get("usage7dResetAt"))
    if direct:
        return direct
    if account.get("usageWindow") == "five_hour":
        return 0
    return _to_ms(account.get("usageResetAt"))


def _weekly_pct(account: dict) -> float | None:
    direct = _finite_pct(account.get("usage7dRemainingPct"))
    if direct is not None:
        return direct
    if account.get("usageWindow") == "five_hour":
        return None
    return _finite_pct(account.get("usageRemainingPct"))


def _active_seat_key(account: dict, reset: int, five_h: tuple[int, float | None, bool, bool], now_ms: int) -> tuple[int, int, int]:
    pct = _weekly_pct(account)
    if pct is not None and pct <= USAGE_REMAINING_FLOOR_PCT:
        return (3, 0, reset)
    hours_left = max(1.0, (reset - now_ms) / 3_600_000.0)
    pace = (pct if pct is not None else 50.0) / hours_left
    _, five_h_pct, active, guarded = five_h
    if guarded:
        return (2, -int(round(pace * 10000)), reset)
    if active and five_h_pct is not None:
        pace *= 0.75 + 0.25 * max(0.0, min(1.0, five_h_pct / 100.0))
    return (0, -int(round(pace * 10000)), reset)


def seat_sort_key(account: dict, now_ms: int) -> tuple[int, int, int]:
    """Return ``(group, neg_scaled_pace, reset_ms)`` for seat sorting."""
    reset = _weekly_reset(account)
    observed = _to_ms(account.get("usageObservedAt"))
    five_h = _five_hour_state(account, now_ms)
    stale = bool(observed and now_ms - observed > USAGE_MAX_AGE_MS)
    if not reset or stale:
        return (2, 0, five_h[0]) if five_h[3] else (1, 0, 0)
    if reset <= now_ms:
        return (2, 0, five_h[0]) if five_h[3] else (0, -int(round(FRESHLY_RESET_PACE * 10000)), 0)
    return _active_seat_key(account, reset, five_h, now_ms)
