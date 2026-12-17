#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Audit and migrate active OpenCode V1 session history into isolated V2 (GH#42527)."""

from __future__ import annotations

import argparse
from dataclasses import dataclass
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
import opencode_v2_tabby_cli  # noqa: E402
from opencode_v2_history_audit import AuditOptions, audit_sources, print_audit  # noqa: E402
from opencode_v2_history_filter import SessionFilter, parse_since_ms  # noqa: E402
from opencode_v2_history_import import ImportContext, import_one_db  # noqa: E402
from opencode_v2_history_io import (  # noqa: E402
    backup_v2_db,
    describe_loopback_service_error,
    existing_v2_session_ids,
    load_json_file,
    load_loopback_service,
    save_json_private,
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


def _build_session_filter(args: argparse.Namespace) -> SessionFilter:
    since_raw = getattr(args, "since", "") or ""
    since_ms = parse_since_ms(since_raw) if since_raw else None
    raw_sessions = list(getattr(args, "session", []) or [])
    if any(not s or not s.strip() for s in raw_sessions):
        raise ValueError("--session requires a non-empty session ID")
    raw_excludes = list(getattr(args, "exclude_title", []) or [])
    if any(not p or not p.strip() for p in raw_excludes):
        raise ValueError("--exclude-title requires a non-empty glob pattern")
    return SessionFilter(
        interactive_only=bool(getattr(args, "interactive_only", False)),
        exclude_titles=tuple(raw_excludes),
        since_ms=since_ms,
        session_ids=frozenset(s.strip() for s in raw_sessions),
        archive_automated=bool(getattr(args, "archive_automated", False)),
    )


@dataclass(frozen=True)
class _MigratePaths:
    sources: list[Path]
    v2_db: Path | None
    state_path: Path
    archives: list[Path]


def _run_import_loop(
    paths: _MigratePaths,
    service: tuple[str, dict[str, str]],
    limit: int,
    session_filter: SessionFilter,
) -> tuple[int, int, dict[str, int], int]:
    state = load_json_file(paths.state_path)
    state.setdefault("imported_ids", [])
    state.setdefault("sources", {})
    known_v2 = existing_v2_session_ids(paths.v2_db) | set(state["imported_ids"])
    imported_total, already_total = 0, 0
    all_skipped: dict[str, int] = {}
    remaining = limit if limit > 0 else None

    ctx = ImportContext(service, known_v2, state, paths.v2_db, session_filter)
    for db in paths.sources:
        imp, alr, skp = import_one_db(db, ctx, remaining)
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
        save_json_private(paths.state_path, state)
        if remaining is not None:
            remaining = max(0, remaining - imp - alr)
            if remaining == 0:
                break
    return imported_total, already_total, all_skipped, ctx.archived_automated


def _run_migrate(
    args: argparse.Namespace,
    paths: _MigratePaths,
    session_filter: SessionFilter,
) -> int:
    verified_ok: set[str] = set()
    report = audit_sources(
        paths.sources,
        paths.v2_db,
        paths.state_path,
        paths.archives,
        AuditOptions(verified_ok=verified_ok, session_filter=session_filter),
    )
    partial = report["partial_sessions"]
    if args.dry_run:
        print_audit(report, "text")
        print("Dry run: no V1 or V2 databases modified.")
        return 0
    if report["pending_sessions"] == 0:
        state = load_json_file(paths.state_path)
        old_partial = dict(state.get("partial_sessions", {}))
        for sid in verified_ok:
            state.get("partial_sessions", {}).pop(sid, None)
        if partial:
            state.setdefault("partial_sessions", {}).update(partial)
        if state.get("partial_sessions", {}) != old_partial:
            save_json_private(paths.state_path, state)
        if partial:
            print(f"{len(partial)} prior import(s) have transcripts differing from V1: {json.dumps(partial, sort_keys=True)}")
        print("0 active V1 sessions need migration; V2 history unchanged.")
        return 0
    service_path = Path(args.service_json).expanduser() if args.service_json else _default_service_json()
    service = load_loopback_service(service_path)
    if service is None:
        print(describe_loopback_service_error(service_path, "migrating history"), file=sys.stderr)
        return 1
    if paths.v2_db is not None and paths.v2_db.is_file():
        print(f"V2 SQLite backup written: {backup_v2_db(paths.v2_db)}")

    imported, already, all_skipped, archived_auto = _run_import_loop(
        paths, service, args.limit, session_filter
    )
    archived_note = f"; archived {archived_auto} automated session(s)" if archived_auto else ""
    print(
        f"Migrated {imported} V1 session(s) into V2 "
        f"({already} already present, {sum(all_skipped.values())} skipped{archived_note}; "
        f"{len(paths.archives)} sealed archive segment(s) kept read-only)."
    )
    if all_skipped:
        print(f"Skipped reasons: {json.dumps(all_skipped, sort_keys=True)}")
    return 1 if all_skipped.get("service-unreachable") else 0


def _add_filter_args(subparser: argparse.ArgumentParser) -> None:
    subparser.add_argument(
        "--interactive-only",
        action="store_true",
        help="Skip headless worker, skill-eval, agent-workspace, and scratch-directory sessions",
    )
    subparser.add_argument(
        "--exclude-title",
        action="append",
        default=[],
        metavar="GLOB",
        help="Exclude sessions whose title matches GLOB (repeatable)",
    )
    subparser.add_argument(
        "--since",
        default="",
        metavar="DATE",
        help="Include only sessions created or updated on/after DATE (YYYY-MM-DD, ISO-8601, or epoch)",
    )
    subparser.add_argument(
        "--session",
        action="append",
        default=[],
        metavar="ID",
        help="Include only the specified session ID(s) and required ancestor parents (repeatable)",
    )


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
    _add_filter_args(p_audit)
    p_mig = sub.add_parser("migrate", help="Import pending active V1 sessions into V2")
    p_mig.add_argument("--dry-run", action="store_true", help="Preview without modifying V2")
    p_mig.add_argument("--limit", type=int, default=0, help="Maximum sessions to import in this run")
    p_mig.add_argument(
        "--archive-automated",
        action="store_true",
        help="Archive imported sessions matching automation heuristics via V2 PATCH /api/session/{id}",
    )
    _add_filter_args(p_mig)
    opencode_v2_tabby_cli.add_parser(sub)
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    """CLI entry point."""
    args = _parse_args(argv)
    sources = dedupe_existing_files(Path(p).expanduser() for p in args.source) if args.source else discover_v1_databases()
    v2_db = Path(args.v2_db).expanduser() if args.v2_db else v2_db_path()
    state_path = Path(args.state_file).expanduser() if args.state_file else _default_state_file()
    archives = [] if args.source else discover_v1_archive_segments()
    if args.command == "tabby":
        service_path = Path(args.service_json).expanduser() if args.service_json else _default_service_json()
        ctx = opencode_v2_tabby_cli.Ctx(sources, archives, v2_db, service_path, v2_data_dir())
        return opencode_v2_tabby_cli.run(args, ctx)
    try:
        session_filter = _build_session_filter(args)
    except ValueError as exc:
        print(str(exc), file=sys.stderr)
        return 2
    paths = _MigratePaths(sources, v2_db, state_path, archives)
    if args.command == "audit":
        print_audit(
            audit_sources(
                paths.sources,
                paths.v2_db,
                paths.state_path,
                paths.archives,
                AuditOptions(session_filter=session_filter),
            ),
            args.format,
        )
        return 0
    return _run_migrate(args, paths, session_filter)


if __name__ == "__main__":
    sys.exit(main())
