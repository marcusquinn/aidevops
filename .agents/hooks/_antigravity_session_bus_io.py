#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Atomic file, git, and process helpers for the Antigravity session-bus bridge."""

from __future__ import annotations

import json
import os
from pathlib import Path
import re
import subprocess  # nosec B404 -- fixed local ps/git argv probes only, never a shell
import tempfile
from typing import Any

BUS_VERSION = 1
DELIVER_PER_BATCH = 5
MAX_WAKE_HOPS = 3
FRAME_PREFIX = "[aidevops session-bus]"

SAFE_ID_RE = re.compile(r"^[A-Za-z0-9_-]{1,128}$")
MSG_FILE_RE = re.compile(r"^\d{13}-msg_[A-Za-z0-9]+\.json$")
_REPO_SLUG_RE = re.compile(r"[:/]([^/:\s]+/[^/\s]+?)(?:\.git)?/?$")
_ISSUE_RE = re.compile(r"\b(?:Issue|GH)\s*#(\d{1,7})\b", re.IGNORECASE)
_PR_RE = re.compile(r"\bPR\s*#(\d{1,7})\b", re.IGNORECASE)
_TRUTHY = frozenset({"1", "true", "yes"})


def bus_disabled() -> bool:
    return os.environ.get("AIDEVOPS_SESSION_BUS_DISABLE", "").strip().lower() in _TRUTHY


def bus_root() -> Path:
    override = os.environ.get("AIDEVOPS_SESSION_BUS_DIR", "").strip()
    if override:
        return Path(override).expanduser()
    return Path.home() / ".aidevops" / ".agent-workspace" / "state" / "session-bus"


def session_id_for(conversation_id: Any) -> str:
    raw = str(conversation_id or "").strip()
    if not raw or not SAFE_ID_RE.fullmatch(raw):
        return ""
    sid = raw if raw.startswith("agy_") else f"agy_{raw}"
    return sid if SAFE_ID_RE.fullmatch(sid) else ""


def read_json(path: Path) -> dict[str, Any] | None:
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
        return data if isinstance(data, dict) else None
    except (OSError, ValueError):
        return None


def write_json_atomic(path: Path, payload: dict[str, Any]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    fd, tmp_name = tempfile.mkstemp(prefix=f".{path.name}.", dir=str(path.parent))
    tmp_path = Path(tmp_name)
    try:
        os.chmod(tmp_path, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(json.dumps(payload) + "\n")
        os.replace(tmp_path, path)
    except OSError:
        tmp_path.unlink(missing_ok=True)
        raise


def _run_probe(argv: list[str], env: dict[str, str] | None = None, timeout: float = 2.0) -> str:
    try:
        # nosemgrep: python.lang.security.audit.dangerous-subprocess-use-audit.dangerous-subprocess-use-audit,python.django.security.injection.command.subprocess-injection.subprocess-injection
        proc = subprocess.run(  # nosec B603 nosemgrep -- fixed ps/git probe argv, shell=False.
            argv,
            capture_output=True,
            text=True,
            timeout=timeout,
            env=env,
            check=False,
        )
        return proc.stdout if proc.returncode == 0 else ""
    except (OSError, subprocess.SubprocessError):
        return ""


def process_start_token(pid: int) -> str:
    if pid <= 0:
        return ""
    ps_bin = "/bin/ps" if Path("/bin/ps").is_file() else "ps"
    probe_env = {**os.environ, "LC_ALL": "C", "TZ": "UTC"}
    stdout = _run_probe([ps_bin, "-o", "pid=,lstart=", "-p", str(pid)], env=probe_env, timeout=2.0)
    for line in stdout.splitlines():
        match = re.match(r"^\s*(\d+)\s+(\S.*)$", line)
        if match and int(match.group(1)) == pid:
            return "ps:" + re.sub(r"\s+", " ", match.group(2).strip())
    return ""


def git_facts(cwd: str) -> tuple[str, str, str]:
    if not cwd or not os.path.isdir(cwd):
        return "", "", ""
    rev = _run_probe(["git", "-C", cwd, "rev-parse", "--show-toplevel", "--abbrev-ref", "HEAD"], timeout=1.5)
    lines = rev.strip().splitlines()
    worktree = lines[0].strip() if len(lines) >= 1 else ""
    branch = lines[1].strip() if len(lines) >= 2 else ""
    remote = _run_probe(["git", "-C", cwd, "config", "--get", "remote.origin.url"], timeout=1.5).strip()
    match = _REPO_SLUG_RE.search(remote) if remote else None
    repo = match.group(1) if match else ""
    return repo, branch, worktree


def parse_refs(text: str) -> tuple[int | None, int | None]:
    issue_match = _ISSUE_RE.search(text or "")
    pr_match = _PR_RE.search(text or "")
    issue = int(issue_match.group(1)) if issue_match else None
    pr = int(pr_match.group(1)) if pr_match else None
    return issue, pr


def derive_handle(repo: str, worktree: str, session_id: str, issue: int | None, pr: int | None) -> str:
    name = repo.rsplit("/", 1)[-1] if repo else Path(worktree).name if worktree else ""
    base = re.sub(r"[^a-z0-9._-]+", "-", name.lower()).strip("-")[:40] or "session"
    if issue:
        return f"{base}-{issue}-agy"
    if pr:
        return f"{base}-pr{pr}-agy"
    return f"{base}-{session_id[-6:].lower()}"
