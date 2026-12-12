# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Pure V1 SQLite -> V2 POST /api/experimental/session/import projection (GH#42527)."""

from __future__ import annotations

import json
from typing import Any

_VALID_FINISH = frozenset({"stop", "length", "tool-calls", "content-filter", "error", "unknown"})


def _parse_json_obj(raw: Any) -> dict[str, Any]:
    if isinstance(raw, dict):
        return raw
    if not isinstance(raw, str) or not raw.strip():
        return {}
    try:
        parsed = json.loads(raw)
    except ValueError:
        return {}
    return parsed if isinstance(parsed, dict) else {}


def _nonneg_int(value: Any, default: int = 0) -> int:
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        return default
    return max(0, int(value))


def _nonneg_float(value: Any) -> float:
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        return 0.0
    return max(0.0, float(value))


def topological_session_order(rows: list[dict[str, Any]]) -> list[dict[str, Any]]:
    """Order V1 session rows so parents precede children (oldest roots first)."""
    by_id = {str(row["id"]): row for row in rows if isinstance(row.get("id"), str)}
    sorted_ids = sorted(
        by_id.keys(),
        key=lambda sid: (_nonneg_int(by_id[sid].get("time_created")), sid),
    )
    ordered: list[dict[str, Any]] = []
    state: dict[str, int] = {}

    def visit(sid: str) -> None:
        if state.get(sid, 0) != 0:
            return
        state[sid] = 1
        parent = by_id[sid].get("parent_id")
        if isinstance(parent, str) and parent in by_id and state.get(parent, 0) != 1:
            visit(parent)
        state[sid] = 2
        ordered.append(by_id[sid])

    for sid in sorted_ids:
        visit(sid)
    return ordered


def _parse_session_model(raw: Any) -> dict[str, str] | None:
    obj = _parse_json_obj(raw)
    model_id = str(obj.get("id") or obj.get("modelID") or "")
    provider_id = str(obj.get("providerID") or "")
    if not model_id or not provider_id:
        return None
    out = {"id": model_id, "providerID": provider_id}
    variant = obj.get("variant")
    if isinstance(variant, str) and variant:
        out["variant"] = variant
    return out


def project_session_info(row: dict[str, Any]) -> dict[str, Any] | None:
    """Map one V1 session SQLite row to V2 Session.Info schema."""
    sid = row.get("id")
    if not isinstance(sid, str) or not sid.startswith("ses"):
        return None
    created = _nonneg_int(row.get("time_created"))
    updated = _nonneg_int(row.get("time_updated"), created)
    directory = str(row.get("directory") or "/")
    info: dict[str, Any] = {
        "id": sid,
        "projectID": str(row.get("project_id") or "global"),
        "cost": _nonneg_float(row.get("cost")),
        "tokens": {
            "input": _nonneg_int(row.get("tokens_input")),
            "output": _nonneg_int(row.get("tokens_output")),
            "reasoning": _nonneg_int(row.get("tokens_reasoning")),
            "cache": {
                "read": _nonneg_int(row.get("tokens_cache_read")),
                "write": _nonneg_int(row.get("tokens_cache_write")),
            },
        },
        "time": {"created": created, "updated": max(created, updated)},
        "location": {"directory": directory},
    }
    for src, dst in (("parent_id", "parentID"), ("title", "title"), ("agent", "agent")):
        val = row.get(src)
        if isinstance(val, str) and val:
            info[dst] = val
    model = _parse_session_model(row.get("model"))
    if model is not None:
        info["model"] = model
    meta = _parse_json_obj(row.get("metadata"))
    if meta:
        info["metadata"] = meta
    return info


def _project_tool_part(part_data: dict[str, Any], fallback_id: str, created: int) -> dict[str, Any] | None:
    state = part_data.get("state")
    if not isinstance(state, dict):
        return None
    status = state.get("status")
    tool_input = state.get("input") if isinstance(state.get("input"), dict) else {}
    if status == "completed":
        v2_state: dict[str, Any] = {
            "status": "completed",
            "input": tool_input,
            "content": [{"type": "text", "text": str(state.get("output") or "")}],
        }
    elif status == "error":
        v2_state = {
            "status": "error",
            "input": tool_input,
            "error": {"type": "tool_error", "message": str(state.get("error") or "tool error")},
        }
    else:
        return None
    time_obj = state.get("time") if isinstance(state.get("time"), dict) else {}
    return {
        "type": "tool",
        "id": str(part_data.get("callID") or fallback_id),
        "name": str(part_data.get("tool") or "tool"),
        "state": v2_state,
        "time": {"created": _nonneg_int(time_obj.get("start"), created)},
    }


def _project_one_part(part: dict[str, Any], created: int) -> dict[str, Any] | None:
    pdata = _parse_json_obj(part.get("data"))
    ptype = pdata.get("type")
    if ptype in ("text", "reasoning") and isinstance(pdata.get("text"), str):
        return {"type": ptype, "text": pdata["text"]}
    if ptype == "tool":
        return _project_tool_part(pdata, str(part.get("id") or "tool"), created)
    return None


def _project_assistant_content(parts: list[dict[str, Any]], created: int) -> list[dict[str, Any]]:
    items = [_project_one_part(part, created) for part in parts]
    return [item for item in items if item is not None]


def _completed_time(time_obj: dict[str, Any], msg_row: dict[str, Any], created: int) -> int:
    """V2 drops assistant messages lacking time.completed (treated as in progress).

    V1 history is closed: use the recorded completion, else the last row update
    (interrupted turn). Pending tool parts are never projected, so nothing resumes.
    """
    completed = _nonneg_int(time_obj.get("completed"), 0)
    if completed <= 0:
        completed = _nonneg_int(msg_row.get("time_updated"), 0)
    return max(created, completed)


def _user_text(parts: list[dict[str, Any]]) -> str:
    datas = [_parse_json_obj(p.get("data")) for p in parts]
    texts = [d.get("text", "") for d in datas if d.get("type") == "text"]
    return "\n".join(t for t in texts if isinstance(t, str))


def project_message(
    msg_row: dict[str, Any], parts: list[dict[str, Any]]
) -> dict[str, Any] | None:
    """Map one V1 message row + ordered parts to V2 Session.Message.Info."""
    raw_id = str(msg_row.get("id") or "")
    if not raw_id:
        return None
    msg_id = raw_id if raw_id.startswith("msg_") else f"msg_{raw_id}"
    mdata = _parse_json_obj(msg_row.get("data"))
    time_obj = _parse_json_obj(mdata.get("time"))
    created = _nonneg_int(time_obj.get("created"), _nonneg_int(msg_row.get("time_created")))
    role = mdata.get("role")
    if role == "user":
        return {"id": msg_id, "type": "user", "time": {"created": created}, "text": _user_text(parts)}
    if role != "assistant":
        return None
    item: dict[str, Any] = {
        "id": msg_id,
        "type": "assistant",
        "time": {"created": created},
        "agent": str(mdata.get("agent") or "build"),
        "model": {
            "id": str(mdata.get("modelID") or "unknown"),
            "providerID": str(mdata.get("providerID") or "unknown"),
        },
        "content": _project_assistant_content(parts, created),
    }
    item["time"]["completed"] = _completed_time(time_obj, msg_row, created)
    if mdata.get("finish") in _VALID_FINISH:
        item["finish"] = mdata["finish"]
    return item


def build_import_payload(
    session_row: dict[str, Any],
    messages_with_parts: list[tuple[dict[str, Any], list[dict[str, Any]]]],
    *, require_full_content: bool = False,
) -> dict[str, Any] | None:
    """Build exact V2 POST /api/experimental/session/import request body."""
    info = project_session_info(session_row)
    if info is None:
        return None
    messages = []
    for msg_row, parts in messages_with_parts:
        projected = project_message(msg_row, parts)
        if require_full_content:
            if projected is None:
                return None
            if projected["type"] == "user":
                for part in parts:
                    data = _parse_json_obj(part.get("data"))
                    if data.get("type") != "text" or not isinstance(data.get("text"), str):
                        return None
            elif len(projected["content"]) != len(parts):
                return None
        if projected is not None:
            messages.append(projected)
    return {"info": info, "messages": messages, "location": info["location"]}
