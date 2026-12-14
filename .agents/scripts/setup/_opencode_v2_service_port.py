# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Seed a non-ephemeral OpenCode V2 service.json port (GH#42959)."""

import os

DEFAULT_PORT = 4097


def resolve_default_port():
    """OpenCode V2 itself defaults to 49374 (macOS ephemeral range)."""
    raw = os.environ.get('AIDEVOPS_OPENCODE_V2_PORT', '').strip()
    port = int(raw) if raw.isdecimal() else 0
    return port if 0 < port < 65536 else DEFAULT_PORT


def seed_service_port(service_path, load_dict, write_json):
    """Seed service.json "port" when unset; never overwrite explicit config.

    Returns None when skipped, True when written, False when the write failed.
    """
    if not service_path or os.path.islink(service_path):
        return None
    # Reject a symlinked config dir (would redirect writes to e.g. the global
    # config). Ancestors above it may legitimately be links (/var, /tmp).
    parent = os.path.dirname(service_path)
    if parent and os.path.islink(parent):
        return None
    data = load_dict(service_path) if os.path.lexists(service_path) else {}
    if data is None or 'port' in data:
        return None
    os.makedirs(parent, mode=0o700, exist_ok=True)
    return bool(write_json(service_path, {**data, 'port': resolve_default_port()}))
