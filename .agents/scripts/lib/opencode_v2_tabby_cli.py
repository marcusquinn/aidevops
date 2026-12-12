# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""``tabby`` subcommands of opencode_v2_history_migrate.py (GH#42718).

``preview`` is read-only. ``apply`` imports only explicitly selected sessions,
verifies full transcript parity, then redirects tabs through recovery markers
and one-shot launch claims. ``status`` and ``rollback`` use the local receipt.
Tabby configuration and Chromium storage are never written.
"""

from __future__ import annotations

import argparse
from datetime import datetime
import os
from pathlib import Path
import sys
from typing import Any

from opencode_v2_history_io import (
    backup_v2_db,
    existing_v2_session_ids,
    load_loopback_service,
    open_sqlite_ro,
    post_session_import,
    read_v1_session_messages,
    read_v1_sessions_meta,
)
from opencode_v2_history_schema import build_import_payload
import opencode_v2_tabby_redirect as redirect
from tabby_opencode_recovery import (
    CONFIDENT_KINDS,
    SessionRow,
    classify_tab,
    extract_tabs,
    load_recovery,
    mark_duplicates,
)

_KIND_NOTE = {
    "exact": "exact recovery marker",
    "suffix": "unique session-ID suffix + project",
    "archive": "sealed archive match: explicit selection required",
    "title": "title only: explicit REF=SESSION_ID required",
    "none": "no session: unchanged",
    "stale-marker": "marker without a known V1 session: unchanged",
    "already-v2": "already V2: unchanged",
    "unrelated": "not OpenCode: unchanged",
}


def add_parser(sub: Any) -> None:
    p_tabby = sub.add_parser("tabby", help="Preview and migrate saved Tabby OpenCode V1 tabs to V2")
    tsub = p_tabby.add_subparsers(dest="tabby_command", required=True)
    for name, help_text in (("preview", "List saved tabs and their V1 matches (read-only)"),
                            ("apply", "Import, verify and redirect selected tabs")):
        p = tsub.add_parser(name, help=help_text)
        p.add_argument("--recovery-json", default="", help="Exported tabsRecovery JSON file")
        p.add_argument("--tabby-storage", default="", help="Chromium Local Storage leveldb dir (copied, never modified)")
        if name == "apply":
            p.add_argument("--select", action="append", default=[], metavar="REF[=SESSION_ID]")
            p.add_argument("--select-confident", action="store_true", help="Select all exact and suffix matches")
            p.add_argument("--claim-ttl-hours", type=int, default=redirect.DEFAULT_CLAIM_TTL_HOURS)
            p.add_argument("--dry-run", action="store_true", help="Show the plan without importing or writing")
    tsub.add_parser("status", help="Show receipts and pending/consumed one-shot claims")
    p_rb = tsub.add_parser("rollback", help="Undo the active receipt(s): remove claims, restore V1 markers")
    p_rb.add_argument("--run-id", default="", help="Only this receipt (default: all active)")


def _sessions(sources: list[Path], archives: list[Path]) -> tuple[list[SessionRow], dict[str, Path]]:
    rows: dict[str, SessionRow] = {}
    where: dict[str, Path] = {}
    for archived, dbs in ((False, sources), (True, archives)):
        for db in dbs:
            for row in read_v1_sessions_meta(db):
                sid = row.get("id")
                if not isinstance(sid, str) or row.get("parent_id") or sid in rows:
                    continue
                rows[sid] = SessionRow(sid, str(row.get("directory") or ""), str(row.get("title") or ""), archived, db.name)
                where[sid] = db
    return list(rows.values()), where


def _classify(args: argparse.Namespace, sources: list[Path], archives: list[Path]):
    recovery = load_recovery(args.recovery_json, args.tabby_storage)
    tabs = extract_tabs(recovery)
    sessions, where = _sessions(sources, archives)
    root = redirect.recovery_root()
    classified = [classify_tab(t, sessions, root) for t in tabs]
    mark_duplicates(classified)
    return tabs, classified, where


def _print_preview(classified: list[dict[str, Any]]) -> None:
    counts: dict[str, int] = {}
    for item in classified:
        counts[item["kind"]] = counts.get(item["kind"], 0) + 1
    print(f"{len(classified)} saved Tabby tab(s): " + ", ".join(f"{k}={v}" for k, v in sorted(counts.items())))
    for item in classified:
        if item["kind"] in ("unrelated", "none", "stale-marker", "already-v2"):
            continue
        cands = ", ".join(c["id"] + (" [archive]" if c.get("archived") else "") for c in item["candidates"])
        dup = f" (duplicate of {item['duplicate_of']})" if item.get("duplicate_of") else ""
        print(f"  {item['ref']}  {item['profile'] or '-'}  {_KIND_NOTE[item['kind']]}{dup}: {cands}")
    print("Preview only: no Tabby, V1 or V2 data modified. Apply with: tabby apply --select REF[=SESSION_ID] ...")


def _resolve_selection(args: argparse.Namespace, classified: list[dict[str, Any]]) -> tuple[list[tuple[dict[str, Any], str]], list[str]]:
    by_ref = {c["ref"]: c for c in classified}
    chosen: dict[str, str] = {}
    errors: list[str] = []
    if args.select_confident:
        for item in classified:
            if item["kind"] in CONFIDENT_KINDS and len(item["candidates"]) == 1:
                chosen[item["ref"]] = item["candidates"][0]["id"]
    for spec in args.select:
        ref, _, sid = spec.partition("=")
        item = by_ref.get(ref)
        if item is None:
            errors.append(f"unknown tab reference {ref}")
            continue
        ids = [c["id"] for c in item["candidates"]]
        if item["kind"] == "already-v2" and ids and ids[0] in redirect.active_sessions():
            continue  # redirected by an active receipt: re-selecting is an idempotent no-op
        if item["kind"] in ("unrelated", "none", "stale-marker", "already-v2"):
            errors.append(f"{ref}: {_KIND_NOTE[item['kind']]}")
        elif item["kind"] in ("title", "archive") and not sid:
            errors.append(f"{ref}: needs explicit REF=SESSION_ID ({_KIND_NOTE[item['kind']]})")
        elif sid and sid not in ids:
            errors.append(f"{ref}: {sid} is not a candidate for this tab")
        else:
            chosen[ref] = sid or ids[0]
    return [(by_ref[r], s) for r, s in chosen.items()], errors


def _import_selected(session_ids: list[str], where: dict[str, Path], v2_db: Path | None, service: tuple[str, dict[str, str]] | None) -> dict[str, str]:
    """Import selected sessions not yet in V2; return per-session failure reasons."""
    known = existing_v2_session_ids(v2_db)
    failures: dict[str, str] = {}
    for sid in session_ids:
        if sid in known:
            continue
        if service is None:
            failures[sid] = "v2-service-offline"
            continue
        db = where[sid]
        row = next(r for r in read_v1_sessions_meta(db) if r.get("id") == sid)
        with open_sqlite_ro(db) as conn:
            payload = build_import_payload(row, read_v1_session_messages(conn, sid))
        if payload is None:
            failures[sid] = "invalid-schema"
            continue
        status, detail = post_session_import(service[0], service[1], payload)
        if status not in ("imported", "already_present"):
            failures[sid] = detail or status
    return failures


def _build_plan(picked: list[tuple[dict[str, Any], str]], tabs: list[Any], where: dict[str, Path], sessions_dir: dict[str, str]) -> list[dict[str, Any]]:
    tab_by_ref = {t.ref: t for t in tabs}
    plan: list[dict[str, Any]] = []
    for item, sid in picked:
        tab = tab_by_ref[item["ref"]]
        exact = item["kind"] == "exact"
        plan.append({"ref": item["ref"], "kind": item["kind"], "session_id": sid,
                     "directory": sessions_dir[sid], "claim_directory": "" if exact else os.path.realpath(tab.cwd)})
    return plan


def _apply(args: argparse.Namespace, sources: list[Path], archives: list[Path], v2_db: Path | None, service_json: Path, data_dir: Path | None) -> int:
    tabs, classified, where = _classify(args, sources, archives)
    picked, errors = _resolve_selection(args, classified)
    for message in errors:
        print(f"Rejected selection: {message}", file=sys.stderr)
    if errors or not (picked or args.select or args.select_confident):
        print("Nothing applied: fix the selection (see preview).", file=sys.stderr)
        return 1
    if not picked:
        print("Idempotent no-op: receipts already cover every selection.")
        return 0
    sessions_dir = {s.id: s.directory for s in _sessions(sources, archives)[0]}
    plan = _build_plan(picked, tabs, where, sessions_dir)
    done = redirect.active_keys()
    fresh: list[dict[str, Any]] = []
    for e in plan:  # duplicate tabs share one redirect per (session, launch directory)
        key = (e["session_id"], e["claim_directory"])
        if key not in done:
            done.add(key)
            fresh.append(e)
    missing = [e["session_id"] for e in fresh if not os.path.isdir(e["directory"])]
    if missing:
        print(f"Session directory missing for: {', '.join(missing)}; nothing applied.", file=sys.stderr)
        return 1
    print(f"Plan: {len(plan)} selected, {len(plan) - len(fresh)} already redirected, {len(fresh)} to redirect.")
    if args.dry_run or not fresh:
        print("Dry run: nothing written." if args.dry_run else "Idempotent no-op: receipts already cover every selection.")
        return 0
    if v2_db is None or data_dir is None:
        print("Isolated V2 database not found.", file=sys.stderr)
        return 1
    ids = sorted({e["session_id"] for e in fresh})
    service = load_loopback_service(service_json)
    backup = ""
    if any(sid not in existing_v2_session_ids(v2_db) for sid in ids):
        if service is None:
            print("V2 service is offline or not on loopback; start opencode2 before applying.", file=sys.stderr)
            return 1
        backup = str(backup_v2_db(v2_db))
        print(f"V2 SQLite backup written: {backup}")
    failures = _import_selected(ids, where, v2_db, service)
    for sid in ids:
        ok, reason = (False, failures[sid]) if sid in failures else redirect.verify_transcript_parity(where[sid], v2_db, sid)
        if not ok:
            print(f"Parity check failed for {sid}: {reason}; no tab redirected.", file=sys.stderr)
            return 1
    run_id = datetime.now().strftime("%Y%m%d-%H%M%S") + f"-{os.getpid()}"
    entries = [redirect.redirect_entry(e, run_id, data_dir, args.claim_ttl_hours) for e in fresh]
    path = redirect.new_receipt(run_id, backup, entries)
    print(f"Redirected {len(entries)} tab(s) to V2 after full transcript parity. Receipt: {path}")
    print("Restart Tabby to resume them in V2. Undo: tabby rollback")
    return 0


def _status() -> int:
    receipts = redirect.load_receipts()
    if not receipts:
        print("No Tabby V2 migration receipts.")
        return 0
    for receipt in receipts:
        print(f"{receipt['run_id']}: {receipt['state']}")
        for entry in receipt["entries"]:
            print(f"  {entry['ref']} {entry['session_id']} {entry['kind']}: {redirect.entry_status(entry)}")
    return 0


def _rollback(run_id: str) -> int:
    active = [r for r in redirect.load_receipts() if r.get("state") == "active" and run_id in ("", r["run_id"])]
    if not active:
        print("No active receipt to roll back.")
        return 0
    for receipt in active:
        for line in redirect.rollback_receipt(receipt):
            print(line)
        print(f"Rolled back {receipt['run_id']}; imported V2 sessions are kept.")
    return 0


def run(args: argparse.Namespace, sources: list[Path], archives: list[Path], v2_db: Path | None, service_json: Path, data_dir: Path | None) -> int:
    """Dispatch a ``tabby`` subcommand."""
    cmd = args.tabby_command
    try:
        if cmd == "preview":
            _, classified, _ = _classify(args, sources, archives)
            _print_preview(classified)
            return 0
        if cmd == "apply":
            return _apply(args, sources, archives, v2_db, service_json, data_dir)
    except ValueError as exc:
        print(f"Tabby recovery data unavailable: {exc}", file=sys.stderr)
        return 1
    return _status() if cmd == "status" else _rollback(args.run_id)
