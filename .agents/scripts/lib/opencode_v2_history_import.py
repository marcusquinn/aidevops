# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Import V1 sessions and verify their persisted V2 transcripts."""

from __future__ import annotations

from pathlib import Path
from typing import Any

from opencode_v2_history_filter import (
    CATEGORY_INTERACTIVE,
    SessionFilter,
    classify_rows,
    load_headless_ledger_ids,
    select_rows,
)
from opencode_v2_history_io import (
    open_sqlite_ro,
    patch_session_archived,
    post_session_import,
    read_v1_session_messages,
    read_v1_sessions_meta,
)
from opencode_v2_history_schema import build_import_payload, topological_session_order
from opencode_v2_history_verify import find_partial_imports, verify_session


class ImportContext:
    """Shared mutable import context for one migrate run."""

    def __init__(
        self,
        service: tuple[str, dict[str, str]],
        known_v2: set[str],
        state: dict[str, Any],
        v2_db: Path | None,
        session_filter: SessionFilter | None = None,
    ) -> None:
        self.service = service
        self.known_v2 = known_v2
        self.state = state
        self.v2_db = v2_db
        self.session_filter = session_filter or SessionFilter()
        self.ledger_ids = load_headless_ledger_ids()
        self.archived_automated = 0


def _maybe_archive_automated(
    ctx: ImportContext, sid: str, category: str, skipped: dict[str, int]
) -> None:
    if not ctx.session_filter.archive_automated or category == CATEGORY_INTERACTIVE:
        return
    ok, detail = patch_session_archived(ctx.service[0], ctx.service[1], sid, True)
    if ok:
        ctx.archived_automated += 1
    else:
        key = f"archive-failed:{detail}" if detail else "archive-failed"
        skipped[key] = skipped.get(key, 0) + 1


def _import_session(
    ctx: ImportContext, payload: dict[str, Any], category: str, skipped: dict[str, int]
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
    _maybe_archive_automated(ctx, sid, category, skipped)
    return "imported" if status == "imported" else "already"


def import_one_db(
    db_path: Path, ctx: ImportContext, limit_remaining: int | None
) -> tuple[int, int, dict[str, int]]:
    """Import pending sessions from one source, retaining partial-import evidence."""
    rows = topological_session_order(read_v1_sessions_meta(db_path))
    verified_ok: set[str] = set()
    partial = find_partial_imports(db_path, rows, ctx.known_v2, ctx.v2_db, verified_ok)
    for sid in verified_ok:
        ctx.state.get("partial_sessions", {}).pop(sid, None)
    if partial:
        ctx.state.setdefault("partial_sessions", {}).update(partial)
    categories = classify_rows(rows, ctx.ledger_ids)
    selected_rows = select_rows(rows, ctx.session_filter, categories)
    filtered_out = len(rows) - len(selected_rows)
    pending_rows = [r for r in selected_rows if str(r.get("id") or "") not in ctx.known_v2]
    if limit_remaining is not None:
        pending_rows = pending_rows[:limit_remaining]
    counts = {"imported": 0, "already": 0}
    skipped: dict[str, int] = {}
    if filtered_out > 0:
        skipped["filtered-out"] = filtered_out
    if partial:
        skipped["partial-prior-import"] = len(partial)
    if not pending_rows:
        return 0, 0, skipped

    with open_sqlite_ro(db_path) as conn:
        for row in pending_rows:
            sid = str(row["id"])
            payload = build_import_payload(row, read_v1_session_messages(conn, sid))
            if payload is None:
                skipped["invalid-schema"] = skipped.get("invalid-schema", 0) + 1
                continue
            outcome = _import_session(ctx, payload, categories.get(sid, CATEGORY_INTERACTIVE), skipped)
            if outcome in counts:
                counts[outcome] += 1
            elif outcome == "unreachable":
                break
    return counts["imported"], counts["already"], skipped
