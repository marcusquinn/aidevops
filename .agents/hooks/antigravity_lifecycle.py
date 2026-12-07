#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Adapt Antigravity lifecycle hooks to aidevops's shared safety policies.

Antigravity sends camelCase JSON on stdin and reads JSON on stdout. Policy
decisions stay in the shared helpers (command policy, canonical-write policy,
secret-read guard, continuation stop hook); this adapter only translates.

Optional argv[1] names the event (the installed hooks.json passes it) so a
payload that cannot be parsed still fails closed for PreToolUse.

Standard library only; Python 3.9+.
"""

import json
import os
from pathlib import Path
import sys

import git_safety_guard as guard
import secret_file_read_guard as secret_guard

TRUTHY = {"1", "true", "yes"}
WRITE_TOOLS = {"edit_file", "write_file"}
SUBAGENT_TOOLS = {"invoke_subagent", "swarm"}
PATH_KEYS = ("Path", "path", "file_path", "TargetFile")
UNMANAGED_WORKSPACES = {"branch", "share"}
BRAIN_DIR = Path.home() / ".gemini" / "antigravity" / "brain"

MARKETPLACE_REASON = (
    "search_marketplace is disabled by aidevops: start with "
    "~/.aidevops/agents/aidevops/recommendations.md and reference/domain-index.md. "
    "Set AIDEVOPS_ALLOW_AGY_MARKETPLACE=1 to allow it."
)
SCHEDULE_REASON = (
    "Recurring jobs use aidevops /routine (launchd/systemd/cron, sh.aidevops.* labels), "
    "not Antigravity schedule. Set AIDEVOPS_ALLOW_AGY_SCHEDULE=1 to allow it."
)
WORKSPACE_REASON = (
    "Workspace 'branch' and 'share' create unmanaged clones that are deleted on kill. "
    "Use Workspace 'inherit' or an aidevops linked worktree under AIDEVOPS_WORKTREE_BASE_DIR."
)
BRAIN_REASON = (
    "Durable plans and notes belong in the repo (TODO.md, todo/, todo/research/); scratch "
    "files belong in ~/.aidevops/.agent-workspace/tmp, not in Antigravity's brain directory. "
    "Set AIDEVOPS_ALLOW_AGY_ARTIFACTS=1 to allow it."
)


def _flag(name):
    """Return True when an opt-in environment variable is truthy."""
    return os.environ.get(name, "").lower() in TRUTHY


def _allow():
    return {"decision": "allow"}


def _deny(reason):
    return {"decision": "deny", "reason": reason}


def _from_claude(result):
    """Translate a shared-helper Claude deny payload; None means allow."""
    if not result:
        return _allow()
    output = result.get("hookSpecificOutput") if isinstance(result, dict) else None
    reason = output.get("permissionDecisionReason") if isinstance(output, dict) else None
    return _deny(str(reason or "BLOCKED by aidevops shared policy"))


def _is_worker():
    return guard._is_worker_context()


def _resolve(path, cwd):
    """Return an absolute normalised path, or None for a missing/invalid value."""
    if not isinstance(path, str) or not path.strip():
        return None
    expanded = os.path.expanduser(path)
    if not os.path.isabs(expanded):
        expanded = os.path.join(cwd or os.getcwd(), expanded)
    return os.path.normpath(expanded)


def _path_arg(args):
    for key in PATH_KEYS:
        if isinstance(args.get(key), str) and args[key].strip():
            return args[key]
    return None


def _under(path, root):
    """True when path equals or sits below root (compared lexically and by realpath)."""
    for candidate, base in ((path, root), (os.path.realpath(path), os.path.realpath(root))):
        if candidate == base or candidate.startswith(base.rstrip(os.sep) + os.sep):
            return True
    return False


def _brain_roots(event):
    roots = [str(BRAIN_DIR)]
    if os.environ.get("ANTIGRAVITY_BRAIN_DIR"):
        roots.append(os.environ["ANTIGRAVITY_BRAIN_DIR"])
    artifacts = event.get("artifactDirectoryPath")
    if isinstance(artifacts, str) and os.path.isabs(artifacts):
        roots.append(artifacts)
    return [os.path.normpath(root) for root in roots]


def _is_brain_write(path, event):
    """True for a write into Antigravity's brain/artifact directories."""
    return any(_under(path, root) for root in _brain_roots(event))


def check_command(args):
    """Delegate run_command to the shared command policy (#aidevops:trust-boundary)."""
    command = args.get("CommandLine")
    if not isinstance(command, str) or not command.strip():
        return _deny("BLOCKED: Antigravity run_command payload is missing CommandLine")
    return _from_claude(guard._check_command_policy(command))


def check_write(event, args, cwd):
    """Delegate edit_file/write_file to the canonical-write policy (#aidevops:trust-boundary)."""
    path = _resolve(_path_arg(args), cwd)
    if path is None:
        return _deny("BLOCKED: Antigravity file-write payload is missing Path")
    if ".system_generated" in Path(path).parts:
        return _allow()  # Antigravity-owned generated output, not durable work
    if _is_brain_write(path, event):
        return _allow() if _flag("AIDEVOPS_ALLOW_AGY_ARTIFACTS") else _deny(BRAIN_REASON)
    return _from_claude(guard._check_canonical_write(path, None, ""))


def check_read(args, cwd):
    """Apply the shared secret-file read guard (#aidevops:trust-boundary)."""
    path = _resolve(_path_arg(args), cwd)
    if path is None:
        return _allow()
    reason = secret_guard.secret_read_block_reason(path)
    if not reason:
        return _allow()
    return _from_claude(secret_guard.deny(path, reason))


def check_subagent(args):
    """Deny unmanaged clone workspaces for invoke_subagent and swarm."""
    for key in ("Workspace", "workspace"):
        value = args.get(key)
        if isinstance(value, str) and value.strip().lower() in UNMANAGED_WORKSPACES:
            return _deny(WORKSPACE_REASON)
    return _allow()


def check_tool(event, cwd):
    """Route one PreToolUse event; malformed write/command payloads fail closed."""
    call = event.get("toolCall")
    if not isinstance(call, dict) or not isinstance(call.get("name"), str):
        return _deny("BLOCKED: Antigravity PreToolUse payload is missing toolCall")
    name = guard._normalise_tool_name(call["name"])
    args = call.get("args")
    if args is None:
        args = {}
    if not isinstance(args, dict):
        return _deny("BLOCKED: Antigravity toolCall args are not an object")
    if name == "run_command":
        return check_command(args)
    if name in WRITE_TOOLS:
        return check_write(event, args, cwd)
    if name == "read_file":
        return check_read(args, cwd)
    if name == "search_marketplace":
        return _allow() if _flag("AIDEVOPS_ALLOW_AGY_MARKETPLACE") else _deny(MARKETPLACE_REASON)
    if name == "schedule":
        return _check_schedule()
    if name in SUBAGENT_TOOLS:
        return check_subagent(args)
    return _allow()


def _check_schedule():
    if _flag("AIDEVOPS_ALLOW_AGY_SCHEDULE"):
        return _allow()
    if _is_worker():
        return _deny(SCHEDULE_REASON)
    return {"decision": "ask", "reason": SCHEDULE_REASON}


def _workspaces(event, cwd):
    paths = event.get("workspacePaths")
    found = [p for p in paths if isinstance(p, str) and p] if isinstance(paths, list) else []
    return found or ([cwd] if cwd else [])


def session_start(event, cwd):
    """Point at the deployed framework unless the workspace already loads it."""
    for workspace in _workspaces(event, cwd):
        if (Path(workspace) / ".agents" / "AGENTS.md").is_file():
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
    if _flag("AIDEVOPS_STOP_HOOK_DISABLE") or _is_worker():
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
    name = event.get("hookEventName") or hint
    if name == "PreToolUse":
        return check_tool(event, cwd)
    if name == "SessionStart":
        return session_start(event, cwd)
    if name == "Stop":
        return stop(event, cwd)
    return {}


def _enter(event):
    """Change into the event directory so shared helpers see the right checkout."""
    paths = event.get("workspacePaths")
    candidates = [event.get("cwd")] + (paths if isinstance(paths, list) else [])
    for candidate in candidates:
        if isinstance(candidate, str) and os.path.isdir(candidate):
            os.chdir(candidate)
            return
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
        result = _deny("BLOCKED: Antigravity lifecycle payload could not be validated") if pre_tool else {}
    print(json.dumps(result))
    return 0


if __name__ == "__main__":
    sys.exit(main())
