# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Local, opt-in OpenCode Desktop companion. No access to Desktop's private DB."""

from __future__ import annotations

import argparse
import json
import os
import re
import socket
import subprocess
import sys
from http.client import HTTPConnection, HTTPException, HTTPSConnection
from pathlib import Path
from urllib.parse import urlsplit

from lib.opencode_v2_service_io import load_loopback_service, read_regular_json
from tabby_colour_utils import generate_tab_colour, hex_to_hsl, hue_distance
from tabby_workspace_scope import eligible_path, is_buzz_path, workspace_root

HOME = Path.home()
STATE = HOME / ".aidevops"
CONFIG = HOME / ".config/aidevops"
REGISTRY = CONFIG / "repos.json"
HUES = {"red": 0, "orange": 30, "yellow": 55, "green": 125, "cyan": 185,
        "blue": 220, "purple": 275, "pink": 330}


def api(method, path, body=None):
    """Use only the managed service; do not follow redirects or environment proxies."""
    root = Path(os.getenv("AIDEVOPS_OPENCODE_V2_ROOT") or STATE / "runtimes/opencode-v2")
    service = load_loopback_service(root / "state/opencode/service.json")
    if not service:
        raise ValueError("Managed OpenCode 2 loopback service unavailable")
    url, headers = service
    parsed = urlsplit(url)
    transport = HTTPSConnection if parsed.scheme == "https" else HTTPConnection
    conn = transport(parsed.hostname, parsed.port, timeout=12)
    try:
        headers["Content-Type"] = "application/json"
        conn.request(method, path, None if body is None else json.dumps(body), headers)
        response = conn.getresponse()
        if not 200 <= response.status < 300:
            raise ValueError(f"OpenCode {method} rejected ({response.status})")
        data = json.loads(response.read(16 * 1024 * 1024))
        return data.get("data", data) if isinstance(data, dict) else data
    finally:
        conn.close()


def registered():
    root = workspace_root()
    seen = set()
    for entry in (read_regular_json(REGISTRY) or {}).get("initialized_repos", []):
        raw = entry.get("path")
        if not isinstance(raw, str) or not raw or not eligible_path(raw, root) or is_buzz_path(raw):
            continue
        path = Path(raw).expanduser().resolve()
        if path in seen or not (path / ".git").is_dir() or "_worktrees" in path.parts:
            continue
        seen.add(path)
        yield path, entry


def projects(apply=False):
    known = {Path(row["canonical"]).resolve(): row for row in api("GET", "/api/project")
             if row.get("canonical")}
    result = []
    for path, entry in registered():
        project = known.get(path, {})
        icon = project.get("icon") or {}
        colour = generate_tab_colour(str(path))
        hue = hex_to_hsl(colour)[0]
        preferred = entry.get("opencode_color")
        shade = preferred if preferred in (*HUES, "gray") else min(
            HUES, key=lambda name: hue_distance(hue, HUES[name]))
        status = "available"
        if project:
            status = "preserved" if any(icon.values()) else "pending"
        if apply and status == "pending":
            # Re-read before mutation. Never replace an avatar, logo or hand-picked hue.
            fresh = next((p for p in api("GET", "/api/project") if p["id"] == project["id"]), {})
            if fresh.get("canonical") != project["canonical"] or any((fresh.get("icon") or {}).values()):
                status = "changed"
            elif re.fullmatch(r"[A-Za-z0-9_-]+", project["id"]):
                saved = api("PATCH", "/api/project/" + project["id"], {"icon": {"color": shade}})
                if saved.get("icon", {}).get("color") != shade:
                    raise ValueError("Project colour write not confirmed")
                status = "applied"
        result.append({"directory": str(path), "name": str(path.relative_to(workspace_root())),
                       "colour": colour, "native": icon.get("color") or shade, "status": status,
                       "pinned": entry.get("opencode_pin") is True})
    return sorted(result, key=lambda row: (not row["pinned"], row["name"].casefold()))


def check_cloud(directory):
    # #aidevops:trust-boundary — never pass private workspaces or host credentials to ACP.
    if (os.getenv("AIDEVOPS_RUNTIME_POLICY") or os.getenv("AIDEVOPS_PRIVATE_WORKLOAD", "0") != "0"
            or os.getenv("AIDEVOPS_SESSION_ORIGIN") in ("triage", "model-replay")
            or not Path(directory).is_absolute()):
        raise ValueError("Cloud agent unavailable for this context")
    dirs = {CONFIG, Path(os.getenv("XDG_CONFIG_HOME") or HOME / ".config") / "aidevops"}
    for config in dirs:
        file = config / "local-only-roots.json"
        if not file.exists() and not file.is_symlink():
            continue
        info = file.lstat()
        roots = (read_regular_json(file) or {}).get("roots")
        if (info.st_uid != os.getuid() or info.st_mode & 0o777 != 0o600 or info.st_size > 65536
                or not isinstance(roots, list) or len(roots) > 256):
            raise ValueError("Invalid private roots policy")
        for root in roots:
            if not isinstance(root, str) or not Path(root).is_absolute():
                raise ValueError("Invalid private root")
            if Path(directory).resolve().is_relative_to(Path(root).resolve()):
                raise ValueError("Protected workspace")


def antigravity(action, directory):
    check_cloud(directory)
    from _agy_consultant_io import find_agy_bin
    from _agy_consultant_probe import probe_status

    binary = find_agy_bin()
    if not binary or not os.path.isabs(binary):
        raise ValueError("Install and sign in to agy first")
    if action == "quota":
        status = probe_status(agy_bin=binary)
        return {name: group.get("min_remaining_fraction") for name, group in status["groups"].items()}
    scratch = STATE / ".agent-workspace" / "work" / "desktop-acp"
    scratch.mkdir(parents=True, exist_ok=True, mode=0o700)
    if scratch.is_symlink() or scratch.stat().st_uid != os.getuid() or scratch.stat().st_mode & 0o077:
        raise ValueError("Unsafe ACP directory")
    check_cloud(scratch)
    os.chdir(scratch)
    # The client uses this one directory for session/new and session/load. No
    # project name, active transcript, credentials or extra MCP servers are seeded.
    env = {k: os.environ[k] for k in ("HOME", "USER", "LANG", "PATH", "SHELL", "TMPDIR") if k in os.environ}
    print(json.dumps({"workspace": str(scratch)}), flush=True)
    os.execve(binary, [binary, "acp", "--stdio", "--disable-telemetry", "--sandbox",
                       "--include-default-customizations=false"], env)


def device():
    name = socket.gethostname()
    if sys.platform == "darwin":
        for key in ("ComputerName", "LocalHostName"):
            result = subprocess.run(["/usr/sbin/scutil", "--get", key], capture_output=True,
                                    text=True, check=False, timeout=3)
            if result.returncode == 0 and result.stdout.strip():
                name = result.stdout.strip()
                break
    return {"name": name, "version": api("GET", "/api/info")["version"]}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="action", required=True)
    commands.add_parser("device")
    for name in ("projects", "colours"):
        sub = commands.add_parser(name)
        if name == "colours":
            sub.add_argument("--apply", action="store_true", help="Fill missing native colours only")
    for name in ("acp", "quota"):
        commands.add_parser(name).add_argument("directory")
    for name in ("routines", "run", "receipt", "sync", "pause", "resume"):
        sub = commands.add_parser(name)
        sub.add_argument("directory")
        if name != "routines":
            sub.add_argument("routine")
        if name == "sync":
            sub.add_argument("--session", default=os.getenv("OPENCODE_SESSION_ID"))
        if name in ("run", "sync", "pause", "resume"):
            sub.add_argument("--apply", action="store_true")
    args = parser.parse_args()
    if args.action == "device":
        result = device()
    elif args.action in ("projects", "colours"):
        result = projects(getattr(args, "apply", False))
    elif args.action in ("acp", "quota"):
        result = antigravity(args.action, args.directory)
    else:
        from lib.opencode_desktop_routines import dispatch
        result = dispatch(args, registered(), api)
    print(json.dumps(result))


if __name__ == "__main__":
    try:
        main()
    except (ValueError, KeyError, OSError, HTTPException, TypeError, subprocess.SubprocessError) as exc:
        print(f"Desktop companion: {exc}", file=sys.stderr)
        sys.exit(1)
