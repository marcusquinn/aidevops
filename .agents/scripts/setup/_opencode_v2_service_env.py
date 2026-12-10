# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Live OpenCode V2 service pool-environment inspection (GH#42588)."""

from __future__ import annotations

import json
import os
import re
import subprocess  # nosec B404 -- fixed `ps eww` argv probe only, never a shell
import tempfile
from typing import Any

_ENV_PRESENT_RE = re.compile(r"(?:^|\s)(?:HOME|PATH|USER)=")
_POOL_ENV_RE = re.compile(r"(?:^|\s)AIDEVOPS_OAUTH_POOL_FILE=(\S+)")


def load_regular_dict(path: str) -> dict[str, Any] | None:
    """Read a non-symlink regular JSON object file; return None if missing/invalid."""
    if not path or os.path.islink(path) or not os.path.isfile(path):
        return None
    try:
        with open(path, "r", encoding="utf-8") as handle:
            data: Any = json.load(handle)
    except (OSError, ValueError):
        return None
    return data if isinstance(data, dict) else None


def write_json_atomic(path: str, payload: dict[str, Any]) -> None:
    """Write a 0600 JSON object file atomically via temporary file + replace."""
    parent = os.path.dirname(path) or "."
    os.makedirs(parent, mode=0o700, exist_ok=True)
    fd, tmp_path = tempfile.mkstemp(prefix=".oauth-pool-migrate.", dir=parent)
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as out:
            json.dump(payload, out, indent=2)
            out.write("\n")
        os.replace(tmp_path, path)
    except OSError:
        if os.path.exists(tmp_path):
            os.unlink(tmp_path)
        raise


def _load_service_pid(service_json: str) -> int | None:
    info = load_regular_dict(service_json)
    raw_pid = info.get("pid") if info else None
    return raw_pid if (isinstance(raw_pid, int) and not isinstance(raw_pid, bool) and raw_pid > 1) else None


def _pid_is_live(pid: int) -> bool:
    try:
        os.kill(pid, 0)
        return True
    except PermissionError:
        return True
    except OSError:
        return False


def _read_proc_environ_pool(proc_env: str) -> str | None:
    try:
        with open(proc_env, "rb") as handle:
            entries = handle.read().split(b"\0")
    except OSError:
        return None
    for entry in entries:
        if entry.startswith(b"AIDEVOPS_OAUTH_POOL_FILE="):
            return entry.split(b"=", 1)[1].decode("utf-8", errors="replace")
    return ""


def _read_ps_environ_pool(pid: int) -> str | None:
    try:
        result = subprocess.run(
            ["ps", "eww", "-p", str(pid), "-o", "command="],  # nosec B603 B607
            capture_output=True,
            text=True,
            timeout=5,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    if result.returncode != 0 or not _ENV_PRESENT_RE.search(result.stdout):
        # macOS SIP or process restrictions hid the environment; fail safe.
        return None
    match = _POOL_ENV_RE.search(result.stdout)
    return match.group(1) if match else ""


def live_service_using_legacy_pool(service_json: str, legacy_path: str) -> int | None:
    """Return live V2 service PID if it may still read legacy_path, else None."""
    pid = _load_service_pid(service_json)
    if pid is None or not _pid_is_live(pid):
        return None
    proc_env = f"/proc/{pid}/environ"
    pool_env = _read_proc_environ_pool(proc_env) if os.path.isfile(proc_env) else _read_ps_environ_pool(pid)
    # Fail safe when live service env is unreadable (e.g. macOS SIP).
    if pool_env is None or (pool_env and os.path.realpath(pool_env) == os.path.realpath(legacy_path)):
        return pid
    return None
