#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Antigravity lifecycle hook bridge onto the shared aidevops session bus."""

from __future__ import annotations

import os
import time
from typing import Any

from _antigravity_session_bus_inbox import (
    claim_continuation_messages,
    claim_pending,
    frame_message,
    notify_idle_subscribers,
)
from _antigravity_session_bus_io import (
    BUS_VERSION,
    bus_disabled,
    bus_root,
    derive_handle,
    git_facts,
    parse_refs,
    process_start_token,
    read_json,
    session_id_for,
    write_json_atomic,
)

_METADATA_TTL_SECONDS = 30


def _event_cwd(event: dict[str, Any]) -> str:
    cwd = event.get("cwd")
    if isinstance(cwd, str) and cwd and os.path.isdir(cwd):
        return cwd
    workspaces = event.get("workspacePaths")
    if isinstance(workspaces, list) and workspaces:
        first = workspaces[0]
        if isinstance(first, str) and first and os.path.isdir(first):
            return first
    return os.getcwd()


def _first_line(raw: Any, width: int) -> str:
    text = str(raw or "").strip()
    return text.splitlines()[0].strip()[:width] if text else ""


def _detect_runtime(event: dict[str, Any]) -> str:
    """Distinguish Antigravity App vs CLI vs IDE from transcriptPath or environment."""
    transcript = str(event.get("transcriptPath") or "").replace("\\", "/").lower()
    if "/antigravity-cli/" in transcript:
        return "antigravity-cli"
    if "/antigravity-ide/" in transcript:
        return "antigravity-ide"
    if "/antigravity/" in transcript:
        return "antigravity-app"
    if os.environ.get("ANTIGRAVITY_AGENTAPI_EXE") or os.environ.get("ANTIGRAVITY_LS_ADDRESS"):
        return "antigravity-app"
    return "antigravity-cli"


def _resolve_metadata(
    existing: dict[str, Any] | None,
    cwd: str,
    pid: int,
    now_epoch: int,
) -> tuple[str, str, str, str]:
    reuse_git = (
        isinstance(existing, dict)
        and existing.get("directory") == cwd
        and now_epoch - int(existing.get("updated_epoch") or 0) < _METADATA_TTL_SECONDS
    )
    if reuse_git and existing is not None:
        repo = str(existing.get("repo") or "")
        branch = str(existing.get("branch") or "")
        worktree = str(existing.get("worktree") or "")
    else:
        repo, branch, worktree = git_facts(cwd)

    if isinstance(existing, dict) and existing.get("pid") == pid and existing.get("start_token"):
        token = str(existing["start_token"])
    else:
        token = process_start_token(pid)
    return repo, branch, worktree, token


def publish_presence(event: dict[str, Any], status: str) -> dict[str, Any] | None:
    """Upsert this Antigravity session's presence record on the shared session bus."""
    if bus_disabled():
        return None
    session_id = session_id_for(event.get("conversationId"))
    if not session_id:
        return None

    root = bus_root()
    presence_file = root / "presence" / f"{session_id}.json"
    existing = read_json(presence_file)
    cwd = _event_cwd(event)
    pid = os.getppid()
    now_epoch = int(time.time())

    repo, branch, worktree, token = _resolve_metadata(existing, cwd, pid, now_epoch)
    last_input = _first_line(event.get("lastUserInput"), 120)
    prev_title = str((existing or {}).get("title") or "")
    # SessionStart often precedes the first input. Do not pin the placeholder
    # forever, or replace a meaningful first title on every subsequent turn.
    placeholder = f"Antigravity {session_id[-6:]}"
    title = (prev_title if prev_title and prev_title != placeholder else last_input or placeholder)[:200]
    issue, pr = parse_refs(f"{title} {branch}")
    handle = derive_handle(repo, worktree or cwd, session_id, issue, pr)

    record: dict[str, Any] = {
        "v": BUS_VERSION,
        "session_id": session_id,
        "title": title,
        "pid": pid,
        "start_token": token,
        "kind": "antigravity",
        "runtime": _detect_runtime(event),
        "messageable": True,
        "repo": repo,
        "worktree": worktree,
        "branch": branch,
        "directory": cwd,
        "issue": issue,
        "pr": pr,
        "status": status,
        "current_task": last_input[:120],
        "last_activity_epoch": now_epoch,
        "handle": handle,
        "updated_epoch": now_epoch,
    }
    write_json_atomic(presence_file, record)
    return record


def on_session_start(event: dict[str, Any]) -> tuple[dict[str, Any] | None, list[str]]:
    """Register Antigravity presence at SessionStart and drain any offline queued messages."""
    record = publish_presence(event, "busy")
    if record is None:
        return None, []
    claimed = claim_pending(bus_root(), str(record["session_id"]))
    return record, [frame_message(msg) for msg in claimed]


def on_pre_invocation(event: dict[str, Any]) -> dict[str, Any]:
    """Refresh busy presence and inject any pending session-bus messages before model runs."""
    record = publish_presence(event, "busy")
    if record is None:
        return {}
    claimed = claim_pending(bus_root(), str(record["session_id"]))
    if not claimed:
        return {}
    body = "\n\n".join(frame_message(msg) for msg in claimed)
    return {"injectSteps": [{"systemMessage": {"systemMessage": body}}]}


def on_stop(event: dict[str, Any]) -> dict[str, Any]:
    """Continue once for unread asks arriving mid-turn; otherwise mark idle and notify."""
    if bus_disabled():
        return {"decision": "stop"}
    session_id = session_id_for(event.get("conversationId"))
    if not session_id:
        return {"decision": "stop"}

    root = bus_root()
    can_continue = (
        event.get("terminationReason") == "NO_TOOL_CALL"
        and event.get("continuationActive") is not True
    )
    if can_continue:
        urgent = claim_continuation_messages(root, session_id)
        if urgent:
            publish_presence(event, "busy")
            reason = "\n\n".join(frame_message(msg) for msg in urgent)
            return {"decision": "continue", "reason": reason}

    record = publish_presence(event, "idle")
    if record is not None:
        notify_idle_subscribers(root, record)
    return {"decision": "stop"}
