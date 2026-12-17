#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Detect and reconcile direct `browse` MCP overrides in V1/V2 OpenCode configs (GH#43209)."""

from __future__ import annotations

import datetime
import json
import os
import re
import stat
import sys
from typing import Any

KEY_BROWSE = "browse"
KEY_SERVERS = "servers"
LOC_V1 = "mcp.browse"
LOC_V2 = "mcp.servers.browse"
_JSONC_RE = re.compile(r'"(?:\\.|[^"\\])*"|//[^\n]*|/\*[\s\S]*?\*/')


def strip_jsonc(text: str) -> str:
    """Strip JSONC comments and trailing commas for read-only collision checks."""
    stripped = _JSONC_RE.sub(lambda m: m.group(0) if m.group(0).startswith('"') else "", text)
    return re.sub(r",(\s*[}\]])", r"\1", stripped)


def _command_parts(entry: Any) -> list[str]:
    cmd = entry.get("command") if isinstance(entry, dict) else None
    if isinstance(cmd, str):
        return cmd.split()
    return [p for p in cmd if isinstance(p, str)] if isinstance(cmd, list) else []


def is_aidevops_entry(entry: Any, location: str) -> bool:
    """Return True only when *entry* matches aidevops's lazy browse MCP registration."""
    parts = _command_parts(entry)
    uses_helper = any(p.endswith("opencode-browse-helper.sh") for p in parts)
    lazy = entry.get("disabled") is True if location == LOC_V2 else entry.get("enabled") is False
    return uses_helper and lazy


def is_direct_browse_install(entry: Any) -> bool:
    """Return True when *entry* invokes the bare `browse mcp` command directly."""
    parts = _command_parts(entry)
    if not parts or any("opencode-browse-helper.sh" in p for p in parts):
        return False
    return os.path.basename(os.path.expanduser(parts[0])) == KEY_BROWSE and "mcp" in parts[1:]


def _write_fd(path: str, payload: bytes, flags: int, mode: int) -> None:
    fd = os.open(path, flags, mode)
    try:
        os.write(fd, payload)
    finally:
        os.close(fd)


def create_backup(path: str, raw_bytes: bytes) -> str:
    """Create a timestamped 0600 backup beside *path*."""
    ts = datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    for suffix in range(1000):
        candidate = f"{path}.bak.{ts}" + (f".{suffix}" if suffix else "")
        try:
            _write_fd(candidate, raw_bytes, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
            return candidate
        except FileExistsError:
            continue
    raise RuntimeError(f"Could not allocate unique backup path for {path}")


def write_atomic(path: str, text: str) -> None:
    """Atomically replace *path* preserving mode (defaulting to 0600)."""
    mode = stat.S_IMODE(os.stat(path).st_mode) or 0o600
    tmp_path = f"{path}.tmp.{os.getpid()}"
    _write_fd(tmp_path, text.encode("utf-8"), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, mode)
    os.replace(tmp_path, path)


def _load_config(path: str) -> tuple[bytes, dict[str, Any] | None, bool, str]:
    try:
        with open(path, "rb") as fh:
            raw_bytes = fh.read()
        raw_text = raw_bytes.decode("utf-8")
    except OSError as exc:
        return b"", None, False, str(exc)
    for pure, text in ((True, raw_text), (False, strip_jsonc(raw_text))):
        try:
            parsed = json.loads(text)
            return raw_bytes, parsed if isinstance(parsed, dict) else None, pure, ""
        except json.JSONDecodeError:
            continue
    return raw_bytes, None, False, ""


def _find_collisions(mcp: dict[str, Any]) -> list[tuple[str, Any]]:
    checks = [
        (LOC_V1, mcp),
        (LOC_V2, mcp.get(KEY_SERVERS)),
    ]
    return [
        (loc, container[KEY_BROWSE])
        for loc, container in checks
        if isinstance(container, dict)
        and KEY_BROWSE in container
        and not is_aidevops_entry(container[KEY_BROWSE], loc)
    ]


def _warning_for(
    ctx: tuple[str, str, str, str], pure_json: bool, key_path: str, entry: Any
) -> str:
    mode, label, path, cli_name = ctx
    prefix = f"WARN\t{label} OpenCode config {path} has"
    if mode == "check":
        return f"{prefix} conflicting {key_path} entry overriding aidevops lazy browse MCP (fix: {cli_name} doctor --fix)"
    if mode == "auto-safe" and not is_direct_browse_install(entry):
        return f"{prefix} custom {key_path} entry differing from aidevops lazy browse MCP (review or run: {cli_name} doctor --fix)"
    if not pure_json:
        return f"{prefix} JSONC comments; remove {key_path} manually to restore aidevops lazy browse MCP"
    return ""


def _process_config(mode: str, label: str, path: str, cli_name: str) -> tuple[int, int]:
    raw_bytes, data, pure_json, err = _load_config(path)
    if err:
        print(f"WARN\tCould not read {label} OpenCode config {path}: {err}")
        return 0, 0
    mcp = data.get("mcp") if isinstance(data, dict) else None
    collisions = _find_collisions(mcp) if isinstance(mcp, dict) else []
    if not collisions or not isinstance(mcp, dict):
        return 0, 0

    ctx = (mode, label, path, cli_name)
    warnings = [w for k, e in collisions if (w := _warning_for(ctx, pure_json, k, e))]
    removable = [k for k, e in collisions if not _warning_for(ctx, pure_json, k, e)]
    for w in warnings:
        print(w)

    if removable:
        backup = create_backup(path, raw_bytes)
        for key_path in removable:
            (mcp[KEY_SERVERS] if key_path == LOC_V2 else mcp).pop(KEY_BROWSE, None)
        write_atomic(path, json.dumps(data, indent=2) + "\n")
        print(
            f"FIXED\tRemoved conflicting {', '.join(removable)} from {label} OpenCode config "
            f"{path} (backup: {backup})"
        )
    return len(warnings), len(removable)


def main(argv: list[str]) -> int:
    """Check or reconcile V1 and isolated V2 OpenCode configs."""
    if len(argv) < 5:
        print("WARN\tMissing arguments for browse MCP config reconciler")
        return 1
    mode, v1_root, v2_root, cli_name = argv[1:5]
    candidates = [
        (label, os.path.join(root, "opencode", name))
        for label, root in (("V1", v1_root), ("V2", v2_root))
        for name in ("opencode.json", "opencode.jsonc")
    ]
    seen: set[str] = set()
    unresolved = 0
    fixed = 0
    for label, path in candidates:
        if os.path.isfile(path) and (real := os.path.realpath(path)) not in seen:
            seen.add(real)
            u, f = _process_config(mode, label, path, cli_name)
            unresolved += u
            fixed += f
    if unresolved == 0 and fixed == 0:
        print("OK\tNo conflicting browse MCP overrides found in V1 or isolated V2 OpenCode configs")
    return 1 if unresolved > 0 else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
