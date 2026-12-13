# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

"""Scalar, header, and prose retry-duration parsers for provider errors (GH#42875)."""

from __future__ import annotations

import math
import re
from datetime import datetime, timezone
from email.utils import parsedate_to_datetime
from typing import Any, Iterable

from headless_runtime_provider_events import QUOTA_EVENT_MARKERS, QUOTA_EVENT_NAMES

# Cap parsed provider reset durations at 8 days (matches openai-usage-limit.mjs).
MAX_RESET_SECONDS = 8 * 24 * 60 * 60

PROSE_RETRY_PATTERNS = (
    (re.compile(r"(?:retry after|try again in)\s+(\d+)\s*(?:second|seconds|sec|secs|s)\b", re.I), 1),
    (re.compile(r"(?:retry after|try again in)\s+(\d+)\s*(?:minute|minutes|min|mins|m)\b", re.I), 60),
    (re.compile(r"(?:retry after|try again in)\s+(\d+)\s*(?:hour|hours|hr|hrs|h)\b", re.I), 3600),
    (re.compile(r"(?:retry after|try again in)\s+(\d+)\s*(?:day|days|d)\b", re.I), 86400),
)

RESETS_AT_RE = re.compile(r"""(?:"resets_at"|\bresets_at)\s*[=:]\s*"?([^",\s}]+)"?""", re.I)
RESETS_IN_RE = re.compile(r"""(?:"resets_in_seconds"|\bresets_in_seconds)\s*[=:]\s*"?(\d+(?:\.\d+)?)"?""", re.I)
LIMIT_WINDOW_RE = re.compile(r"""(?:"limit_window_minutes"|\blimit_window_minutes)\s*[=:]\s*"?(\d+(?:\.\d+)?)"?""", re.I)
CODEX_HEADER_KEY_RE = re.compile(r"x-codex-([a-z0-9_-]+)-(reset-after-seconds|used-percent)", re.I)
CODEX_HEADER_TEXT_RE = re.compile(
    r"""x-codex-([a-z0-9_-]+)-(reset-after-seconds|used-percent)\s*["']?\s*[=:]\s*["']?(\d+(?:\.\d+)?)""",
    re.I,
)
RETRY_AFTER_JSON_RE = re.compile(r""""retry-after"\s*:\s*(?:"([^"\r\n]+)"|(\d+))""", re.I)
RETRY_AFTER_LINE_RE = re.compile(r"""^\s*retry-after\s*:\s*([^\r\n]+)$""", re.I | re.M)
HTTP_429_RE = re.compile(r"\b429\b")


def clamp_seconds(value: int) -> int:
    return min(value, MAX_RESET_SECONDS) if value > 0 else 0


def parse_positive_number(value: Any) -> float | None:
    if isinstance(value, bool) or value is None:
        return None
    try:
        parsed = float(value)
    except (TypeError, ValueError):
        return None
    return parsed if math.isfinite(parsed) and parsed > 0 else None


def parse_resets_at_delta(value: Any, now_epoch: int) -> int:
    numeric = parse_positive_number(value)
    epoch: int | None = None
    if numeric is not None:
        raw_epoch = int(numeric)
        epoch = raw_epoch // 1000 if raw_epoch > 10_000_000_000 else raw_epoch
    elif isinstance(value, str) and value.strip():
        try:
            dt = datetime.fromisoformat(value.strip().replace("Z", "+00:00"))
            epoch = int((dt if dt.tzinfo else dt.replace(tzinfo=timezone.utc)).timestamp())
        except ValueError:
            epoch = None
    return clamp_seconds(epoch - now_epoch) if epoch is not None and epoch > now_epoch else 0


def parse_retry_after_header_value(raw_value: Any, now_epoch: int) -> int:
    numeric = parse_positive_number(raw_value)
    if numeric is not None:
        return clamp_seconds(int(numeric))
    cleaned = raw_value.strip() if isinstance(raw_value, str) else ""
    try:
        dt = parsedate_to_datetime(cleaned) if cleaned else None
    except (TypeError, ValueError):
        dt = None
    if dt is None:
        return 0
    aware = dt if dt.tzinfo else dt.replace(tzinfo=timezone.utc)
    return clamp_seconds(int(aware.timestamp()) - now_epoch)


def _select_codex_window_seconds(resets: dict[str, int], used_pcts: dict[str, float]) -> int:
    exhausted = [secs for win, secs in resets.items() if secs > 0 and used_pcts.get(win, 0.0) >= 100.0]
    if exhausted:
        return clamp_seconds(max(exhausted))
    primary = resets.get("primary", 0)
    positive = [secs for secs in resets.values() if secs > 0]
    chosen = primary if primary > 0 else (max(positive) if positive else 0)
    return clamp_seconds(chosen)


def _codex_reset_from_triples(triples: Iterable[tuple[str, str, Any]]) -> int:
    resets: dict[str, int] = {}
    used_pcts: dict[str, float] = {}
    for window, metric, raw_val in triples:
        parsed = parse_positive_number(raw_val)
        if parsed is None:
            continue
        if metric == "reset-after-seconds":
            resets[window] = max(resets.get(window, 0), int(parsed))
        else:
            used_pcts[window] = max(used_pcts.get(window, 0.0), parsed)
    return _select_codex_window_seconds(resets, used_pcts)


def codex_reset_from_headers(headers: dict[str, Any]) -> int:
    triples = [
        (match.group(1).lower(), match.group(2).lower(), raw_val)
        for raw_key, raw_val in headers.items()
        for match in (CODEX_HEADER_KEY_RE.fullmatch(str(raw_key)),)
        if match
    ]
    return _codex_reset_from_triples(triples)


def codex_reset_from_text(text: str) -> int:
    triples = [
        (match.group(1).lower(), match.group(2).lower(), match.group(3))
        for match in CODEX_HEADER_TEXT_RE.finditer(text)
    ]
    return _codex_reset_from_triples(triples)


def has_quota_marker(text: str) -> bool:
    lowered = text.lower()
    return any(token in lowered for token in QUOTA_EVENT_MARKERS + QUOTA_EVENT_NAMES)
