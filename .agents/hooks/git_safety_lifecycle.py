# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Runtime-parent admission adapter; policy helpers own the registry protocol."""

import hashlib
import os
import re
from pathlib import Path
import subprocess
import sys


def diagnostic_advisory(payload, session_id):
    """Return advisory-only output once across short-lived hooks in a session."""
    if not payload.get("diagnostic") or not session_id:
        return None
    marker_dir = (Path.home() / ".aidevops" / ".agent-workspace" / "tmp"
                  / "lifecycle-advisory")
    marker = marker_dir / hashlib.sha256(session_id.encode()).hexdigest()
    try:
        marker_dir.mkdir(parents=True, exist_ok=True, mode=0o700)
        with marker.open("x"):
            pass
    except OSError:
        # Existing marker or unwritable advisory state never changes admission.
        return None
    message = ("[worker-lifecycle] coverage-gap: schema-upgrade-required; "
               "lifecycle coverage is observe-only until the store is upgraded. "
               "No owner admitted or cleanup authorized. This operation is not blocked.")
    return {"systemMessage": message, "hookSpecificOutput": {
        "hookEventName": "PreToolUse", "additionalContext": message,
    }}


def check_session_owner(resolve_helper, run_helper, paths, session_id, command=""):
    """Register the runtime parent, not this short-lived hook process."""
    if sys.platform not in {"linux", "darwin"}:
        return None
    helper = resolve_helper(
        "AIDEVOPS_LIFECYCLE_SESSION_HELPER", "worker-lifecycle-session-helper.py",
    )
    reason = "helper-unavailable"
    if helper:
        # #aidevops:trust-boundary — the installed hook execs directly under
        # the runtime. A command-authored PID or session override is not used.
        arguments = ["--cwd", os.getcwd(), "--runtime-pid", str(os.getppid()),
                     "--session-id", session_id]
        for path in paths:
            arguments.extend(["--path", path])
        if command:
            arguments.extend(["--command", command])
        try:
            returncode, payload = run_helper(helper, arguments, isolate_python=True)
            # coverage-gap: valid schema-1 store, observe-only (GH#36349).
            if returncode == 0 and payload.get("status") in {
                "admitted", "coverage-gap", "excluded-unregistered", "not-applicable",
            }:
                return diagnostic_advisory(payload, session_id)
            reason = _safe_reason(payload.get("reason")) or f"helper-exit-{returncode}"
        except (OSError, subprocess.SubprocessError, ValueError, TypeError, AttributeError):
            reason = "helper-failed"
    # The helper's reason is a fixed protocol token; never host paths (GH#36430).
    message = f"BLOCKED: lifecycle owner admission unavailable ({reason})"
    if reason in REASON_GUIDANCE:
        message = f"{message}; {REASON_GUIDANCE[reason]}"
    return {"hookSpecificOutput": {
        "hookEventName": "PreToolUse", "permissionDecision": "deny",
        "permissionDecisionReason": message,
    }}


# Recovery guidance per safe helper reason; never host paths or secrets.
REASON_GUIDANCE = {
    # GH#37827: copied/migrated worktrees keep a marker bound to the old host.
    "generation-directory-mismatch": (
        "this worktree's lifecycle marker belongs to another installation, path or "
        "directory, usually because the folder was copied from another machine or "
        "restored from backup. Its files and Git data are intact; no write is "
        "authorized here. Recovery: from a workdir outside it, inspect read-only with "
        "git -C <worktree> status, then run worktree-rescue-helper.sh export <worktree>, "
        "create a fresh worktree at the reported commit and import there (see "
        "reference/machine-migration.md). Do not delete markers, reset the registry "
        "or bypass the gate"
    ),
    # GH#42082: cleanup closed admission and sealed the worktree for retirement.
    "generation-not-open": (
        "this worktree's lifecycle owner admission was closed by cleanup, so it is sealed "
        "for retirement and no write is authorized here. Read-only inspection: from "
        "another workdir, run git -C <worktree> status. Recovery: for a persistent "
        "Buzz agent home, stop the agent and run aidevops buzz worktrees release "
        "<worktree> (the next start recreates a fresh generation); for an ordinary "
        "worktree, work in a fresh worktree. Do not delete markers or reset the registry"
    ),
}


def _safe_reason(value):
    """Accept only short protocol tokens, never free-form helper output."""
    if isinstance(value, str) and re.fullmatch(r"[A-Za-z][A-Za-z0-9_.-]{0,63}", value):
        return value
    return ""


def pre_tool_deny(reason: str) -> dict:
    """Build a Claude Code PreToolUse deny payload."""
    return {
        "hookSpecificOutput": {
            "hookEventName": "PreToolUse",
            "permissionDecision": "deny",
            "permissionDecisionReason": reason,
        }
    }


def format_command_policy_deny(
    decision: str, rule_id: str, reason: str, raw_hint=None,
) -> dict:
    """Format a shared command-policy refusal with an optional Rewrite hint."""
    detail = (
        f"BLOCKED by shared command policy ({decision}, {rule_id})\n\n"
        f"Reason: {reason}"
    )
    hint = raw_hint.strip() if isinstance(raw_hint, str) else ""
    if hint:
        detail = f"{detail}\nRewrite: {hint}"
    return pre_tool_deny(detail)
