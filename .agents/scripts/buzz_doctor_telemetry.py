# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Read-only shard telemetry and alert deduplication for Buzz doctor (GH#42095)."""

from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
import re
import sqlite3
import stat
import time
from typing import Any

from buzz_doctor_worktrees import expand_path
from opencode_db_compat import extract_v2_tool_calls, parse_json_dict, table_columns, v2_db_path

POLICY_BLOCK_RE = re.compile(r"(?:^|\n|\b)BLOCKED(?:\s+by\b|\s*:)", re.IGNORECASE)
HIGH_ERROR_RATE_THRESHOLD = 0.30
HIGH_ERROR_MIN_CALLS = 5
HIGH_POLICY_BLOCK_THRESHOLD = 3
HIGH_INSTRUCTION_RELOAD_THRESHOLD = 3
NON_PRIMARY_AGENTS = frozenset({"compaction", "title", "summary"})
INSTRUCTIONS_UPDATED_MARKER = "Instructions updated"
_SQL_IN_BATCH_SIZE = 500


def _parse_tool_state(raw_data: Any) -> dict[str, Any] | None:
    if not isinstance(raw_data, str):
        return None
    try:
        part = json.loads(raw_data)
    except json.JSONDecodeError:
        return None
    state = part.get("state") if isinstance(part, dict) else None
    return state if isinstance(state, dict) else None


def _classify_status(status: Any, error_text: str) -> tuple[int, int, int]:
    if status == "completed":
        return 1, 0, 0
    if status == "error":
        blocked = 1 if POLICY_BLOCK_RE.search(error_text) else 0
        return 1, 1, blocked
    return 0, 0, 0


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


def _is_anomalous_shard(total: int, failed: int, blocked: int) -> bool:
    if blocked >= HIGH_POLICY_BLOCK_THRESHOLD:
        return True
    return total >= HIGH_ERROR_MIN_CALLS and (failed / total) >= HIGH_ERROR_RATE_THRESHOLD


def _read_regular_json(path: Path) -> dict[str, Any] | None:
    try:
        if path.is_symlink() or not path.is_file():
            return None
        parsed = json.loads(path.read_text(encoding="utf-8"))
        return parsed if isinstance(parsed, dict) else None
    except (OSError, ValueError):
        return None


def _v2_config_path(home: Path) -> Path:
    explicit = os.environ.get("AIDEVOPS_OPENCODE_V2_CONFIG", "").strip()
    if explicit:
        return expand_path(explicit)
    explicit_dir = os.environ.get("AIDEVOPS_OPENCODE_V2_CONFIG_DIR", "").strip()
    if explicit_dir:
        return expand_path(explicit_dir) / "opencode.json"
    explicit_home = os.environ.get("AIDEVOPS_OPENCODE_V2_CONFIG_HOME", "").strip()
    if explicit_home:
        return expand_path(explicit_home) / "opencode" / "opencode.json"
    explicit_root = os.environ.get("AIDEVOPS_OPENCODE_V2_ROOT", "").strip()
    if explicit_root:
        return expand_path(explicit_root) / "config" / "opencode" / "opencode.json"
    return home / ".aidevops" / "runtimes" / "opencode-v2" / "config" / "opencode" / "opencode.json"


def _load_expected_v2_defaults(home: Path) -> tuple[str, str]:
    cfg = _read_regular_json(_v2_config_path(home))
    if cfg is None:
        return "", ""
    agent = str(cfg.get("default_agent") or "Build+").strip()
    model = str(cfg.get("model") or "").strip()
    if not model:
        agents = cfg.get("agents")
        profile = agents.get(agent) if isinstance(agents, dict) else None
        if isinstance(profile, dict):
            model = str(profile.get("model") or "").strip()
    return agent, model


def _load_member_model_pins(home: Path) -> dict[str, str]:
    configured = os.environ.get("AIDEVOPS_TEAM_MODEL_PINS_FILE", "").strip()
    pin_path = expand_path(configured) if configured else home / ".config" / "aidevops" / "buzz-model-pins.json"
    doc = _read_regular_json(pin_path)
    if not doc or doc.get("version") != 1 or not isinstance(doc.get("pins"), dict):
        return {}
    return {
        str(k).strip().lower(): str(v).strip()
        for k, v in doc["pins"].items()
        if isinstance(k, str) and isinstance(v, str) and k.strip() and v.strip()
    }


def _extract_provider_model(data: dict[str, Any]) -> str:
    model_obj = data.get("model")
    if isinstance(model_obj, dict):
        provider = str(model_obj.get("providerID") or model_obj.get("provider") or "").strip()
        model_id = str(model_obj.get("id") or model_obj.get("modelID") or model_obj.get("model") or "").strip()
        if provider and model_id:
            return f"{provider}/{model_id}"
    provider = str(data.get("providerID") or "").strip()
    model_id = str(data.get("modelID") or "").strip()
    return f"{provider}/{model_id}" if provider and model_id else ""


def _extract_input_tokens(data: dict[str, Any]) -> int:
    tokens = data.get("tokens")
    if not isinstance(tokens, dict):
        return 0
    total = 0
    inp = tokens.get("input")
    if isinstance(inp, int) and inp > 0:
        total += inp
    cache = tokens.get("cache")
    if isinstance(cache, dict):
        for key in ("read", "write"):
            val = cache.get(key)
            if isinstance(val, int) and val > 0:
                total += val
    return total


def _is_instruction_reload(msg_type: str, data: dict[str, Any]) -> bool:
    if msg_type not in {"system", "synthetic"}:
        return False
    meta = data.get("metadata")
    if isinstance(meta, dict) and meta.get("notice") == "instructions":
        return True
    desc = data.get("description")
    if isinstance(desc, str) and desc.startswith(INSTRUCTIONS_UPDATED_MARKER):
        return True
    text = data.get("text")
    return isinstance(text, str) and INSTRUCTIONS_UPDATED_MARKER in text


def _build_worktree_matcher(
    worktrees: list[str], member_by_worktree: dict[str, str] | None
) -> list[tuple[str, str]]:
    mapping = member_by_worktree or {}
    entries: dict[str, str] = {}
    for wt in worktrees:
        if not wt:
            continue
        try:
            real_wt = os.path.realpath(wt)
        except OSError:
            real_wt = wt
        entries[real_wt] = mapping.get(real_wt) or mapping.get(wt) or Path(wt).name
    return sorted(entries.items(), key=lambda item: len(item[0]), reverse=True)


def _match_member_for_directory(directory: str, matchers: list[tuple[str, str]]) -> str | None:
    if not directory:
        return None
    try:
        real_dir = os.path.realpath(directory)
    except OSError:
        real_dir = directory
    for real_wt, member in matchers:
        if real_dir == real_wt or real_dir.startswith(real_wt + os.sep):
            return member
    return None


def _new_v2_member_bucket(expected_agent: str, expected_model: str) -> dict[str, Any]:
    return {
        "sessions": 0,
        "root_sessions": 0,
        "assistant_turns": 0,
        "tool_calls": 0,
        "tool_errors": 0,
        "policy_blocks": 0,
        "instruction_reloads": 0,
        "input_tokens": 0,
        "_session_tokens": 0,
        "_observed_models": set(),
        "_observed_agents": set(),
        "expected_agent": expected_agent,
        "expected_model": expected_model,
    }


def _collect_v2_sessions(
    conn: sqlite3.Connection, matchers: list[tuple[str, str]]
) -> dict[str, tuple[str, bool, int]]:
    cols = table_columns(conn, "session_v2")
    if "id" not in cols or "directory" not in cols:
        return {}
    parent_expr = "parent_id" if "parent_id" in cols else "NULL"
    tokens_expr = "COALESCE(tokens_input, 0)" if "tokens_input" in cols else "0"
    cursor = conn.execute(
        f"SELECT id, directory, {parent_expr}, {tokens_expr} FROM session_v2"  # nosec B608 - validated constant column expressions
    )
    matched: dict[str, tuple[str, bool, int]] = {}
    for session_id, directory, parent_id, tokens_input in cursor:
        member = _match_member_for_directory(str(directory or ""), matchers)
        if member is None:
            continue
        is_root = not str(parent_id or "").strip()
        tok = int(tokens_input) if isinstance(tokens_input, int) and tokens_input > 0 else 0
        matched[str(session_id)] = (member, is_root, tok)
    return matched


def _record_v2_message(
    bucket: dict[str, Any],
    is_root: bool,
    row: tuple[str, str, int, dict[str, Any]],
) -> None:
    msg_id, msg_type, msg_ts, data = row
    if _is_instruction_reload(msg_type, data):
        bucket["instruction_reloads"] += 1
        return
    if msg_type != "assistant":
        return
    bucket["assistant_turns"] += 1
    bucket["input_tokens"] += _extract_input_tokens(data)
    for call in extract_v2_tool_calls(data, msg_id, msg_ts):
        t_inc, f_inc, b_inc = _classify_status(call["status"], call["error"])
        bucket["tool_calls"] += t_inc
        bucket["tool_errors"] += f_inc
        bucket["policy_blocks"] += b_inc
    if is_root:
        agent = str(data.get("agent") or "").strip()
        if agent not in NON_PRIMARY_AGENTS:
            if agent:
                bucket["_observed_agents"].add(agent)
            model = _extract_provider_model(data)
            if model:
                bucket["_observed_models"].add(model)


def _member_telemetry_findings(
    member: str, bucket: dict[str, Any], window_hours: int
) -> list[dict[str, Any]]:
    findings: list[dict[str, Any]] = []
    if _is_anomalous_shard(bucket["tool_calls"], bucket["tool_errors"], bucket["policy_blocks"]):
        findings.append(
            {
                "category": "telemetry",
                "severity": "warning",
                "target": member,
                "summary": (
                    f"V2 Buzz member {member} had {bucket['tool_errors']}/{bucket['tool_calls']} "
                    f"failed tool calls ({bucket['policy_blocks']} policy-blocked) in the last {window_hours}h"
                ),
                "repairable": False,
                "action": "Review recent tool refusals in the shared OpenCode V2 database for this Buzz member",
            }
        )
    exp_model = bucket["expected_model"]
    exp_agent = bucket["expected_agent"]
    observed_models = bucket["observed_models"]
    observed_agents = bucket["observed_agents"]
    if (exp_model and any(m != exp_model for m in observed_models)) or (
        exp_agent and any(a != exp_agent for a in observed_agents)
    ):
        findings.append(
            {
                "category": "telemetry",
                "severity": "warning",
                "target": member,
                "summary": (
                    f"V2 Buzz member {member} executed root turns on unexpected route "
                    f"(observed models={','.join(observed_models) or 'none'}, "
                    f"agents={','.join(observed_agents) or 'none'}; "
                    f"expected {exp_agent or 'any'}/{exp_model or 'any'}) in the last {window_hours}h"
                ),
                "repairable": False,
                "action": "Restart this Buzz agent so OpenCode V2 ACP binds the configured route, or check `aidevops buzz model-pin list`",
            }
        )
    if bucket["instruction_reloads"] >= HIGH_INSTRUCTION_RELOAD_THRESHOLD:
        findings.append(
            {
                "category": "telemetry",
                "severity": "warning",
                "target": member,
                "summary": (
                    f"V2 Buzz member {member} recorded {bucket['instruction_reloads']} "
                    f"instruction reloads in the last {window_hours}h"
                ),
                "repairable": False,
                "action": "Verify <v2-config>/opencode/AGENTS.md is a stable non-symlink file via `aidevops setup`",
            }
        )
    return findings


def _finalize_v2_findings(
    buckets: dict[str, dict[str, Any]], window_hours: int
) -> tuple[list[dict[str, Any]], dict[str, dict[str, Any]]]:
    findings: list[dict[str, Any]] = []
    public_members: dict[str, dict[str, Any]] = {}
    for member, bucket in sorted(buckets.items()):
        bucket["observed_models"] = sorted(bucket.pop("_observed_models"))
        bucket["observed_agents"] = sorted(bucket.pop("_observed_agents"))
        session_tokens = bucket.pop("_session_tokens")
        if bucket["input_tokens"] == 0 and session_tokens > 0:
            bucket["input_tokens"] = session_tokens
        public_members[member] = bucket
        findings.extend(_member_telemetry_findings(member, bucket, window_hours))
    return findings, public_members


def _scan_v2_message_batches(
    conn: sqlite3.Connection,
    cutoff_ms: int,
    matched_sessions: dict[str, tuple[str, bool, int]],
    route_defaults: tuple[str, str, dict[str, str]],
) -> tuple[dict[str, dict[str, Any]], set[str]]:
    expected_agent, expected_model, pins = route_defaults
    buckets: dict[str, dict[str, Any]] = {}
    active_sessions: set[str] = set()
    session_ids = list(matched_sessions.keys())
    for start in range(0, len(session_ids), _SQL_IN_BATCH_SIZE):
        batch = session_ids[start : start + _SQL_IN_BATCH_SIZE]
        placeholders = ",".join("?" for _ in batch)
        query = (
            "SELECT id, session_id, type, time_created, data FROM session_message "
            f"WHERE time_created >= ? AND type IN ('assistant', 'system', 'synthetic') "
            f"AND session_id IN ({placeholders})"  # nosec B608 - parameterized placeholder list
        )
        for msg_id, session_id, msg_type, msg_ts, raw_data in conn.execute(query, [cutoff_ms, *batch]):
            data = parse_json_dict(raw_data)
            if data is None:
                continue
            sid = str(session_id)
            member, is_root, sess_tokens = matched_sessions[sid]
            bucket = buckets.get(member)
            if bucket is None:
                bucket = _new_v2_member_bucket(expected_agent, pins.get(member.lower(), expected_model))
                buckets[member] = bucket
            if sid not in active_sessions:
                active_sessions.add(sid)
                bucket["sessions"] += 1
                bucket["root_sessions"] += 1 if is_root else 0
                bucket["_session_tokens"] += sess_tokens
            _record_v2_message(bucket, is_root, (str(msg_id), str(msg_type), int(msg_ts or 0), data))
    return buckets, active_sessions


def _empty_v2_summary() -> dict[str, Any]:
    return {
        "v2_db_scanned": False,
        "v2_sessions_scanned": 0,
        "v2_assistant_turns": 0,
        "v2_instruction_reloads": 0,
        "v2_input_tokens": 0,
        "tool_calls": 0,
        "tool_errors": 0,
        "policy_blocks": 0,
        "v2_members": {},
    }


def _scan_v2_shared_db(
    home: Path,
    db_path: Path,
    window_hours: int,
    worktrees: list[str],
    member_by_worktree: dict[str, str] | None,
) -> tuple[list[dict[str, Any]], dict[str, Any]]:
    summary = _empty_v2_summary()
    matchers = _build_worktree_matcher(worktrees, member_by_worktree)
    if not matchers:
        return [], summary
    cutoff_ms = int((time.time() - window_hours * 3600) * 1000)
    expected_agent, expected_model = _load_expected_v2_defaults(home)
    pins = _load_member_model_pins(home)
    conn: sqlite3.Connection | None = None
    try:
        conn = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True, timeout=0.5)
        conn.execute("PRAGMA busy_timeout = 500")
        conn.execute("PRAGMA query_only = ON")
        if not {"id", "session_id", "type", "time_created", "data"}.issubset(table_columns(conn, "session_message")):
            return [], summary
        summary["v2_db_scanned"] = True
        matched_sessions = _collect_v2_sessions(conn, matchers)
        if not matched_sessions:
            return [], summary
        buckets, active_sessions = _scan_v2_message_batches(
            conn, cutoff_ms, matched_sessions, (expected_agent, expected_model, pins)
        )
    except sqlite3.Error:
        return [], summary
    finally:
        if conn is not None:
            conn.close()

    findings, members = _finalize_v2_findings(buckets, window_hours)
    summary.update(
        {
            "v2_sessions_scanned": len(active_sessions),
            "v2_assistant_turns": sum(m["assistant_turns"] for m in members.values()),
            "v2_instruction_reloads": sum(m["instruction_reloads"] for m in members.values()),
            "v2_input_tokens": sum(m["input_tokens"] for m in members.values()),
            "tool_calls": sum(m["tool_calls"] for m in members.values()),
            "tool_errors": sum(m["tool_errors"] for m in members.values()),
            "policy_blocks": sum(m["policy_blocks"] for m in members.values()),
            "v2_members": members,
        }
    )
    return findings, summary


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


def check_shard_telemetry(
    home: Path,
    window_hours: int,
    worktrees: list[str] | None = None,
    member_by_worktree: dict[str, str] | None = None,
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
        **_empty_v2_summary(),
    }
    cutoff_ms = int((time.time() - window_hours * 3600) * 1000)
    findings = _scan_v1_shards(work_dir / "opencode-interactive", cutoff_ms, window_hours, stats)
    v2_db = v2_db_path(home)
    if v2_db is not None and worktrees:
        v2_findings, v2_summary = _scan_v2_shared_db(home, v2_db, window_hours, worktrees, member_by_worktree)
        findings.extend(v2_findings)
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
