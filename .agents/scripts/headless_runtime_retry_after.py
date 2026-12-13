#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

"""Extract trusted retry/reset durations from provider failure logs (GH#42875)."""

from __future__ import annotations

import json
import sys
import time
from pathlib import Path
from typing import Any

from headless_runtime_provider_events import (
    QUOTA_EVENT_NAMES,
    trusted_legacy_record,
    trusted_plaintext,
)
from headless_runtime_retry_values import (
    HTTP_429_RE,
    LIMIT_WINDOW_RE,
    PROSE_RETRY_PATTERNS,
    RESETS_AT_RE,
    RESETS_IN_RE,
    RETRY_AFTER_JSON_RE,
    RETRY_AFTER_LINE_RE,
    clamp_seconds,
    codex_reset_from_headers,
    codex_reset_from_text,
    has_quota_marker,
    parse_positive_number,
    parse_resets_at_delta,
    parse_retry_after_header_value,
)


def _try_parse_json_dict(raw: Any) -> dict[str, Any] | None:
    stripped = raw.strip() if isinstance(raw, str) else ""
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
    seen: set[int] = set()
    while queue:
        current = queue.pop(0)
        if id(current) in seen:
            continue
        seen.add(id(current))
        dicts.append(current)
        headers.extend(v for k in ("responseHeaders", "headers") for v in (current.get(k),) if isinstance(v, dict))
        queue.extend(v for k in ("error", "data") for v in (current.get(k),) if isinstance(v, dict))
        raw_texts = [v for k in ("responseBody", "body", "message") for v in (current.get(k),) if isinstance(v, str) and v]
        texts.extend(raw_texts)
        queue.extend(parsed for raw in raw_texts for parsed in (_try_parse_json_dict(raw),) if parsed is not None)
    return dicts, headers, texts


def _first_positive(candidates: Any) -> int:
    return next((val for val in candidates if val > 0), 0)


def _extract_from_text(text: str, now_epoch: int, allow_limit_window: bool = False) -> int:
    lowered = text.lower()
    retry_after_vals = [m.group(1) or m.group(2) for m in reversed(list(RETRY_AFTER_JSON_RE.finditer(text)))]
    retry_after_vals.extend(m.group(1) for m in reversed(list(RETRY_AFTER_LINE_RE.finditer(text))))
    limit_candidates = (
        [clamp_seconds(int(p) * 60) for m in reversed(list(LIMIT_WINDOW_RE.finditer(text))) for p in (parse_positive_number(m.group(1)),) if p is not None]
        if allow_limit_window or has_quota_marker(text)
        else []
    )
    return _first_positive((
        _first_positive(parse_resets_at_delta(m.group(1), now_epoch) for m in reversed(list(RESETS_AT_RE.finditer(text)))),
        _first_positive(clamp_seconds(int(p)) for m in reversed(list(RESETS_IN_RE.finditer(text))) for p in (parse_positive_number(m.group(1)),) if p is not None),
        codex_reset_from_text(text),
        _first_positive(parse_retry_after_header_value(raw, now_epoch) for raw in retry_after_vals),
        _first_positive(clamp_seconds(int(m.group(1)) * mult) for pat, mult in PROSE_RETRY_PATTERNS for m in (pat.search(lowered),) if m),
        _first_positive(limit_candidates),
    ))


def _detect_error_flags(dicts: list[dict[str, Any]], combined_text: str) -> tuple[bool, bool]:
    is_429 = bool(HTTP_429_RE.search(combined_text)) or any(
        d.get("statusCode") == 429 or d.get("status") == 429 for d in dicts
    )
    is_quota = has_quota_marker(combined_text) or any(
        str(d.get(f) or "").lower() in QUOTA_EVENT_NAMES for d in dicts for f in ("name", "type", "code")
    )
    return is_quota, is_429


def _extract_from_headers(headers: list[dict[str, Any]], now_epoch: int) -> int:
    merged: dict[str, Any] = {}
    for hdr in headers:
        merged.update(hdr)
    return _first_positive((
        codex_reset_from_headers(merged) if merged else 0,
        _first_positive(
            parse_retry_after_header_value(v, now_epoch)
            for k, v in merged.items()
            if str(k).lower() == "retry-after"
        ),
    ))


def _extract_from_error_object(obj: dict[str, Any], now_epoch: int) -> tuple[int, bool, bool]:
    dicts, headers, texts = _collect_error_parts(obj)
    combined_text = "\n".join(texts)
    is_quota, is_429 = _detect_error_flags(dicts, combined_text)
    seconds = _first_positive((
        _first_positive(parse_resets_at_delta(d.get("resets_at"), now_epoch) for d in dicts if "resets_at" in d),
        _first_positive(clamp_seconds(int(p)) for d in dicts if "resets_in_seconds" in d for p in (parse_positive_number(d.get("resets_in_seconds")),) if p is not None),
        _extract_from_headers(headers, now_epoch),
        _extract_from_text(combined_text, now_epoch, allow_limit_window=is_quota) if combined_text else 0,
        _first_positive(clamp_seconds(int(p) * 60) for d in dicts if "limit_window_minutes" in d and (is_quota or "plan_type" in d) for p in (parse_positive_number(d.get("limit_window_minutes")),) if p is not None),
    ))
    return seconds, is_quota, is_429


def _classify_json_line(parsed: dict[str, Any]) -> tuple[bool, str]:
    event_type = parsed.get("type")
    is_stream = isinstance(event_type, str)
    if (event_type == "error" and isinstance(parsed.get("error"), dict)) or trusted_legacy_record(parsed):
        return is_stream, "trusted"
    if not is_stream and (isinstance(parsed.get("error"), dict) or any(k in parsed for k in ("resets_at", "resets_in_seconds", "limit_window_minutes"))):
        return False, "raw"
    return is_stream, "ignore"


def _scan_log_sources(
    path: Path,
) -> tuple[bool, list[dict[str, Any]], list[dict[str, Any]], list[str], list[str]]:
    has_stream = False
    buckets: dict[str, list[dict[str, Any]]] = {"trusted": [], "raw": []}
    trusted_plain: list[str] = []
    other_plain: list[str] = []
    for raw_line in path.read_text(errors="ignore").splitlines():
        line = raw_line.strip()
        if not line:
            continue
        parsed = _try_parse_json_dict(line)
        if parsed is not None:
            is_stream, kind = _classify_json_line(parsed)
            has_stream = has_stream or is_stream
            if kind in buckets:
                buckets[kind].append(parsed)
        else:
            (trusted_plain if trusted_plaintext(line) else other_plain).append(line)
    return has_stream, buckets["trusted"], buckets["raw"], trusted_plain, other_plain


def extract_retry_after_seconds(path: Path, now_epoch: int) -> int:
    """Return parsed retry/reset seconds from a worker log or error details file."""
    if not path.is_file():
        return 0
    has_stream, trusted_errors, raw_errors, trusted_plain, other_plain = _scan_log_sources(path)
    error_objects = trusted_errors if has_stream else trusted_errors + raw_errors
    extracted = [_extract_from_error_object(err, now_epoch) for err in reversed(error_objects)]
    structured_secs = _first_positive(secs for secs, _, _ in extracted)
    if structured_secs > 0:
        return structured_secs
    plain_lines = trusted_plain if has_stream else trusted_plain + other_plain
    combined_plain = "\n".join(plain_lines)
    plain_secs = _extract_from_text(combined_plain, now_epoch) if combined_plain else 0
    if plain_secs > 0:
        return plain_secs
    saw_quota = any(q for _, q, _ in extracted) or has_quota_marker(combined_plain)
    saw_429 = any(s for _, _, s in extracted) or bool(HTTP_429_RE.search(combined_plain))
    return 0 if saw_quota else (60 if saw_429 else 0)


def main(argv: list[str]) -> int:
    if len(argv) not in (2, 3):
        return 2
    now_epoch = int(argv[2]) if len(argv) == 3 and argv[2].isdigit() else int(time.time())
    print(extract_retry_after_seconds(Path(argv[1]), now_epoch))
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
