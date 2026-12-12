# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Audit reporting helpers for V1->V2 session history migration (GH#42527)."""

from __future__ import annotations

import json
from pathlib import Path
from typing import Any

from opencode_v2_history_io import (
    existing_v2_session_ids,
    load_json_file,
    read_v1_sessions_meta,
)
from opencode_v2_history_verify import find_partial_imports


def audit_sources(
    sources: list[Path], v2_db: Path | None, state_path: Path, archives: list[Path],
    verified_ok: set[str] | None = None,
) -> dict[str, Any]:
    """Compare active V1 session IDs across *sources* against V2 DB + state file."""
    state = load_json_file(state_path)
    known_v2 = existing_v2_session_ids(v2_db) | set(state.get("imported_ids") or [])
    per_source: list[dict[str, Any]] = []
    seen_v1: set[str] = set()
    imported_unique: set[str] = set()
    partial: dict[str, str] = {}

    for db in sources:
        rows = read_v1_sessions_meta(db)
        partial.update(find_partial_imports(db, rows, known_v2, v2_db, verified_ok))
        ids = {str(r["id"]) for r in rows if isinstance(r.get("id"), str)}
        seen_v1 |= ids
        present = ids & known_v2
        imported_unique |= present
        per_source.append(
            {"path": str(db), "total": len(ids), "imported": len(present), "pending": len(ids - known_v2)}
        )

    return {
        "database_count": len(sources),
        "total_sessions": len(seen_v1),
        "imported_sessions": len(imported_unique),
        "pending_sessions": len(seen_v1 - known_v2),
        "partial_sessions": partial,
        "sealed_archives": [str(p) for p in archives],
        "sources": per_source,
    }


def _print_summary(report: dict[str, Any]) -> None:
    total = report["total_sessions"]
    archive_count = len(report["sealed_archives"])
    if total == 0 and archive_count == 0:
        return
    arc = f"; {archive_count} sealed archive(s) read-only" if archive_count else ""
    print(
        f"{total} session(s) in {report['database_count']} V1 DB(s), "
        f"imported {report['imported_sessions']} ({report['pending_sessions']} pending){arc}"
    )
    if report["pending_sessions"] > 0:
        print("  Hint: aidevops opencode-runtime migrate-history --dry-run")


def _print_text(report: dict[str, Any]) -> None:
    print(
        f"V1 session history: {report['total_sessions']} active session(s) across "
        f"{report['database_count']} database(s), {report['imported_sessions']} in V2, "
        f"{report['pending_sessions']} pending"
    )
    for src in report["sources"]:
        print(f"  - {src['path']}: {src['total']} total, {src['imported']} imported, {src['pending']} pending")
    if report["sealed_archives"]:
        print(
            f"Sealed archive segments ({len(report['sealed_archives'])}, kept read-only — "
            "search via session_text_search.py):"
        )
        for path in report["sealed_archives"]:
            print(f"  - {path}")
    if report["pending_sessions"] > 0:
        print("Hint: aidevops opencode-runtime migrate-history --dry-run")


def print_audit(report: dict[str, Any], fmt: str) -> None:
    """Render history parity report in json, summary, or text format."""
    if fmt == "json":
        print(json.dumps(report, indent=2))
    elif fmt == "summary":
        _print_summary(report)
    else:
        _print_text(report)
    if fmt != "json" and report.get("partial_sessions"):
        print(f"Partial prior imports (transcript differs from V1): {json.dumps(report['partial_sessions'], sort_keys=True)}")
