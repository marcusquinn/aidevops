#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Audit and migrate active OpenCode V1 session history into isolated V2 (GH#42527)."""

from __future__ import annotations

import argparse
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import sys
from typing import Any

_SCRIPTS_DIR = str(Path(__file__).resolve().parent)
_LIB_DIR = str(Path(__file__).resolve().parent / "lib")
for _dir in (_LIB_DIR, _SCRIPTS_DIR):
    if _dir not in sys.path:
        sys.path.insert(0, _dir)

from opencode_db_discovery import (  # noqa: E402
    dedupe_existing_files,
    discover_v1_archive_segments,
    discover_v1_databases,
    v2_data_dir,
    v2_db_path,
)
from opencode_v2_history_audit import audit_sources, print_audit  # noqa: E402
from opencode_v2_history_io import (  # noqa: E402
    backup_v2_db,
    existing_v2_session_ids,
    load_json_file,
    load_loopback_service,
    open_sqlite_ro,
    post_session_import,
    read_v1_session_messages,
    read_v1_sessions_meta,
    save_json_private,
)
from opencode_v2_history_verify import find_partial_imports, verify_session  # noqa: E402
from opencode_v2_history_schema import (  # noqa: E402
    build_import_payload,
    topological_session_order,
)


def _default_service_json() -> Path:
    state_home = os.environ.get("AIDEVOPS_OPENCODE_V2_STATE_HOME", "").strip()
    if state_home:
        return Path(state_home).expanduser() / "opencode" / "service.json"
    v2_root = Path(
        os.environ.get("AIDEVOPS_OPENCODE_V2_ROOT", "").strip()
        or str(Path.home() / ".aidevops" / "runtimes" / "opencode-v2")
    ).expanduser()
    return v2_root / "state" / "opencode" / "service.json"


def _default_state_file() -> Path:
    data_root = v2_data_dir() or (Path.home() / ".aidevops" / "runtimes" / "opencode-v2" / "data")
    return data_root / "opencode" / "aidevops-maintenance" / "v1-history-migration-state.json"


class _ImportCtx:
    """Shared mutable import context for one migrate run."""

    def __init__(
        self,
        service: tuple[str, dict[str, str]],
        known_v2: set[str],
        state: dict[str, Any],
        v2_db: Path | None,
    ) -> None:
        self.service = service
        self.known_v2 = known_v2
        self.state = state
        self.v2_db = v2_db


def _import_session(
    ctx: _ImportCtx, payload: dict[str, Any], skipped: dict[str, int]
) -> str:
    """POST one session and verify V2 transcript; return 'imported', 'already', or ''."""
    sid = payload["info"]["id"]
    status, detail = post_session_import(ctx.service[0], ctx.service[1], payload)
    if status not in ("imported", "already_present"):
        skipped[detail] = skipped.get(detail, 0) + 1
        return "unreachable" if status == "unreachable" else ""
    reason = verify_session(ctx.v2_db, sid, payload)
    if reason:
        key = f"unverified-import:{reason.split(':')[0]}"
        skipped[key] = skipped.get(key, 0) + 1
        ctx.state.setdefault("partial_sessions", {})[sid] = reason
        return ""
    ctx.state.get("partial_sessions", {}).pop(sid, None)
    ctx.known_v2.add(sid)
    ctx.state["imported_ids"].append(sid)
    return "imported" if status == "imported" else "already"


def _import_one_db(
    db_path: Path, ctx: _ImportCtx, limit_remaining: int | None
) -> tuple[int, int, dict[str, int]]:
    rows = topological_session_order(read_v1_sessions_meta(db_path))
    verified_ok: set[str] = set()
    partial = find_partial_imports(db_path, rows, ctx.known_v2, ctx.v2_db, verified_ok)
    for sid in verified_ok:
        ctx.state.get("partial_sessions", {}).pop(sid, None)
    if partial:
        ctx.state.setdefault("partial_sessions", {}).update(partial)
    pending_rows = [r for r in rows if str(r.get("id") or "") not in ctx.known_v2]
    if limit_remaining is not None:
        pending_rows = pending_rows[:limit_remaining]
    counts = {"imported": 0, "already": 0}
    skipped: dict[str, int] = {}
    if partial:
        skipped["partial-prior-import"] = len(partial)
    if not pending_rows:
        return 0, 0, skipped

    with open_sqlite_ro(db_path) as conn:
        for row in pending_rows:
            payload = build_import_payload(row, read_v1_session_messages(conn, str(row["id"])))
            if payload is None:
                skipped["invalid-schema"] = skipped.get("invalid-schema", 0) + 1
                continue
            outcome = _import_session(ctx, payload, skipped)
            if outcome in counts:
                counts[outcome] += 1
            elif outcome == "unreachable":
                break
    return counts["imported"], counts["already"], skipped


def _run_import_loop(
    sources: list[Path],
    service: tuple[str, dict[str, str]],
    v2_db: Path | None,
    state_path: Path,
    limit: int,
) -> tuple[int, int, dict[str, int]]:
    state = load_json_file(state_path)
    state.setdefault("imported_ids", [])
    state.setdefault("sources", {})
    known_v2 = existing_v2_session_ids(v2_db) | set(state["imported_ids"])
    imported_total, already_total = 0, 0
    all_skipped: dict[str, int] = {}
    remaining = limit if limit > 0 else None

    ctx = _ImportCtx(service, known_v2, state, v2_db)
    for db in sources:
        imp, alr, skp = _import_one_db(db, ctx, remaining)
        imported_total += imp
        already_total += alr
        for reason, cnt in skp.items():
            all_skipped[reason] = all_skipped.get(reason, 0) + cnt
        state["sources"][str(db)] = {
            "imported": imp,
            "already_present": alr,
            "skipped": skp,
            "updated_at": datetime.now(timezone.utc).isoformat(),
        }
        state["imported_ids"] = sorted(set(state["imported_ids"]))
        save_json_private(state_path, state)
        if remaining is not None:
            remaining = max(0, remaining - imp - alr)
            if remaining == 0:
                break
    return imported_total, already_total, all_skipped


def _run_migrate(
    args: argparse.Namespace,
    sources: list[Path],
    v2_db: Path | None,
    state_path: Path,
    archives: list[Path],
) -> int:
    report = audit_sources(sources, v2_db, state_path, archives)
    known = existing_v2_session_ids(v2_db)
    partial: dict[str, str] = {}
    for db in sources:
        partial.update(find_partial_imports(db, read_v1_sessions_meta(db), known, v2_db))
    if args.dry_run:
        print_audit(report, "text")
        if partial:
            print(f"Partial prior imports (transcript differs from V1): {json.dumps(partial, sort_keys=True)}")
        print("Dry run: no V1 or V2 databases modified.")
        return 0
    if report["pending_sessions"] == 0:
        if partial:
            state = load_json_file(state_path)
            state.setdefault("partial_sessions", {}).update(partial)
            save_json_private(state_path, state)
            print(f"{len(partial)} prior import(s) have transcripts differing from V1: {json.dumps(partial, sort_keys=True)}")
        print("0 active V1 sessions need migration; V2 history unchanged.")
        return 0
    service_path = Path(args.service_json).expanduser() if args.service_json else _default_service_json()
    service = load_loopback_service(service_path)
    if service is None:
        print("V2 service is offline or not on loopback; start opencode2 before migrating history.", file=sys.stderr)
        return 1
    if v2_db is not None and v2_db.is_file():
        print(f"V2 SQLite backup written: {backup_v2_db(v2_db)}")

    imported, already, all_skipped = _run_import_loop(sources, service, v2_db, state_path, args.limit)
    print(
        f"Migrated {imported} V1 session(s) into V2 "
        f"({already} already present, {sum(all_skipped.values())} skipped; "
        f"{len(archives)} sealed archive segment(s) kept read-only)."
    )
    if all_skipped:
        print(f"Skipped reasons: {json.dumps(all_skipped, sort_keys=True)}")
    return 1 if all_skipped.get("service-unreachable") else 0


def _parse_args(argv: list[str] | None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Audit and migrate active OpenCode V1 session history into isolated V2"
    )
    parser.add_argument("--source", action="append", default=[], help="Explicit V1 SQLite DB path(s)")
    parser.add_argument("--v2-db", default="", help="Path to isolated V2 opencode.db")
    parser.add_argument("--state-file", default="", help="Path to resumable migration state JSON")
    parser.add_argument("--service-json", default="", help="Path to V2 service.json")
    sub = parser.add_subparsers(dest="command", required=True)
    p_audit = sub.add_parser("audit", help="Report V1 active sessions and sealed archives vs V2")
    p_audit.add_argument("--format", choices=("text", "summary", "json"), default="text")
    p_mig = sub.add_parser("migrate", help="Import pending active V1 sessions into V2")
    p_mig.add_argument("--dry-run", action="store_true", help="Preview without modifying V2")
    p_mig.add_argument("--limit", type=int, default=0, help="Maximum sessions to import in this run")
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    """CLI entry point."""
    args = _parse_args(argv)
    sources = dedupe_existing_files(Path(p).expanduser() for p in args.source) if args.source else discover_v1_databases()
    v2_db = Path(args.v2_db).expanduser() if args.v2_db else v2_db_path()
    state_path = Path(args.state_file).expanduser() if args.state_file else _default_state_file()
    archives = [] if args.source else discover_v1_archive_segments()
    if args.command == "audit":
        print_audit(audit_sources(sources, v2_db, state_path, archives), args.format)
        return 0
    return _run_migrate(args, sources, v2_db, state_path, archives)


if __name__ == "__main__":
    sys.exit(main())
