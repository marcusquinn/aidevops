# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Pure schedule-window matchers for launchd and cron schedules (GH#43690)."""

from __future__ import annotations

from datetime import datetime, timedelta
import re
from typing import Any


def iter_window_minutes(now_dt: datetime, window_minutes: int) -> list[tuple[datetime, int]]:
    """Return minute boundaries in [now_dt, now_dt + window_minutes] with delta seconds."""
    if window_minutes <= 0:
        return []
    base = now_dt.replace(second=0, microsecond=0)
    max_delta = window_minutes * 60
    points: list[tuple[datetime, int]] = []
    for offset in range(0, window_minutes + 1):
        candidate = base + timedelta(minutes=offset)
        delta_s = int((candidate - now_dt).total_seconds())
        if 0 <= delta_s <= max_delta:
            points.append((candidate, delta_s))
    return points


def launchd_interval_matches(interval: dict[str, Any], dt: datetime) -> bool:
    """Return True if a launchd StartCalendarInterval dictionary matches dt."""
    checks = (("Month", dt.month), ("Day", dt.day), ("Hour", dt.hour), ("Minute", dt.minute))
    if any(key in interval and interval[key] != actual for key, actual in checks):
        return False
    if "Weekday" not in interval:
        return True
    expected = interval["Weekday"]
    launchd_dow = (dt.weekday() + 1) % 7
    return isinstance(expected, int) and (expected % 7) == launchd_dow


def _parse_cron_bounds(base: str, min_val: int, max_val: int) -> tuple[int, int] | None:
    if base == "*":
        return min_val, max_val
    if "-" in base:
        lo_s, hi_s = base.split("-", 1)
        bounds = (int(lo_s), int(hi_s)) if (lo_s.isdigit() and hi_s.isdigit()) else None
    elif base.isdigit():
        val = int(base)
        bounds = (val, val)
    else:
        bounds = None
    if bounds is None or bounds[0] < min_val or bounds[1] > max_val or bounds[0] > bounds[1]:
        return None
    return bounds


def _parse_cron_part(part: str, min_val: int, max_val: int, is_dow: bool) -> set[int] | None:
    cleaned = part.strip()
    if not cleaned:
        return None
    base, step_str = cleaned.split("/", 1) if "/" in cleaned else (cleaned, "1")
    if not step_str.isdigit() or int(step_str) <= 0:
        return None
    bounds = _parse_cron_bounds(base, min_val, max_val)
    if bounds is None:
        return None
    start, end = bounds
    return {0 if (is_dow and val == 7) else val for val in range(start, end + 1, int(step_str))}


def _parse_cron_field(field: str, min_val: int, max_val: int, is_dow: bool = False) -> set[int] | None:
    values: set[int] = set()
    for part in field.split(","):
        parsed = _parse_cron_part(part, min_val, max_val, is_dow)
        if parsed is None:
            return None
        values.update(parsed)
    return values


def cron_is_high_frequency_poller(minute_field: str, hour_field: str) -> bool:
    """Return True for every-1..5-minute cron schedules."""
    if hour_field != "*":
        return False
    match = re.fullmatch(r"\*/(\d+)", minute_field)
    return minute_field == "*" or bool(match and int(match.group(1)) <= 5)


def _cron_day_matches(dom_field: str, dow_field: str, doms: set[int], dows: set[int], dt: datetime) -> bool:
    dom_star = dom_field == "*"
    dow_star = dow_field == "*"
    cron_dow = (dt.weekday() + 1) % 7
    if dom_star and dow_star:
        return True
    if dom_star:
        return cron_dow in dows
    if dow_star:
        return dt.day in doms
    return dt.day in doms or cron_dow in dows


def cron_matches(expr: str, dt: datetime) -> bool:
    """Return True if a 5-field cron expression matches dt."""
    parts = expr.split()
    if len(parts) != 5:
        return False
    specs = (
        (parts[0], 0, 59, False),
        (parts[1], 0, 23, False),
        (parts[2], 1, 31, False),
        (parts[3], 1, 12, False),
        (parts[4], 0, 7, True),
    )
    parsed = [_parse_cron_field(field, lo, hi, is_dow) for field, lo, hi, is_dow in specs]
    if any(item is None for item in parsed):
        return False
    mins, hours, doms, months, dows = (item for item in parsed if item is not None)
    base_match = dt.minute in mins and dt.hour in hours and dt.month in months
    return base_match and _cron_day_matches(parts[2], parts[4], doms, dows, dt)
