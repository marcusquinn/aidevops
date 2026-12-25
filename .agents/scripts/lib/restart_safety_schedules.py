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
    systemd_oncalendar_due_in,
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


_DEFERRED_TERMINAL_STATUSES = frozenset({"success", "failure", "completed", "cancelled", "canceled", "expired"})
_CRONTAB_ABSENT_RE = re.compile(r"no crontab for\b", re.IGNORECASE)


def _evaluate_deferred_job(entry: Path, now_epoch: int, window_seconds: int) -> ItemOutcome:
    data, error = _read_regular_json_dict(entry)
    if error is not None or data is None:
        return None, {"kind": "deferred_job_unverifiable", "detail": error or "invalid job"}
    status = str(data.get("status") or "").lower()
    job_id = _safe_label(str(data.get("id") or entry.stem))
    job_name = _safe_label(str(data.get("name") or job_id))
    due_epoch = data.get("due_epoch")
    if status in {"running", "claimed"}:
        return {"kind": "deferred_job_running", "id": job_id, "label": job_name, "due_in_seconds": 0}, None
    if status == "queued":
        if not isinstance(due_epoch, int) or isinstance(due_epoch, bool):
            return None, {"kind": "deferred_job_unverifiable", "detail": f"missing or invalid due_epoch: {job_name}"}
        if due_epoch <= now_epoch + window_seconds:
            return {
                "kind": "deferred_job_due",
                "id": job_id,
                "label": job_name,
                "due_in_seconds": max(0, due_epoch - now_epoch),
            }, None
        return None, None
    if status in _DEFERRED_TERMINAL_STATUSES:
        return None, None
    return None, {"kind": "deferred_job_unverifiable", "detail": f"unrecognized status '{_safe_label(status or 'missing')}': {job_name}"}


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


def _read_crontab_file(crontab_file: str) -> tuple[str, str | None]:
    path = Path(crontab_file)
    if path.is_symlink() or not path.is_file():
        return "", f"unreadable crontab file: {_safe_label(path.name)}"
    try:
        return path.read_text(encoding="utf-8"), None
    except OSError:
        return "", f"unreadable crontab file: {_safe_label(path.name)}"


def _read_crontab_text(crontab_file: str) -> tuple[str, str | None]:
    if crontab_file == "none":
        return "", None
    if crontab_file:
        return _read_crontab_file(crontab_file)
    try:
        proc = subprocess.run(["crontab", "-l"], capture_output=True, text=True, timeout=5, check=False)  # nosec B603,B607
    except (OSError, subprocess.SubprocessError):
        return "", "crontab -l failed or timed out"
    if proc.returncode == 0:
        return proc.stdout, None
    if _CRONTAB_ABSENT_RE.search(proc.stderr or "") and not (proc.stdout or "").strip():
        return "", None
    return "", f"crontab -l exited with status {proc.returncode}"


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
    if not points:
        return [], []
    text, error = _read_crontab_text(crontab_file)
    if error is not None:
        return [], [{"kind": "crontab_unverifiable", "detail": error}]
    blockers = [b for line in text.splitlines() if (b := _evaluate_crontab_line(line, points)) is not None]
    return blockers, []


def _evaluate_systemd_timer(timer_path: Path, now_dt: datetime, window_minutes: int) -> ItemOutcome:
    label = _safe_label(timer_path.stem)
    if timer_path.is_symlink() or not timer_path.is_file() or _POLLER_LABEL_RE.search(label):
        return None, None
    try:
        content = timer_path.read_text(encoding="utf-8")
    except OSError:
        return None, {"kind": "systemd_unverifiable", "detail": f"unreadable timer: {label}"}
    specs: list[str] = []
    for raw_line in content.splitlines():
        stripped = raw_line.strip()
        if not stripped.startswith("OnCalendar="):
            continue
        spec_val = stripped.split("=", 1)[1].strip()
        if not spec_val:
            specs.clear()
        else:
            specs.append(spec_val)
    earliest_due: int | None = None
    has_unsupported = False
    for spec in specs:
        due_s, supported = systemd_oncalendar_due_in(spec, now_dt, window_minutes)
        if not supported:
            has_unsupported = True
        elif due_s is not None and (earliest_due is None or due_s < earliest_due):
            earliest_due = due_s
    if earliest_due is not None:
        return {"kind": "systemd_timer_due", "label": label, "due_in_seconds": earliest_due}, None
    if has_unsupported:
        return None, {"kind": "systemd_unverifiable", "detail": f"unsupported OnCalendar in timer: {label}"}
    return None, None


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
    now_dt = datetime.fromtimestamp(args.now_epoch)
    points = iter_window_minutes(now_dt, window_minutes)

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
            lambda p: _evaluate_systemd_timer(p, now_dt, window_minutes),
        ) if window_minutes > 0 else ([], []),
        _check_crontab(args.crontab_file, points),
    ]
    blockers = [item for part_b, _ in results for item in part_b]
    unknowns = [item for _, part_u in results for item in part_u]
    print(json.dumps({"blockers": blockers, "unknowns": unknowns}))
    return 0


if __name__ == "__main__":
    sys.exit(main())
