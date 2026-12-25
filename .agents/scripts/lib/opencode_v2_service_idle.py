# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""OpenCode V2 service background shell and descendant idle checks (GH#43690)."""

from __future__ import annotations

from collections.abc import Callable
import os
from pathlib import Path
import re
import subprocess  # nosec B404 -- read-only portable ps inspection
from typing import TYPE_CHECKING, Any

_TERMINAL_SHELL_STATUSES = frozenset({"completed", "exited", "stopped", "error", "cancelled"})
_IDLE_SIDECAR_RE = re.compile(
    r"(?:^|[/:])(?:ps|awk|gawk|mawk|.*-language-server|gopls|rust-analyzer|clangd|zls|jdtls|sourcekit-lsp|based?pyright.*)$"
)
_MCP_SIDECAR_RE = re.compile(r"(?:^|[/\s])(?:mcp-server|@modelcontextprotocol|context7-mcp)")
_OPENCODE_PTY_DAEMON_RE = re.compile(r"(?:^|[/\s])opencode-pty(?=\s).*\sdaemon(?:\s|$)")

if TYPE_CHECKING:
    GetStatusFn = Callable[[str, dict[str, str], str], tuple[int, dict[str, Any] | None]]


def _shell_entry_is_terminal(entry: object) -> bool:
    return isinstance(entry, dict) and str(entry.get("status") or "").lower() in _TERMINAL_SHELL_STATUSES


def shells_are_idle(get_status: GetStatusFn, url: str, headers: dict[str, str]) -> bool:
    """Require a successful shell inventory containing only terminal entries."""
    status, payload = get_status(url, headers, "/api/shell")
    if status != 200 or not isinstance(payload, dict):
        return False
    data = payload.get("data")
    items = list(data.values()) if isinstance(data, dict) else data
    return isinstance(items, list) and all(_shell_entry_is_terminal(entry) for entry in items)


def _read_process_table() -> tuple[dict[int, int], dict[int, str]] | None:
    """Read (ppid_map, args_map) for live non-zombie processes via portable ps."""
    try:
        proc = subprocess.run(  # nosec B603,B607 -- fixed read-only ps flags resolved via PATH
            ["ps", "-axo", "pid=,ppid=,stat=,args="],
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
        if raw_pid.isdigit() and raw_ppid.isdigit() and not stat.startswith("Z"):
            p_int = int(raw_pid)
            ppid_map[p_int] = int(raw_ppid)
            args_map[p_int] = cmd_args
    return ppid_map, args_map


def _self_ancestor_pids(ppid_map: dict[int, int]) -> set[int]:
    """Return this process and its ancestors so self-inspection is never a blocker."""
    skip_self: set[int] = set()
    cur: int | None = os.getpid()
    for _ in range(64):
        if cur is None or cur <= 1:
            break
        skip_self.add(cur)
        cur = ppid_map.get(cur)
    return skip_self


def _descendant_pids(root_pid: int, ppid_map: dict[int, int]) -> set[int]:
    """Return root_pid plus all recursive child PIDs present in ppid_map."""
    descendants: set[int] = {root_pid}
    changed = True
    while changed:
        changed = False
        for p_int, pp_int in ppid_map.items():
            if p_int not in descendants and pp_int in descendants:
                descendants.add(p_int)
                changed = True
    return descendants


def _find_pty_daemons(args_map: dict[int, str], descendants: set[int], pty_dir_str: str) -> set[int]:
    """Locate opencode-pty daemon PIDs tied to the service tree or runtime dir."""
    return {
        p_int
        for p_int, cmd_args in args_map.items()
        if _OPENCODE_PTY_DAEMON_RE.search(cmd_args)
        and (p_int in descendants or (bool(pty_dir_str) and pty_dir_str in cmd_args))
    }


def _is_idle_sidecar(cmd_args: str) -> bool:
    first_tok = cmd_args.split(None, 1)[0] if cmd_args else ""
    base = Path(first_tok).name if first_tok else ""
    return bool(_IDLE_SIDECAR_RE.search(base) or _MCP_SIDECAR_RE.search(cmd_args))


def _is_live_background_child(
    p_int: int,
    pp_int: int,
    root_pid: int,
    pty_daemons: set[int],
    args_map: dict[int, str],
) -> bool:
    if pp_int in pty_daemons:
        return True
    return pp_int == root_pid and not _is_idle_sidecar(args_map.get(p_int, ""))


def service_has_background_descendants(pid: int, pty_runtime_dir: Path | None = None) -> bool | None:
    """Return True if pid (or its opencode-pty daemon) owns live background jobs, False if none, None on error."""
    table = _read_process_table()
    if table is None:
        return None
    ppid_map, args_map = table
    skip_self = _self_ancestor_pids(ppid_map)
    descendants = _descendant_pids(pid, ppid_map)
    pty_daemons = _find_pty_daemons(args_map, descendants, str(pty_runtime_dir) if pty_runtime_dir else "")
    excluded = skip_self | pty_daemons | {pid}
    return any(
        p_int not in excluded and _is_live_background_child(p_int, pp_int, pid, pty_daemons, args_map)
        for p_int, pp_int in ppid_map.items()
    )
