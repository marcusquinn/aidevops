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


def project_message(
    msg_row: dict[str, Any], parts: list[dict[str, Any]]
) -> dict[str, Any] | None:
    """Map one V1 message row + ordered parts to V2 Session.Message.Info."""
    raw_id = str(msg_row.get("id") or "")
    msg_id = raw_id if raw_id.startswith("msg_") else f"msg_{raw_id}" if raw_id else ""
    if not msg_id:
        return None
    mdata = _parse_json_obj(msg_row.get("data"))
    time_obj = mdata.get("time") if isinstance(mdata.get("time"), dict) else {}
    created = _nonneg_int(time_obj.get("created"), _nonneg_int(msg_row.get("time_created")))
    role = mdata.get("role")
    if role == "user":
        texts = [
            _parse_json_obj(p.get("data")).get("text", "")
            for p in parts
            if _parse_json_obj(p.get("data")).get("type") == "text"
        ]
        return {"id": msg_id, "type": "user", "time": {"created": created}, "text": "\n".join(t for t in texts if isinstance(t, str))}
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
    # V2 drops assistant messages lacking time.completed (treated as in-progress).
    # V1 history is closed: use the recorded completion, else the last row update
    # (interrupted turn). Pending/running tool parts are never projected, so a
    # historical turn can never resume a tool call.
    completed = _nonneg_int(time_obj.get("completed"), 0)
    if completed <= 0:
        completed = _nonneg_int(msg_row.get("time_updated"), 0)
    item["time"]["completed"] = max(created, completed)
    if mdata.get("finish") in _VALID_FINISH:
        item["finish"] = mdata["finish"]
    return item


def expected_transcript(payload: dict[str, Any]) -> list[dict[str, Any]]:
    """Summarise payload messages (id, type, content size) for post-import verification."""
    out: list[dict[str, Any]] = []
    ordered = sorted(payload.get("messages", []), key=lambda m: (m["time"]["created"], m["id"]))
    for msg in ordered:
        entry: dict[str, Any] = {"id": msg["id"], "type": msg["type"]}
        if msg["type"] == "user":
            entry["text"] = msg.get("text", "")
        else:
            entry["parts"] = len(msg.get("content", []))
        out.append(entry)
    return out


def compare_transcript(
    expected: list[dict[str, Any]], actual: list[dict[str, Any]]
) -> str:
    """Return '' when V2 *actual* matches *expected* in IDs, roles, sequence, content."""
    exp_ids = [e["id"] for e in expected]
    act_ids = [a["id"] for a in actual]
    if exp_ids != act_ids:
        missing = len(set(exp_ids) - set(act_ids))
        return f"message-mismatch: expected {len(exp_ids)} got {len(act_ids)} ({missing} missing)"
    for exp, act in zip(expected, actual):
        if exp["type"] != act["type"]:
            return f"role-mismatch: {exp['id']}"
        data = act.get("data")
        if not isinstance(data, dict):
            continue
        if exp["type"] == "user" and "text" in data and data["text"] != exp["text"]:
            return f"content-mismatch: {exp['id']}"
        if exp["type"] == "assistant" and isinstance(data.get("content"), list):
            if len(data["content"]) != exp["parts"]:
                return f"content-mismatch: {exp['id']}"
    return ""


def build_import_payload(
    session_row: dict[str, Any],
    messages_with_parts: list[tuple[dict[str, Any], list[dict[str, Any]]]],
) -> dict[str, Any] | None:
    """Build exact V2 POST /api/experimental/session/import request body."""
    info = project_session_info(session_row)
    if info is None:
        return None
    messages = [
        projected
        for msg_row, parts in messages_with_parts
        if (projected := project_message(msg_row, parts)) is not None
    ]
    return {"info": info, "messages": messages, "location": info["location"]}
