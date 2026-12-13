#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

"""Extract trusted retry/reset durations from provider failure logs (GH#42875).

Parses Codex/OpenAI quota reset payloads (`resets_at`, `resets_in_seconds`,
`X-Codex-*-Reset-After-Seconds`, `Retry-After`, `limit_window_minutes`) and
legacy prose hints strictly from trusted error channels so untrusted assistant
or tool output inside OpenCode JSONL streams cannot poison backoff duration.
"""

from __future__ import annotations

import json
import math
import re
import sys
import time
from datetime import datetime, timezone
from email.utils import parsedate_to_datetime
from pathlib import Path
from typing import Any

from headless_runtime_provider_events import (
    QUOTA_EVENT_MARKERS,
    QUOTA_EVENT_NAMES,
    trusted_legacy_record,
    trusted_plaintext,
)

# Cap parsed provider reset durations at 8 days (matches openai-usage-limit.mjs).
MAX_RESET_SECONDS = 8 * 24 * 60 * 60

PROSE_RETRY_PATTERNS = (
    (re.compile(r"retry after\s+(\d+)\s*(?:second|seconds|sec|secs|s)\b", re.I), 1),
    (re.compile(r"retry after\s+(\d+)\s*(?:minute|minutes|min|mins|m)\b", re.I), 60),
    (re.compile(r"retry after\s+(\d+)\s*(?:hour|hours|hr|hrs|h)\b", re.I), 3600),
    (re.compile(r"retry after\s+(\d+)\s*(?:day|days|d)\b", re.I), 86400),
    (re.compile(r"try again in\s+(\d+)\s*(?:second|seconds|sec|secs|s)\b", re.I), 1),
    (re.compile(r"try again in\s+(\d+)\s*(?:minute|minutes|min|mins|m)\b", re.I), 60),
    (re.compile(r"try again in\s+(\d+)\s*(?:hour|hours|hr|hrs|h)\b", re.I), 3600),
    (re.compile(r"try again in\s+(\d+)\s*(?:day|days|d)\b", re.I), 86400),
)

RESETS_AT_RE = re.compile(r"""(?:"resets_at"|\bresets_at)\s*[=:]\s*"?([^",\s}]+)"?""", re.I)
RESETS_IN_RE = re.compile(r"""(?:"resets_in_seconds"|\bresets_in_seconds)\s*[=:]\s*"?(\d+(?:\.\d+)?)"?""", re.I)
LIMIT_WINDOW_RE = re.compile(r"""(?:"limit_window_minutes"|\blimit_window_minutes)\s*[=:]\s*"?(\d+(?:\.\d+)?)"?""", re.I)
CODEX_HEADER_RE = re.compile(
    r"""x-codex-([a-z0-9_-]+)-(reset-after-seconds|used-percent)\s*["']?\s*[=:]\s*["']?(\d+(?:\.\d+)?)""",
    re.I,
)
RETRY_AFTER_JSON_RE = re.compile(r""""retry-after"\s*:\s*(?:"([^"\r\n]+)"|(\d+))""", re.I)
RETRY_AFTER_LINE_RE = re.compile(r"""^\s*retry-after\s*:\s*([^\r\n]+)$""", re.I | re.M)
HTTP_429_RE = re.compile(r"\b429\b")


def _clamp_seconds(value: int) -> int:
    if value <= 0:
        return 0
    return min(value, MAX_RESET_SECONDS)


def _parse_positive_number(value: Any) -> float | None:
    if isinstance(value, bool) or value is None:
        return None
    try:
        parsed = float(value)
    except (TypeError, ValueError):
        return None
    return parsed if math.isfinite(parsed) and parsed > 0 else None


def _parse_epoch_or_iso(value: Any) -> int | None:
    numeric = _parse_positive_number(value)
    if numeric is not None:
        epoch = int(numeric)
        return epoch // 1000 if epoch > 10_000_000_000 else epoch
    if not isinstance(value, str):
        return None
    raw = value.strip()
    if not raw:
        return None
    try:
        dt = datetime.fromisoformat(raw.replace("Z", "+00:00"))
    except ValueError:
        return None
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=timezone.utc)
    return int(dt.timestamp())


def _parse_resets_at_delta(value: Any, now_epoch: int) -> int:
    epoch = _parse_epoch_or_iso(value)
    if epoch is None or epoch <= now_epoch:
        return 0
    return _clamp_seconds(epoch - now_epoch)


def _parse_retry_after_header_value(raw_value: Any, now_epoch: int) -> int:
    numeric = _parse_positive_number(raw_value)
    if numeric is not None:
        return _clamp_seconds(int(numeric))
    if not isinstance(raw_value, str):
        return 0
    cleaned = raw_value.strip()
    if not cleaned:
        return 0
    try:
        dt = parsedate_to_datetime(cleaned)
    except (TypeError, ValueError):
        return 0
    if dt is None:
        return 0
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=timezone.utc)
    delta = int(dt.timestamp()) - now_epoch
    return _clamp_seconds(delta)


def _select_codex_window_seconds(resets: dict[str, int], used_pcts: dict[str, float]) -> int:
    if not resets:
        return 0
    exhausted = [
        secs for win, secs in resets.items()
        if secs > 0 and used_pcts.get(win, 0.0) >= 100.0
    ]
    if exhausted:
        return _clamp_seconds(max(exhausted))
    primary = resets.get("primary", 0)
    if primary > 0:
        return _clamp_seconds(primary)
    positive = [secs for secs in resets.values() if secs > 0]
    return _clamp_seconds(max(positive)) if positive else 0


def _codex_reset_from_headers(headers: dict[str, Any]) -> int:
    resets: dict[str, int] = {}
    used_pcts: dict[str, float] = {}
    for raw_key, raw_val in headers.items():
        key = str(raw_key).lower()
        match = re.fullmatch(r"x-codex-([a-z0-9_-]+)-(reset-after-seconds|used-percent)", key)
        if not match:
            continue
        window, metric = match.group(1), match.group(2)
        parsed = _parse_positive_number(raw_val)
        if parsed is None:
            continue
        if metric == "reset-after-seconds":
            resets[window] = max(resets.get(window, 0), int(parsed))
        else:
            used_pcts[window] = max(used_pcts.get(window, 0.0), parsed)
    return _select_codex_window_seconds(resets, used_pcts)


def _codex_reset_from_text(text: str) -> int:
    resets: dict[str, int] = {}
    used_pcts: dict[str, float] = {}
    for match in CODEX_HEADER_RE.finditer(text):
        window = match.group(1).lower()
        metric = match.group(2).lower()
        parsed = _parse_positive_number(match.group(3))
        if parsed is None:
            continue
        if metric == "reset-after-seconds":
            resets[window] = max(resets.get(window, 0), int(parsed))
        else:
            used_pcts[window] = max(used_pcts.get(window, 0.0), parsed)
    return _select_codex_window_seconds(resets, used_pcts)


def _has_quota_marker(text: str) -> bool:
    lowered = text.lower()
    return any(marker in lowered for marker in QUOTA_EVENT_MARKERS) or any(
        name in lowered for name in QUOTA_EVENT_NAMES
    )


def _try_parse_json_dict(raw: Any) -> dict[str, Any] | None:
    if not isinstance(raw, str):
        return None
    stripped = raw.strip()
    if not stripped.startswith("{"):
        return None
    try:
        parsed = json.loads(stripped)
    except Exception:
        return None
    return parsed if isinstance(parsed, dict) else None


def _collect_error_parts(obj: dict[str, Any]) -> tuple[list[dict[str, Any]], list[dict[str, Any]], list[str]]:
    dicts: list[dict[str, Any]] = []
    headers: list[dict[str, Any]] = []
    texts: list[str] = []
    queue: list[dict[str, Any]] = [obj]
    seen_ids: set[int] = set()

    while queue:
        current = queue.pop(0)
        if id(current) in seen_ids:
            continue
        seen_ids.add(id(current))
        dicts.append(current)

        for hdr_key in ("responseHeaders", "headers"):
            hdr = current.get(hdr_key)
            if isinstance(hdr, dict):
                headers.append(hdr)

        for nested_key in ("error", "data"):
            nested = current.get(nested_key)
            if isinstance(nested, dict):
                queue.append(nested)

        for text_key in ("responseBody", "body", "message"):
            raw_text = current.get(text_key)
            if isinstance(raw_text, str) and raw_text:
                texts.append(raw_text)
                embedded = _try_parse_json_dict(raw_text)
                if embedded is not None:
                    queue.append(embedded)

    return dicts, headers, texts


def _extract_from_text(text: str, now_epoch: int, allow_limit_window: bool = False) -> int:
    for match in reversed(list(RESETS_AT_RE.finditer(text))):
        delta = _parse_resets_at_delta(match.group(1), now_epoch)
        if delta > 0:
            return delta

    for match in reversed(list(RESETS_IN_RE.finditer(text))):
        parsed = _parse_positive_number(match.group(1))
        if parsed is not None:
            return _clamp_seconds(int(parsed))

    codex_secs = _codex_reset_from_text(text)
    if codex_secs > 0:
        return codex_secs

    for match in reversed(list(RETRY_AFTER_JSON_RE.finditer(text))):
        raw_val = match.group(1) or match.group(2)
        secs = _parse_retry_after_header_value(raw_val, now_epoch)
        if secs > 0:
            return secs

    for match in reversed(list(RETRY_AFTER_LINE_RE.finditer(text))):
        secs = _parse_retry_after_header_value(match.group(1), now_epoch)
        if secs > 0:
            return secs

    lowered = text.lower()
    for pattern, multiplier in PROSE_RETRY_PATTERNS:
        match = pattern.search(lowered)
        if match:
            return _clamp_seconds(int(match.group(1)) * multiplier)

    if allow_limit_window or _has_quota_marker(text):
        for match in reversed(list(LIMIT_WINDOW_RE.finditer(text))):
            parsed = _parse_positive_number(match.group(1))
            if parsed is not None:
                return _clamp_seconds(int(parsed) * 60)

    return 0


def _detect_error_flags(dicts: list[dict[str, Any]], combined_text: str) -> tuple[bool, bool]:
    is_quota = _has_quota_marker(combined_text)
    is_429 = bool(HTTP_429_RE.search(combined_text))
    for item in dicts:
        if item.get("statusCode") == 429 or item.get("status") == 429:
            is_429 = True
        for field in ("name", "type", "code"):
            val = str(item.get(field) or "").lower()
            if val in QUOTA_EVENT_NAMES or val == "provider.quota":
                is_quota = True
    return is_quota, is_429


def _extract_from_headers(headers: list[dict[str, Any]], now_epoch: int) -> int:
    merged: dict[str, Any] = {}
    for hdr in headers:
        merged.update(hdr)
    if not merged:
        return 0
    codex_secs = _codex_reset_from_headers(merged)
    if codex_secs > 0:
        return codex_secs
    for raw_key, raw_val in merged.items():
        if str(raw_key).lower() == "retry-after":
            secs = _parse_retry_after_header_value(raw_val, now_epoch)
            if secs > 0:
                return secs
    return 0


def _extract_from_dicts(dicts: list[dict[str, Any]], now_epoch: int) -> int:
    for item in dicts:
        if "resets_at" in item:
            delta = _parse_resets_at_delta(item.get("resets_at"), now_epoch)
            if delta > 0:
                return delta
    for item in dicts:
        if "resets_in_seconds" in item:
            parsed = _parse_positive_number(item.get("resets_in_seconds"))
            if parsed is not None:
                return _clamp_seconds(int(parsed))
    return 0


def _extract_limit_window_from_dicts(dicts: list[dict[str, Any]], is_quota: bool) -> int:
    for item in dicts:
        if "limit_window_minutes" in item and (is_quota or "plan_type" in item):
            parsed = _parse_positive_number(item.get("limit_window_minutes"))
            if parsed is not None:
                return _clamp_seconds(int(parsed) * 60)
    return 0


def _extract_from_error_object(obj: dict[str, Any], now_epoch: int) -> tuple[int, bool, bool]:
    dicts, headers, texts = _collect_error_parts(obj)
    combined_text = "\n".join(texts)
    is_quota, is_429 = _detect_error_flags(dicts, combined_text)

    for candidate in (
        _extract_from_dicts(dicts, now_epoch),
        _extract_from_headers(headers, now_epoch),
        _extract_from_text(combined_text, now_epoch, allow_limit_window=is_quota) if combined_text else 0,
        _extract_limit_window_from_dicts(dicts, is_quota),
    ):
        if candidate > 0:
            return candidate, is_quota, is_429
    return 0, is_quota, is_429


def _is_trusted_stream_error(obj: dict[str, Any]) -> bool:
    """Allowlist matching headless-runtime-provider-classifier.py."""
    if obj.get("type") == "error" and isinstance(obj.get("error"), dict):
        return True
    return trusted_legacy_record(obj)


def _is_raw_error_fixture(obj: dict[str, Any]) -> bool:
    """Raw JSON error payloads accepted only outside JSONL agent streams."""
    if isinstance(obj.get("error"), dict):
        return True
    return any(key in obj for key in ("resets_at", "resets_in_seconds", "limit_window_minutes"))


def _scan_log_sources(
    path: Path,
) -> tuple[bool, list[dict[str, Any]], list[dict[str, Any]], list[str], list[str]]:
    has_json_stream = False
    trusted_errors: list[dict[str, Any]] = []
    raw_errors: list[dict[str, Any]] = []
    trusted_plain_lines: list[str] = []
    other_plain_lines: list[str] = []

    for raw_line in path.read_text(errors="ignore").splitlines():
        line = raw_line.strip()
        if not line:
            continue
        if line.startswith("{"):
            parsed = _try_parse_json_dict(line)
            if parsed is not None:
                event_type = parsed.get("type")
                if isinstance(event_type, str):
                    has_json_stream = True
                if _is_trusted_stream_error(parsed):
                    trusted_errors.append(parsed)
                elif not isinstance(event_type, str) and _is_raw_error_fixture(parsed):
                    raw_errors.append(parsed)
                continue
        if trusted_plaintext(line):
            trusted_plain_lines.append(line)
        else:
            other_plain_lines.append(line)

    return has_json_stream, trusted_errors, raw_errors, trusted_plain_lines, other_plain_lines


def extract_retry_after_seconds(path: Path, now_epoch: int) -> int:
    """Return parsed retry/reset seconds from a worker log or error details file."""
    if not path.is_file():
        return 0

    has_json_stream, trusted_errors, raw_errors, trusted_plain_lines, other_plain_lines = _scan_log_sources(path)
    error_objects = trusted_errors if has_json_stream else (trusted_errors + raw_errors)

    saw_quota = False
    saw_429 = False

    # Inspect structured error objects from newest (last) to oldest.
    for err_obj in reversed(error_objects):
        seconds, obj_quota, obj_429 = _extract_from_error_object(err_obj, now_epoch)
        saw_quota = saw_quota or obj_quota
        saw_429 = saw_429 or obj_429
        if seconds > 0:
            return seconds

    # Inspect trusted plaintext lines; include all plaintext only for non-JSONL files.
    plain_lines = trusted_plain_lines if has_json_stream else (trusted_plain_lines + other_plain_lines)
    if plain_lines:
        combined_plain = "\n".join(plain_lines)
        plain_seconds = _extract_from_text(combined_plain, now_epoch, allow_limit_window=False)
        if plain_seconds > 0:
            return plain_seconds
        if _has_quota_marker(combined_plain):
            saw_quota = True
        if HTTP_429_RE.search(combined_plain):
            saw_429 = True

    if saw_quota:
        return 0
    return 60 if saw_429 else 0


def main(argv: list[str]) -> int:
    if len(argv) not in (2, 3):
        return 2
    now_epoch = int(time.time())
    if len(argv) == 3 and argv[2]:
        try:
            now_epoch = int(argv[2])
        except ValueError:
            now_epoch = int(time.time())
    print(extract_retry_after_seconds(Path(argv[1]), now_epoch))
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
