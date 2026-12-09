#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Shared OpenCode V1 + V2 SQLite schema and message compatibility helpers.

Re-exports DB discovery helpers from ``opencode_db_discovery`` and provides
structured decoders for OpenCode 2 ``session_message`` payloads.
"""

from __future__ import annotations

import json
from typing import Any

from opencode_db_discovery import (  # noqa: F401
    V1_MESSAGE_TABLE,
    V1_SESSION_TABLE,
    V2_MESSAGE_TABLE,
    V2_SESSION_TABLE,
    archive_segments,
    dedupe_existing_files,
    detect_session_tables,
    has_v1_sessions,
    has_v2_sessions,
    session_exists,
    table_columns,
    v2_data_dir,
    v2_db_path,
)


def parse_json_dict(raw: Any) -> dict[str, Any] | None:
    """Parse a JSON string into a dict, returning None on invalid or non-dict values."""
    if isinstance(raw, dict):
        return raw
    if not isinstance(raw, str) or not raw:
        return None
    try:
        parsed = json.loads(raw)
    except (json.JSONDecodeError, TypeError, ValueError):
        return None
    return parsed if isinstance(parsed, dict) else None


def _join_nonempty(*values: Any) -> str:
    return "/".join(str(v) for v in values if v)


def extract_model_str(data: dict[str, Any]) -> str:
    """Extract normalized provider/model[/variant] from V1 or V2 message data."""
    model_obj = data.get("model")
    if isinstance(model_obj, dict):
        joined = _join_nonempty(
            model_obj.get("providerID") or model_obj.get("provider"),
            model_obj.get("id") or model_obj.get("modelID") or model_obj.get("model"),
            model_obj.get("variant"),
        )
        if joined:
            return joined
    return _join_nonempty(data.get("providerID"), data.get("modelID"), data.get("variant"))


def extract_v2_text_parts(
    msg_type: str, data: dict[str, Any], *, include_synthetic: bool = False
) -> list[str]:
    """Return non-empty text strings from a V2 session_message row."""
    if msg_type == "user" or (include_synthetic and msg_type in ("synthetic", "system")):
        text = data.get("text")
        return [text] if isinstance(text, str) and text else []
    content = data.get("content") if msg_type == "assistant" else None
    if not isinstance(content, list):
        return []
    return [
        part["text"]
        for part in content
        if isinstance(part, dict)
        and part.get("type") == "text"
        and isinstance(part.get("text"), str)
        and part["text"]
    ]


def format_v2_error(error_value: Any) -> str:
    """Normalize a V2 tool error (dict or string) to a single readable string."""
    if isinstance(error_value, str):
        return error_value
    if not isinstance(error_value, dict):
        return ""
    message = error_value.get("message") or error_value.get("error") or error_value.get("name")
    return message if isinstance(message, str) and message else json.dumps(error_value, sort_keys=True)


def _v2_tool_output_text(state: dict[str, Any]) -> str:
    output = state.get("output")
    if isinstance(output, str):
        return output
    content = state.get("content")
    if not isinstance(content, list):
        return ""
    return "\n".join(
        part["text"]
        for part in content
        if isinstance(part, dict) and isinstance(part.get("text"), str)
    )


def _normalize_v2_tool_part(part: dict[str, Any], msg_id: str, index: int, msg_ts: int) -> dict[str, Any]:
    state = part.get("state") if isinstance(part.get("state"), dict) else {}
    part_time = part.get("time") if isinstance(part.get("time"), dict) else {}
    created = part_time.get("created")
    raw_input = state.get("input")
    raw_meta = state.get("metadata")
    return {
        "id": str(part.get("id") or f"{msg_id}:tool:{index}"),
        "tool": str(part.get("name") or part.get("tool") or ""),
        "status": str(state.get("status") or ""),
        "input": raw_input if isinstance(raw_input, dict) else {},
        "output": _v2_tool_output_text(state),
        "error": format_v2_error(state.get("error")),
        "metadata": raw_meta if isinstance(raw_meta, dict) else {},
        "time_created": created if isinstance(created, int) else msg_ts,
    }


def extract_v2_tool_calls(
    data: dict[str, Any], msg_id: str, msg_ts: int
) -> list[dict[str, Any]]:
    """Extract normalized tool-call dicts from a V2 assistant session_message."""
    content = data.get("content")
    if not isinstance(content, list):
        return []
    return [
        _normalize_v2_tool_part(part, msg_id, index, msg_ts)
        for index, part in enumerate(content)
        if isinstance(part, dict) and part.get("type") == "tool"
    ]


def _normalize_v2_file(item: dict[str, Any]) -> dict[str, Any]:
    mime = str(item.get("mime") or item.get("mediaType") or item.get("mimeType") or "")
    url = str(item.get("url") or item.get("path") or "")
    raw_data = item.get("data")
    if not url and isinstance(raw_data, str) and raw_data:
        url = f"data:{mime or 'application/octet-stream'};base64,{raw_data}"
    elif url.startswith("/"):
        url = f"file://{url}"
    return {
        "mime": mime,
        "url": url,
        "filename": str(item.get("filename") or item.get("name") or ""),
    }


def extract_v2_user_files(data: dict[str, Any]) -> list[dict[str, Any]]:
    """Extract normalized attachment dicts from a V2 user session_message."""
    files = data.get("files")
    if not isinstance(files, list):
        return []
    return [_normalize_v2_file(item) for item in files if isinstance(item, dict)]


def _v2_content_item_part(item: dict[str, Any], msg_time: Any) -> tuple[str, Any]:
    item_type = item.get("type", "unknown")
    if item_type == "text":
        payload: dict[str, Any] = {"type": "text", "text": item.get("text", "")}
    elif item_type == "tool":
        state = item.get("state") if isinstance(item.get("state"), dict) else {}
        payload = {"type": "tool", "tool": item.get("name") or item.get("tool") or "tool", "state": state}
    else:
        payload = {"type": item_type}
    return json.dumps(payload), msg_time


def v2_message_to_synthetic_parts(
    msg_id: Any, msg_type: str, raw_data: Any, msg_time: Any
) -> list[tuple[str, Any]]:
    """Convert one V2 session_message row into V1-compatible (json, time) parts."""
    data = parse_json_dict(raw_data)
    if data is None:
        return []
    if msg_type == "user":
        return [(json.dumps({"type": "text", "text": t}), msg_time) for t in extract_v2_text_parts(msg_type, data)]
    if msg_type == "assistant":
        content = data.get("content")
        parts = [_v2_content_item_part(item, msg_time) for item in (content if isinstance(content, list) else ()) if isinstance(item, dict)]
        finish = data.get("finish")
        if finish:
            parts.append((json.dumps({"type": "step-finish", "reason": finish}), msg_time))
        return parts
    if msg_type in ("compaction", "idle"):
        return [(json.dumps({"type": msg_type, "reason": data.get("outcome") or data.get("status") or msg_type}), msg_time)]
    return [
        (json.dumps({"type": "tool", "tool": c["tool"], "state": {"status": c["status"], "input": c["input"]}}), c["time_created"])
        for c in extract_v2_tool_calls(data, str(msg_id), int(msg_time or 0))
    ]
