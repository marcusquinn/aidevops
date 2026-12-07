# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Per-tool policy checks for the Antigravity lifecycle hook adapter.

Every decision delegates to the shared aidevops helpers (command policy,
canonical-write policy, secret-read guard); this module only translates the
Antigravity tool payloads and applies the Antigravity-specific overrides.
Standard library only; Python 3.9+.
"""

import os
from pathlib import Path

import git_safety_guard as guard
import secret_file_read_guard as secret_guard

TRUTHY = {"1", "true", "yes"}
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


def flag(name):
    """Return True when an opt-in environment variable is truthy."""
    return os.environ.get(name, "").lower() in TRUTHY


def allow():
    return {"decision": "allow"}


def deny(reason):
    return {"decision": "deny", "reason": reason}


def is_worker():
    return guard._is_worker_context()


def _from_claude(result):
    """Translate a shared-helper Claude deny payload; None means allow."""
    if not result:
        return allow()
    output = result.get("hookSpecificOutput") if isinstance(result, dict) else None
    reason = output.get("permissionDecisionReason") if isinstance(output, dict) else None
    return deny(str(reason or "BLOCKED by aidevops shared policy"))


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


def _brain_verdict():
    return allow() if flag("AIDEVOPS_ALLOW_AGY_ARTIFACTS") else deny(BRAIN_REASON)


def check_command(args):
    """Delegate run_command to the shared command policy (#aidevops:trust-boundary)."""
    command = args.get("CommandLine")
    if not isinstance(command, str) or not command.strip():
        return deny("BLOCKED: Antigravity run_command payload is missing CommandLine")
    return _from_claude(guard._check_command_policy(command))


def check_write(event, args, cwd):
    """Delegate edit_file/write_file to the canonical-write policy (#aidevops:trust-boundary)."""
    path = _resolve(_path_arg(args), cwd)
    if path is None:
        return deny("BLOCKED: Antigravity file-write payload is missing Path")
    if ".system_generated" in Path(path).parts:
        return allow()  # Antigravity-owned generated output, not durable work
    if _is_brain_write(path, event):
        return _brain_verdict()
    return _from_claude(guard._check_canonical_write(path, None, ""))


def check_read(args, cwd):
    """Apply the shared secret-file read guard (#aidevops:trust-boundary)."""
    path = _resolve(_path_arg(args), cwd)
    reason = secret_guard.secret_read_block_reason(path) if path else None
    return _from_claude(secret_guard.deny(path, reason)) if reason else allow()


def check_subagent(args):
    """Deny unmanaged clone workspaces for invoke_subagent and swarm."""
    for key in ("Workspace", "workspace"):
        value = args.get(key)
        if isinstance(value, str) and value.strip().lower() in UNMANAGED_WORKSPACES:
            return deny(WORKSPACE_REASON)
    return allow()


def check_marketplace():
    return allow() if flag("AIDEVOPS_ALLOW_AGY_MARKETPLACE") else deny(MARKETPLACE_REASON)


def check_schedule():
    if flag("AIDEVOPS_ALLOW_AGY_SCHEDULE"):
        return allow()
    if is_worker():
        return deny(SCHEDULE_REASON)
    return {"decision": "ask", "reason": SCHEDULE_REASON}
