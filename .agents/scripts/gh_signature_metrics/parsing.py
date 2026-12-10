# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Timestamp, numeric, and semver parsing helpers."""

from __future__ import annotations

import re
from datetime import datetime, timezone
from typing import Any

_SEMVER_RE = re.compile(r"\b(\d+\.\d+\.\d+)\b")


def to_int(value: Any) -> int:
    if isinstance(value, bool):
        return 0
    if isinstance(value, (int, float)):
        return int(value)
    if isinstance(value, str):
        try:
            return int(float(value.strip()))
        except ValueError:
            return 0
    return 0


def _numeric_ts_ms(num: int) -> int:
    if num <= 0:
        return 0
    if num >= 10**18:
        return num // 10**6
    if num >= 10**15:
        return num // 10**3
    return num if num >= 10**12 else num * 1000


def _iso_ts_ms(text: str) -> int:
    if text.isdigit():
        return _numeric_ts_ms(int(text))
    try:
        dt = datetime.fromisoformat(text.replace("Z", "+00:00"))
        if dt.tzinfo is None:
            dt = dt.replace(tzinfo=timezone.utc)
        return int(dt.timestamp() * 1000)
    except ValueError:
        return 0


def parse_ts_ms(raw: Any) -> int:
    if isinstance(raw, bool) or raw is None:
        return 0
    if isinstance(raw, (int, float)):
        return _numeric_ts_ms(int(raw))
    if isinstance(raw, str) and raw.strip():
        return _iso_ts_ms(raw.strip())
    return 0


def extract_semver(raw: Any) -> str:
    if not isinstance(raw, str):
        return ""
    match = _SEMVER_RE.search(raw)
    return match.group(1) if match else ""
