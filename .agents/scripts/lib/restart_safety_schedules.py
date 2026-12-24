#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Read-only inspection of imminent scheduled aidevops automations (GH#43690)."""

from __future__ import annotations

import argparse
from collections.abc import Callable
from datetime import datetime
import json
from pathlib import Path
import plistlib
import re
import subprocess  # nosec B404 -- read-only crontab inspection
import sys
from typing import Any

from restart_safety_schedule_match import (
    cron_is_high_frequency_poller,
    cron_matches,
    iter_window_minutes,
    launchd_interval_matches,
    systemd_oncalendar_matches,
)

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

ResultPair = tuple[list[dict[str, Any]], list[dict[str, Any]]]
ItemOutcome = tuple[dict[str, Any] | None, dict[str, Any] | None]


def _safe_label(raw: str, max_len: int = 96) -> str:
    cleaned = re.sub(r"[^A-Za-z0-9._:@/-]+", " ", raw).strip()
    return cleaned[:max_len] or "automation"


def _scan_dir(
    path: Path,
    pattern: str,
    kind: str,
    detail: str,
    evaluator: Callable[[Path], ItemOutcome],
) -> ResultPair:
    if not path.exists() and not path.is_symlink():
        return [], []
    # #aidevops:trust-boundary: refuse symlinked schedule state directories.
    if path.is_symlink() or not path.is_dir():
        return [], [{"kind": kind, "detail": detail}]
    outcomes = [evaluator(entry) for entry in sorted(path.glob(pattern))]
    return [b for b, _ in outcomes if b], [u for _, u in outcomes if u]


def _read_regular_json_dict(entry: Path) -> tuple[dict[str, Any] | None, str | None]:
    if entry.is_symlink() or not entry.is_file():
        return None, f"symlink or non-file: {_safe_label(entry.name)}"
    try:
        data = json.loads(entry.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None, f"unreadable job: {_safe_label(entry.name)}"
    if not isinstance(data, dict):
        return None, f"malformed job: {_safe_label(entry.name)}"
    return data, None


def _evaluate_deferred_job(entry: Path, now_epoch: int, window_seconds: int) -> ItemOutcome:
    data, error = _read_regular_json_dict(entry)
    if error is not None or data is None:
        return None, {"kind": "deferred_job_unverifiable", "detail": error or "invalid job"}
    status = str(data.get("status") or "").lower()
    job_id = _safe_label(str(data.get("id") or entry.stem))
    job_name = _safe_label(str(data.get("name") or job_id))
    run_at = data.get("run_at_epoch")
    blocker: dict[str, Any] | None = None
    if status == "running":
        blocker = {"kind": "deferred_job_running", "id": job_id, "label": job_name, "due_in_seconds": 0}
    elif status == "pending" and isinstance(run_at, int) and run_at <= now_epoch + window_seconds:
        blocker = {"kind": "deferred_job_due", "id": job_id, "label": job_name, "due_in_seconds": max(0, run_at - now_epoch)}
    return blocker, None


def _read_regular_plist_dict(plist_path: Path) -> tuple[dict[str, Any] | None, str | None]:
    if plist_path.is_symlink() or not plist_path.is_file():
        return None, None
    try:
        data = plistlib.loads(plist_path.read_bytes())
    except (OSError, ValueError, plistlib.InvalidFileException):
        return None, f"unreadable plist: {_safe_label(plist_path.name)}"
    if not isinstance(data, dict) or data.get("Disabled") is True:
        return None, None
    return data, None


def _evaluate_launchd_plist(plist_path: Path, points: list[tuple[datetime, int]]) -> ItemOutcome:
    data, error = _read_regular_plist_dict(plist_path)
    if error is not None:
        return None, {"kind": "launchd_unverifiable", "detail": error}
    if data is None:
        return None, None
    label = _safe_label(str(data.get("Label") or plist_path.stem))
    raw_cal = data.get("StartCalendarInterval")
    if _POLLER_LABEL_RE.search(label) or raw_cal is None:
        return None, None
    intervals = raw_cal if isinstance(raw_cal, list) else [raw_cal]
    cal_dicts = [item for item in intervals if isinstance(item, dict) and item]
    due_in = next(
        (delta_s for dt, delta_s in points if any(launchd_interval_matches(item, dt) for item in cal_dicts)),
        None,
    )
    return ({"kind": "launchd_routine_due", "label": label, "due_in_seconds": due_in}, None) if due_in is not None else (None, None)


def _read_crontab_file(crontab_file: str) -> str:
    path = Path(crontab_file)
    if path.is_symlink() or not path.is_file():
        return ""
    try:
        return path.read_text(encoding="utf-8")
    except OSError:
        return ""


def _read_crontab_text(crontab_file: str) -> str:
    if crontab_file == "none":
        return ""
    if crontab_file:
        return _read_crontab_file(crontab_file)
    try:
        proc = subprocess.run(["crontab", "-l"], capture_output=True, text=True, timeout=5, check=False)  # nosec B603,B607
    except (OSError, subprocess.SubprocessError):
        return ""
    return proc.stdout if proc.returncode == 0 else ""


def _evaluate_crontab_line(raw_line: str, points: list[tuple[datetime, int]]) -> dict[str, Any] | None:
    line = raw_line.strip()
    if not line or line.startswith("#") or "# aidevops:" not in line:
        return None
    cmd_part, comment = line.split("# aidevops:", 1)
    fields = cmd_part.strip().split()
    if len(fields) < 6:
        return None
    label = _safe_label(comment.strip() or "aidevops-cron")
    if _POLLER_LABEL_RE.search(label) or _CRON_POLLER_CMD_RE.search(" ".join(fields[5:])) or cron_is_high_frequency_poller(fields[0], fields[1]):
        return None
    expr = " ".join(fields[:5])
    due_in = next((delta_s for dt, delta_s in points if cron_matches(expr, dt)), None)
    return {"kind": "cron_automation_due", "label": label, "due_in_seconds": due_in} if due_in is not None else None


def _check_crontab(crontab_file: str, points: list[tuple[datetime, int]]) -> ResultPair:
    text = _read_crontab_text(crontab_file) if points else ""
    blockers = [b for line in text.splitlines() if (b := _evaluate_crontab_line(line, points)) is not None]
    return blockers, []


def _evaluate_systemd_timer(timer_path: Path, points: list[tuple[datetime, int]]) -> ItemOutcome:
    label = _safe_label(timer_path.stem)
    if timer_path.is_symlink() or not timer_path.is_file() or _POLLER_LABEL_RE.search(label):
        return None, None
    try:
        content = timer_path.read_text(encoding="utf-8")
    except OSError:
        return None, {"kind": "systemd_unverifiable", "detail": f"unreadable timer: {label}"}
    specs = [line.split("=", 1)[1].strip() for line in content.splitlines() if line.strip().startswith("OnCalendar=")]
    due_in = next((d for dt, d in points if any(systemd_oncalendar_matches(s, dt) for s in specs)), None)
    return ({"kind": "systemd_timer_due", "label": label, "due_in_seconds": due_in}, None) if due_in is not None else (None, None)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--now-epoch", type=int, required=True)
    parser.add_argument("--window-minutes", type=int, default=15)
    parser.add_argument("--deferred-jobs-dir", type=Path, required=True)
    parser.add_argument("--launchd-dir", type=Path, required=True)
    parser.add_argument("--systemd-dir", type=Path, required=True)
    parser.add_argument("--crontab-file", default="")
    args = parser.parse_args(argv)

    window_minutes = max(0, args.window_minutes)
    points = iter_window_minutes(datetime.fromtimestamp(args.now_epoch), window_minutes)

    results = [
        _scan_dir(
            args.deferred_jobs_dir,
            "*.json",
            "deferred_jobs_unverifiable",
            "deferred jobs dir is symlink or not a directory",
            lambda p: _evaluate_deferred_job(p, args.now_epoch, window_minutes * 60),
        ),
        _scan_dir(
            args.launchd_dir,
            "sh.aidevops.*.plist",
            "launchd_unverifiable",
            "launchd directory is symlink or unreadable",
            lambda p: _evaluate_launchd_plist(p, points),
        ) if points else ([], []),
        _scan_dir(
            args.systemd_dir,
            "*aidevops*.timer",
            "systemd_unverifiable",
            "systemd user directory is symlink or unreadable",
            lambda p: _evaluate_systemd_timer(p, points),
        ) if points else ([], []),
        _check_crontab(args.crontab_file, points),
    ]
    blockers = [item for part_b, _ in results for item in part_b]
    unknowns = [item for _, part_u in results for item in part_u]
    print(json.dumps({"blockers": blockers, "unknowns": unknowns}))
    return 0


if __name__ == "__main__":
    sys.exit(main())
