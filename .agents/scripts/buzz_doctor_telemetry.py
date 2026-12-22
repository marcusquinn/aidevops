# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Read-only shard telemetry and alert deduplication for Buzz doctor (GH#42095)."""

from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
import sqlite3
import stat
import time
from typing import Any

from buzz_doctor_v2_cold_start import scan_v2_cold_start_log
from buzz_doctor_v2_telemetry import (
    HIGH_ERROR_MIN_CALLS,  # noqa: F401
    HIGH_ERROR_RATE_THRESHOLD,  # noqa: F401
    HIGH_POLICY_BLOCK_THRESHOLD,  # noqa: F401
    POLICY_BLOCK_RE,  # noqa: F401
    classify_tool_status as _classify_status,
    empty_v2_summary,
    is_anomalous_tool_counts as _is_anomalous_shard,
    scan_v2_shared_db,
)
from buzz_doctor_worktrees import expand_path
from opencode_db_compat import extract_v2_tool_calls, parse_json_dict, table_columns, v2_db_path


def _parse_tool_state(raw_data: Any) -> dict[str, Any] | None:
    if not isinstance(raw_data, str):
        return None
    try:
        part = json.loads(raw_data)
    except json.JSONDecodeError:
        return None
    state = part.get("state") if isinstance(part, dict) else None
    return state if isinstance(state, dict) else None


def _classify_tool_part(raw_data: Any) -> tuple[int, int, int]:
    state = _parse_tool_state(raw_data)
    if state is None:
        return 0, 0, 0
    return _classify_status(state.get("status"), str(state.get("error") or ""))


def _scan_v1_parts(conn: sqlite3.Connection, cutoff_ms: int) -> tuple[int, int, int]:
    total = failed = blocked = 0
    if not table_columns(conn, "part"):
        return 0, 0, 0
    cursor = conn.execute(
        "SELECT data FROM part WHERE time_created >= ? AND json_extract(data, '$.type') = 'tool'",
        (cutoff_ms,),
    )
    for (raw_data,) in cursor:
        t_inc, f_inc, b_inc = _classify_tool_part(raw_data)
        total += t_inc
        failed += f_inc
        blocked += b_inc
    return total, failed, blocked


def _scan_v2_messages(conn: sqlite3.Connection, cutoff_ms: int) -> tuple[int, int, int]:
    total = failed = blocked = 0
    if not table_columns(conn, "session_message"):
        return 0, 0, 0
    cursor = conn.execute(
        "SELECT id, time_created, data FROM session_message WHERE type = 'assistant' AND time_created >= ?",
        (cutoff_ms,),
    )
    for msg_id, msg_ts, raw_data in cursor:
        data = parse_json_dict(raw_data)
        if data is None:
            continue
        for call in extract_v2_tool_calls(data, str(msg_id), int(msg_ts or 0)):
            t_inc, f_inc, b_inc = _classify_status(call["status"], call["error"])
            total += t_inc
            failed += f_inc
            blocked += b_inc
    return total, failed, blocked


def _scan_shard_db(db_path: Path, cutoff_ms: int) -> tuple[int, int, int]:
    conn: sqlite3.Connection | None = None
    try:
        conn = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True, timeout=0.5)
        conn.execute("PRAGMA busy_timeout = 500")
        conn.execute("PRAGMA query_only = ON")
        t1, f1, b1 = _scan_v1_parts(conn, cutoff_ms)
        t2, f2, b2 = _scan_v2_messages(conn, cutoff_ms)
        return t1 + t2, f1 + f2, b1 + b2
    except sqlite3.Error:
        return 0, 0, 0
    finally:
        if conn is not None:
            conn.close()


def _scan_v1_shards(
    interactive_root: Path, cutoff_ms: int, window_hours: int, stats: dict[str, Any]
) -> list[dict[str, Any]]:
    findings: list[dict[str, Any]] = []
    if not interactive_root.is_dir():
        return findings
    for shard_dir in sorted(interactive_root.glob("buzz-*")):
        db_path = shard_dir / "opencode" / "opencode.db"
        if not db_path.is_file() or db_path.is_symlink():
            continue
        stats["shards_scanned"] += 1
        total, failed, blocked = _scan_shard_db(db_path, cutoff_ms)
        stats["tool_calls"] += total
        stats["tool_errors"] += failed
        stats["policy_blocks"] += blocked
        if _is_anomalous_shard(total, failed, blocked):
            findings.append(
                {
                    "category": "telemetry",
                    "severity": "warning",
                    "target": shard_dir.name,
                    "summary": (
                        f"Shard {shard_dir.name} had {failed}/{total} failed tool calls "
                        f"({blocked} policy-blocked) in the last {window_hours}h"
                    ),
                    "repairable": False,
                    "action": "Review recent tool refusals in this Buzz agent shard",
                }
            )
    return findings


def _merge_v2_summary(stats: dict[str, Any], v2_summary: dict[str, Any]) -> None:
    for key in (
        "v2_db_scanned",
        "v2_sessions_scanned",
        "v2_assistant_turns",
        "v2_instruction_reloads",
        "v2_input_tokens",
        "v2_members",
    ):
        stats[key] = v2_summary[key]
    stats["tool_calls"] += v2_summary["tool_calls"]
    stats["tool_errors"] += v2_summary["tool_errors"]
    stats["policy_blocks"] += v2_summary["policy_blocks"]


def check_shard_telemetry(
    home: Path,
    window_hours: int,
    worktrees: list[str] | None = None,
    member_by_worktree: dict[str, str] | None = None,
    agents_dir: Path | None = None,
) -> tuple[list[dict[str, Any]], dict[str, Any]]:
    work_dir = expand_path(
        os.environ.get("AIDEVOPS_WORK_DIR", str(home / ".aidevops" / ".agent-workspace" / "work"))
    )
    stats: dict[str, Any] = {
        "shards_scanned": 0,
        "window_hours": window_hours,
        "tool_calls": 0,
        "tool_errors": 0,
        "policy_blocks": 0,
        **empty_v2_summary(),
    }
    cutoff_ms = int((time.time() - window_hours * 3600) * 1000)
    findings = _scan_v1_shards(work_dir / "opencode-interactive", cutoff_ms, window_hours, stats)
    v2_db = v2_db_path(home)
    if v2_db is not None and worktrees:
        v2_findings, v2_summary = scan_v2_shared_db(home, v2_db, window_hours, worktrees, member_by_worktree)
        findings.extend(v2_findings)
        _merge_v2_summary(stats, v2_summary)
    cold_findings, cold_summary = scan_v2_cold_start_log(
        home,
        window_hours,
        worktrees or [],
        member_by_worktree,
        agents_dir=agents_dir,
    )
    findings.extend(cold_findings)
    stats["v2_cold_start"] = cold_summary
    return findings, stats


def _read_previous_fingerprint(state_path: Path) -> str:
    try:
        if not state_path.is_file() or state_path.is_symlink():
            return ""
        data = json.loads(state_path.read_text(encoding="utf-8"))
        return str(data.get("last_fingerprint") or "") if isinstance(data, dict) else ""
    except (OSError, json.JSONDecodeError):
        return ""


def _write_private_json(path: Path, payload: dict[str, Any]) -> None:
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        tmp_path = path.with_suffix(f".tmp.{os.getpid()}")
        fd = os.open(str(tmp_path), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        try:
            os.write(fd, (json.dumps(payload, sort_keys=True) + "\n").encode("utf-8"))
        finally:
            os.close(fd)
        os.chmod(str(tmp_path), stat.S_IRUSR | stat.S_IWUSR)
        os.replace(str(tmp_path), str(path))
    except OSError:
        pass


def deduplicate_alert_state(home: Path, findings: list[dict[str, Any]]) -> bool:
    state_path = expand_path(
        os.environ.get(
            "AIDEVOPS_BUZZ_DOCTOR_STATE",
            str(home / ".aidevops" / ".agent-workspace" / "state" / "buzz-doctor-state.json"),
        )
    )
    signature_items = sorted(
        f"{item['category']}|{item['target']}|{item['summary']}" for item in findings
    )
    fingerprint = (
        hashlib.sha256("\n".join(signature_items).encode("utf-8")).hexdigest()
        if signature_items
        else ""
    )
    deduplicated = bool(fingerprint and fingerprint == _read_previous_fingerprint(state_path))
    _write_private_json(
        state_path,
        {
            "schema_version": 1,
            "last_fingerprint": fingerprint,
            "findings_count": len(findings),
            "updated_at": int(time.time()),
        },
    )
    return deduplicated
