# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Registered-routine background handoff watches, milestones, and bounded launch (GH#42186)."""

from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
from typing import Any

from buzz_handoff_store import (
    DEFAULT_TTL_DAYS,
    load_outbox,
    load_watches,
    prune_records,
    save_outbox,
    save_watches,
    state_dir,
    validate_key,
    validate_repo,
)

ROUTINE_ID_RE = re.compile(r"^r(?:[A-Za-z0-9][A-Za-z0-9_-]*|-[A-Za-z0-9][A-Za-z0-9_-]*)$")
RUN_ID_RE = re.compile(r"^[A-Za-z0-9_.:-]{4,120}$")
RECEIPT_PATH_RE = re.compile(r"^[~A-Za-z0-9_./-]{1,300}$")
ROUTINE_EVENTS = frozenset({"routine_started", "routine_completed", "routine_failed"})
TERMINAL_ROUTINE_EVENTS = frozenset({"routine_completed", "routine_failed"})
ALLOWED_ROUTINE_STATUSES = frozenset({"running", "success", "failure", "deferred"})
SCRIPT_DIR = Path(__file__).resolve().parent


def validate_routine_id(routine_id: str) -> str:
    if not ROUTINE_ID_RE.fullmatch(routine_id):
        raise ValueError(f"invalid routine id: {routine_id!r}")
    return routine_id


def validate_run_id(run_id: str) -> str:
    if not RUN_ID_RE.fullmatch(run_id):
        raise ValueError(f"invalid run id: {run_id!r}")
    return run_id


def validate_receipt_path(path: str) -> str:
    if not path:
        return ""
    if ".." in path.split("/") or not RECEIPT_PATH_RE.fullmatch(path):
        raise ValueError("invalid receipt path")
    return path


def _build_routine_milestone(
    watch: dict[str, Any], spec: dict[str, Any], milestone_id: str
) -> dict[str, Any]:
    event = spec["event"]
    now = spec["now"]
    return {
        "schema_version": 1,
        "kind": "routine",
        "id": milestone_id,
        "repo": watch["repo"],
        "routine_id": watch["routine_id"],
        "run_id": watch["run_id"],
        "agent_key": watch["agent_key"],
        "conversation_key": watch["conversation_key"],
        "event": event,
        "status": spec["status"],
        "exit_code": int(spec["exit_code"]),
        "duration_sec": max(0, int(spec["duration_sec"])),
        "receipt_path": spec["receipt_path"],
        "notify_owner": event == "routine_failed",
        "ts": now,
        "expires_at": int(watch.get("expires_at") or (now + DEFAULT_TTL_DAYS * 86400)),
    }


def _matches_routine_watch(watch: dict[str, Any], spec: dict[str, Any]) -> bool:
    if watch.get("kind") != "routine":
        return False
    if watch.get("routine_id") != spec["routine_id"]:
        return False
    if spec.get("repo") and watch.get("repo") != spec["repo"]:
        return False
    return not spec.get("run_id") or watch.get("run_id") == spec["run_id"]


def bind_routine_watch(spec: dict[str, Any]) -> dict[str, Any]:
    repo = validate_repo(spec["repo"])
    routine_id = validate_routine_id(spec["routine_id"])
    run_id = validate_run_id(spec["run_id"])
    agent_key = validate_key(spec["agent_key"], "agent_key")
    conversation_key = validate_key(spec["conversation_key"], "conversation_key")
    channel = validate_key(spec["channel"], "channel") if spec.get("channel") else ""
    root = validate_key(spec["root"], "root") if spec.get("root") else ""
    ttl_days = max(1, min(int(spec.get("ttl_days") or DEFAULT_TTL_DAYS), 30))
    now = int(spec["now"])

    watches_path = state_dir() / "watches.json"
    watches, _ = prune_records(load_watches(watches_path), now)
    binding_id = hashlib.sha256(
        f"routine|{agent_key}|{conversation_key}|{repo}|{routine_id}|{run_id}".encode("utf-8")
    ).hexdigest()[:16]
    record: dict[str, Any] = {
        "schema_version": 1,
        "kind": "routine",
        "id": binding_id,
        "repo": repo,
        "routine_id": routine_id,
        "run_id": run_id,
        "agent_key": agent_key,
        "conversation_key": conversation_key,
        "channel": channel,
        "root": root,
        "created_at": now,
        "expires_at": now + ttl_days * 86400,
        "closed": False,
        "last_status": "running",
    }
    watches = [row for row in watches if row.get("id") != binding_id]
    watches.append(record)
    save_watches(watches_path, watches)
    emit_routine_milestone(
        {
            "repo": repo,
            "routine_id": routine_id,
            "run_id": run_id,
            "event": "routine_started",
            "status": "running",
            "exit_code": 0,
            "duration_sec": 0,
            "receipt_path": "",
            "now": now,
        }
    )
    return record


def emit_routine_milestone(spec: dict[str, Any]) -> int:
    event = str(spec.get("event") or "")
    status = str(spec.get("status") or "")
    if event not in ROUTINE_EVENTS:
        raise ValueError(f"unsupported routine milestone event: {event!r}")
    if status not in ALLOWED_ROUTINE_STATUSES:
        raise ValueError(f"unsupported routine status: {status!r}")
    normalized = {
        "repo": validate_repo(spec["repo"]) if spec.get("repo") else "",
        "routine_id": validate_routine_id(spec["routine_id"]),
        "run_id": validate_run_id(spec["run_id"]) if spec.get("run_id") else "",
        "event": event,
        "status": status,
        "exit_code": int(spec.get("exit_code") or 0),
        "duration_sec": max(0, int(spec.get("duration_sec") or 0)),
        "receipt_path": validate_receipt_path(str(spec.get("receipt_path") or "")),
        "now": int(spec["now"]),
    }

    root = state_dir()
    watches_path = root / "watches.json"
    outbox_path = root / "outbox.jsonl"
    watches, _ = prune_records(load_watches(watches_path), normalized["now"])
    outbox = load_outbox(outbox_path)
    seen_ids = {str(row.get("id") or "") for row in outbox}

    emitted = 0
    for watch in watches:
        if not _matches_routine_watch(watch, normalized):
            continue
        digest_input = (
            f"routine|{watch['agent_key']}|{watch['conversation_key']}|{watch['repo']}|"
            f"{watch['routine_id']}|{watch['run_id']}|{event}|{status}|"
            f"{normalized['exit_code']}|{normalized['receipt_path']}"
        )
        milestone_id = hashlib.sha256(digest_input.encode("utf-8")).hexdigest()[:16]
        if milestone_id not in seen_ids:
            outbox.append(_build_routine_milestone(watch, normalized, milestone_id))
            seen_ids.add(milestone_id)
            emitted += 1
        watch["last_status"] = status
        if event in TERMINAL_ROUTINE_EVENTS:
            watch["closed"] = True

    save_watches(watches_path, watches)
    if emitted > 0:
        save_outbox(outbox_path, outbox)
    return emitted


def run_registered_routine(spec: dict[str, Any]) -> tuple[int, dict[str, Any]]:
    repo = validate_repo(spec["repo"])
    routine_id = validate_routine_id(spec["routine_id"])
    agent_key = validate_key(spec["agent_key"], "agent_key")
    conversation_key = validate_key(spec["conversation_key"], "conversation_key")
    channel = validate_key(spec["channel"], "channel") if spec.get("channel") else ""
    root = validate_key(spec["root"], "root") if spec.get("root") else ""
    ttl_days = max(1, min(int(spec.get("ttl_days") or DEFAULT_TTL_DAYS), 30))
    now = int(spec["now"])
    run_id = validate_run_id(spec.get("run_id") or f"{routine_id}-{now}-{os.getpid()}")

    runner = SCRIPT_DIR / "pulse-routine-run-now.sh"
    if not runner.is_file():
        return 1, {"ok": False, "error": "routine manual runner not installed"}

    cmd = [
        "bash",
        str(runner),
        "--repo",
        repo,
        "--routine",
        routine_id,
        "--run-id",
        run_id,
        "--agent-key",
        agent_key,
        "--conversation-key",
        conversation_key,
        "--ttl-days",
        str(ttl_days),
        "--now",
        str(now),
    ]
    if channel:
        cmd.extend(["--channel", channel])
    if root:
        cmd.extend(["--root", root])

    proc = subprocess.run(  # nosec B603 -- fixed in-tree bash runner
        cmd,
        capture_output=True,
        text=True,
        timeout=30.0,
        check=False,
    )
    if proc.returncode != 0:
        detail = proc.stderr.strip() or proc.stdout.strip() or f"exit {proc.returncode}"
        return proc.returncode, {"ok": False, "repo": repo, "routine_id": routine_id, "error": detail}
    return 0, {
        "ok": True,
        "repo": repo,
        "routine_id": routine_id,
        "run_id": run_id,
        "status": "started",
    }
