# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Tab classification, preview output and selection rules for ``tabby`` subcommands (GH#42718)."""

from __future__ import annotations

import argparse
from pathlib import Path
from typing import Any, NamedTuple

from opencode_v2_history_io import read_v1_sessions_meta
import opencode_v2_tabby_redirect as redirect
from tabby_opencode_recovery import (
    CONFIDENT_KINDS,
    SessionRow,
    classify_tab,
    extract_tabs,
    load_recovery,
    mark_duplicates,
)

_UNCHANGED_KINDS = ("unrelated", "none", "stale-marker", "already-v2", "unsupported-launch")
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
    "unsupported-launch": "requires aidevops opencode --tabby-shell without a V1/session override: unchanged",
}


class Ctx(NamedTuple):
    """Resolved runtime paths shared by every ``tabby`` subcommand."""

    sources: list[Path]
    archives: list[Path]
    v2_db: Path | None
    service_json: Path
    data_dir: Path | None


def _sessions(ctx: Ctx) -> tuple[list[SessionRow], dict[str, Path]]:
    rows: dict[str, SessionRow] = {}
    where: dict[str, Path] = {}
    for archived, dbs in ((False, ctx.sources), (True, ctx.archives)):
        for db in dbs:
            for row in read_v1_sessions_meta(db):
                sid = row.get("id")
                if not isinstance(sid, str) or row.get("parent_id") or sid in rows:
                    continue
                rows[sid] = SessionRow(
                    sid, str(row.get("directory") or ""), str(row.get("title") or ""), archived, db.name)
                where[sid] = db
    return list(rows.values()), where


def classify_saved_tabs(
    args: argparse.Namespace, ctx: Ctx
) -> tuple[list[Any], list[dict[str, Any]], dict[str, Path], dict[str, str]]:
    tabs = extract_tabs(load_recovery(args.recovery_json, args.tabby_storage))
    sessions, where = _sessions(ctx)
    classified = [classify_tab(t, sessions, redirect.recovery_root()) for t in tabs]
    mark_duplicates(classified)
    return tabs, classified, where, {s.id: s.directory for s in sessions}


def print_preview(classified: list[dict[str, Any]]) -> None:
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
    archived = any(c.get("archived") for c in item["candidates"])
    if (kind in _EXPLICIT_KINDS or archived) and not sid:
        return f"{ref}: needs explicit REF=SESSION_ID ({_KIND_NOTE[kind]})"
    if sid and sid not in ids:
        return f"{ref}: {sid} is not a candidate for this tab"
    return ""


def _already_redirected(item: dict[str, Any], redirected: Any) -> bool:
    """True when an active receipt already redirected this tab (re-select is a no-op)."""
    if item["kind"] != "already-v2" or not item["candidates"]:
        return False
    return item["candidates"][0]["id"] in redirected


def _pick_one(item: dict[str, Any] | None, ref: str, sid: str, redirected: Any) -> tuple[str, str]:
    """Return (session id to choose, error); both empty means skip silently."""
    if item is None:
        return "", f"unknown tab reference {ref}"
    if _already_redirected(item, redirected):
        return "", ""
    error = _validate_pick(item, sid)
    if error:
        return "", error
    return sid or item["candidates"][0]["id"], ""


def resolve_selection(
    args: argparse.Namespace, classified: list[dict[str, Any]]
) -> tuple[list[tuple[dict[str, Any], str]], list[str]]:
    by_ref = {c["ref"]: c for c in classified}
    chosen: dict[str, str] = {}
    errors: list[str] = []
    if args.select_confident:
        chosen.update({c["ref"]: c["candidates"][0]["id"] for c in classified
                       if c["kind"] in CONFIDENT_KINDS and len(c["candidates"]) == 1
                       and not c["candidates"][0].get("archived")})
    redirected = redirect.active_sessions()
    for spec in args.select:
        ref, _, sid = spec.partition("=")
        picked, error = _pick_one(by_ref.get(ref), ref, sid, redirected)
        if error:
            errors.append(error)
        elif picked:
            chosen[ref] = picked
    return [(by_ref[r], s) for r, s in chosen.items()], errors
