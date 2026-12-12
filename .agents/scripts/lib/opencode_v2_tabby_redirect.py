# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Transcript parity, V2 recovery markers, one-shot launch claims and receipts (GH#42718).

Tabby and Chromium storage are never written. A saved tab is redirected by
replacing the private recovery marker it already points at, or by arming a
one-shot launch claim for its project directory; both are reversible from the
receipt this module writes.
"""

from __future__ import annotations

from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import sqlite3
import time
from typing import Any

from opencode_v2_history_io import open_sqlite_ro, read_v1_session_messages, read_v1_sessions_meta
from opencode_v2_history_schema import build_import_payload

DEFAULT_CLAIM_TTL_HOURS = 72


def work_dir() -> Path:
    env = os.environ.get("AIDEVOPS_WORK_DIR", "").strip()
    return Path(env).expanduser() if env else Path.home() / ".aidevops" / ".agent-workspace" / "work"


def recovery_root() -> Path:
    return work_dir() / "opencode-tabby-recovery"


def _private_dir(path: Path) -> Path:
    path.mkdir(parents=True, exist_ok=True)
    os.chmod(path, 0o700)
    return path


def _atomic_write(path: Path, text: str) -> None:
    tmp = path.with_name(f".{path.name}.{os.getpid()}.tmp")
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(text)
        os.replace(tmp, path)
    finally:
        if tmp.exists():
            tmp.unlink()
    os.chmod(path, 0o600)


def _sha(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def _signature(msg: dict[str, Any]) -> tuple[Any, ...]:
    if msg.get("type") == "user":
        return ("user", msg.get("text") or "")
    content = msg.get("content") if isinstance(msg.get("content"), list) else []
    items = tuple(
        (str(c.get("type")), c.get("text") if "text" in c else f"{c.get('name')}:{c.get('id')}")
        for c in content
        if isinstance(c, dict)
    )
    return ("assistant", items)


def _v2_messages(v2_db: Path, session_id: str) -> dict[str, dict[str, Any]]:
    with open_sqlite_ro(v2_db) as conn:
        rows = conn.execute("SELECT id, data FROM session_message WHERE session_id = ?", (session_id,)).fetchall()
    out: dict[str, dict[str, Any]] = {}
    for row in rows:
        try:
            data = json.loads(row[1])
        except (TypeError, ValueError):
            data = {}
        out[str(row[0])] = data if isinstance(data, dict) else {}
    return out


def verify_transcript_parity(v1_db: Path, v2_db: Path, session_id: str) -> tuple[bool, str]:
    """Return (ok, reason) after comparing every projected V1 message against V2."""
    rows = [r for r in read_v1_sessions_meta(v1_db) if r.get("id") == session_id]
    if not rows:
        return False, "v1-session-missing"
    try:
        with open_sqlite_ro(v1_db) as conn:
            payload = build_import_payload(rows[0], read_v1_session_messages(conn, session_id))
    except sqlite3.Error:
        return False, "v1-unreadable"
    if payload is None:
        return False, "invalid-schema"
    try:
        v2 = _v2_messages(v2_db, session_id)
    except sqlite3.Error:
        return False, "v2-unreadable"
    return _compare_messages({m["id"]: m for m in payload["messages"]}, v2)


def _message_problem(want: dict[str, Any], got: dict[str, Any]) -> str:
    if got.get("type") != want["type"] or _signature(got) != _signature(want):
        return "message-content-mismatch"
    if want["type"] != "assistant":
        return ""
    time_obj = got.get("time")
    if not isinstance(time_obj, dict):
        return "assistant-time-missing"
    return "" if "completed" in time_obj else "assistant-incomplete"


def _compare_messages(expected: dict[str, dict[str, Any]], v2: dict[str, dict[str, Any]]) -> tuple[bool, str]:
    if set(expected) != set(v2):
        return False, f"message-count-mismatch v1={len(expected)} v2={len(v2)}"
    for msg_id, want in expected.items():
        problem = _message_problem(want, v2[msg_id])
        if problem:
            return False, problem
    return True, "ok"


def write_v2_marker(session_id: str, directory: str, data_dir: Path) -> Path:
    """Write a schema-2 V2 marker whose owner is not live; returns the marker path."""
    root = _private_dir(recovery_root())
    marker_dir = _private_dir(root / session_id)
    marker = marker_dir / "recovery.json"
    payload = {
        "schema_version": 2,
        "runtime": "v2",
        "session_id": session_id,
        "directory": os.path.realpath(directory),
        "data_dir": os.path.realpath(str(data_dir)),
        "owner_pid": 0,
        "owner_start": "",
    }
    _atomic_write(marker, json.dumps(payload) + "\n")
    return marker


def arm_claim(session_id: str, directory: str, ttl_hours: int) -> Path:
    """Arm a one-shot claim honoured by the launcher for ``ttl_hours`` (GH#42595 format)."""
    claims = _private_dir(recovery_root() / "launch-claims")
    # The launcher expires a claim 120s after `created`; a future `created`
    # keeps it valid until the next Tabby launch without changing the launcher.
    created = int(time.time()) + ttl_hours * 3600
    claim = claims / f"{created}-{session_id}.claim"
    text = f"session_id={session_id}\ndirectory={os.path.realpath(directory)}\ncreated={created}\nruntime=v2\n"
    _atomic_write(claim, text)
    return claim


def _migration_dir() -> Path:
    return recovery_root() / "v2-migration"


def load_receipts() -> list[dict[str, Any]]:
    folder = _migration_dir() / "receipts"
    out: list[dict[str, Any]] = []
    if folder.is_dir() and not folder.is_symlink():
        for path in sorted(folder.glob("*.json")):
            try:
                data = json.loads(path.read_text(encoding="utf-8"))
            except (OSError, ValueError):
                continue
            if isinstance(data, dict):
                data["_path"] = str(path)
                out.append(data)
    return out


def _save_receipt(receipt: dict[str, Any]) -> Path:
    folder = _private_dir(_migration_dir() / "receipts")
    path = folder / f"{receipt['run_id']}.json"
    _atomic_write(path, json.dumps({k: v for k, v in receipt.items() if k != "_path"}, indent=2) + "\n")
    return path


def active_keys() -> set[tuple[str, str]]:
    keys: set[tuple[str, str]] = set()
    for receipt in load_receipts():
        if receipt.get("state") == "active":
            keys.update((e["session_id"], e.get("claim_directory", "")) for e in receipt.get("entries", []))
    return keys


def active_sessions() -> set[str]:
    return {sid for sid, _ in active_keys()}


def _stage_marker(sid: str, run_id: str) -> tuple[str, str]:
    """Back up a non-V2 marker; return (action, backup path)."""
    marker = recovery_root() / sid / "recovery.json"
    if not (marker.is_file() and not marker.is_symlink()):
        return "created", ""
    try:
        existing = json.loads(marker.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        existing = {}
    if existing.get("runtime") == "v2":
        return "kept", ""
    backup_path = _private_dir(_migration_dir() / "backups" / run_id) / f"{sid}.recovery.json"
    _atomic_write(backup_path, marker.read_text(encoding="utf-8"))
    return "replaced", str(backup_path)


def redirect_entry(entry: dict[str, Any], run_id: str, data_dir: Path, ttl_hours: int) -> dict[str, Any]:
    """Redirect one verified tab; returns its receipt entry."""
    sid = entry["session_id"]
    _private_dir(recovery_root())
    action, backup = _stage_marker(sid, run_id)
    if action != "kept":
        write_v2_marker(sid, entry["directory"], data_dir)
    claim = "" if entry["kind"] == "exact" else str(arm_claim(sid, entry["claim_directory"], ttl_hours))
    return {
        "ref": entry["ref"], "kind": entry["kind"], "session_id": sid, "directory": entry["directory"],
        "claim_directory": entry.get("claim_directory", ""), "marker_action": action,
        "marker_sha256": _sha(recovery_root() / sid / "recovery.json"), "marker_backup": backup, "claim_file": claim,
    }


def new_receipt(run_id: str, v2_backup: str, entries: list[dict[str, Any]]) -> Path:
    return _save_receipt({
        "schema": 1, "run_id": run_id, "state": "active", "v2_backup": v2_backup,
        "created_at": datetime.now(timezone.utc).isoformat(), "entries": entries,
    })


def entry_status(entry: dict[str, Any]) -> str:
    claim = entry.get("claim_file") or ""
    if not claim:
        return "marker-redirected"
    return "pending" if Path(claim).is_file() else "consumed"


def _rollback_entry(entry: dict[str, Any]) -> str:
    sid = entry["session_id"]
    claim = entry.get("claim_file") or ""
    if claim and Path(claim).is_file():
        Path(claim).unlink()
    marker = recovery_root() / sid / "recovery.json"
    if not marker.is_file() or _sha(marker) != entry["marker_sha256"]:
        return f"{sid}: marker changed since migration; left untouched"
    action = entry["marker_action"]
    if action == "kept":
        return f"{sid}: existing V2 marker kept"
    if action == "replaced":
        _atomic_write(marker, Path(entry["marker_backup"]).read_text(encoding="utf-8"))
        return f"{sid}: V1 marker restored"
    marker.unlink()
    try:
        marker.parent.rmdir()
    except OSError:
        pass
    return f"{sid}: migration marker removed"


def rollback_receipt(receipt: dict[str, Any]) -> list[str]:
    """Undo one active receipt; returns one-line outcomes without tab data."""
    lines = [_rollback_entry(entry) for entry in receipt.get("entries", [])]
    receipt["state"] = "rolled_back"
    receipt["rolled_back_at"] = datetime.now(timezone.utc).isoformat()
    _save_receipt(receipt)
    return lines
