# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Atomic file writes and disabled-by-default MCP reconciliation for Antigravity setup.

Used by ``antigravity-setup.py``. Python 3.9+, standard library only.
"""

import copy
import json
import os
from pathlib import Path
import tempfile

LAUNCHER = str(Path.home() / ".aidevops" / "agents" / "scripts" / "browser-mcp-launcher.sh")
MCP_DEFAULTS = {
    "context7": {"command": "npx", "args": ["-y", "@upstash/context7-mcp@latest"], "timeoutSeconds": 60},
    "playwright": {"command": "bash", "timeoutSeconds": 60,
                   "args": [LAUNCHER, "playwright", "npx", "-y", "@playwright/mcp@0.0.79",
                            "--headless", "--isolated"]},
    "shadcn": {"command": "npx", "args": ["-y", "shadcn@latest", "mcp"], "timeoutSeconds": 60},
    "openapi-search": {"serverUrl": "https://openapi-mcp.openapisearch.com/mcp"},
    "cloudflare-api": {"serverUrl": "https://mcp.cloudflare.com/mcp"},
}


def write_changed(path, text, default_mode=0o644):
    """Atomically update an owned file, preserving mode and detecting races."""
    original = path.read_bytes() if path.exists() else None
    if original == text.encode():
        return False
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, temporary = tempfile.mkstemp(prefix=".aidevops-", dir=path.parent)
    try:
        with os.fdopen(fd, "w") as output:
            output.write(text)
            output.flush()
            os.fchmod(output.fileno(), path.stat().st_mode & 0o777 if path.exists() else default_mode)
        if (path.read_bytes() if path.exists() else None) != original:
            raise ValueError("destination changed concurrently; retry setup")
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)
    return True


def json_text(data):
    return json.dumps(data, indent=2) + "\n"


def reconcile_mcp(data):
    """Add missing shared defaults disabled; never alter user entries or choices."""
    desired = copy.deepcopy(data)
    servers = desired.setdefault("mcpServers", {})
    if not isinstance(servers, dict):
        raise ValueError("mcpServers is not an object")
    messages = []
    for name, default in MCP_DEFAULTS.items():
        if name not in servers:
            servers[name] = dict(copy.deepcopy(default), disabled=True)
            messages.append(f"{name}: added disabled; enable explicitly when needed")
    return desired, messages


def install_mcp(config_dir):
    path = config_dir / "mcp_config.json"
    text = path.read_text() if path.exists() else ""
    data = json.loads(text) if text.strip() else {}
    if not isinstance(data, dict):
        raise ValueError("mcp_config.json is not a JSON object")
    desired, messages = reconcile_mcp(data)
    if desired == data:
        print("Antigravity MCP configuration already reconciled")
        return
    for message in messages:
        print(f"Antigravity: {message}")
    write_changed(path, json_text(desired), default_mode=0o600)
