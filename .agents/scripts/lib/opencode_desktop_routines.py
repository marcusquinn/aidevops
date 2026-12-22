# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Pulse remains the only executor. Native Automations sample receipts, not commands."""

from __future__ import annotations

import fcntl
import os
import re
import shlex
import subprocess
from pathlib import Path

from .opencode_desktop_schedule import cron
from .opencode_v2_service_io import read_regular_json

SCRIPTS = Path(__file__).resolve().parent.parent
BASE = "/api/experimental/automation"
WORK = Path.home() / ".aidevops/.agent-workspace"


def registry(directory):
    todo = directory / "TODO.md"
    if not todo.is_file() or todo.is_symlink():
        return {}
    rows = subprocess.run(  # nosec B603 -- fixed installed reader; registered TODO path is a single argument
        ["/bin/bash", str(SCRIPTS / "opencode-desktop-routines.sh"), str(todo)],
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
    file = Path(os.getenv("ROUTINE_STATE_FILE") or WORK / "routine-state.json")
    state = (read_regular_json(file) or {}).get(rid, {})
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


def create_receipt(args, directory, payload, api):
    if args.action != "sync":
        raise ValueError("No mirror to change")
    if not re.fullmatch(r"ses_[a-zA-Z0-9_-]+", args.session or ""):
        raise ValueError("New receipts require --session from an open local session")
    session = api("GET", "/api/session/" + args.session)
    if session["location"]["directory"] != str(directory):
        raise ValueError("Session does not belong to this directory")
    return api("POST", BASE, {**payload, "sessionID": args.session, "timeout": "1 minute"})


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
        result = create_receipt(args, directory, payload, api)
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


def manual_run(slug, rid):
    if not re.fullmatch(r"[\w.-]+/[\w.-]+", slug):
        raise ValueError("Expected a registered owner/repository")
    before = receipt(rid)
    result = subprocess.run(  # nosec B603 -- fixed guarded helper, validated slug and enabled registry ID
        ["/bin/bash", str(SCRIPTS / "pulse-routine-run-now.sh"), "--repo", slug, "--routine", rid],
        cwd=SCRIPTS, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=3600, check=False)
    if result.returncode:
        raise ValueError("Pulse refused or could not start the routine; check its approval and lock")
    after = receipt(rid)
    status = after.get("last_status") if after != before else None
    return {"id": rid, "outcome": status or "Request accepted; check Pulse for the result."}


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
        return manual_run(entry["slug"], args.routine)
    if not getattr(args, "apply", False):
        return reconcile(args, directory, schedules, api)
    WORK.mkdir(parents=True, exist_ok=True, mode=0o700)
    with (WORK / "desktop-automation.lock").open("a", encoding="utf-8") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        return reconcile(args, directory, schedules, api)
