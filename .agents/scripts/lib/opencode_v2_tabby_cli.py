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
from typing import Any, NamedTuple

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

_UNCHANGED_KINDS = ("unrelated", "none", "stale-marker", "already-v2")
_EXPLICIT_KINDS = ("title", "archive")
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


class Ctx(NamedTuple):
    """Resolved runtime paths shared by every ``tabby`` subcommand."""

    sources: list[Path]
    archives: list[Path]
    v2_db: Path | None
    service_json: Path
    data_dir: Path | None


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


def _sessions(ctx: Ctx) -> tuple[list[SessionRow], dict[str, Path]]:
    rows: dict[str, SessionRow] = {}
    where: dict[str, Path] = {}
    for archived, dbs in ((False, ctx.sources), (True, ctx.archives)):
        for db in dbs:
            for row in read_v1_sessions_meta(db):
                sid = row.get("id")
                if not isinstance(sid, str) or row.get("parent_id") or sid in rows:
                    continue
                rows[sid] = SessionRow(sid, str(row.get("directory") or ""), str(row.get("title") or ""), archived, db.name)
                where[sid] = db
    return list(rows.values()), where


def _classify(args: argparse.Namespace, ctx: Ctx) -> tuple[list[Any], list[dict[str, Any]], dict[str, Path], dict[str, str]]:
    tabs = extract_tabs(load_recovery(args.recovery_json, args.tabby_storage))
    sessions, where = _sessions(ctx)
    classified = [classify_tab(t, sessions, redirect.recovery_root()) for t in tabs]
    mark_duplicates(classified)
    return tabs, classified, where, {s.id: s.directory for s in sessions}


def _print_preview(classified: list[dict[str, Any]]) -> None:
    counts: dict[str, int] = {}
    for item in classified:
        counts[item["kind"]] = counts.get(item["kind"], 0) + 1
    print(f"{len(classified)} saved Tabby tab(s): " + ", ".join(f"{k}={v}" for k, v in sorted(counts.items())))
    for item in classified:
        if item["kind"] in _UNCHANGED_KINDS:
            continue
        cands = ", ".join(c["id"] + (" [archive]" if c.get("archived") else "") for c in item["candidates"])
        dup = f" (duplicate of {item['duplicate_of']})" if item.get("duplicate_of") else ""
        print(f"  {item['ref']}  {item['profile'] or '-'}  {_KIND_NOTE[item['kind']]}{dup}: {cands}")
    print("Preview only: no Tabby, V1 or V2 data modified. Apply with: tabby apply --select REF[=SESSION_ID] ...")


def _validate_pick(item: dict[str, Any], sid: str) -> str:
    """Return an error for selecting *sid* on this tab, or an empty string."""
    ref, kind, ids = item["ref"], item["kind"], [c["id"] for c in item["candidates"]]
    if kind in _UNCHANGED_KINDS:
        return f"{ref}: {_KIND_NOTE[kind]}"
    if kind in _EXPLICIT_KINDS and not sid:
        return f"{ref}: needs explicit REF=SESSION_ID ({_KIND_NOTE[kind]})"
    if sid and sid not in ids:
        return f"{ref}: {sid} is not a candidate for this tab"
    return ""


def _resolve_selection(args: argparse.Namespace, classified: list[dict[str, Any]]) -> tuple[list[tuple[dict[str, Any], str]], list[str]]:
    by_ref = {c["ref"]: c for c in classified}
    chosen: dict[str, str] = {}
    errors: list[str] = []
    if args.select_confident:
        chosen.update({c["ref"]: c["candidates"][0]["id"] for c in classified
                       if c["kind"] in CONFIDENT_KINDS and len(c["candidates"]) == 1})
    redirected = redirect.active_sessions()
    for spec in args.select:
        ref, _, sid = spec.partition("=")
        item = by_ref.get(ref)
        if item is None:
            errors.append(f"unknown tab reference {ref}")
        elif item["kind"] == "already-v2" and item["candidates"] and item["candidates"][0]["id"] in redirected:
            continue  # redirected by an active receipt: re-selecting is an idempotent no-op
        elif (error := _validate_pick(item, sid)):
            errors.append(error)
        else:
            chosen[ref] = sid or item["candidates"][0]["id"]
    return [(by_ref[r], s) for r, s in chosen.items()], errors


def _import_one(sid: str, db: Path, service: tuple[str, dict[str, str]]) -> str:
    """Import one session; return a failure reason or an empty string."""
    row = next(r for r in read_v1_sessions_meta(db) if r.get("id") == sid)
    with open_sqlite_ro(db) as conn:
        payload = build_import_payload(row, read_v1_session_messages(conn, sid))
    if payload is None:
        return "invalid-schema"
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


def _build_plan(picked: list[tuple[dict[str, Any], str]], tabs: list[Any], dirs: dict[str, str]) -> list[dict[str, Any]]:
    """One entry per (session, launch directory); duplicate tabs share a redirect."""
    cwd_by_ref = {t.ref: t.cwd for t in tabs}
    done = redirect.active_keys()
    plan: list[dict[str, Any]] = []
    for item, sid in picked:
        claim_dir = "" if item["kind"] == "exact" else os.path.realpath(cwd_by_ref[item["ref"]])
        key = (sid, claim_dir)
        if key not in done:
            done.add(key)
            plan.append({"ref": item["ref"], "kind": item["kind"], "session_id": sid,
                         "directory": dirs[sid], "claim_directory": claim_dir})
    return plan


def _prepare_v2(ids: list[str], ctx: Ctx) -> tuple[bool, str]:
    """Back up V2 when imports are needed; return (ok, backup path)."""
    if all(sid in existing_v2_session_ids(ctx.v2_db) for sid in ids):
        return True, ""
    if load_loopback_service(ctx.service_json) is None:
        print("V2 service is offline or not on loopback; start opencode2 before applying.", file=sys.stderr)
        return False, ""
    assert ctx.v2_db is not None
    backup = str(backup_v2_db(ctx.v2_db))
    print(f"V2 SQLite backup written: {backup}")
    return True, backup


def _import_and_verify(ids: list[str], where: dict[str, Path], ctx: Ctx) -> tuple[bool, str]:
    ok, backup = _prepare_v2(ids, ctx)
    if not ok:
        return False, ""
    failures = _import_selected(ids, where, ctx)
    assert ctx.v2_db is not None
    for sid in ids:
        passed, reason = (False, failures[sid]) if sid in failures else redirect.verify_transcript_parity(where[sid], ctx.v2_db, sid)
        if not passed:
            print(f"Parity check failed for {sid}: {reason}; no tab redirected.", file=sys.stderr)
            return False, ""
    return True, backup


def _apply(args: argparse.Namespace, ctx: Ctx) -> int:
    tabs, classified, where, dirs = _classify(args, ctx)
    picked, errors = _resolve_selection(args, classified)
    for message in errors:
        print(f"Rejected selection: {message}", file=sys.stderr)
    if errors or not (picked or args.select or args.select_confident):
        print("Nothing applied: fix the selection (see preview).", file=sys.stderr)
        return 1
    plan = _build_plan(picked, tabs, dirs)
    missing = [e["session_id"] for e in plan if not os.path.isdir(e["directory"])]
    if missing:
        print(f"Session directory missing for: {', '.join(missing)}; nothing applied.", file=sys.stderr)
        return 1
    print(f"Plan: {len(plan)} to redirect.")
    if args.dry_run or not plan:
        print("Dry run: nothing written." if args.dry_run else "Idempotent no-op: receipts already cover every selection.")
        return 0
    if ctx.v2_db is None or ctx.data_dir is None:
        print("Isolated V2 database not found.", file=sys.stderr)
        return 1
    ok, backup = _import_and_verify(sorted({e["session_id"] for e in plan}), where, ctx)
    if not ok:
        return 1
    run_id = datetime.now().strftime("%Y%m%d-%H%M%S") + f"-{os.getpid()}"
    entries = [redirect.redirect_entry(e, run_id, ctx.data_dir, args.claim_ttl_hours) for e in plan]
    print(f"Redirected {len(entries)} tab(s) to V2 after full transcript parity. Receipt: {redirect.new_receipt(run_id, backup, entries)}")
    print("Restart Tabby to resume them in V2. Undo: tabby rollback")
    return 0


def _status() -> int:
    receipts = redirect.load_receipts()
    if not receipts:
        print("No Tabby V2 migration receipts.")
    for receipt in receipts:
        print(f"{receipt['run_id']}: {receipt['state']}")
        for entry in receipt["entries"]:
            print(f"  {entry['ref']} {entry['session_id']} {entry['kind']}: {redirect.entry_status(entry)}")
    return 0


def _rollback(run_id: str) -> int:
    active = [r for r in redirect.load_receipts() if r.get("state") == "active" and run_id in ("", r["run_id"])]
    if not active:
        print("No active receipt to roll back.")
    for receipt in active:
        for line in redirect.rollback_receipt(receipt):
            print(line)
        print(f"Rolled back {receipt['run_id']}; imported V2 sessions are kept.")
    return 0


def run(args: argparse.Namespace, ctx: Ctx) -> int:
    """Dispatch a ``tabby`` subcommand."""
    cmd = args.tabby_command
    try:
        if cmd == "preview":
            _print_preview(_classify(args, ctx)[1])
            return 0
        if cmd == "apply":
            return _apply(args, ctx)
    except ValueError as exc:
        print(f"Tabby recovery data unavailable: {exc}", file=sys.stderr)
        return 1
    return _status() if cmd == "status" else _rollback(args.run_id)
