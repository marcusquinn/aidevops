# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Audit reporting helpers for V1->V2 session history migration (GH#42527)."""

from __future__ import annotations

from dataclasses import dataclass
import json
from pathlib import Path
from typing import Any

from opencode_v2_history_filter import (
    SessionFilter,
    category_counts,
    classify_rows,
    load_headless_ledger_ids,
    select_rows,
)
from opencode_v2_history_io import (
    existing_v2_session_ids,
    load_json_file,
    read_v1_sessions_meta,
)
from opencode_v2_history_verify import find_partial_imports


@dataclass
class AuditOptions:
    """Optional verification sink and session filter for audit_sources."""

    verified_ok: set[str] | None = None
    session_filter: SessionFilter | None = None


def audit_sources(
    sources: list[Path], v2_db: Path | None, state_path: Path, archives: list[Path],
    options: AuditOptions | set[str] | None = None,
) -> dict[str, Any]:
    """Compare active V1 session IDs across *sources* against V2 DB + state file."""
    if isinstance(options, set):
        verified_ok: set[str] | None = options
        flt = SessionFilter()
    elif isinstance(options, AuditOptions):
        verified_ok = options.verified_ok
        flt = options.session_filter or SessionFilter()
    else:
        verified_ok = None
        flt = SessionFilter()
    state = load_json_file(state_path)
    known_v2 = existing_v2_session_ids(v2_db) | set(state.get("imported_ids") or [])
    ledger_ids = load_headless_ledger_ids()
    per_source: list[dict[str, Any]] = []
    seen_v1: set[str] = set()
    selected_v1: set[str] = set()
    imported_unique: set[str] = set()
    categories_by_id: dict[str, str] = {}
    partial: dict[str, str] = {}

    for db in sources:
        rows = read_v1_sessions_meta(db)
        partial.update(find_partial_imports(db, rows, known_v2, v2_db, verified_ok))
        row_cats = classify_rows(rows, ledger_ids)
        categories_by_id.update(row_cats)
        ids = {str(r["id"]) for r in rows if isinstance(r.get("id"), str)}
        matched_rows = select_rows(rows, flt, row_cats)
        matched_ids = {str(r["id"]) for r in matched_rows if isinstance(r.get("id"), str)}
        seen_v1 |= ids
        selected_v1 |= matched_ids
        present = ids & known_v2
        imported_unique |= present
        entry: dict[str, Any] = {
            "path": str(db),
            "total": len(ids),
            "imported": len(present),
            "pending": len(matched_ids - known_v2) if flt.active else len(ids - known_v2),
        }
        if flt.active:
            entry["selected"] = len(matched_ids)
            entry["filtered_out"] = len(ids - matched_ids)
        per_source.append(entry)

    pending_set = (selected_v1 - known_v2) if flt.active else (seen_v1 - known_v2)
    return {
        "database_count": len(sources),
        "total_sessions": len(seen_v1),
        "imported_sessions": len(imported_unique),
        "pending_sessions": len(pending_set),
        "selected_sessions": len(selected_v1),
        "filtered_out_sessions": len(seen_v1 - selected_v1),
        "filter_active": flt.active,
        "categories": category_counts(categories_by_id),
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
    cats = report.get("categories") or {}
    if cats:
        cat_text = ", ".join(f"{name}={count}" for name, count in cats.items())
        print(f"Categories: {cat_text}")
    if report.get("filter_active"):
        print(
            f"Selection filter: {report['selected_sessions']} matched, "
            f"{report['filtered_out_sessions']} filtered out, "
            f"{report['pending_sessions']} pending to import"
        )
    for src in report["sources"]:
        extra = (
            f", {src['selected']} selected, {src['filtered_out']} filtered out"
            if report.get("filter_active") and "selected" in src
            else ""
        )
        print(f"  - {src['path']}: {src['total']} total, {src['imported']} imported, {src['pending']} pending{extra}")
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
