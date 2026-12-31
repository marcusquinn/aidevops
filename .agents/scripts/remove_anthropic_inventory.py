#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Offline hints for /remove-anthropic. No profile contents or commands."""

import os
import re
import shutil
import sys
from pathlib import Path

CLAUDE_EXTENSION = "fcoeoabgfenejglbffodgkkbkcdhcgfn"
BROWSERS = {
    "Chrome": "Google/Chrome",
    "Brave Browser": "BraveSoftware/Brave-Browser",
    "Brave Browser Beta": "BraveSoftware/Brave-Browser-Beta",
    "Microsoft Edge": "Microsoft Edge",
    "Vivaldi": "Vivaldi",
    "Chromium": "Chromium",
}


def present(path: Path) -> bool:
    """Count a link as a candidate, without resolving its destination."""
    try:
        path.lstat()
    except FileNotFoundError:
        return False
    return True


def locations(label: str, *paths: Path) -> None:
    found = unknown = 0
    for path in paths:
        try:
            found += present(path)
        except OSError:
            unknown += 1
    print(f"{label}: {found} candidate(s), {unknown} unreadable")


def browser(label: str, root: Path) -> None:
    """Count default and numbered Chromium profiles without reading user data."""
    profiles = extensions = stores = unknown = 0
    try:
        if not present(root):
            print(f"{label}: standard root not found")
            return
        if root.resolve(strict=True) != root:
            print(f"{label}: linked root skipped")
            return
        for profile in root.iterdir():
            if not re.fullmatch(r"Default|Profile [0-9]+", profile.name):
                continue
            try:
                if profile.is_symlink() or not profile.is_dir():
                    unknown += 1
                    continue
                profiles += 1
                code = profile / "Extensions"
                data = profile / "IndexedDB"
                if code.is_symlink() or data.is_symlink():
                    unknown += 1
                    continue
                extensions += present(code / CLAUDE_EXTENSION)
                stores += present(data / "https_claude.ai_0.indexeddb.leveldb")
            except OSError:
                unknown += 1
    except (OSError, RuntimeError):
        unknown += 1
    print(
        f"{label}: profiles={profiles}, extension paths={extensions}, "
        f"Claude site stores={stores}, incomplete={unknown}"
    )


def macos(home: Path) -> None:
    support = home / "Library/Application Support"
    apps = home / "Applications"
    locations("Desktop app", Path("/Applications/Claude.app"), apps / "Claude.app")
    locations("Code URL handler", apps / "Claude Code URL Handler.app")
    locations("Desktop state (may contain history)", support / "Claude")
    locations(
        "ClaudeBar (shared utility)",
        Path("/Applications/ClaudeBar.app"),
        apps / "ClaudeBar.app",
    )
    for name, folder in BROWSERS.items():
        browser(name, support / folder)
        locations(f"{name} web app", apps / f"{name} Apps.localized/Claude.app")


def main() -> int:
    if len(sys.argv) != 1:
        print("Read-only inventory takes no arguments.", file=sys.stderr)
        return 2
    home = Path.home()
    print("Partial offline inventory. Candidates are not removal authority.")
    print("Claude command on PATH:", bool(shutil.which("claude")))
    locations("Native CLI", home / ".local/bin/claude", home / ".local/share/claude")
    locations("Claude state (preserve history)", home / ".claude", home / ".claude.json")
    keys = ("ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "CLAUDE_CODE_OAUTH_TOKEN")
    print("Provider environment key names present:", sum(k in os.environ for k in keys))
    if sys.platform == "darwin":
        macos(home)
    else:
        print("Apps and browsers not checked on this platform.")
    print(
        "Not checked: custom paths, other profiles, cookies, browser registrations, "
        "credential stores, provider routing, processes, scheduled jobs or remote services."
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
