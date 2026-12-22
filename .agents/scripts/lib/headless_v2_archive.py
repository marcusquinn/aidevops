#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Archive finished headless OpenCode V2 sessions so they leave the Recent list (GH#43212)."""

from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import sqlite3
import sys
import time
from typing import Any
from urllib.error import HTTPError, URLError
from urllib.parse import quote
from urllib.request import Request, urlopen

_LIB_DIR = str(Path(__file__).resolve().parent)
if _LIB_DIR not in sys.path:
    sys.path.insert(0, _LIB_DIR)

from opencode_v2_mcp_audit import load_loopback_service  # noqa: E402


def _default_service_json() -> Path:
    state_home = os.environ.get("AIDEVOPS_OPENCODE_V2_STATE_HOME", "").strip()
    if state_home:
        return Path(state_home).expanduser() / "opencode" / "service.json"
    v2_root = os.environ.get("AIDEVOPS_OPENCODE_V2_ROOT", "").strip()
    base = Path(v2_root).expanduser() if v2_root else Path.home() / ".aidevops" / "runtimes" / "opencode-v2"
    return base / "state" / "opencode" / "service.json"


def _open_ro(db_path: Path) -> sqlite3.Connection:
    uri = f"file:{quote(str(db_path), safe='/')}?mode=ro"
    conn = sqlite3.connect(uri, uri=True, timeout=5.0)
    conn.execute("PRAGMA query_only = 1")
    return conn


def _is_regular_file(path: Path) -> bool:
    return (not path.is_symlink()) and path.is_file()


def _table_columns(conn: sqlite3.Connection, table: str) -> set[str]:
    return {str(r[1]) for r in conn.execute(f"PRAGMA table_info({table})")}  # nosec B608 - fixed callers


def _top_level_worker_ids(worker_db: Path) -> list[str]:
    if not _is_regular_file(worker_db):
        return []
    try:
        with _open_ro(worker_db) as conn:
            cols = _table_columns(conn, "session_v2")
            if "id" not in cols:
                return []
            where = "WHERE parent_id IS NULL" if "parent_id" in cols else ""
            rows = conn.execute(f"SELECT id FROM session_v2 {where}").fetchall()  # nosec B608
            return [r[0] for r in rows if isinstance(r[0], str)]
    except sqlite3.Error:
        return []


def _ledger_session_ids(ledger_db: Path) -> set[str]:
    if not _is_regular_file(ledger_db):
        return set()
    try:
        with _open_ro(ledger_db) as conn:
            tables = {
                str(r[0])
                for r in conn.execute(
                    "SELECT name FROM sqlite_master WHERE type='table' "
                    "AND name IN ('worker_sessions', 'provider_sessions')"
                )
            }
            return {
                r[0]
                for table in ("worker_sessions", "provider_sessions")
                if table in tables
                for r in conn.execute(f"SELECT session_id FROM {table}")  # nosec B608 - fixed allowlist
                if isinstance(r[0], str)
            }
    except sqlite3.Error:
        return set()


def _active_service_ids(service: tuple[str, dict[str, str]] | None) -> set[str] | None:
    if service is None:
        return None
    req = Request(f"{service[0]}/api/session/active", headers=service[1], method="GET")
    try:
        with urlopen(req, timeout=5) as resp:  # nosec B310 - loopback verified
            payload: Any = json.loads(resp.read().decode("utf-8") or "{}")
    except (HTTPError, URLError, OSError, ValueError):
        return None
    items = payload.get("data") if isinstance(payload, dict) else payload
    if isinstance(items, dict):
        return set(items)
    if not isinstance(items, list):
        return None
    return {
        item if isinstance(item, str) else item["id"]
        for item in items
        if isinstance(item, str) or (isinstance(item, dict) and isinstance(item.get("id"), str))
    }


def _patch_archived(service: tuple[str, dict[str, str]], sid: str) -> bool:
    req = Request(
        f"{service[0]}/api/session/{quote(sid, safe='')}",
        data=b'{"archived":true}',
        headers={**service[1], "Content-Type": "application/json"},
        method="PATCH",
    )
    try:
        with urlopen(req, timeout=5) as resp:  # nosec B310 - loopback verified
            return 200 <= getattr(resp, "status", 200) < 300
    except (HTTPError, URLError, OSError):
        return False


def _sqlite_archive_ids(shared_db: Path, session_ids: list[str]) -> int:
    if not session_ids or not _is_regular_file(shared_db):
        return 0
    now_ms = int(time.time() * 1000)
    try:
        with sqlite3.connect(str(shared_db), timeout=5.0) as conn:
            cols = _table_columns(conn, "session_v2")
            if "time_archived" not in cols:
                return 0
            parent_clause = "AND parent_id IS NULL " if "parent_id" in cols else ""
            sql = (
                "UPDATE session_v2 SET time_archived = ? "  # nosec B608 - fixed table/cols
                f"WHERE id = ? {parent_clause}AND time_archived IS NULL"
            )
            updated = sum(
                max(0, conn.execute(sql, (now_ms, sid)).rowcount or 0)
                for sid in session_ids
            )
            conn.commit()
            return updated
    except sqlite3.Error:
        return 0


def _archive_session_ids(
    shared_db: Path, session_ids: list[str], service_json: Path
) -> tuple[int, int]:
    service = load_loopback_service(service_json)
    fallback = [sid for sid in session_ids if service is None or not _patch_archived(service, sid)]
    via_api = len(session_ids) - len(fallback)
    return via_api, _sqlite_archive_ids(shared_db, fallback)


def _find_sweep_candidates(
    shared_db: Path, ledger_ids: set[str], active_ids: set[str], cutoff_ms: int
) -> list[str]:
    if not ledger_ids or not _is_regular_file(shared_db):
        return []
    try:
        with _open_ro(shared_db) as conn:
            cols = _table_columns(conn, "session_v2")
            if not {"id", "time_archived", "time_updated"} <= cols:
                return []
            clauses = ["time_archived IS NULL", "time_updated < ?"]
            clauses += [f"{c} IS NULL" for c in ("parent_id", "time_busy") if c in cols]
            sql = (
                "SELECT id FROM session_v2 WHERE "  # nosec B608 - fixed allowlist
                + " AND ".join(clauses)
                + " ORDER BY time_updated ASC"
            )
            rows = conn.execute(sql, (cutoff_ms,)).fetchall()
    except sqlite3.Error:
        return []
    return [r[0] for r in rows if isinstance(r[0], str) and r[0] in ledger_ids and r[0] not in active_ids]


def _cmd_archive_ids(args: argparse.Namespace) -> int:
    ids = _top_level_worker_ids(Path(args.ids_from_db).expanduser())
    if not ids:
        return 0
    service_json = Path(args.service_json).expanduser() if args.service_json else _default_service_json()
    via_api, via_db = _archive_session_ids(Path(args.shared_db).expanduser(), ids, service_json)
    print(f"archived={via_api + via_db} api={via_api} sqlite={via_db}")
    return 0


def _cmd_sweep(args: argparse.Namespace) -> int:
    stamp = Path(args.stamp_file).expanduser() if args.stamp_file else None
    if stamp is not None and stamp.is_file() and not args.force:
        return 0
    shared_db = Path(args.shared_db).expanduser()
    ledger_ids = _ledger_session_ids(Path(args.ledger_db).expanduser())
    service_json = Path(args.service_json).expanduser() if args.service_json else _default_service_json()
    active_ids = _active_service_ids(load_loopback_service(service_json))
    if active_ids is None:
        print("sweep deferred: active service state unavailable", file=sys.stderr)
        return 1
    cutoff_ms = int((time.time() - max(0, args.min_age_seconds)) * 1000)
    candidates = _find_sweep_candidates(shared_db, ledger_ids, active_ids, cutoff_ms)
    batch = candidates[: args.limit] if args.limit > 0 else candidates
    via_api, via_db = _archive_session_ids(shared_db, batch, service_json) if batch else (0, 0)
    remaining = max(0, len(candidates) - len(batch))
    if stamp is not None and remaining == 0:
        stamp.parent.mkdir(parents=True, exist_ok=True)
        stamp.write_text(f"{int(time.time())}\n", encoding="utf-8")
    print(f"swept={via_api + via_db} api={via_api} sqlite={via_db} remaining={remaining}")
    return 0


def main(argv: list[str] | None = None) -> int:
    """CLI entry point."""
    parser = argparse.ArgumentParser(description="Archive finished headless OpenCode V2 sessions")
    sub = parser.add_subparsers(dest="command", required=True)

    p_ids = sub.add_parser("archive-ids", help="Archive top-level sessions from one merged worker DB")
    p_ids.add_argument("--shared-db", required=True)
    p_ids.add_argument("--ids-from-db", required=True)
    p_ids.add_argument("--service-json", default="")

    p_sweep = sub.add_parser("sweep", help="Archive stale (>2h) ledger-owned headless V2 sessions")
    p_sweep.add_argument("--shared-db", required=True)
    p_sweep.add_argument("--ledger-db", required=True)
    p_sweep.add_argument("--service-json", default="")
    p_sweep.add_argument("--min-age-seconds", type=int, default=7200)
    p_sweep.add_argument("--limit", type=int, default=200)
    p_sweep.add_argument("--stamp-file", default="")
    p_sweep.add_argument("--force", action="store_true")

    args = parser.parse_args(argv)
    return _cmd_archive_ids(args) if args.command == "archive-ids" else _cmd_sweep(args)


if __name__ == "__main__":
    sys.exit(main())
