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
from collections import Counter
from datetime import datetime
import os
from pathlib import Path
import subprocess
import sys
from typing import Any

from opencode_v2_tabby_import import import_and_verify
import opencode_v2_tabby_redirect as redirect
from opencode_v2_tabby_select import Ctx, classify_saved_tabs, print_preview, resolve_selection


def add_parser(sub: Any) -> None:
    p_tabby = sub.add_parser("tabby", help="Preview and migrate saved Tabby OpenCode V1 tabs to V2")
    tsub = p_tabby.add_subparsers(dest="tabby_command", required=True)
    for name, help_text in (("preview", "List saved tabs and their V1 matches (read-only)"),
                            ("apply", "Import, verify and redirect selected tabs")):
        p = tsub.add_parser(name, help=help_text)
        p.add_argument("--recovery-json", default="", help="Exported tabsRecovery JSON file")
        p.add_argument("--tabby-storage", default="",
                       help="Reserved: refuses raw LevelDB; use --recovery-json")
        if name == "apply":
            p.add_argument("--select", action="append", default=[], metavar="REF[=SESSION_ID]")
            p.add_argument("--select-confident", action="store_true", help="Select all exact and suffix matches")
            p.add_argument("--claim-ttl-hours", type=int, default=redirect.DEFAULT_CLAIM_TTL_HOURS)
            p.add_argument("--dry-run", action="store_true", help="Show the plan without importing or writing")
    tsub.add_parser("status", help="Show receipts and pending/consumed one-shot claims")
    p_rb = tsub.add_parser("rollback", help="Undo the active receipt(s): remove claims, restore V1 markers")
    p_rb.add_argument("--run-id", default="", help="Only this receipt (default: all active)")


def _build_plan(
    picked: list[tuple[dict[str, Any], str]], tabs: list[Any], dirs: dict[str, str]
) -> list[dict[str, Any]]:
    """Exact markers can be shared; a directory claim needs a unique consumer."""
    cwd_by_ref = {t.ref: t.cwd for t in tabs}
    consumers = Counter(os.path.realpath(t.cwd) for t in tabs
                        if t.runtime != "other" and os.path.isabs(t.cwd))
    done = redirect.active_keys()
    reserved = {directory for _, directory in done if directory}
    plan: list[dict[str, Any]] = []
    for item, sid in picked:
        claim_dir = ""
        if item["kind"] != "exact":
            cwd = cwd_by_ref[item["ref"]]
            if not os.path.isabs(cwd) or not os.path.isdir(cwd):
                raise ValueError(f"{item['ref']}: an absolute, existing launch directory is required")
            claim_dir = os.path.realpath(cwd)
            if consumers[claim_dir] != 1 or (claim_dir in reserved and (sid, claim_dir) not in done):
                raise ValueError(f"{item['ref']}: ambiguous OpenCode launch directory; use an exact marker")
        key = (sid, claim_dir)
        if key not in done:
            done.add(key)
            plan.append({"ref": item["ref"], "kind": item["kind"], "session_id": sid,
                         "directory": dirs[sid], "claim_directory": claim_dir})
    return plan


def _plan_apply(args: argparse.Namespace, ctx: Ctx) -> tuple[list[dict[str, Any]], dict[str, Path], str]:
    """Return (plan, session->db, error); a non-empty error means nothing may be applied."""
    tabs, classified, where, dirs = classify_saved_tabs(args, ctx)
    picked, errors = resolve_selection(args, classified)
    for message in errors:
        print(f"Rejected selection: {message}", file=sys.stderr)
    plan = _build_plan(picked, tabs, dirs)
    has_selection = bool(picked or args.select or args.select_confident)
    return plan, where, _plan_error(args, ctx, plan, bool(errors) or not has_selection)


def _plan_error(args: argparse.Namespace, ctx: Ctx, plan: list[dict[str, Any]], bad_selection: bool) -> str:
    """First blocking problem with the plan, or an empty string."""
    if bad_selection:
        return "Nothing applied: fix the selection (see preview)."
    missing = [e["session_id"] for e in plan if not os.path.isdir(e["directory"])]
    if missing:
        return f"Session directory missing for: {', '.join(missing)}; nothing applied."
    no_db = ctx.v2_db is None or ctx.data_dir is None
    if plan and no_db and not args.dry_run:
        return "Isolated V2 database not found."
    if (plan and ctx.v2_db is not None and ctx.data_dir is not None
            and ctx.v2_db.resolve() != (ctx.data_dir / "opencode" / "opencode.db").resolve()):
        return "V2 database does not match the configured runtime data home; nothing applied."
    return ""


def _apply(args: argparse.Namespace, ctx: Ctx) -> int:
    plan, where, error = _plan_apply(args, ctx)
    if error:
        print(error, file=sys.stderr)
        return 1
    print(f"Plan: {len(plan)} to redirect.")
    if args.dry_run or not plan:
        print("Dry run: nothing written." if args.dry_run
              else "Idempotent no-op: receipts already cover every selection.")
        return 0
    blocker = _redirect_blocker()
    if blocker:
        print(blocker, file=sys.stderr)
        return 1
    ok, backup = import_and_verify(sorted({e["session_id"] for e in plan}), where, ctx)
    if not ok or ctx.data_dir is None:
        return 1
    return _redirect(plan, backup, ctx.data_dir, args.claim_ttl_hours)


def _redirect(plan: list[dict[str, Any]], backup: str, data_dir: Path, ttl_hours: int) -> int:
    run_id = datetime.now().strftime("%Y%m%d-%H%M%S-%f") + f"-{os.getpid()}"
    try:
        receipt = redirect.apply_plan(run_id, backup, plan, data_dir, ttl_hours)
    except OSError as exc:
        print(f"Redirect failed: {exc}. Check tabby status; undo with tabby rollback --run-id {run_id}.",
              file=sys.stderr)
        return 1
    print(f"Redirected {len(plan)} tab(s) to V2 after full transcript parity. Receipt: {receipt}")
    print("Restart Tabby to resume them in V2. Undo: tabby rollback")
    return 0


def _redirect_blocker() -> str:
    if any(r.get("state") == "applying" for r in redirect.load_receipts()):
        return "Unfinished redirect: check tabby status and run tabby rollback before retrying."
    if not _v2_launcher_ready():
        return "Select and configure the V2 runtime before redirecting saved tabs; nothing applied."
    return ""


def _v2_launcher_ready() -> bool:
    helper = Path(__file__).resolve().parent.parent / "opencode-runtime-profile.py"
    try:
        # Both argv lists use our interpreter, a fixed sibling helper and literal
        # subcommands; no tab contents, user arguments or shell enter execution.
        selected = subprocess.run([sys.executable, str(helper), "selected"],  # nosec B603
                                  capture_output=True, text=True, timeout=10, check=True)
        readiness = subprocess.run([sys.executable, str(helper), "v2-readiness"],  # nosec B603
                                   capture_output=True, timeout=10, check=False)
        return selected.stdout.strip() == "v2" and readiness.returncode == 0
    except (OSError, subprocess.SubprocessError):
        return False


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
    active = [r for r in redirect.load_receipts()
              if r.get("state") in ("active", "applying") and run_id in ("", r["run_id"])]
    if not active:
        print("No active receipt to roll back.")
    for receipt in active:
        for line in redirect.rollback_receipt(receipt):
            print(line)
        print(f"Rollback {receipt['run_id']}: {receipt['state']}; imported V2 sessions are kept.")
    return 0


def run(args: argparse.Namespace, ctx: Ctx) -> int:
    """Dispatch a ``tabby`` subcommand."""
    cmd = args.tabby_command
    try:
        if cmd == "preview":
            print_preview(classify_saved_tabs(args, ctx)[1])
            return 0
        if cmd == "status":
            return _status()
        if cmd == "apply" and args.dry_run:
            return _apply(args, ctx)
        with redirect.migration_lock():
            return _apply(args, ctx) if cmd == "apply" else _rollback(args.run_id)
    except (ValueError, OSError) as exc:
        print(f"Tabby recovery data unavailable: {exc}", file=sys.stderr)
        return 1
