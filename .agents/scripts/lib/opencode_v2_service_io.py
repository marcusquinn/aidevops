# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Shared symlink-safe JSON and loopback V2 service endpoint helpers (GH#42887)."""

from __future__ import annotations

import base64
from http.client import HTTPConnection, HTTPSConnection
import ipaddress
import json
import os
from pathlib import Path
import re
import subprocess  # nosec B404 -- read-only portable ps inspection
from typing import Any
from urllib.parse import ParseResult, urlparse

_LOOPBACK_HOSTS = frozenset({"127.0.0.1", "localhost", "::1"})
_TERMINAL_JOB_STATUSES = frozenset({"completed", "error", "cancelled"})
_TERMINAL_SHELL_STATUSES = frozenset({"completed", "exited", "stopped", "error", "cancelled"})
_IDLE_SIDECAR_RE = re.compile(
    r"(?:^|[/:])(?:ps|awk|gawk|mawk|.*-language-server|gopls|rust-analyzer|clangd|zls|jdtls|sourcekit-lsp|based?pyright.*)$"
)
_MCP_SIDECAR_RE = re.compile(r"(?:^|[/\s])(?:mcp-server|@modelcontextprotocol|context7-mcp)")
_OPENCODE_PTY_DAEMON_RE = re.compile(r"(?:^|[/\s])opencode-pty(?:\s|$).*\sdaemon(?:\s|$)")


def read_regular_json(path: Path) -> dict[str, Any] | None:
    """Read a non-symlink regular JSON object file; return None if missing/invalid."""
    # #aidevops:trust-boundary: refuse symlinks on credential, config, and service files.
    if path.is_symlink() or not path.is_file():
        return None
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None
    return data if isinstance(data, dict) else None


def _wildcard_loopback_host(host: str | None) -> str | None:
    """Map an unspecified IPv4/IPv6 bind host to its loopback peer, else None."""
    try:
        addr = ipaddress.ip_address(host or "")
    except ValueError:
        return None
    if addr.is_unspecified:
        return "127.0.0.1" if addr.version == 4 else "[::1]"
    return None


def _has_disallowed_url_parts(parsed: ParseResult) -> bool:
    """Reject non-HTTP(S) schemes, embedded userinfo, or query/fragment parts."""
    if parsed.scheme not in ("http", "https"):
        return True
    if parsed.username is not None or parsed.password is not None:
        return True
    return bool(parsed.query or parsed.fragment)


def _normalize_loopback_url(raw_url: str) -> str | None:
    """Normalize a loopback or wildcard V2 service URL to an explicit loopback base URL."""
    cleaned = raw_url.strip()
    parsed = urlparse(cleaned)
    # #aidevops:trust-boundary: never send Basic auth or API keys off loopback,
    # and reject embedded userinfo, query/fragment components, or invalid ports.
    if _has_disallowed_url_parts(parsed):
        return None
    try:
        port = parsed.port
    except ValueError:
        return None
    host = parsed.hostname
    if host in _LOOPBACK_HOSTS:
        return cleaned.rstrip("/")
    mapped = _wildcard_loopback_host(host)
    if mapped is None or port is None:
        return None
    path = parsed.path.rstrip("/")
    return f"{parsed.scheme}://{mapped}:{port}{path}"


def load_loopback_service(service_path: Path) -> tuple[str, dict[str, str]] | None:
    """Return (base_url, headers) for a verified loopback V2 service, else None."""
    data = read_regular_json(service_path) or {}
    raw_url = data.get("url") if isinstance(data.get("url"), str) else ""
    base_url = _normalize_loopback_url(raw_url)
    if base_url is None:
        return None
    headers = {"Accept": "application/json"}
    password = data.get("password")
    if isinstance(password, str) and password:
        token = base64.b64encode(f"opencode:{password}".encode("utf-8")).decode("ascii")
        headers["Authorization"] = f"Basic {token}"
    return base_url, headers


def _get_local_status(url: str, headers: dict[str, str], route: str) -> tuple[int, dict[str, Any] | None]:
    """Direct connection only: no proxies or credential-bearing redirects."""
    parsed = urlparse(url)
    if not parsed.hostname or not parsed.port:
        return 0, None
    transport = HTTPSConnection if parsed.scheme == "https" else HTTPConnection
    conn = transport(parsed.hostname, parsed.port, timeout=4)
    try:
        conn.request("GET", route, headers=headers)
        response = conn.getresponse()
        body = response.read(1048576)
        if response.status != 200:
            return response.status, None
        data = json.loads(body)
        return response.status, data if isinstance(data, dict) else None
    finally:
        conn.close()


def _get_local(url: str, headers: dict[str, str], route: str) -> dict[str, Any]:
    """Direct connection only: no proxies or credential-bearing redirects."""
    _status, data = _get_local_status(url, headers, route)
    return data if isinstance(data, dict) else {}


def _shells_are_idle(url: str, headers: dict[str, str]) -> bool:
    """Fail closed if /api/shell returns HTTP 200 with any non-terminal shell entry."""
    status, payload = _get_local_status(url, headers, "/api/shell")
    if status != 200 or payload is None:
        return True
    data = payload.get("data")
    if data is None:
        return True
    items = list(data.values()) if isinstance(data, dict) else data
    if not isinstance(items, list):
        return False
    for entry in items:
        if not isinstance(entry, dict):
            return False
        shell_status = str(entry.get("status") or "").lower()
        if shell_status not in _TERMINAL_SHELL_STATUSES:
            return False
    return True


def _service_has_background_descendants(pid: int, pty_runtime_dir: Path | None = None) -> bool | None:
    """Return True if pid (or its opencode-pty daemon) owns live background jobs, False if none, None on scan error."""
    ps_bin = os.environ.get("AIDEVOPS_RESTART_SAFETY_PS") or "ps"
    try:
        proc = subprocess.run(  # nosec B603 -- fixed read-only ps flags
            [ps_bin, "-axo", "pid=,ppid=,stat=,args="],
            capture_output=True,
            text=True,
            env={**os.environ, "LC_ALL": "C"},
            timeout=5,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    if proc.returncode != 0:
        return None

    ppid_map: dict[int, int] = {}
    args_map: dict[int, str] = {}
    for line in proc.stdout.splitlines():
        parts = line.strip().split(None, 3)
        if len(parts) < 4:
            continue
        raw_pid, raw_ppid, stat, cmd_args = parts
        if not (raw_pid.isdigit() and raw_ppid.isdigit()) or stat.startswith("Z"):
            continue
        p_int = int(raw_pid)
        ppid_map[p_int] = int(raw_ppid)
        args_map[p_int] = cmd_args

    # Exclude our own inspection process chain so a check run inside a session
    # does not false-detect its own ps/python command.
    skip_self: set[int] = set()
    cur = os.getpid()
    for _ in range(64):
        if cur <= 1:
            break
        skip_self.add(cur)
        nxt = ppid_map.get(cur)
        if nxt is None:
            break
        cur = nxt

    descendants: set[int] = {pid}
    changed = True
    while changed:
        changed = False
        for p_int, pp_int in ppid_map.items():
            if p_int not in descendants and pp_int in descendants:
                descendants.add(p_int)
                changed = True

    pty_dir_str = str(pty_runtime_dir) if pty_runtime_dir else ""
    pty_daemons: set[int] = set()
    for p_int, cmd_args in args_map.items():
        if _OPENCODE_PTY_DAEMON_RE.search(cmd_args):
            if p_int in descendants or (pty_dir_str and pty_dir_str in cmd_args):
                pty_daemons.add(p_int)

    for p_int, pp_int in ppid_map.items():
        if p_int == pid or p_int in skip_self or p_int in pty_daemons:
            continue
        if pp_int in pty_daemons:
            return True
        if pp_int == pid:
            cmd_args = args_map.get(p_int, "")
            first_tok = cmd_args.split(None, 1)[0] if cmd_args else ""
            base = Path(first_tok).name if first_tok else ""
            if _IDLE_SIDECAR_RE.search(base) or _MCP_SIDECAR_RE.search(cmd_args):
                continue
            return True
    return False


def service_idle(service: Path, expected_pid: int | None, exclude_session: str | None = None) -> bool:
    """Require the registered process, zero active sessions, no unfinished jobs, and no live PTY/background shells."""
    pid = (read_regular_json(service) or {}).get("pid")
    if type(pid) is not int or pid <= 1 or (expected_pid is not None and pid != expected_pid):
        return False
    endpoint = load_loopback_service(service)
    if not endpoint:
        return False
    url, headers = endpoint
    if _get_local(url, headers, "/api/info").get("pid") != pid:
        return False
    active = _get_local(url, headers, "/api/session/active").get("data")
    if not isinstance(active, dict):
        return False
    if exclude_session:
        if any(sid != exclude_session for sid in active):
            return False
    elif active != {}:
        return False
    jobs = _get_local(url, headers, "/api/experimental/job").get("data")
    if not (
        isinstance(jobs, list)
        and all(isinstance(job, dict) and job.get("status") in _TERMINAL_JOB_STATUSES for job in jobs)
    ):
        return False
    if not _shells_are_idle(url, headers):
        return False
    return _service_has_background_descendants(pid, service.parent / "pty") is False


def _is_non_loopback_bind(raw_url: str) -> str | None:
    """Return the bound hostname if raw_url targets a specific non-loopback host."""
    parsed = urlparse(raw_url.strip())
    host = parsed.hostname
    if not host or parsed.scheme not in ("http", "https"):
        return None
    if host in _LOOPBACK_HOSTS or _wildcard_loopback_host(host) is not None:
        return None
    return host


def _diagnose_service_url(raw_url: object) -> str:
    """Return a static reason code describing why a service URL failed loopback validation."""
    if not isinstance(raw_url, str) or not raw_url.strip():
        return "service_url_missing"
    if _is_non_loopback_bind(raw_url) is not None:
        return "service_non_loopback"
    return "service_invalid_url"


def diagnose_loopback_service_error(service_path: Path) -> str:
    """Return a fixed static reason code when load_loopback_service cannot load service_path."""
    # #aidevops:trust-boundary: static reason codes only; never leak paths, URLs, or secrets.
    path_checks = (
        (service_path.is_symlink(), "service_symlink"),
        (not service_path.exists(), "service_missing"),
        (not service_path.is_file(), "service_not_file"),
    )
    reason = next((code for failed, code in path_checks if failed), "")
    if reason:
        return reason
    data = read_regular_json(service_path)
    return "service_invalid_json" if data is None else _diagnose_service_url(data.get("url"))


def describe_loopback_service_error(service_path: Path, action: str) -> str:
    """Return an actionable message distinguishing offline vs non-loopback V2 service binds."""
    data = read_regular_json(service_path) or {}
    raw_url = data.get("url") if isinstance(data.get("url"), str) else ""
    host = _is_non_loopback_bind(raw_url)
    if host is not None:
        return (
            f"V2 service is bound to non-loopback host ({host}); refusing to send credentials off loopback. "
            f"Run this step before setting a mesh/interface hostname, or run `opencode2 service unset hostname && opencode2 service start` temporarily before {action}."
        )
    return f"V2 service is offline or not on loopback; start opencode2 before {action}."
