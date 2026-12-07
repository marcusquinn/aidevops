#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Adapt Antigravity lifecycle hooks to aidevops's shared safety policies.

Antigravity sends camelCase JSON on stdin and reads JSON on stdout. Policy
decisions stay in the shared helpers (command policy, canonical-write policy,
secret-read guard, continuation stop hook); ``antigravity_policy`` applies them
per tool and this adapter routes events.

Optional argv[1] names the event (the installed hooks.json passes it) so a
payload that cannot be parsed still fails closed for PreToolUse.

Standard library only; Python 3.9+.
"""

import json
import os
from pathlib import Path
import sys

import antigravity_policy as policy
from antigravity_policy import allow, deny, flag, guard, secret_guard  # noqa: F401 (re-exported for callers)


def _tool_handlers(event, args, cwd):
    """Map each guarded Antigravity tool name to its policy check."""
    return {
        "run_command": lambda: policy.check_command(args),
        "edit_file": lambda: policy.check_write(event, args, cwd),
        "write_file": lambda: policy.check_write(event, args, cwd),
        "read_file": lambda: policy.check_read(args, cwd),
        "search_marketplace": policy.check_marketplace,
        "schedule": policy.check_schedule,
        "invoke_subagent": lambda: policy.check_subagent(args),
        "swarm": lambda: policy.check_subagent(args),
    }


def check_tool(event, cwd):
    """Route one PreToolUse event; malformed write/command payloads fail closed."""
    call = event.get("toolCall")
    if not isinstance(call, dict) or not isinstance(call.get("name"), str):
        return deny("BLOCKED: Antigravity PreToolUse payload is missing toolCall")
    args = {} if call.get("args") is None else call["args"]
    if not isinstance(args, dict):
        return deny("BLOCKED: Antigravity toolCall args are not an object")
    handler = _tool_handlers(event, args, cwd).get(guard._normalise_tool_name(call["name"]))
    return handler() if handler else allow()


def _workspaces(event, cwd):
    paths = event.get("workspacePaths")
    found = [p for p in paths if isinstance(p, str) and p] if isinstance(paths, list) else []
    return found or ([cwd] if cwd else [])


def session_start(event, cwd):
    """Point at the deployed framework unless the workspace already loads it."""
    if any((Path(workspace) / ".agents" / "AGENTS.md").is_file() for workspace in _workspaces(event, cwd)):
        return {}
    agents = Path(__file__).resolve().parent.parent
    message = (
        f"aidevops is active. Read {agents / 'AGENTS.md'} and {agents / 'build-plus.md'}. "
        f"Antigravity runtime notes: {agents / 'tools/ai-assistants/antigravity.md'}. "
        "Work in linked worktrees, keep durable work in the repo, and resume the current "
        "task after compaction."
    )
    return {"injectSteps": [{"systemMessage": {"systemMessage": message}}]}


def stop(event, cwd):
    """Bridge to the shared continuation hook; every uncertainty allows the stop."""
    if event.get("continuationActive") is True or event.get("error"):
        return {}
    if flag("AIDEVOPS_STOP_HOOK_DISABLE") or policy.is_worker():
        return {}
    try:
        import session_continuation_stop as continuation
        reason = continuation.decide({
            "session_id": str(event.get("conversationId") or ""),
            "transcript_path": event.get("transcriptPath"),
            "cwd": cwd,
            "stop_hook_active": False,
        })
    except Exception:  # noqa: BLE001 - unknown transcript formats must never trap a session
        return {}
    return {"decision": "continue", "reason": reason} if reason else {}


def handle(event, hint=""):
    """Return the Antigravity hook output for one parsed event."""
    cwd = event.get("cwd") if isinstance(event.get("cwd"), str) else ""
    handlers = {"PreToolUse": check_tool, "SessionStart": session_start, "Stop": stop}
    handler = handlers.get(event.get("hookEventName") or hint)
    return handler(event, cwd) if handler else {}


def _enter(event):
    """Change into the event directory so shared helpers see the right checkout."""
    paths = event.get("workspacePaths")
    candidates = [event.get("cwd")] + (paths if isinstance(paths, list) else [])
    for candidate in candidates:
        if isinstance(candidate, str) and os.path.isdir(candidate):
            os.chdir(candidate)
            return


def main(argv=None, stream=None):
    arguments = sys.argv[1:] if argv is None else argv
    hint = arguments[0] if arguments else ""
    raw = (stream or sys.stdin).read()
    try:
        event = json.loads(raw)
        if not isinstance(event, dict):
            raise ValueError("payload is not an object")
        _enter(event)
        result = handle(event, hint)
    except (OSError, ValueError, TypeError, AttributeError):
        pre_tool = hint == "PreToolUse" or '"PreToolUse"' in raw
        result = deny("BLOCKED: Antigravity lifecycle payload could not be validated") if pre_tool else {}
    print(json.dumps(result))
    return 0


if __name__ == "__main__":
    sys.exit(main())
