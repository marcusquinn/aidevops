#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Screen inherited Git environment that could redirect `git init` writes (GH#41744).

Split from `canonical_git_init.py` to keep each module small.
"""

from __future__ import annotations

import os
import re
import shlex
from pathlib import Path

# A null-device config file can only remove configuration, so hermetic
# sandboxes that set it are not redirects (GH#41755).
_NULL_CONFIG_ENV = frozenset({"GIT_CONFIG_GLOBAL", "GIT_CONFIG_SYSTEM"})
# `-c` keys that change what init copies in or loads (GH#41733): parity with
# `--template` and GIT_TEMPLATE_DIR, includes that could set them, and
# `core.worktree` defensively. Git section and variable names are case-insensitive.
REDIRECT_CONFIG = re.compile(
    r"init\.templatedir|core\.worktree|include\..*|includeif\..*", re.IGNORECASE
)
_CONFIG_FILE_RISK = re.compile(
    r"templatedir|worktree|^\s*\[\s*include", re.IGNORECASE | re.MULTILINE
)


_MAX_CONFIG_COUNT = 1000


def _env_config_keys() -> list[str]:
    """Config keys injected through GIT_CONFIG_PARAMETERS / GIT_CONFIG_COUNT."""
    keys: list[str] = []
    try:
        keys.extend(t.partition("=")[0] for t in shlex.split(os.environ.get("GIT_CONFIG_PARAMETERS", "")))
    except ValueError:
        keys.append("<unparseable GIT_CONFIG_PARAMETERS>")
    count = os.environ.get("GIT_CONFIG_COUNT", "")
    if count.isdigit() and int(count) <= _MAX_CONFIG_COUNT:
        for i in range(int(count)):
            key = os.environ.get(f"GIT_CONFIG_KEY_{i}")
            if not key or f"GIT_CONFIG_VALUE_{i}" not in os.environ:
                keys.append("<missing indexed config entry>")
                break
            keys.append(key)
    elif count:
        keys.append("<invalid GIT_CONFIG_COUNT>")
    return keys


def _config_file_redirects(value: str) -> bool:
    """Whether a config file named by env sets a key that changes init's writes."""
    # Git resolves a relative path after `git init D` changes directory, so
    # screening from this process's directory would read a different file.
    if not os.path.isabs(value):
        return True
    try:
        # utf-8-sig drops a leading BOM, which Git ignores but the regex would not.
        text = Path(value).read_text(encoding="utf-8-sig", errors="replace")
    except OSError:
        return True
    return bool(_CONFIG_FILE_RISK.search(text))


def redirects(name: str) -> bool:
    """Whether inherited variable `name` can change what `git init` writes.

    Session-injected config (signing, identity, safe.directory) does not move
    init's destination or template, so it is screened by key rather than refused
    wholesale (GH#41768).
    """
    value = os.environ.get(name)
    if not value or (name in _NULL_CONFIG_ENV and value == os.devnull):
        return False
    #aidevops:trust-boundary: only configuration proven free of template,
    # worktree and include keys is accepted; unreadable or unparseable is refused.
    if name in ("GIT_CONFIG_PARAMETERS", "GIT_CONFIG_COUNT"):
        return any(
            key.startswith("<") or REDIRECT_CONFIG.fullmatch(key)
            for key in _env_config_keys()
        )
    if name in _NULL_CONFIG_ENV:
        return _config_file_redirects(value)
    return True
