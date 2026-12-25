# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Pure systemd OnCalendar schedule-window matchers (GH#43690)."""

from __future__ import annotations

from collections.abc import Callable
from datetime import datetime, timedelta
import re
from typing import NamedTuple

from restart_safety_schedule_match import iter_window_minutes

_SYSTEMD_DAYS = {
    "mon": 0,
    "tue": 1,
    "wed": 2,
    "thu": 3,
    "fri": 4,
    "sat": 5,
    "sun": 6,
}
_SYSTEMD_CALENDAR_RE = re.compile(
    r"(?:([A-Za-z]{3})\s+)?"
    r"(\*|\d{4})-((?:\*|\d{1,2})(?:/\d{1,2})?)-((?:\*|\d{1,2})(?:/\d{1,2})?)\s+"
    r"((?:\*|\d{1,2})(?:/\d{1,2})?):((?:\*|\d{1,2})(?:/\d{1,2})?)"
    r"(?::((?:\*|\d{1,2})(?:/\d{1,2})?))?"
)
_SYSTEMD_SHORTHANDS: dict[str, Callable[[datetime], bool]] = {
    "hourly": lambda dt: dt.minute == 0,
    "daily": lambda dt: dt.hour == 0 and dt.minute == 0,
    "weekly": lambda dt: dt.weekday() == 0 and dt.hour == 0 and dt.minute == 0,
    "monthly": lambda dt: dt.day == 1 and dt.hour == 0 and dt.minute == 0,
}


class _SystemdCalendar(NamedTuple):
    dow: int | None
    year_tok: str
    months: set[int]
    days: set[int]
    hours: set[int]
    minutes: set[int]
    seconds: list[int]


def _parse_systemd_step(tok: str, min_val: int, max_val: int) -> set[int] | None:
    base, step_s = tok.split("/", 1)
    if not step_s.isdigit() or int(step_s) <= 0:
        return None
    step = int(step_s)
    start = min_val if base == "*" else (int(base) if base.isdigit() else -1)
    if start < 0 or start > max_val:
        return None
    return {val for val in range(start, max_val + 1, step) if val >= min_val}


def _parse_systemd_field(tok: str, min_val: int, max_val: int) -> set[int] | None:
    if tok == "*":
        return set(range(min_val, max_val + 1))
    if "/" in tok:
        return _parse_systemd_step(tok, min_val, max_val)
    if tok.isdigit() and min_val <= int(tok) <= max_val:
        return {int(tok)}
    return None


def _parse_systemd_calendar(spec: str) -> _SystemdCalendar | None:
    match = _SYSTEMD_CALENDAR_RE.fullmatch(spec)
    if not match:
        return None
    dow_tok, year_tok, mon_tok, day_tok, hour_tok, min_tok, sec_tok = match.groups()
    dow = _SYSTEMD_DAYS.get(dow_tok.lower()) if dow_tok else None
    if dow_tok and dow is None:
        return None
    field_specs = (
        (mon_tok, 1, 12),
        (day_tok, 1, 31),
        (hour_tok, 0, 23),
        (min_tok, 0, 59),
        (sec_tok or "0", 0, 59),
    )
    parsed = [_parse_systemd_field(tok, lo, hi) for tok, lo, hi in field_specs]
    if any(item is None for item in parsed):
        return None
    months, days, hours, minutes, seconds = (item for item in parsed if item is not None)
    return _SystemdCalendar(dow, year_tok, months, days, hours, minutes, sorted(seconds))


def _systemd_minute_matches(cal: _SystemdCalendar, dt: datetime) -> bool:
    if cal.dow is not None and cal.dow != dt.weekday():
        return False
    if cal.year_tok != "*" and int(cal.year_tok) != dt.year:
        return False
    checks = ((dt.month, cal.months), (dt.day, cal.days), (dt.hour, cal.hours), (dt.minute, cal.minutes))
    return all(val in allowed for val, allowed in checks)


def _first_matching_second(
    cal: _SystemdCalendar, cand_min: datetime, now_dt: datetime, max_delta: int
) -> int | None:
    for sec in cal.seconds:
        delta_s = int((cand_min.replace(second=sec) - now_dt).total_seconds())
        if 0 <= delta_s <= max_delta:
            return delta_s
    return None


def systemd_oncalendar_matches(spec: str, dt: datetime) -> bool | None:
    """Return True/False if a supported systemd OnCalendar spec matches dt, or None if unsupported."""
    cleaned = spec.strip()
    shorthand = _SYSTEMD_SHORTHANDS.get(cleaned)
    if shorthand is not None:
        return shorthand(dt)
    cal = _parse_systemd_calendar(cleaned)
    if cal is None:
        return None
    return _systemd_minute_matches(cal, dt) and dt.second in cal.seconds


def systemd_oncalendar_due_in(spec: str, now_dt: datetime, window_minutes: int) -> tuple[int | None, bool]:
    """Return (due_in_seconds, supported) for a systemd OnCalendar spec in [now_dt, now_dt + window_minutes]."""
    cleaned = spec.strip()
    shorthand = _SYSTEMD_SHORTHANDS.get(cleaned)
    if shorthand is not None:
        points = iter_window_minutes(now_dt, window_minutes)
        return next((d for dt, d in points if shorthand(dt)), None), True
    cal = _parse_systemd_calendar(cleaned)
    if cal is None:
        return None, False
    base = now_dt.replace(second=0, microsecond=0)
    max_delta = window_minutes * 60
    offsets = range(0, window_minutes + 1) if window_minutes > 0 else ()
    for offset in offsets:
        cand_min = base + timedelta(minutes=offset)
        if not _systemd_minute_matches(cal, cand_min):
            continue
        delta_s = _first_matching_second(cal, cand_min, now_dt, max_delta)
        if delta_s is not None:
            return delta_s, True
    return None, True


def extract_systemd_oncalendar_specs(content: str) -> list[str]:
    """Extract effective OnCalendar= values from a systemd timer unit body."""
    specs: list[str] = []
    for raw_line in content.splitlines():
        stripped = raw_line.strip()
        if not stripped.startswith("OnCalendar="):
            continue
        spec_val = stripped.split("=", 1)[1].strip()
        if spec_val:
            specs.append(spec_val)
        else:
            specs.clear()
    return specs


def systemd_timer_due_in(specs: list[str], now_dt: datetime, window_minutes: int) -> tuple[int | None, bool]:
    """Return (earliest_due_seconds, has_unsupported) across timer OnCalendar specs."""
    earliest_due: int | None = None
    has_unsupported = False
    for spec in specs:
        due_s, supported = systemd_oncalendar_due_in(spec, now_dt, window_minutes)
        if not supported:
            has_unsupported = True
        elif due_s is not None and (earliest_due is None or due_s < earliest_due):
            earliest_due = due_s
    return earliest_due, has_unsupported
