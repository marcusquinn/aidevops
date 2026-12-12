# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Transcript parity, V2 recovery markers, one-shot launch claims and receipts (GH#42718).

Tabby and Chromium storage are never written. A saved tab is redirected by
replacing the private recovery marker it already points at, or by arming a
one-shot launch claim for its project directory; both are reversible from the
receipt this module writes.
"""

from __future__ import annotations

from contextlib import suppress
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import time
from typing import Any


from opencode_v2_tabby_storage import (
    _atomic_write, _migration_dir, _private_dir, _save_receipt, _sha, _sync_dir,
    load_receipts as load_receipts, migration_lock as migration_lock, recovery_root as recovery_root,
)

DEFAULT_CLAIM_TTL_HOURS = 72


def _marker_text(session_id: str, directory: str, data_dir: Path) -> str:
    """Serialize once so the journal records the exact bytes to be installed."""
    payload = {
        "schema_version": 2,
        "runtime": "v2",
        "session_id": session_id,
        "directory": os.path.realpath(directory),
        "data_dir": os.path.realpath(str(data_dir)),
        "owner_pid": 0,
        "owner_start": "",
    }
    return json.dumps(payload) + "\n"


def _plan_claim(session_id: str, directory: str, ttl_hours: int) -> tuple[Path, str]:
    """Choose an unused claim path before journalling the redirect."""
    claims = _private_dir(recovery_root() / "launch-claims")
    # The launcher expires a claim 120s after `created`; a future `created`
    # keeps it valid until the next Tabby launch without changing the launcher.
    created = int(time.time()) + ttl_hours * 3600
    claim = claims / f"{created}-{session_id}.claim"
    while os.path.lexists(claim):
        created += 1
        claim = claims / f"{created}-{session_id}.claim"
    text = f"session_id={session_id}\ndirectory={os.path.realpath(directory)}\ncreated={created}\nruntime=v2\n"
    return claim, text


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
    if marker.parent.is_symlink() or marker.is_symlink():
        raise OSError("Refusing symlink recovery marker")
    if not marker.exists():
        return "created", ""
    if not marker.is_file():
        raise OSError("Expected a regular recovery marker")
    try:
        existing = json.loads(marker.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        existing = {}
    if existing.get("runtime") == "v2":
        return "kept", ""
    backup_path = _private_dir(_migration_dir() / "backups" / run_id) / f"{sid}.recovery.json"
    _atomic_write(backup_path, marker.read_text(encoding="utf-8"))
    return "replaced", str(backup_path)


def _redirect_entry(entry: dict[str, Any], receipt: dict[str, Any], data_dir: Path, ttl_hours: int) -> None:
    """Journal the undo information before either redirect can become visible."""
    sid = entry["session_id"]
    action, backup = _stage_marker(sid, receipt["run_id"])
    marker = _private_dir(recovery_root() / sid) / "recovery.json"
    text = _marker_text(sid, entry["directory"], data_dir)
    if action == "kept" and _marker_identity(json.loads(marker.read_text())) != _marker_identity(json.loads(text)):
        raise ValueError("Existing V2 marker targets a different runtime or session")
    claim = None if entry["kind"] == "exact" else _plan_claim(sid, entry["claim_directory"], ttl_hours)
    record = {
        **entry, "marker_action": action, "marker_backup": backup,
        "marker_sha256": _sha(marker) if action == "kept" else hashlib.sha256(text.encode()).hexdigest(),
        "marker_identity": _marker_identity(json.loads(text)),
        "claim_file": str(claim[0]) if claim else "", "progress": "prepared",
    }
    receipt["entries"].append(record)
    _save_receipt(receipt)
    if action != "kept":
        _atomic_write(marker, text)
    if claim:
        _atomic_write(*claim)
    record["progress"] = "applied"
    _save_receipt(receipt)


def apply_plan(run_id: str, v2_backup: str, plan: list[dict[str, Any]], data_dir: Path, ttl_hours: int) -> Path:
    _private_dir(recovery_root())
    receipt: dict[str, Any] = {
        "schema": 1, "run_id": run_id, "state": "applying", "v2_backup": v2_backup,
        "created_at": datetime.now(timezone.utc).isoformat(), "entries": [],
    }
    _save_receipt(receipt)
    for entry in plan:
        _redirect_entry(entry, receipt, data_dir, ttl_hours)
    receipt["state"] = "active"
    return _save_receipt(receipt)


def entry_status(entry: dict[str, Any]) -> str:
    if entry.get("progress") == "prepared":
        return "redirect incomplete; check rollback"
    claim = entry.get("claim_file") or ""
    if not claim:
        return "marker-redirected"
    if not Path(claim).is_file():
        return "consumed"
    fields = dict(line.split("=", 1) for line in Path(claim).read_text().splitlines() if "=" in line)
    return "expired" if int(fields.get("created", "0")) + 120 < time.time() else "pending"


def _marker_identity(data: dict[str, Any]) -> dict[str, Any]:
    """Only process ownership may change during a normal resumed TUI launch."""
    return {k: v for k, v in data.items() if k not in ("owner_pid", "owner_start")}


def _matches_marker(marker: Path, entry: dict[str, Any]) -> bool:
    if marker.is_symlink() or marker.parent.is_symlink() or not marker.is_file():
        return False
    if _sha(marker) == entry["marker_sha256"]:
        return True
    try:
        data = json.loads(marker.read_text(encoding="utf-8"))
    except (ValueError, OSError):
        return False
    return isinstance(data, dict) and _marker_identity(data) == entry.get("marker_identity")


def _marker_untouched(marker: Path, entry: dict[str, Any]) -> bool:
    """A crash can occur after journalling but before the marker write."""
    if entry.get("progress") != "prepared":
        return False
    if entry["marker_action"] == "created":
        return not os.path.lexists(marker)
    if entry["marker_action"] != "replaced" or not marker.is_file() or marker.is_symlink():
        return False
    return _sha(marker) == _sha(Path(entry["marker_backup"]))


def _rollback_entry(entry: dict[str, Any]) -> str:
    sid = entry["session_id"]
    claim = entry.get("claim_file") or ""
    if claim and Path(claim).is_file():
        Path(claim).unlink()
        _sync_dir(Path(claim).parent)
    marker = recovery_root() / sid / "recovery.json"
    action = entry["marker_action"]
    if _marker_untouched(marker, entry):
        action = "untouched"
    elif not _matches_marker(marker, entry):
        action = "changed"
    elif action == "replaced":
        _atomic_write(marker, Path(entry["marker_backup"]).read_text(encoding="utf-8"))
    elif action == "created":
        marker.unlink()
        _sync_dir(marker.parent)
        with suppress(OSError):
            marker.parent.rmdir()
    notes = {
        "changed": "marker changed since migration; left untouched",
        "kept": "existing V2 marker kept",
        "replaced": "V1 marker restored",
        "created": "migration marker removed",
        "untouched": "marker was not modified",
    }
    entry["rollback_pending"] = action == "changed"
    if action != "changed":
        entry["progress"] = "rolled_back"
    return f"{sid}: {notes[action]}"


def rollback_receipt(receipt: dict[str, Any]) -> list[str]:
    """Undo one active receipt; returns one-line outcomes without tab data."""
    entries = receipt.get("entries", [])
    lines = []
    for entry in reversed(entries):
        if entry.get("progress") != "rolled_back":
            lines.append(_rollback_entry(entry))
            _save_receipt(receipt)
    receipt["state"] = "applying" if any(e.get("rollback_pending") for e in entries) else "rolled_back"
    receipt["rolled_back_at"] = datetime.now(timezone.utc).isoformat()
    _save_receipt(receipt)
    return lines
