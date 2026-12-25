#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Pre-restart snapshot, post-restart health check, and failure reporting for OpenCode V2 (GH#43709)."""

from __future__ import annotations

import argparse
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import re
import secrets
import subprocess  # nosec B404 -- read-only ps lstart lookup
import sys
import tempfile
import time
from typing import Any

try:
    from .opencode_v2_service_idle import _TERMINAL_SHELL_STATUSES
    from .opencode_v2_service_io import _get_local, _get_local_status, load_loopback_service, read_regular_json
except ImportError:
    from opencode_v2_service_idle import _TERMINAL_SHELL_STATUSES
    from opencode_v2_service_io import _get_local, _get_local_status, load_loopback_service, read_regular_json

_SAFE_ID_RE = re.compile(r"^[A-Za-z0-9_-]{1,128}$")
_SAFE_REASON_RE = re.compile(r"^[A-Za-z0-9._-]{1,64}$")
_SNAPSHOT_FILENAME = "restart-recovery.json"
_ADVISORY_FILENAME = "opencode-v2-restart-failed.advisory"
_MAX_TOAST_SPOOL_ENTRIES = 40
_TOAST_TTL_MS = 120_000
_DEFAULT_HEALTH_TIMEOUT_S = 5.0
_HEALTH_POLL_INTERVAL_S = 0.25


def _is_safe_id(value: object) -> bool:
    return isinstance(value, str) and bool(_SAFE_ID_RE.match(value))


def _sanitize_reason(reason: str) -> str:
    cleaned = re.sub(r"[^A-Za-z0-9._-]+", "_", (reason or "service_restart").strip()).strip("_")[:64]
    return cleaned if cleaned and _SAFE_REASON_RE.match(cleaned) else "service_restart"


def _pid_alive(pid: int) -> bool:
    if pid <= 1:
        return False
    try:
        os.kill(pid, 0)
        return True
    except PermissionError:
        return True
    except OSError:
        return False


def _pid_start_token(pid: int) -> str:
    if pid <= 1:
        return ""
    try:
        proc = subprocess.run(  # nosec B603,B607 -- fixed read-only ps lstart lookup
            ["ps", "-o", "lstart=", "-p", str(pid)],
            capture_output=True,
            text=True,
            env={**os.environ, "LC_ALL": "C", "TZ": "UTC"},
            timeout=3,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return ""
    if proc.returncode != 0:
        return ""
    normalized = " ".join(proc.stdout.strip().split())
    return f"ps:{normalized}" if normalized else ""


def _ensure_private_dir(directory: Path) -> bool:
    # #aidevops:trust-boundary: refuse symlinked state, toast, or advisory directories.
    if directory.is_symlink():
        return False
    try:
        directory.mkdir(parents=True, mode=0o700, exist_ok=True)
        os.chmod(directory, 0o700)
    except OSError:
        return False
    return not directory.is_symlink() and directory.is_dir()


def _write_text_atomic(path: Path, text: str) -> bool:
    # #aidevops:trust-boundary: refuse symlink targets and enforce 0700/0600 ownership.
    if path.is_symlink() or not _ensure_private_dir(path.parent):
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


def _default_bus_dir() -> Path:
    raw = os.environ.get("AIDEVOPS_SESSION_BUS_DIR")
    return Path(raw) if raw else Path.home() / ".aidevops" / ".agent-workspace" / "state" / "session-bus"


def _default_toast_dir() -> Path:
    raw = os.environ.get("AIDEVOPS_V2_TOAST_DIR")
    return Path(raw) if raw else Path.home() / ".aidevops" / ".agent-workspace" / "state" / "v2-tui-toasts"


def _default_advisories_dir() -> Path:
    raw = os.environ.get("AIDEVOPS_ADVISORIES_DIR")
    return Path(raw) if raw else Path.home() / ".aidevops" / "advisories"


def _merge_session(
    sessions: dict[str, dict[str, Any]],
    session_id: str,
    *,
    source: str,
    handle: str = "",
    title: str = "",
    directory: str = "",
    status: str = "busy",
    background_jobs: int = 0,
    was_permission: bool = False,
) -> None:
    existing = sessions.get(session_id)
    if existing is None:
        sessions[session_id] = {
            "session_id": session_id,
            "handle": handle[:80],
            "title": title[:200],
            "directory": directory[:512],
            "status": status,
            "background_jobs": max(0, background_jobs),
            "was_permission": was_permission,
            "sources": [source],
        }
        return
    if source not in existing["sources"]:
        existing["sources"].append(source)
    if handle and not existing["handle"]:
        existing["handle"] = handle[:80]
    if title and not existing["title"]:
        existing["title"] = title[:200]
    if directory and not existing["directory"]:
        existing["directory"] = directory[:512]
    existing["background_jobs"] = max(existing["background_jobs"], max(0, background_jobs))
    if was_permission:
        existing["was_permission"] = True
    if status == "busy":
        existing["status"] = "busy"


def _collect_presence_candidates(
    bus_dir: Path,
    old_pid: int,
    now_ms: int,
) -> tuple[dict[str, dict[str, Any]], set[str], set[str]]:
    sessions: dict[str, dict[str, Any]] = {}
    excluded: set[str] = set()
    keepalive_ids: set[str] = set()
    presence_dir = bus_dir / "presence"
    keepalive_dir = bus_dir / "keepalive"
    if presence_dir.is_symlink() or not presence_dir.is_dir():
        return sessions, excluded, keepalive_ids

    for entry in sorted(presence_dir.iterdir()):
        if entry.suffix != ".json":
            continue
        record = read_regular_json(entry)
        if not record:
            continue
        sid = record.get("session_id")
        if not _is_safe_id(sid):
            continue
        assert isinstance(sid, str)
        rec_pid = record.get("pid")
        kind = str(record.get("kind") or "")
        is_remote = bool(record.get("interface"))
        if kind != "serve" or is_remote:
            excluded.add(sid)
            continue
        if rec_pid != old_pid:
            continue
        status = str(record.get("status") or "").lower()
        bg_raw = record.get("background_jobs")
        bg_jobs = int(bg_raw) if isinstance(bg_raw, int) and bg_raw > 0 else 0
        if status == "busy" or bg_jobs > 0 or status == "permission":
            _merge_session(
                sessions,
                sid,
                source="presence",
                handle=str(record.get("handle") or ""),
                title=str(record.get("title") or ""),
                directory=str(record.get("directory") or ""),
                status="permission" if status == "permission" else "busy",
                background_jobs=bg_jobs,
                was_permission=(status == "permission"),
            )
        ka_data = read_regular_json(keepalive_dir / f"{sid}.json")
        if ka_data and ka_data.get("on") is True:
            exp = ka_data.get("expires_at")
            if isinstance(exp, (int, float)) and exp > now_ms:
                keepalive_ids.add(sid)
    return sessions, excluded, keepalive_ids


def _collect_loopback_candidates(
    service_file: Path,
    old_pid: int,
    sessions: dict[str, dict[str, Any]],
    excluded: set[str],
) -> None:
    if os.environ.get("OPENCODE_V2_UPGRADE_SERVICE_PROBE_CMD"):
        return
    endpoint = load_loopback_service(service_file)
    if endpoint is None:
        return
    url, headers = endpoint
    try:
        info = _get_local(url, headers, "/api/info")
    except OSError:
        return
    if info.get("pid") != old_pid:
        return

    try:
        active_payload = _get_local(url, headers, "/api/session/active").get("data")
    except OSError:
        active_payload = None
    if isinstance(active_payload, dict):
        for sid, meta in active_payload.items():
            if not _is_safe_id(sid) or sid in excluded:
                continue
            if isinstance(meta, dict) and meta.get("parentID"):
                continue
            _merge_session(sessions, sid, source="api_active", status="busy")

    try:
        shell_status, shell_payload = _get_local_status(url, headers, "/api/shell")
    except OSError:
        return
    if shell_status != 200 or not isinstance(shell_payload, dict):
        return
    raw_shells = shell_payload.get("data")
    items = list(raw_shells.values()) if isinstance(raw_shells, dict) else raw_shells
    if not isinstance(items, list):
        return
    for item in items:
        if not isinstance(item, dict):
            continue
        st = str(item.get("status") or "").lower()
        if st in _TERMINAL_SHELL_STATUSES:
            continue
        sid = item.get("sessionID") or item.get("session_id")
        if _is_safe_id(sid) and sid not in excluded:
            assert isinstance(sid, str)
            _merge_session(sessions, sid, source="api_shell", status="busy", background_jobs=1)


def capture_snapshot(state_home: Path, old_pid: int, reason: str, bus_dir: Path) -> str:
    """Capture pre-restart interrupted and keepalive V2 sessions into restart-recovery.json."""
    now_epoch = int(time.time())
    now_ms = now_epoch * 1000
    restart_id = f"rst_{now_epoch}_{old_pid}_{secrets.token_hex(4)}"
    service_file = state_home / "opencode" / "service.json"
    sessions, excluded, keepalive_ids = _collect_presence_candidates(bus_dir, old_pid, now_ms)
    if service_file.is_file() and not service_file.is_symlink():
        _collect_loopback_candidates(service_file, old_pid, sessions, excluded)

    snapshot = {
        "version": 1,
        "restart_id": restart_id,
        "reason": _sanitize_reason(reason),
        "old_pid": old_pid,
        "old_start_token": _pid_start_token(old_pid),
        "restarted_at": datetime.fromtimestamp(now_epoch, tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "restarted_epoch": now_epoch,
        "interrupted_sessions": [sessions[sid] for sid in sorted(sessions)],
        "keepalive_sessions": sorted(keepalive_ids),
        "consumed_by": None,
    }
    target = state_home / "opencode" / _SNAPSHOT_FILENAME
    if not _write_text_atomic(target, json.dumps(snapshot, indent=2) + "\n"):
        return ""
    return restart_id


def clear_snapshot(state_home: Path, restart_id: str) -> None:
    """Remove an unconsumed snapshot matching restart_id (e.g. when service stop failed)."""
    target = state_home / "opencode" / _SNAPSHOT_FILENAME
    # #aidevops:trust-boundary: never follow or delete symlinked recovery files.
    data = read_regular_json(target)
    if data and data.get("restart_id") == restart_id and data.get("consumed_by") is None:
        target.unlink(missing_ok=True)


def emit_failure_toast(toast_dir: Path, title: str, message: str) -> bool:
    """Append one V2 TUI error toast entry matching v2-tui-toast-bridge.mjs schema."""
    spool_path = toast_dir / "toasts.jsonl"
    # #aidevops:trust-boundary: refuse symlinked toast spool directory or file.
    if toast_dir.is_symlink() or spool_path.is_symlink():
        return False
    now_ms = int(time.time() * 1000)
    cutoff_ms = now_ms - _TOAST_TTL_MS
    entries: list[dict[str, Any]] = []
    if spool_path.is_file() and not spool_path.is_symlink():
        try:
            for line in spool_path.read_text(encoding="utf-8").splitlines():
                if not line.strip():
                    continue
                parsed = json.loads(line)
                if isinstance(parsed, dict) and isinstance(parsed.get("id"), str) and float(parsed.get("ts", 0)) >= cutoff_ms:
                    entries.append(parsed)
        except (OSError, ValueError):
            entries = []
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
    return _write_text_atomic(spool_path, payload)


def write_failure_advisory(advisories_dir: Path, reason: str, detail: str) -> bool:
    """Write a durable session-start advisory for a failed OpenCode V2 service restart."""
    advisory_path = advisories_dir / _ADVISORY_FILENAME
    ts = datetime.now(tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    clean_detail = " ".join(detail.replace("\r", " ").replace("\n", " ").split())[:300]
    line = (
        f"[OPENCODE V2 RESTART FAILED] {ts} ({_sanitize_reason(reason)}): {clean_detail}. "
        "Check `opencode2 service status` and run `opencode2 service restart`.\n"
    )
    return _write_text_atomic(advisory_path, line)


def clear_failure_advisory(advisories_dir: Path) -> None:
    """Clear any previous OpenCode V2 restart failure advisory after a healthy restart."""
    advisory_path = advisories_dir / _ADVISORY_FILENAME
    # #aidevops:trust-boundary: never unlink symlinks.
    if advisory_path.is_file() and not advisory_path.is_symlink():
        advisory_path.unlink(missing_ok=True)


def _service_once_healthy(service_file: Path) -> tuple[bool, str]:
    data = read_regular_json(service_file)
    if data is None:
        return False, "service.json missing or unreadable after restart"
    pid = data.get("pid")
    if type(pid) is not int or pid <= 1 or not _pid_alive(pid):
        return False, f"service PID {pid!r} is not alive after restart"
    raw_url = data.get("url")
    if not isinstance(raw_url, str) or not raw_url.strip():
        return True, "ok"
    probe_cmd = os.environ.get("OPENCODE_V2_UPGRADE_SERVICE_PROBE_CMD")
    if probe_cmd:
        return True, "ok"
    endpoint = load_loopback_service(service_file)
    if endpoint is None:
        return False, "service.json URL failed loopback validation"
    url, headers = endpoint
    try:
        info = _get_local(url, headers, "/api/info")
    except OSError as exc:
        return False, f"loopback /api/info unreachable ({exc.__class__.__name__})"
    if info.get("pid") != pid:
        return False, f"loopback /api/info pid mismatch (expected {pid}, got {info.get('pid')!r})"
    return True, "ok"


def verify_health(
    state_home: Path,
    restart_rc: int,
    reason: str,
    timeout_s: float,
    toast_dir: Path,
    advisories_dir: Path,
) -> int:
    """Verify V2 service health after restart; emit toast + advisory on failure, clear on success."""
    if restart_rc != 0:
        detail = f"opencode2 service restart exited with status {restart_rc}"
        emit_failure_toast(toast_dir, "OpenCode V2 service restart failed", f"{detail}; run 'opencode2 service restart'")
        write_failure_advisory(advisories_dir, reason, detail)
        return 1

    service_file = state_home / "opencode" / "service.json"
    deadline = time.monotonic() + max(0.0, timeout_s)
    last_error = "service health check did not pass"
    while True:
        healthy, last_error = _service_once_healthy(service_file)
        if healthy:
            clear_failure_advisory(advisories_dir)
            return 0
        if time.monotonic() >= deadline:
            break
        time.sleep(_HEALTH_POLL_INTERVAL_S)

    emit_failure_toast(
        toast_dir,
        "OpenCode V2 service unhealthy after restart",
        f"{last_error}; run 'opencode2 service status' or 'opencode2 service restart'",
    )
    write_failure_advisory(advisories_dir, reason, last_error)
    return 1


def _parse_timeout(cli_value: float | None) -> float:
    if cli_value is not None:
        return max(0.0, cli_value)
    raw = os.environ.get("AIDEVOPS_OPENCODE_V2_HEALTH_TIMEOUT_SECONDS", "")
    try:
        return max(0.0, float(raw)) if raw else _DEFAULT_HEALTH_TIMEOUT_S
    except ValueError:
        return _DEFAULT_HEALTH_TIMEOUT_S


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)

    cap = sub.add_parser("capture")
    cap.add_argument("--state-home", type=Path, required=True)
    cap.add_argument("--old-pid", type=int, required=True)
    cap.add_argument("--reason", default="service_restart")
    cap.add_argument("--bus-dir", type=Path, default=None)

    clr = sub.add_parser("clear-snapshot")
    clr.add_argument("--state-home", type=Path, required=True)
    clr.add_argument("--restart-id", required=True)

    ver = sub.add_parser("verify-health")
    ver.add_argument("--state-home", type=Path, required=True)
    ver.add_argument("--restart-rc", type=int, required=True)
    ver.add_argument("--reason", default="service_restart")
    ver.add_argument("--timeout", type=float, default=None)
    ver.add_argument("--toast-dir", type=Path, default=None)
    ver.add_argument("--advisories-dir", type=Path, default=None)

    fail = sub.add_parser("record-failure")
    fail.add_argument("--reason", default="service_restart")
    fail.add_argument("--detail", required=True)
    fail.add_argument("--toast-dir", type=Path, default=None)
    fail.add_argument("--advisories-dir", type=Path, default=None)

    args = parser.parse_args(argv)
    if args.command == "capture":
        rid = capture_snapshot(args.state_home, args.old_pid, args.reason, args.bus_dir or _default_bus_dir())
        if rid:
            print(rid)
            return 0
        return 1
    if args.command == "clear-snapshot":
        clear_snapshot(args.state_home, args.restart_id)
        return 0
    if args.command == "verify-health":
        return verify_health(
            args.state_home,
            args.restart_rc,
            args.reason,
            _parse_timeout(args.timeout),
            args.toast_dir or _default_toast_dir(),
            args.advisories_dir or _default_advisories_dir(),
        )
    if args.command == "record-failure":
        toast_dir = args.toast_dir or _default_toast_dir()
        advisories_dir = args.advisories_dir or _default_advisories_dir()
        emit_failure_toast(toast_dir, "OpenCode V2 service restart failed", args.detail)
        write_failure_advisory(advisories_dir, args.reason, args.detail)
        return 0
    return 1


if __name__ == "__main__":
    sys.exit(main())
