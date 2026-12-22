# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Convert only representable Pulse schedules into native Automation triggers."""
import re


def calendar_fields(kind, day):
    days = "sun mon tue wed thu fri sat".split()
    if kind == "daily" and not day:
        return "* * *"
    if kind == "weekly" and day in days:
        return f"* * {days.index(day)}"
    if kind == "monthly" and day.isdigit() and 1 <= int(day) <= 31:
        return f"{int(day)} * *"
    return None


def cron(repeat):
    raw = re.fullmatch(r"cron\(([\d*, /-]+)\)", repeat)
    if raw and len(raw[1].split()) == 5:
        return " ".join(raw[1].split())
    match = re.fullmatch(r"(daily|weekly|monthly)\(([a-z0-9]*)@([01]?\d|2[0-3]):([0-5]\d)\)", repeat.lower())
    if not match:
        return None
    kind, day, hour, minute = match.groups()
    fields = calendar_fields(kind, day)
    return f"{int(minute)} {int(hour)} {fields}" if fields else None
