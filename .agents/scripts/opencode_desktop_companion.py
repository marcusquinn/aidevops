# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Local, opt-in OpenCode Desktop companion. No access to Desktop's private DB."""

from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
from http.client import HTTPConnection, HTTPException, HTTPSConnection
from pathlib import Path
from urllib.parse import urlsplit

from lib.opencode_desktop_acp import antigravity
from lib.opencode_desktop_local import computer_name, registered
from lib.opencode_v2_service_io import load_loopback_service
from tabby_colour_utils import generate_tab_colour, hex_to_hsl, hue_distance
from tabby_workspace_scope import workspace_root

HOME = Path.home()
STATE = HOME / ".aidevops"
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


def fill_colour(project, shade):
    # Re-read before mutation. Never replace an avatar, logo or hand-picked hue.
    fresh = next((p for p in api("GET", "/api/project") if p["id"] == project["id"]), {})
    if fresh.get("canonical") != project["canonical"] or any((fresh.get("icon") or {}).values()):
        return "changed"
    if not re.fullmatch(r"[A-Za-z0-9_-]+", project["id"]):
        raise ValueError("Invalid project ID")
    saved = api("PATCH", "/api/project/" + project["id"], {"icon": {"color": shade}})
    if saved.get("icon", {}).get("color") != shade:
        raise ValueError("Project colour write not confirmed")
    return "applied"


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
            status = fill_colour(project, shade)
        result.append({"directory": str(path), "name": str(path.relative_to(workspace_root())),
                       "colour": colour, "native": icon.get("color") or shade, "status": status,
                       "maintenance": entry.get("maintenance") is not False,
                       "pulse": entry.get("pulse") is True,
                       "pinned": entry.get("opencode_pin") is True})
    return sorted(result, key=lambda row: (not row["pinned"], row["name"].casefold()))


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
        result = {"name": computer_name(), "version": api("GET", "/api/info")["version"]}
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
