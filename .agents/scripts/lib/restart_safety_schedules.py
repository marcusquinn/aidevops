#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Read-only inspection of imminent scheduled aidevops automations (GH#43690)."""

from __future__ import annotations

import argparse
from datetime import datetime, timedelta
import json
from pathlib import Path
import plistlib
import re
import shlex
import subprocess  # nosec B404 -- read-only crontab inspection
import sys
from typing import Any

# High-frequency background pollers run every 1-5 minutes continuously; they
# should not permanently block every host reboot check on their own (any active
# worker or running job they spawned is already caught separately).
_POLLER_LABEL_RE = re.compile(
    r"(?:^|[.-])(pulse|auto-update|deferred-jobs?|opencode2-boot-trigger|watchdog|session-bus-relay)(?:$|[.-])",
    re.IGNORECASE,
)
_CRON_POLLER_CMD_RE = re.compile(
    r"(?:pulse-wrapper|auto-update-helper|deferred-job-helper\.sh\s+run-due)",
    re.IGNORECASE,
)
_SYSTEMD_DAYS = {
    "mon": 0,
    "tue": 1,
    "wed": 2,
    "thu": 3,
    "fri": 4,
    "sat": 5,
    "sun": 6,
}


def _safe_label(raw: str, max_len: int = 96) -> str:
    cleaned = re.sub(r"[^A-Za-z0-9._:@/-]+", " ", raw).strip()
    return cleaned[:max_len] or "automation"


def _iter_window_minutes(now_dt: datetime, window_minutes: int) -> list[tuple[datetime, int]]:
    """Return minute boundaries in [now_dt, now_dt + window_minutes] with delta seconds."""
    if window_minutes <= 0:
        return []
    base = now_dt.replace(second=0, microsecond=0)
    points: list[tuple[datetime, int]] = []
    for offset in range(0, window_minutes + 1):
        candidate = base + timedelta(minutes=offset)
        delta_s = int((candidate - now_dt).total_seconds())
        if delta_s < 0:
            if offset == 0:
                delta_s = 0
            else:
                continue
        if delta_s <= window_minutes * 60:
            points.append((candidate, delta_s))
    return points


def _check_deferred_jobs(
    jobs_dir: Path, now_epoch: int, window_seconds: int
) -> tuple[list[dict[str, Any]], list[dict[str, Any]]]:
    blockers: list[dict[str, Any]] = []
    unknowns: list[dict[str, Any]] = []
    if not jobs_dir.exists() and not jobs_dir.is_symlink():
        return blockers, unknowns
    # #aidevops:trust-boundary: refuse symlinked scheduled-jobs state directory.
    if jobs_dir.is_symlink() or not jobs_dir.is_dir():
        unknowns.append({"kind": "deferred_jobs_unverifiable", "detail": "deferred jobs dir is symlink or not a directory"})
        return blockers, unknowns
    for entry in sorted(jobs_dir.iterdir()):
        if entry.suffix != ".json":
            continue
        if entry.is_symlink() or not entry.is_file():
            unknowns.append({"kind": "deferred_job_unverifiable", "detail": f"symlink or non-file: {_safe_label(entry.name)}"})
            continue
        try:
            data = json.loads(entry.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            unknowns.append({"kind": "deferred_job_unverifiable", "detail": f"unreadable job: {_safe_label(entry.name)}"})
            continue
        if not isinstance(data, dict):
            unknowns.append({"kind": "deferred_job_unverifiable", "detail": f"malformed job: {_safe_label(entry.name)}"})
            continue
        status = str(data.get("status") or "").lower()
        job_id = _safe_label(str(data.get("id") or entry.stem))
        job_name = _safe_label(str(data.get("name") or job_id))
        if status == "running":
            blockers.append({"kind": "deferred_job_running", "id": job_id, "label": job_name, "due_in_seconds": 0})
        elif status == "pending":
            run_at = data.get("run_at_epoch")
            if isinstance(run_at, int) and run_at <= now_epoch + window_seconds:
                due_in = max(0, run_at - now_epoch)
                blockers.append({"kind": "deferred_job_due", "id": job_id, "label": job_name, "due_in_seconds": due_in})
    return blockers, unknowns


def _launchd_interval_matches(interval: dict[str, Any], dt: datetime) -> bool:
    # launchd Weekday: 0 and 7 are Sunday; Python weekday(): Monday=0..Sunday=6.
    launchd_dow = (dt.weekday() + 1) % 7
    checks = (
        ("Month", dt.month),
        ("Day", dt.day),
        ("Hour", dt.hour),
        ("Minute", dt.minute),
    )
    for key, actual in checks:
        if key in interval and interval[key] != actual:
            return False
    if "Weekday" in interval:
        expected = interval["Weekday"]
        if not isinstance(expected, int) or (expected % 7) != launchd_dow:
            return False
    return True


def _check_launchd(
    launchd_dir: Path, points: list[tuple[datetime, int]]
) -> tuple[list[dict[str, Any]], list[dict[str, Any]]]:
    blockers: list[dict[str, Any]] = []
    unknowns: list[dict[str, Any]] = []
    if not points or (not launchd_dir.exists() and not launchd_dir.is_symlink()):
        return blockers, unknowns
    if launchd_dir.is_symlink() or not launchd_dir.is_dir():
        unknowns.append({"kind": "launchd_unverifiable", "detail": "launchd directory is symlink or unreadable"})
        return blockers, unknowns
    for plist_path in sorted(launchd_dir.glob("sh.aidevops.*.plist")):
        if plist_path.is_symlink() or not plist_path.is_file():
            continue
        try:
            data = plistlib.loads(plist_path.read_bytes())
        except (OSError, ValueError, plistlib.InvalidFileException):
            unknowns.append({"kind": "launchd_unverifiable", "detail": f"unreadable plist: {_safe_label(plist_path.name)}"})
            continue
        if not isinstance(data, dict) or data.get("Disabled") is True:
            continue
        label = _safe_label(str(data.get("Label") or plist_path.stem))
        if _POLLER_LABEL_RE.search(label):
            continue
        raw_cal = data.get("StartCalendarInterval")
        if raw_cal is None:
            continue
        intervals = raw_cal if isinstance(raw_cal, list) else [raw_cal]
        cal_dicts = [item for item in intervals if isinstance(item, dict) and item]
        if not cal_dicts:
            continue
        for dt, delta_s in points:
            if any(_launchd_interval_matches(item, dt) for item in cal_dicts):
                blockers.append({"kind": "launchd_routine_due", "label": label, "due_in_seconds": delta_s})
                break
    return blockers, unknowns


def _parse_cron_field(field: str, min_val: int, max_val: int, is_dow: bool = False) -> set[int] | None:
    values: set[int] = set()
    for part in field.split(","):
        part = part.strip()
        if not part:
            return None
        step = 1
        if "/" in part:
            base, step_str = part.split("/", 1)
            if not step_str.isdigit() or int(step_str) <= 0:
                return None
            step = int(step_str)
        else:
            base = part
        if base == "*":
            start, end = min_val, max_val
        elif "-" in base:
            lo_s, hi_s = base.split("-", 1)
            if not (lo_s.isdigit() and hi_s.isdigit()):
                return None
            start, end = int(lo_s), int(hi_s)
        elif base.isdigit():
            start = end = int(base)
        else:
            return None
        if start < min_val or end > max_val or start > end:
            return None
        for val in range(start, end + 1, step):
            values.add(0 if (is_dow and val == 7) else val)
    return values


def _cron_is_high_frequency_poller(minute_field: str, hour_field: str) -> bool:
    if hour_field != "*":
        return False
    if minute_field == "*":
        return True
    match = re.fullmatch(r"\*/(\d+)", minute_field)
    return bool(match and int(match.group(1)) <= 5)


def _cron_matches(expr: str, dt: datetime) -> bool:
    parts = expr.split()
    if len(parts) != 5:
        return False
    mins = _parse_cron_field(parts[0], 0, 59)
    hours = _parse_cron_field(parts[1], 0, 23)
    doms = _parse_cron_field(parts[2], 1, 31)
    months = _parse_cron_field(parts[3], 1, 12)
    dows = _parse_cron_field(parts[4], 0, 7, is_dow=True)
    if None in (mins, hours, doms, months, dows):
        return False
    assert mins is not None and hours is not None and doms is not None and months is not None and dows is not None
    cron_dow = (dt.weekday() + 1) % 7
    if dt.minute not in mins or dt.hour not in hours or dt.month not in months:
        return False
    dom_star = parts[2] == "*"
    dow_star = parts[4] == "*"
    if dom_star and dow_star:
        return True
    if dom_star:
        return cron_dow in dows
    if dow_star:
        return dt.day in doms
    return dt.day in doms or cron_dow in dows


def _read_crontab_text(crontab_cmd: str | None) -> str:
    if crontab_cmd == "none":
        return ""
    argv = shlex.split(crontab_cmd) if crontab_cmd else ["crontab", "-l"]
    try:
        proc = subprocess.run(argv, capture_output=True, text=True, timeout=5, check=False)  # nosec B603
    except (OSError, subprocess.SubprocessError):
        return ""
    return proc.stdout if proc.returncode == 0 else ""


def _check_crontab(
    crontab_cmd: str | None, points: list[tuple[datetime, int]]
) -> tuple[list[dict[str, Any]], list[dict[str, Any]]]:
    blockers: list[dict[str, Any]] = []
    unknowns: list[dict[str, Any]] = []
    if not points:
        return blockers, unknowns
    text = _read_crontab_text(crontab_cmd)
    if not text.strip():
        return blockers, unknowns
    for raw_line in text.splitlines():
        line = raw_line.strip()
        if not line or line.startswith("#") or "# aidevops:" not in line:
            continue
        cmd_part, comment = line.split("# aidevops:", 1)
        fields = cmd_part.strip().split()
        if len(fields) < 6:
            continue
        expr = " ".join(fields[:5])
        cmd_str = " ".join(fields[5:])
        label = _safe_label(comment.strip() or "aidevops-cron")
        if _POLLER_LABEL_RE.search(label) or _CRON_POLLER_CMD_RE.search(cmd_str):
            continue
        if _cron_is_high_frequency_poller(fields[0], fields[1]):
            continue
        for dt, delta_s in points:
            if _cron_matches(expr, dt):
                blockers.append({"kind": "cron_automation_due", "label": label, "due_in_seconds": delta_s})
                break
    return blockers, unknowns


def _systemd_oncalendar_matches(spec: str, dt: datetime) -> bool:
    cleaned = spec.strip()
    if cleaned == "hourly":
        return dt.minute == 0
    if cleaned == "daily":
        return dt.hour == 0 and dt.minute == 0
    if cleaned == "weekly":
        return dt.weekday() == 0 and dt.hour == 0 and dt.minute == 0
    if cleaned == "monthly":
        return dt.day == 1 and dt.hour == 0 and dt.minute == 0
    match = re.fullmatch(
        r"(?:([A-Za-z]{3})\s+)?(\*|\d{4})-(\*|\d{1,2})-(\*|\d{1,2})\s+(\*|\d{1,2}):(\*|\d{1,2})(?::(\*|\d{1,2}))?",
        cleaned,
    )
    if not match:
        return False
    dow_tok, year_tok, mon_tok, day_tok, hour_tok, min_tok, _sec_tok = match.groups()
    if dow_tok and _SYSTEMD_DAYS.get(dow_tok.lower()) != dt.weekday():
        return False
    if year_tok != "*" and int(year_tok) != dt.year:
        return False
    if mon_tok != "*" and int(mon_tok) != dt.month:
        return False
    if day_tok != "*" and int(day_tok) != dt.day:
        return False
    if hour_tok != "*" and int(hour_tok) != dt.hour:
        return False
    if min_tok != "*" and int(min_tok) != dt.minute:
        return False
    return True


def _check_systemd(
    systemd_dir: Path, points: list[tuple[datetime, int]]
) -> tuple[list[dict[str, Any]], list[dict[str, Any]]]:
    blockers: list[dict[str, Any]] = []
    unknowns: list[dict[str, Any]] = []
    if not points or (not systemd_dir.exists() and not systemd_dir.is_symlink()):
        return blockers, unknowns
    if systemd_dir.is_symlink() or not systemd_dir.is_dir():
        unknowns.append({"kind": "systemd_unverifiable", "detail": "systemd user directory is symlink or unreadable"})
        return blockers, unknowns
    for timer_path in sorted(systemd_dir.glob("*aidevops*.timer")):
        if timer_path.is_symlink() or not timer_path.is_file():
            continue
        label = _safe_label(timer_path.stem)
        if _POLLER_LABEL_RE.search(label):
            continue
        try:
            content = timer_path.read_text(encoding="utf-8")
        except OSError:
            unknowns.append({"kind": "systemd_unverifiable", "detail": f"unreadable timer: {label}"})
            continue
        specs = [
            line.split("=", 1)[1].strip()
            for line in content.splitlines()
            if line.strip().startswith("OnCalendar=")
        ]
        if not specs:
            continue
        for dt, delta_s in points:
            if any(_systemd_oncalendar_matches(spec, dt) for spec in specs):
                blockers.append({"kind": "systemd_timer_due", "label": label, "due_in_seconds": delta_s})
                break
    return blockers, unknowns


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--now-epoch", type=int, required=True)
    parser.add_argument("--window-minutes", type=int, default=15)
    parser.add_argument("--deferred-jobs-dir", type=Path, required=True)
    parser.add_argument("--launchd-dir", type=Path, required=True)
    parser.add_argument("--systemd-dir", type=Path, required=True)
    parser.add_argument("--crontab-cmd", default="")
    args = parser.parse_args(argv)

    window_minutes = max(0, args.window_minutes)
    window_seconds = window_minutes * 60
    now_dt = datetime.fromtimestamp(args.now_epoch)
    points = _iter_window_minutes(now_dt, window_minutes)

    blockers: list[dict[str, Any]] = []
    unknowns: list[dict[str, Any]] = []

    for part_blockers, part_unknowns in (
        _check_deferred_jobs(args.deferred_jobs_dir, args.now_epoch, window_seconds),
        _check_launchd(args.launchd_dir, points),
        _check_systemd(args.systemd_dir, points),
        _check_crontab(args.crontab_cmd or None, points),
    ):
        blockers.extend(part_blockers)
        unknowns.extend(part_unknowns)

    print(json.dumps({"blockers": blockers, "unknowns": unknowns}))
    return 0


if __name__ == "__main__":
    sys.exit(main())
