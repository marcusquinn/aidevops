#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Loopback API active-session and background-shell capture for OpenCode V2 restart recovery (GH#43709)."""

from __future__ import annotations

import http.client
import os
from pathlib import Path
from typing import Callable

try:
    from .opencode_v2_restart_io import as_safe_id
    from .opencode_v2_service_idle import _TERMINAL_SHELL_STATUSES
    from .opencode_v2_service_io import _get_local, _get_local_status, load_loopback_service
except ImportError:
    from opencode_v2_restart_io import as_safe_id
    from opencode_v2_service_idle import _TERMINAL_SHELL_STATUSES
    from opencode_v2_service_io import _get_local, _get_local_status, load_loopback_service

AddObservation = Callable[[str, str, int], None]


def _collect_active_api(
    url: str,
    headers: dict[str, str],
    excluded: set[str],
    add_observation: AddObservation,
) -> None:
    try:
        active_payload = _get_local(url, headers, "/api/session/active").get("data")
    except (OSError, ValueError, http.client.HTTPException):
        return
    if not isinstance(active_payload, dict):
        return
    for raw_sid, meta in active_payload.items():
        sid = as_safe_id(raw_sid)
        if sid is None or sid in excluded:
            continue
        if isinstance(meta, dict) and meta.get("parentID"):
            continue
        add_observation(sid, "api_active", 0)


def _collect_shell_api(
    url: str,
    headers: dict[str, str],
    excluded: set[str],
    add_observation: AddObservation,
) -> None:
    try:
        shell_status, shell_payload = _get_local_status(url, headers, "/api/shell")
    except (OSError, ValueError, http.client.HTTPException):
        return
    if shell_status != 200 or not isinstance(shell_payload, dict):
        return
    raw_shells = shell_payload.get("data")
    items = list(raw_shells.values()) if isinstance(raw_shells, dict) else raw_shells
    if not isinstance(items, list):
        return
    for item in items:
        if not isinstance(item, dict):
            continue
        if str(item.get("status") or "").lower() in _TERMINAL_SHELL_STATUSES:
            continue
        sid = as_safe_id(item.get("sessionID") or item.get("session_id"))
        if sid is not None and sid not in excluded:
            add_observation(sid, "api_shell", 1)


def collect_loopback_candidates(
    service_file: Path,
    old_pid: int,
    excluded: set[str],
    add_observation: AddObservation,
) -> None:
    if os.environ.get("OPENCODE_V2_UPGRADE_SERVICE_PROBE_CMD"):
        return
    endpoint = load_loopback_service(service_file)
    if endpoint is None:
        return
    url, headers = endpoint
    try:
        info = _get_local(url, headers, "/api/info")
    except (OSError, ValueError, http.client.HTTPException):
        return
    if info.get("pid") != old_pid:
        return
    _collect_active_api(url, headers, excluded, add_observation)
    _collect_shell_api(url, headers, excluded, add_observation)
