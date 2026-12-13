# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Backup, selective import and parity verification for selected V1 sessions (GH#42718)."""

from __future__ import annotations

from pathlib import Path
import sys

from opencode_v2_history_io import (
    backup_v2_db,
    describe_loopback_service_error,
    existing_v2_session_ids,
    load_loopback_service,
    open_sqlite_ro,
    post_session_import,
    read_v1_session_messages,
    read_v1_sessions_meta,
)
from opencode_v2_history_schema import build_import_payload
from opencode_v2_tabby_parity import verify_transcript_parity
from opencode_v2_tabby_select import Ctx


def _import_one(sid: str, db: Path, service: tuple[str, dict[str, str]]) -> str:
    """Import one session; return a failure reason or an empty string."""
    row = next(r for r in read_v1_sessions_meta(db) if r.get("id") == sid)
    with open_sqlite_ro(db) as conn:
        payload = build_import_payload(row, read_v1_session_messages(conn, sid), require_full_content=True)
    if payload is None:
        return "invalid-schema-or-unsupported-content"
    status, detail = post_session_import(service[0], service[1], payload)
    return "" if status in ("imported", "already_present") else (detail or status)


def _import_selected(session_ids: list[str], where: dict[str, Path], ctx: Ctx) -> dict[str, str]:
    """Import selected sessions not yet in V2; return per-session failure reasons."""
    known = existing_v2_session_ids(ctx.v2_db)
    service = load_loopback_service(ctx.service_json)
    failures: dict[str, str] = {}
    for sid in (s for s in session_ids if s not in known):
        reason = "v2-service-offline" if service is None else _import_one(sid, where[sid], service)
        if reason:
            failures[sid] = reason
    return failures


def _prepare_v2(ids: list[str], ctx: Ctx) -> tuple[bool, str]:
    """Back up V2 when imports are needed; return (ok, backup path)."""
    if all(sid in existing_v2_session_ids(ctx.v2_db) for sid in ids):
        return True, ""
    if load_loopback_service(ctx.service_json) is None:
        print(describe_loopback_service_error(ctx.service_json, "applying"), file=sys.stderr)
        return False, ""
    if ctx.v2_db is None:
        raise ValueError("V2 database path is required before backup")
    backup = str(backup_v2_db(ctx.v2_db))
    print(f"V2 SQLite backup written: {backup}")
    return True, backup


def import_and_verify(ids: list[str], where: dict[str, Path], ctx: Ctx) -> tuple[bool, str]:
    ok, backup = _prepare_v2(ids, ctx)
    if not ok:
        return False, ""
    failures = _import_selected(ids, where, ctx)
    if ctx.v2_db is None:
        raise ValueError("V2 database path is required before parity verification")
    for sid in ids:
        if sid in failures:
            passed, reason = False, failures[sid]
        else:
            passed, reason = verify_transcript_parity(where[sid], ctx.v2_db, sid)
        if not passed:
            print(f"Parity check failed for {sid}: {reason}; no tab redirected.", file=sys.stderr)
            return False, ""
    return True, backup
