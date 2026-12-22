#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Adapt Antigravity / agy lifecycle hooks to aidevops's shared safety policies."""

from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import sys
from typing import Any

import _antigravity_session_bus as session_bus
from antigravity_title import session_start_message
import git_safety_guard as guard
import secret_file_read_guard as secret_guard

_DIRECT_FILE_TOOLS = frozenset({
    "edit_file",
    "write_file",
    "replace_file_content",
    "multi_replace_file_content",
    "write_to_file",
})
_PATH_ARG_KEYS = ("Path", "TargetFile", "AbsolutePath", "SearchPath", "SearchDirectory", "DirectoryPath", "path", "file_path", "filePath", "directory")
_READ_INSPECTION_TOOLS = frozenset({"read_file", "view_file", "grep_search", "find_by_name", "list_dir"})
_UNMANAGED_WORKSPACES = frozenset({"branch", "share"})
_TRUTHY = frozenset({"1", "true", "yes"})


def _session_start_output(event: dict[str, Any]) -> dict[str, Any]:
    """Inject bounded aidevops pointers and session-bus identity at SessionStart."""
    agents = Path(__file__).resolve().parent.parent
    record: dict[str, Any] | None = None
    framed_inbox: list[str] = []
    try:
        record, framed_inbox = session_bus.on_session_start(event)
    except Exception:  # noqa: BLE001 -- session-bus registration must fail open.
        record, framed_inbox = None, []

    message = (
        f"aidevops plugin active. Framework rules: {agents / 'AGENTS.md'}. "
        f"Default workflow: {agents / 'build-plus.md'}. "
        f"Experience-based tool/service recommendations: {agents / 'aidevops/recommendations.md'}. "
        f"Antigravity guide: {agents / 'tools/ai-assistants/antigravity.md'}. "
        "Keep canonical repositories read-only; make edits in a linked worktree."
    )
    steps = [{"systemMessage": session_start_message(message, record)}]
    if framed_inbox:
        steps.append({"systemMessage": {"systemMessage": "\n\n".join(framed_inbox)}})
    return {"injectSteps": steps}


def _pre_invocation_output(event: dict[str, Any]) -> dict[str, Any]:
    try:
        return session_bus.on_pre_invocation(event)
    except Exception:  # noqa: BLE001 -- bus delivery fails open on non-tool hooks.
        return {}


def _stop_output(event: dict[str, Any]) -> dict[str, Any]:
    try:
        return session_bus.on_stop(event)
    except Exception:  # noqa: BLE001 -- bus stop hook fails open.
        return {"decision": "stop"}


def _allow() -> dict[str, str]:
    """Return Antigravity's required PreToolUse allow response."""
    return {"decision": "allow"}


def _translate_guard_result(result: dict[str, Any] | None) -> dict[str, Any]:
    """Translate a git_safety_guard result to Antigravity's PreToolUse contract."""
    if not isinstance(result, dict):
        return _allow()
    hook_out = result.get("hookSpecificOutput")
    if isinstance(hook_out, dict) and hook_out.get("permissionDecision") == "deny":
        reason = str(hook_out.get("permissionDecisionReason") or "Blocked by aidevops safety policy")
        return {"decision": "deny", "reason": reason}
    # Antigravity PreToolUse requires an explicit decision; omit/empty `{}` is treated as deny.
    return _allow()


def _extract_target_path(args: dict[str, Any]) -> str:
    """Return the first non-empty string path argument from a file-tool call."""
    for key in _PATH_ARG_KEYS:
        value = args.get(key)
        if isinstance(value, str) and value.strip():
            return value
    return ""


def _check_run_command(args: dict[str, Any], event: dict[str, Any]) -> dict[str, Any]:
    """Validate an Antigravity run_command payload via command policy and owner admission."""
    command = args.get("CommandLine") or args.get("command")
    if not isinstance(command, str) or not command.strip():
        return {"decision": "deny", "reason": "Antigravity run_command payload is missing CommandLine"}
    policy_result = _translate_guard_result(guard._check_command_policy(command))
    if policy_result.get("decision") == "deny":
        return policy_result
    session_id = str(event.get("conversationId") or "")
    return _translate_guard_result(guard._check_session_owner([], session_id, command))


def _check_file_write(tool_name: str, args: dict[str, Any], event: dict[str, Any]) -> dict[str, Any]:
    """Validate an Antigravity direct file-write payload via canonical-write policy."""
    target_path = _extract_target_path(args)
    if not target_path:
        return {"decision": "deny", "reason": f"Antigravity {tool_name} payload is missing target path"}
    session_id = str(event.get("conversationId") or "")
    return _translate_guard_result(guard._check_canonical_write(target_path, session_id=session_id))


def _extract_read_targets(tool_name: str, args: dict[str, Any]) -> list[str]:
    """Return all path-like arguments from a read/search tool call."""
    extra_keys = ("Includes", "Pattern") if tool_name == "find_by_name" else ("Includes",)
    raw_values = [args.get(key) for key in (*_PATH_ARG_KEYS, *extra_keys)]
    items = [item for val in raw_values for item in (val if isinstance(val, list) else [val])]
    return [item for item in items if isinstance(item, str) and item.strip()]


def _check_file_read(tool_name: str, args: dict[str, Any]) -> dict[str, Any]:
    """Block high-risk secret/key file reads via shared secret_file_read_guard (#aidevops:trust-boundary)."""
    for target_path in _extract_read_targets(tool_name, args):
        reason = secret_guard.secret_read_block_reason(os.path.expanduser(target_path))
        if reason:
            return _translate_guard_result(secret_guard.deny(target_path, reason))
    return _allow()


def _check_subagent_workspace(args: dict[str, Any]) -> dict[str, Any]:
    """Block unmanaged branch/share subagent clones that Antigravity deletes on kill."""
    for key in ("Workspace", "workspace"):
        value = args.get(key)
        if isinstance(value, str) and value.strip().lower() in _UNMANAGED_WORKSPACES:
            return {
                "decision": "deny",
                "reason": "Use Workspace 'inherit' or an aidevops linked worktree; 'branch'/'share' clones are deleted on kill.",
            }
    return _allow()


def _check_marketplace() -> dict[str, Any]:
    """Steer away from unsolicited marketplace searches unless explicitly opted in."""
    if os.environ.get("AIDEVOPS_ALLOW_AGY_MARKETPLACE", "").strip().lower() in _TRUTHY:
        return _allow()
    return {
        "decision": "deny",
        "reason": "Start with aidevops/recommendations.md and reference/domain-index.md; set AIDEVOPS_ALLOW_AGY_MARKETPLACE=1 to search Marketplace.",
    }


def _check_pre_tool_use(event: dict[str, Any]) -> dict[str, Any]:
    """Validate Antigravity shell, file, subagent, and marketplace calls via shared policies."""
    tool_call = event.get("toolCall")
    if not isinstance(tool_call, dict):
        return _allow()
    tool_name = str(tool_call.get("name") or "").lower()
    args = tool_call.get("args") if isinstance(tool_call.get("args"), dict) else {}

    handlers = {
        "run_command": lambda: _check_run_command(args, event),
        "invoke_subagent": lambda: _check_subagent_workspace(args),
        "swarm": lambda: _check_subagent_workspace(args),
        "search_marketplace": _check_marketplace,
    }
    if tool_name in handlers:
        return handlers[tool_name]()
    if tool_name in _READ_INSPECTION_TOOLS:
        return _check_file_read(tool_name, args)
    if tool_name in _DIRECT_FILE_TOOLS:
        return _check_file_write(tool_name, args, event)
    return _allow()


def handle(event: dict[str, Any], forced_event: str = "") -> dict[str, Any]:
    """Dispatch an Antigravity lifecycle hook event, including runtimes omitting hookEventName."""
    hook_event = event.get("hookEventName") or forced_event
    if hook_event == "SessionStart":
        return _session_start_output(event)
    if hook_event == "PreInvocation":
        return _pre_invocation_output(event)
    if hook_event == "Stop":
        return _stop_output(event)
    if hook_event == "PreToolUse" or (not hook_event and isinstance(event.get("toolCall"), dict)):
        return _check_pre_tool_use(event)
    return {}


def _resolve_event_cwd(event: dict[str, Any]) -> str:
    """Return the agent working directory carried in an Antigravity hook payload."""
    cwd = event.get("cwd")
    if isinstance(cwd, str) and cwd and os.path.isdir(cwd):
        return cwd
    workspaces = event.get("workspacePaths")
    if isinstance(workspaces, list) and workspaces:
        first = workspaces[0]
        if isinstance(first, str) and first and os.path.isdir(first):
            return first
    return ""


def _parse_cli_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(add_help=False)
    parser.add_argument("--event", default="")
    known, _ = parser.parse_known_args(argv)
    return known


def main(argv: list[str] | None = None) -> int:
    cli = _parse_cli_args(argv)
    try:
        event = json.load(sys.stdin)
        if not isinstance(event, dict):
            raise TypeError("hook payload must be a JSON object")
        target_cwd = _resolve_event_cwd(event)
        if target_cwd:
            os.chdir(target_cwd)
        result = handle(event, forced_event=cli.event)
    except (OSError, ValueError, TypeError, AttributeError):
        if cli.event in ("SessionStart", "PreInvocation"):
            result = {}
        elif cli.event == "Stop":
            result = {"decision": "stop"}
        else:
            result = {"decision": "deny", "reason": "Antigravity lifecycle hook payload could not be validated"}
    print(json.dumps(result))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
