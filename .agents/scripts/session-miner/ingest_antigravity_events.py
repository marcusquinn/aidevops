#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Antigravity transcript event normalization and OpenCode message/part builders."""

from __future__ import annotations

from dataclasses import dataclass, field
from datetime import datetime, timezone
import json
import re
from typing import Any

_USER_REQUEST_RE = re.compile(r"<USER_REQUEST>\s*(.*?)\s*</USER_REQUEST>", re.DOTALL)
_METADATA_BLOCK_RE = re.compile(r"<ADDITIONAL_METADATA>.*?</ADDITIONAL_METADATA>", re.DOTALL)
_SETTINGS_BLOCK_RE = re.compile(r"<USER_SETTINGS_CHANGE>.*?</USER_SETTINGS_CHANGE>", re.DOTALL)
_SYSTEM_MSG_BLOCK_RE = re.compile(r"<SYSTEM_MESSAGE>.*?</SYSTEM_MESSAGE>", re.DOTALL)

_TOOL_NAME_MAP: dict[str, str] = {
    "run_command": "bash",
    "read_file": "read",
    "view_file": "read",
    "edit_file": "edit",
    "replace_file_content": "edit",
    "multi_replace_file_content": "edit",
    "write_file": "write",
    "write_to_file": "write",
    "search_web": "webfetch",
    "find_by_name": "glob",
    "grep_search": "grep",
}

_CANONICAL_INPUT_KEYS: dict[str, tuple[str, tuple[str, ...]]] = {
    "bash": ("command", ("CommandLine", "command")),
    "read": ("filePath", ("Path", "TargetFile", "filePath", "path")),
    "edit": ("filePath", ("Path", "TargetFile", "filePath", "path")),
    "write": ("filePath", ("Path", "TargetFile", "filePath", "path")),
    "glob": ("pattern", ("Pattern", "Query", "pattern")),
    "grep": ("pattern", ("Pattern", "Query", "pattern")),
    "webfetch": ("url", ("url", "query")),
}


@dataclass
class TranscriptAcc:
    session_id: str
    conv_id: str
    fallback_ms: int
    messages: list[tuple[str, str, int, int, str]] = field(default_factory=list)
    parts: list[tuple[str, str, str, int, int, str]] = field(default_factory=list)
    pending_calls: list[tuple[str, str, dict[str, Any]]] = field(default_factory=list)
    min_ts: int | None = None
    max_ts: int = 0
    last_ts: int = 0
    last_model: str = ""
    tokens_in: int = 0
    tokens_out: int = 0
    tokens_cache: int = 0
    first_user_snippet: str = ""
    current_assistant_msg_id: str = ""


def parse_iso_ms(value: Any, fallback_ms: int) -> int:
    if isinstance(value, (int, float)) and value > 0:
        return int(value * 1000) if value < 10_000_000_000 else int(value)
    if not isinstance(value, str) or not value.strip():
        return fallback_ms
    text = value.strip()
    if text.endswith("Z"):
        text = text[:-1] + "+00:00"
    try:
        parsed = datetime.fromisoformat(text)
    except ValueError:
        return fallback_ms
    if parsed.tzinfo is None:
        parsed = parsed.replace(tzinfo=timezone.utc)
    return int(parsed.timestamp() * 1000)


def _unwrap_json_scalar(value: Any) -> Any:
    if isinstance(value, str) and len(value) >= 2 and value[0] in ('"', "{", "["):
        try:
            return json.loads(value)
        except ValueError:
            return value
    return value


def canonicalize_tool_call(raw_name: str, raw_args: Any) -> tuple[str, dict[str, Any]]:
    lower_name = str(raw_name or "unknown").strip().lower()
    tool_name = _TOOL_NAME_MAP.get(lower_name, lower_name or "unknown")
    args_in = raw_args if isinstance(raw_args, dict) else {}
    unwrapped = {str(k): _unwrap_json_scalar(v) for k, v in args_in.items()}
    canonical: dict[str, Any] = dict(unwrapped)
    mapping = _CANONICAL_INPUT_KEYS.get(tool_name)
    if mapping is not None:
        dest_key, source_keys = mapping
        val = next((unwrapped.get(k) for k in source_keys if unwrapped.get(k)), None)
        if val:
            canonical[dest_key] = str(val)
    return tool_name, canonical


def clean_user_input(raw: Any) -> str:
    text = str(raw or "")
    match = _USER_REQUEST_RE.search(text)
    if match:
        return match.group(1).strip()
    cleaned = _METADATA_BLOCK_RE.sub("", text)
    cleaned = _SETTINGS_BLOCK_RE.sub("", cleaned)
    cleaned = _SYSTEM_MSG_BLOCK_RE.sub("", cleaned)
    return cleaned.strip()


def _append_user_input(acc: TranscriptAcc, event: dict[str, Any], step_id: str, ts: int) -> None:
    acc.pending_calls.clear()
    user_text = clean_user_input(event.get("content"))
    if not user_text:
        return
    if not acc.first_user_snippet:
        acc.first_user_snippet = user_text.splitlines()[0][:80]
    msg_id = f"{acc.session_id}_m_{step_id}"
    msg_data = json.dumps({"role": "user", "time": {"created": ts}}, ensure_ascii=False)
    part_data = json.dumps({"type": "text", "text": user_text, "synthetic": False}, ensure_ascii=False)
    acc.messages.append((msg_id, acc.session_id, ts, ts, msg_data))
    acc.parts.append((f"{msg_id}_p_text", msg_id, acc.session_id, ts, ts, part_data))


def _append_planner_response(acc: TranscriptAcc, event: dict[str, Any], step_id: str, ts: int) -> None:
    acc.pending_calls.clear()
    model_id = str(event.get("model") or acc.last_model or "antigravity")
    acc.last_model = model_id
    in_tok = int(event.get("input_tokens") or 0)
    out_tok = int(event.get("output_tokens") or 0)
    cache_tok = int(event.get("cache_read_tokens") or 0)
    acc.tokens_in += in_tok
    acc.tokens_out += out_tok
    acc.tokens_cache += cache_tok

    msg_id = f"{acc.session_id}_m_{step_id}"
    acc.current_assistant_msg_id = msg_id
    msg_data = json.dumps(
        {
            "role": "assistant",
            "modelID": model_id,
            "providerID": "antigravity",
            "tokens": {"input": in_tok, "output": out_tok, "cache": {"read": cache_tok}},
            "time": {"created": ts},
        },
        ensure_ascii=False,
    )
    acc.messages.append((msg_id, acc.session_id, ts, ts, msg_data))

    response_text = str(event.get("content") or event.get("response") or "").strip()
    if response_text:
        acc.parts.append((
            f"{msg_id}_p_text",
            msg_id,
            acc.session_id,
            ts,
            ts,
            json.dumps({"type": "text", "text": response_text}, ensure_ascii=False),
        ))

    raw_calls = event.get("tool_calls")
    if isinstance(raw_calls, list):
        for call in raw_calls:
            if isinstance(call, dict):
                c_name, c_input = canonicalize_tool_call(str(call.get("name") or ""), call.get("args"))
                acc.pending_calls.append((msg_id, c_name, c_input))


def _append_generic_tool_result(acc: TranscriptAcc, event: dict[str, Any], step_id: str, ts: int) -> None:
    parent_msg_id, tool_name, tool_input = acc.pending_calls.pop(0)
    msg_id = parent_msg_id or acc.current_assistant_msg_id
    if not msg_id:
        return
    status_raw = str(event.get("status") or "").upper()
    error_text = str(event.get("error") or "").strip()
    is_error = status_raw == "ERROR" or bool(error_text)
    state: dict[str, Any] = {
        "status": "error" if is_error else "completed",
        "input": tool_input,
    }
    if is_error:
        state["error"] = (error_text or str(event.get("content") or "tool error"))[:2000]
    else:
        state["output"] = str(event.get("content") or "")[:2000]
    acc.parts.append((
        f"{msg_id}_p_tool_{step_id}",
        msg_id,
        acc.session_id,
        ts,
        ts,
        json.dumps({"type": "tool", "tool": tool_name, "state": state}, ensure_ascii=False),
    ))


def dispatch_event(acc: TranscriptAcc, event: dict[str, Any], idx: int) -> None:
    ev_type = str(event.get("type") or "")
    step_id = f"{event.get('step_index', idx)}_{idx}"
    ts = max(parse_iso_ms(event.get("created_at"), acc.fallback_ms), acc.last_ts + 1)
    acc.last_ts = ts
    acc.min_ts = ts if acc.min_ts is None else min(acc.min_ts, ts)
    acc.max_ts = max(acc.max_ts, ts)
    if ev_type == "USER_INPUT":
        _append_user_input(acc, event, step_id, ts)
    elif ev_type == "PLANNER_RESPONSE":
        _append_planner_response(acc, event, step_id, ts)
    elif ev_type == "GENERIC" and acc.pending_calls:
        _append_generic_tool_result(acc, event, step_id, ts)
