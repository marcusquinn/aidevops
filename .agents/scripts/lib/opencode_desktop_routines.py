# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Pulse remains the only executor. Native Automations sample receipts, not commands."""

from __future__ import annotations

import fcntl
import re
import shlex
import subprocess
from pathlib import Path

from .opencode_v2_service_io import read_regular_json

SCRIPTS = Path(__file__).resolve().parent.parent
BASE = "/api/experimental/automation"
WORK = Path.home() / ".aidevops/.agent-workspace"


def cron(repeat):
    raw = re.fullmatch(r"cron\(([\d*, /-]+)\)", repeat)
    if raw and len(raw[1].split()) == 5:
        return " ".join(raw[1].split())
    match = re.fullmatch(r"(daily|weekly|monthly)\(([a-z0-9]*)@([01]\d|2[0-3]):([0-5]\d)\)", repeat)
    if not match:
        return None
    kind, day, hour, minute = match.groups()
    days = "sun mon tue wed thu fri sat".split()
    prefix = f"{int(minute)} {int(hour)} "
    if kind == "daily" and not day:
        return prefix + "* * *"
    if kind == "weekly" and day in days:
        return prefix + f"* * {days.index(day)}"
    if kind == "monthly" and day.isdigit() and 1 <= int(day) <= 31:
        return prefix + f"{int(day)} * *"
    return None


def registry(directory):
    todo = directory / "TODO.md"
    if not todo.is_file() or todo.is_symlink():
        return {}
    rows = subprocess.run(["bash", str(SCRIPTS / "opencode-desktop-routines.sh"), str(todo)],
                          cwd=SCRIPTS, capture_output=True, text=True, timeout=30, check=False)
    if rows.returncode:
        raise ValueError("Pulse registry unavailable or rejected")
    result = {}
    for line in rows.stdout.splitlines():
        rid, repeat, timezone = line.split("\t")
        if rid in result or not re.fullmatch(r"r[A-Za-z0-9_-]+", rid):
            raise ValueError("Invalid or ambiguous routine ID")
        result[rid] = (repeat, timezone)
    return result


def receipt(rid):
    state = (read_regular_json(WORK / "routine-state.json") or {}).get(rid, {})
    return {key: state.get(key) for key in ("last_attempt", "last_status", "last_run")}


def plan(directory, rid, schedule, jobs):
    repeat, tz = schedule
    trigger = {"type": "cron", "cron": cron(repeat)}
    if tz:
        trigger["tz"] = tz
    # No run target, instruction, or agent prompt from a repository enters an Automation.
    command = shlex.join(["aidevops", "opencode-desktop", "companion", "receipt", str(directory), rid])
    action = {"type": "shell", "command": command}
    name = f"Pulse receipt · {rid}"
    matches = [job for job in jobs if job.get("directory") == str(directory)
               and (job.get("name") == name or job.get("action") == action)]
    job = matches[0] if matches else {}
    status = "available"
    if not trigger["cron"]:
        status = "unsupported"
    elif len(matches) > 1 or (matches and (job.get("action") != action or job.get("name") != name)):
        status = "conflict"
    elif matches and job.get("status") not in ("active", "paused"):
        status = "done"
    elif matches:
        status = job["status"] if job["trigger"] == trigger else "drift"
    return ({"id": rid, "repeat": repeat, "timezone": tz, "mirror": status,
             "next": job.get("nextDueAt"), **receipt(rid)}, job,
            {"name": name, "action": action, "trigger": trigger})


def reconcile(args, directory, schedules, api):
    jobs = api("GET", BASE)
    if args.action == "routines":
        return [plan(directory, rid, schedule, jobs)[0] for rid, schedule in schedules.items()]
    row, existing, payload = plan(directory, args.routine, schedules[args.routine], jobs)
    if not args.apply:
        return row
    if row["mirror"] in ("unsupported", "conflict", "done"):
        raise ValueError("Mirror conflict or unsupported schedule")
    if not existing:
        if args.action != "sync":
            raise ValueError("No mirror to change")
        if not re.fullmatch(r"ses_[a-zA-Z0-9_-]+", args.session or ""):
            raise ValueError("New receipts require --session from an open local session")
        session = api("GET", "/api/session/" + args.session)
        if session["location"]["directory"] != str(directory):
            raise ValueError("Session does not belong to this directory")
        result = api("POST", BASE, {**payload, "sessionID": args.session, "timeout": "1 minute"})
    else:
        if not re.fullmatch(r"aut_[a-zA-Z0-9_-]+", existing["id"]):
            raise ValueError("Invalid Automation ID")
        path = BASE + "/" + existing["id"]
        if args.action == "sync" and row["mirror"] == "drift":
            result = api("PATCH", path, {"trigger": payload["trigger"]})
        elif (args.action, existing["status"]) in (("pause", "active"), ("resume", "paused")):
            result = api("POST", path + "/" + args.action, {})
        else:
            return row
    return {"id": args.routine, "mirror": result["status"]}


def dispatch(args, entries, api):
    directory = Path(args.directory).resolve()
    entry = next((e for path, e in entries if path == directory), None)
    if not entry or not entry.get("pulse") or entry.get("maintenance") is False:
        raise ValueError("Select a registered, Pulse-enabled project")
    schedules = registry(directory)
    if args.action != "routines" and args.routine not in schedules:
        raise ValueError("Not an enabled Pulse routine")
    if args.action == "receipt":
        return receipt(args.routine)
    if args.action == "run":
        if not args.apply:
            return {"preview": args.routine, "schedule": schedules[args.routine]}
        result = subprocess.run(["bash", str(SCRIPTS / "pulse-routine-run-now.sh"),
                                 "--repo", entry["slug"], "--routine", args.routine],
                                cwd=SCRIPTS, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                                timeout=30, check=False)
        if result.returncode:
            raise ValueError("Pulse refused or could not start the routine; check its approval and lock")
        return {"started": args.routine}
    if not getattr(args, "apply", False):
        return reconcile(args, directory, schedules, api)
    WORK.mkdir(parents=True, exist_ok=True, mode=0o700)
    with (WORK / "desktop-automation.lock").open("a", encoding="utf-8") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        return reconcile(args, directory, schedules, api)
