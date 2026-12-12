#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Render agy's window title from its JSON stdin, without touching conversations."""

from __future__ import annotations

import json
import os
import re
import sys
from typing import Any

from _antigravity_session_bus_io import bus_disabled, session_id_for


def session_address(session_id: str) -> str:
    """Match the session bus's case-insensitive, six-alphanumeric target."""
    if bus_disabled() or os.environ.get("AIDEVOPS_SESSION_TITLE_ID", "").strip().lower() in {"false", "0"}:
        return ""
    if not session_id.startswith("agy_") or not re.fullmatch(r"[A-Za-z0-9]{6}", session_id[-6:]):
        return ""
    return "@" + session_id[-6:].lower()


def window_title(payload: dict[str, Any]) -> str:
    # The CLI's session_id is NOT the conversationId used by lifecycle hooks.
    address = session_address(session_id_for(payload.get("conversation_id")))
    title = str(payload.get("conversation_title") or "")
    title = " ".join("".join(c if c.isprintable() else " " for c in title).split())
    title = re.sub(r"(?: · @[A-Za-z0-9]{6})+$", "", title) or "Antigravity"
    if len(title) > 60:
        title = title[:59] + "…"
    return f"{title} · {address}" if address else title


if __name__ == "__main__":
    try:
        data = json.load(sys.stdin)
    except (ValueError, OSError):
        data = {}
    print(window_title(data if isinstance(data, dict) else {}))
