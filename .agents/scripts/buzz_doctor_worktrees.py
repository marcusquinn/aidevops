# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Worktree and worker-lifecycle registry checks for Buzz doctor (GH#42095)."""

from __future__ import annotations

import json
import os
from pathlib import Path
import re
import subprocess
import sys
from typing import Any

from trusted_executable import trusted_executable

SCRIPT_DIR = Path(__file__).resolve().parent
BUZZ_BRANCH_RE = re.compile(r"^\[buzz/([^/\]]+)/([^/\]]+)\]$")


def expand_path(raw: str) -> Path:
    return Path(os.path.expanduser(raw))


def _read_lifecycle_dir_config(home: Path) -> Path | None:
    config_file = home / ".config" / "aidevops" / "lifecycle-state-dir"
    try:
        if not config_file.is_file() or config_file.is_symlink():
            return None
        lines = config_file.read_text(encoding="utf-8").splitlines()
    except OSError:
        return None
    candidate = lines[0].strip() if lines else ""
    return expand_path(candidate) if candidate.startswith(("/", "~/")) else None


def resolve_lifecycle_state_dir(home: Path) -> Path:
    env_dir = os.environ.get("AIDEVOPS_LIFECYCLE_STATE_DIR", "").strip()
    if env_dir:
        return expand_path(env_dir)
    configured = _read_lifecycle_dir_config(home)
    if configured is not None:
        return configured
    workspace = os.environ.get(
        "AIDEVOPS_WORKSPACE_DIR", str(home / ".aidevops" / ".agent-workspace")
    )
    return expand_path(workspace) / "worker-lifecycle"


def run_worktree_helper(args: list[str], timeout: float = 5.0) -> tuple[int, str, str]:
    helper = Path(
        os.environ.get(
            "AIDEVOPS_BUZZ_WORKTREE_HELPER",
            str(SCRIPT_DIR / "team-interface-buzz-worktree.sh"),
        )
    )
    if not helper.is_file():
        return 127, "", "worktree helper unavailable"
    bash = trusted_executable("bash")
    if bash is None:
        return 127, "", "no root-controlled bash on PATH"
    try:
        proc = subprocess.run(  # nosec B603 -- root-controlled bash and verified helper path
            [bash, str(helper), *args],
            capture_output=True,
            text=True,
            timeout=timeout,
            check=False,
        )
    except (OSError, subprocess.SubprocessError) as exc:
        return 1, "", str(exc)
    return proc.returncode, proc.stdout, proc.stderr


def _parse_worktree_line(raw_line: str) -> tuple[str | None, dict[str, Any] | None, bool]:
    line = raw_line.strip()
    if not line or line.startswith(("Buzz agent worktree base:", "Summary:")):
        return None, None, False
    parts = line.split(None, 3)
    if len(parts) < 4:
        return None, None, False
    state, wt_path, branch, details = parts
    registered = wt_path if wt_path.startswith("/") and branch != "[unregistered]" else None
    if state != "attention":
        return registered, None, False
    is_unlocked = "unlocked" in details.split()
    finding = {
        "category": "worktrees",
        "severity": "error" if "missing-directory" in details else "warning",
        "target": wt_path,
        "summary": f"{wt_path} {branch}: {details}",
        "repairable": is_unlocked,
        "action": (
            "aidevops buzz worktrees maintain"
            if is_unlocked
            else "inspect worktree via aidevops buzz worktrees status"
        ),
    }
    return registered, finding, is_unlocked


def parse_worktree_status(stdout: str) -> tuple[list[dict[str, Any]], list[str], bool]:
    findings: list[dict[str, Any]] = []
    worktrees: list[str] = []
    has_unlocked = False
    for raw_line in stdout.splitlines():
        wt_path, finding, is_unlocked = _parse_worktree_line(raw_line)
        if wt_path:
            worktrees.append(wt_path)
        if finding is not None:
            findings.append(finding)
        has_unlocked = has_unlocked or is_unlocked
    return findings, worktrees, has_unlocked


def parse_worktree_members(stdout: str) -> dict[str, str]:
    """Map canonical Buzz worktree paths to normalized member labels (<role>-<host>)."""
    members: dict[str, str] = {}
    for raw_line in stdout.splitlines():
        line = raw_line.strip()
        if not line or line.startswith(("Buzz agent worktree base:", "Summary:")):
            continue
        parts = line.split(None, 3)
        if len(parts) < 4:
            continue
        _, wt_path, branch, _ = parts
        if not wt_path.startswith("/") or branch == "[unregistered]":
            continue
        match = BUZZ_BRANCH_RE.match(branch)
        member = f"{match.group(2)}-{match.group(1)}".lower() if match else Path(wt_path).name
        try:
            canonical = os.path.realpath(wt_path)
        except OSError:
            canonical = wt_path
        members[canonical] = member
    return members


def _query_reuse_status(registry: Path, state_dir: Path, worktree: str) -> dict[str, Any] | None:
    try:
        proc = subprocess.run(  # nosec B603 -- fixed python interpreter and registry script
            [
                sys.executable,
                "-E",
                "-s",
                "-B",
                str(registry),
                "--state-dir",
                str(state_dir),
                "reuse-status",
                "--path",
                worktree,
            ],
            capture_output=True,
            text=True,
            timeout=3.0,
            check=False,
        )
        payload = json.loads(proc.stdout)
    except (OSError, subprocess.SubprocessError, json.JSONDecodeError, ValueError):
        return None
    return payload if isinstance(payload, dict) else None


def check_registry_reuse(worktrees: list[str], home: Path) -> list[dict[str, Any]]:
    registry = Path(
        os.environ.get(
            "AIDEVOPS_BUZZ_WORKER_REGISTRY",
            str(SCRIPT_DIR.parent / "worker-lifecycle" / "worker-registry.py"),
        )
    )
    state_dir = resolve_lifecycle_state_dir(home)
    if not registry.is_file() or not state_dir.is_dir():
        return []
    findings: list[dict[str, Any]] = []
    for wt in worktrees:
        if not Path(wt).is_dir():
            continue
        payload = _query_reuse_status(registry, state_dir, wt)
        if payload is None:
            continue
        status = str(payload.get("status") or "")
        if payload.get("reusable") is False or status in {"sealed", "closed", "retired", "blocked"}:
            reason = str(payload.get("reason") or payload.get("detail") or status or "not reusable")
            findings.append(
                {
                    "category": "registry",
                    "severity": "error",
                    "target": wt,
                    "summary": f"Buzz home {wt} is not reusable in worker-lifecycle registry ({reason})",
                    "repairable": False,
                    "action": (
                        "Stop the Buzz agent and inspect registry state with "
                        f"worker-registry.py --state-dir {state_dir} reuse-status --path {wt} "
                        "(doctor never mutates registry SQLite rows directly)"
                    ),
                }
            )
    return findings
