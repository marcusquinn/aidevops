#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""GH#40976: tell program/location *_PATH env references from credential files."""
import os
import re
import stat

# A credential word anywhere in the name keeps the strict credential-file check.
CREDENTIAL_WORD = re.compile(r'(?:^|_)(?:KEY|TOKEN|SECRET|PASSWORD|PASS|CREDENTIALS?)(?:_|$)')


def program_or_location_path(name, value):
    """Return True for a *_PATH naming a directory or executable file.

    MCP launchers such as Codex's node_repl set NODE_REPL_NODE_PATH or
    CODEX_CLI_PATH to programs and directories that are world-readable by
    design, so the credential permission test would flag every one. Targets
    are resolved through symlinks (Homebrew/npm bins are links); metadata only,
    never content. *_FILE/*_CREDENTIALS and credential-word names stay strict.
    """
    if not name.endswith('_PATH') or CREDENTIAL_WORD.search(name):
        return False
    try:
        mode = os.stat(os.path.expanduser(value)).st_mode
    except (OSError, ValueError):
        return False  # Missing/uninspectable: the strict check decides.
    return stat.S_ISDIR(mode) or (stat.S_ISREG(mode) and bool(mode & 0o111))
