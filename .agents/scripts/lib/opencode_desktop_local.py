# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Local device and workspace discovery without starting any server or session."""
import socket
import subprocess
import sys
from pathlib import Path

from tabby_workspace_scope import eligible_path, is_buzz_path, workspace_root

from .opencode_v2_service_io import read_regular_json


def computer_name():
    if sys.platform == "darwin":
        for key in ("ComputerName", "LocalHostName"):
            result = subprocess.run(  # nosec B603 -- fixed system executable, two literal macOS keys
                ["/usr/sbin/scutil", "--get", key], capture_output=True, text=True, check=False, timeout=3)
            if result.returncode == 0 and result.stdout.strip():
                return result.stdout.strip()
    return socket.gethostname()


def registered():
    root = workspace_root()
    registry = Path.home() / ".config/aidevops/repos.json"
    seen = set()
    for entry in (read_regular_json(registry) or {}).get("initialized_repos", []):
        raw = entry.get("path")
        if not isinstance(raw, str) or not raw or not eligible_path(raw, root) or is_buzz_path(raw):
            continue
        path = Path(raw).expanduser().resolve()
        if path in seen or not (path / ".git").is_dir() or "_worktrees" in path.parts:
            continue
        seen.add(path)
        yield path, entry
