#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Owner-only state I/O, toast spool, and advisory helpers for OpenCode V2 restart recovery (GH#43709)."""

from __future__ import annotations

from datetime import datetime, timezone
import json
import os
from pathlib import Path
import re
import secrets
import stat
import subprocess  # nosec B404 -- fixed read-only ps lstart lookup
import tempfile
import time
from typing import Any

_SAFE_ID_RE = re.compile(r"^[A-Za-z0-9_-]{1,128}$")
_SAFE_REASON_RE = re.compile(r"^[A-Za-z0-9._-]{1,64}$")
SNAPSHOT_FILENAME = "restart-recovery.json"
ADVISORY_FILENAME = "opencode-v2-restart-failed.advisory"
_MAX_TOAST_SPOOL_ENTRIES = 40
_TOAST_TTL_MS = 120_000


def as_safe_id(value: object) -> str | None:
    if isinstance(value, str) and _SAFE_ID_RE.match(value):
        return value
    return None


def sanitize_reason(reason: str) -> str:
    cleaned = re.sub(r"[^A-Za-z0-9._-]+", "_", (reason or "service_restart").strip()).strip("_")[:64]
    return cleaned if cleaned and _SAFE_REASON_RE.match(cleaned) else "service_restart"


def pid_alive(pid: int) -> bool:
    if pid <= 1:
        return False
    try:
        os.kill(pid, 0)
        return True
    except PermissionError:
        return True
    except OSError:
        return False


def _ps_executable() -> str:
    for candidate in ("/bin/ps", "/usr/bin/ps"):
        if Path(candidate).is_file():
            return candidate
    return "ps"


def pid_start_token(pid: int) -> str:
    if isinstance(pid, bool) or pid <= 1:
        return ""
    cmd = [_ps_executable(), "-o", "lstart=", "-p", str(int(pid))]
    env = {**os.environ, "LC_ALL": "C", "TZ": "UTC"}
    try:
        proc = subprocess.run(cmd, capture_output=True, text=True, env=env, timeout=3, check=False)  # nosec B603,B607
    except (OSError, subprocess.SubprocessError):
        return ""
    if proc.returncode != 0:
        return ""
    normalized = " ".join(proc.stdout.strip().split())
    return f"ps:{normalized}" if normalized else ""


def ensure_private_dir(directory: Path) -> bool:
    # #aidevops:trust-boundary: refuse symlinked state, toast, or advisory directories.
    if directory.is_symlink():
        return False
    try:
        directory.mkdir(parents=True, mode=stat.S_IRWXU, exist_ok=True)
        os.chmod(directory, stat.S_IRWXU)
    except OSError:
        return False
    return not directory.is_symlink() and directory.is_dir()


def write_text_atomic(path: Path, text: str) -> bool:
    # #aidevops:trust-boundary: refuse symlink targets and enforce 0700/0600 ownership.
    if path.is_symlink() or not ensure_private_dir(path.parent):
        return False
    tmp_path: Path | None = None
    try:
        fd, tmp_name = tempfile.mkstemp(prefix=f".{path.name}.", suffix=".tmp", dir=str(path.parent))
        tmp_path = Path(tmp_name)
        os.chmod(tmp_path, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(text)
        os.replace(tmp_path, path)
        os.chmod(path, 0o600)
        return True
    except OSError:
        if tmp_path is not None:
            tmp_path.unlink(missing_ok=True)
        return False


def default_bus_dir() -> Path:
    raw = os.environ.get("AIDEVOPS_SESSION_BUS_DIR")
    return Path(raw) if raw else Path.home() / ".aidevops" / ".agent-workspace" / "state" / "session-bus"


def default_toast_dir() -> Path:
    raw = os.environ.get("AIDEVOPS_V2_TOAST_DIR")
    return Path(raw) if raw else Path.home() / ".aidevops" / ".agent-workspace" / "state" / "v2-tui-toasts"


def default_advisories_dir() -> Path:
    raw = os.environ.get("AIDEVOPS_ADVISORIES_DIR")
    return Path(raw) if raw else Path.home() / ".aidevops" / "advisories"


def _load_recent_toasts(spool_path: Path, cutoff_ms: int) -> list[dict[str, Any]]:
    if not spool_path.is_file() or spool_path.is_symlink():
        return []
    entries: list[dict[str, Any]] = []
    try:
        lines = spool_path.read_text(encoding="utf-8").splitlines()
    except OSError:
        return []
    for line in lines:
        if not line.strip():
            continue
        try:
            parsed = json.loads(line)
        except ValueError:
            continue
        if isinstance(parsed, dict) and isinstance(parsed.get("id"), str) and float(parsed.get("ts", 0)) >= cutoff_ms:
            entries.append(parsed)
    return entries


def emit_failure_toast(toast_dir: Path, title: str, message: str) -> bool:
    """Append one V2 TUI error toast entry matching v2-tui-toast-bridge.mjs schema."""
    spool_path = toast_dir / "toasts.jsonl"
    # #aidevops:trust-boundary: refuse symlinked toast spool directory or file.
    if toast_dir.is_symlink() or spool_path.is_symlink():
        return False
    now_ms = int(time.time() * 1000)
    entries = _load_recent_toasts(spool_path, now_ms - _TOAST_TTL_MS)
    entries.append({
        "id": f"ov2r-{now_ms}-{secrets.token_hex(4)}",
        "ts": now_ms,
        "sessionID": "",
        "toast": {
            "title": title[:160],
            "message": message[:1000],
            "variant": "error",
            "duration": 15000,
        },
    })
    bounded = entries[-_MAX_TOAST_SPOOL_ENTRIES:]
    payload = "\n".join(json.dumps(item, separators=(",", ":")) for item in bounded) + "\n"
    return write_text_atomic(spool_path, payload)


def write_failure_advisory(advisories_dir: Path, reason: str, detail: str) -> bool:
    """Write a durable session-start advisory for a failed OpenCode V2 service restart."""
    advisory_path = advisories_dir / ADVISORY_FILENAME
    ts = datetime.now(tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    clean_detail = " ".join(detail.replace("\r", " ").replace("\n", " ").split())[:300]
    line = (
        f"[OPENCODE V2 RESTART FAILED] {ts} ({sanitize_reason(reason)}): {clean_detail}. "
        "Check `opencode2 service status` and run `opencode2 service restart`.\n"
    )
    return write_text_atomic(advisory_path, line)


def clear_failure_advisory(advisories_dir: Path) -> None:
    """Clear any previous OpenCode V2 restart failure advisory after a healthy restart."""
    advisory_path = advisories_dir / ADVISORY_FILENAME
    # #aidevops:trust-boundary: never unlink symlinks.
    if advisory_path.is_file() and not advisory_path.is_symlink():
        advisory_path.unlink(missing_ok=True)
