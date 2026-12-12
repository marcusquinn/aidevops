# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Bounded installed-metadata and controller-store queries for hoisted cloning."""

import json
import os
from pathlib import Path
import re
import subprocess  # nosec B404 -- fixed read-only pnpm store query, no shell.

from _worktree_dependency_identity import Rejected, regular_bytes


def _unique_fields(pairs):
    fields = dict(pairs)
    if len(fields) != len(pairs):
        raise ValueError("duplicate metadata key")
    return fields


def _store_value(text):
    # pnpm 10 can serialize the entire .modules.yaml document as JSON.
    if text.lstrip().startswith("{"):
        return json.loads(text, object_pairs_hook=_unique_fields).get("storeDir")
    fields = re.findall(r"^storeDir:(.*)$", text, re.MULTILINE)
    if len(fields) != 1:
        raise ValueError("missing or duplicate store")
    value = fields[0].strip()
    if value.startswith('"'):
        return json.loads(value)
    if value.startswith("'") and value.endswith("'"):
        return value[1:-1].replace("''", "'")
    if any(char in value for char in "#{}[]&*!|>\"'"):
        raise ValueError("unsupported scalar")
    return value


def installed_store(modules):
    """Read a bounded trusted scalar, never use installed metadata as argv authority."""
    try:
        text = regular_bytes(modules / ".modules.yaml", limit=1024 * 1024).decode("utf-8")
        value = _store_value(text)
        if (not isinstance(value, str) or not value.startswith("/")
                or any(ord(char) < 32 for char in value)):
            raise ValueError("invalid store")
        return Path(os.path.normpath(value))
    except (ValueError, OSError, Rejected, RecursionError):
        raise Rejected("hoisted-store-metadata-invalid") from None


def controller_store(pnpm, directory):
    """Resolve configuration independently of the installed tree; never log output."""
    try:
        result = subprocess.run(  # nosec B603 -- resolved pnpm and fixed read-only argv.
            [pnpm, "store", "path", "--silent"], cwd=directory,
            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
            timeout=10, check=True, text=True)
        value = result.stdout.strip()
        if (len(value) > 8192 or not value.startswith("/")
                or any(ord(char) < 32 for char in value)):
            raise ValueError("invalid store query")
        return Path(os.path.normpath(value))
    except (ValueError, OSError, subprocess.SubprocessError):
        raise Rejected("hoisted-store-query-failed") from None
