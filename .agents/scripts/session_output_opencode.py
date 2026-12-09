#!/usr/bin/env python3
"""Read completed tool results from an OpenCode session database."""

from __future__ import annotations

from contextlib import closing
import json
import sqlite3
from pathlib import Path

from opencode_db_compat import (
    extract_v2_tool_calls,
    parse_json_dict,
    session_exists,
    table_columns,
)
from session_output_transcript import (
    ToolResult,
    canonical,
    result_from_opencode_part,
    safe_tool_name,
)


def _v2_tool_success(metadata: dict[str, object]) -> bool:
    exit_code = metadata.get("exit")
    if isinstance(exit_code, int) and not isinstance(exit_code, bool):
        return exit_code == 0
    return True


def _extract_v1_parts(
    connection: sqlite3.Connection, session_id: str
) -> tuple[list[ToolResult], int, int]:
    if not table_columns(connection, "part"):
        return [], 0, 0
    results: list[ToolResult] = []
    parse_errors = 0
    row_count = 0
    rows = connection.execute(
        "SELECT data FROM part WHERE session_id = ? ORDER BY time_created, id",
        (session_id,),
    )
    for (raw_data,) in rows:
        row_count += 1
        try:
            part = json.loads(raw_data)
        except (TypeError, json.JSONDecodeError):
            parse_errors += 1
            continue
        if isinstance(part, dict):
            result = result_from_opencode_part(part)
            if result is not None:
                results.append(result)
    return results, parse_errors, row_count


def _extract_v2_messages(
    connection: sqlite3.Connection, session_id: str
) -> tuple[list[ToolResult], int, int]:
    if not table_columns(connection, "session_message"):
        return [], 0, 0
    results: list[ToolResult] = []
    parse_errors = 0
    row_count = 0
    rows = connection.execute(
        "SELECT id, time_created, data FROM session_message "
        "WHERE session_id = ? AND type = 'assistant' ORDER BY time_created, seq, id",
        (session_id,),
    )
    for msg_id, ts, raw_data in rows:
        row_count += 1
        parsed = parse_json_dict(raw_data)
        if parsed is None:
            parse_errors += 1
            continue
        for call in extract_v2_tool_calls(parsed, str(msg_id), int(ts or 0)):
            if call["status"] != "completed":
                continue
            results.append(
                ToolResult(
                    tool=safe_tool_name(call["tool"]),
                    input_value=canonical(call["input"]),
                    output=canonical(call["output"]),
                    success=_v2_tool_success(call["metadata"]),
                )
            )
    return results, parse_errors, row_count


def extract_opencode_db(path: Path, session_id: str) -> tuple[list[ToolResult], int]:
    if not session_id:
        raise ValueError("--session is required for an OpenCode database")
    if not path.is_file():
        raise ValueError("OpenCode database is unavailable")
    uri = f"{path.absolute().as_uri()}?mode=ro"
    with closing(sqlite3.connect(uri, uri=True)) as connection:
        results, parse_errors, row_count = _extract_v1_parts(connection, session_id)
        if row_count == 0:
            results, parse_errors, row_count = _extract_v2_messages(connection, session_id)
        if row_count == 0:
            if session_exists(connection, session_id):
                raise ValueError("session transcript is not ready")
            raise ValueError("session transcript was not found")
    return results, parse_errors
