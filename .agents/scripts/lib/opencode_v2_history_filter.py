# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Selection filters for V1->V2 history migration (GH#43211)."""

from __future__ import annotations

from dataclasses import dataclass
from datetime import datetime, timezone
import fnmatch
from typing import Any

from opencode_v2_history_classify import (
    CATEGORY_INTERACTIVE,
    category_counts,
    classify_rows,
    load_headless_ledger_ids,
)
from opencode_v2_history_values import _nonneg_int

__all__ = [
    "CATEGORY_INTERACTIVE",
    "SessionFilter",
    "category_counts",
    "classify_rows",
    "load_headless_ledger_ids",
    "parse_since_ms",
    "select_rows",
]


@dataclass(frozen=True)
class SessionFilter:
    """Selection and post-import archiving options for V1->V2 history migration."""

    interactive_only: bool = False
    exclude_titles: tuple[str, ...] = ()
    since_ms: int | None = None
    session_ids: frozenset[str] = frozenset()
    archive_automated: bool = False

    @property
    def active(self) -> bool:
        """Return True when any selection filter narrows the candidate set."""
        return bool(
            self.interactive_only
            or self.exclude_titles
            or self.since_ms is not None
            or self.session_ids
        )


def parse_since_ms(raw: str) -> int:
    """Parse an ISO-8601 date/datetime or Unix epoch (s or ms) into UTC epoch ms."""
    text = raw.strip()
    if not text:
        raise ValueError("--since value must not be empty")
    if text.isdigit():
        val = int(text)
        return val if val >= 10**12 else val * 1000
    iso = text[:-1] + "+00:00" if text.endswith(("Z", "z")) else text
    try:
        dt = datetime.fromisoformat(iso)
    except ValueError as exc:
        raise ValueError(
            f"Invalid --since date {raw!r}; use YYYY-MM-DD, ISO-8601 datetime, or Unix epoch"
        ) from exc
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=timezone.utc)
    return int(dt.timestamp() * 1000)


def _ancestor_chain(sid: str, by_id: dict[str, dict[str, Any]]) -> set[str]:
    chain: set[str] = set()
    cur: str | None = sid
    while isinstance(cur, str) and cur in by_id and cur not in chain:
        chain.add(cur)
        parent = by_id[cur].get("parent_id")
        cur = parent if isinstance(parent, str) and parent else None
    return chain


def _title_excluded(sid: str, by_id: dict[str, dict[str, Any]], patterns: tuple[str, ...]) -> bool:
    if not patterns:
        return False
    for aid in _ancestor_chain(sid, by_id):
        title = str(by_id[aid].get("title") or "")
        if any(fnmatch.fnmatchcase(title, pat) for pat in patterns):
            return True
    return False


def _matches_since(row: dict[str, Any], since_ms: int) -> bool:
    created = _nonneg_int(row.get("time_created"))
    updated = _nonneg_int(row.get("time_updated"), created)
    return max(created, updated) >= since_ms


def select_rows(
    rows: list[dict[str, Any]], flt: SessionFilter, categories: dict[str, str]
) -> list[dict[str, Any]]:
    """Return rows matching *flt* while preserving ancestor parents needed by V2 import."""
    if not flt.active:
        return list(rows)
    by_id = {str(r["id"]): r for r in rows if isinstance(r.get("id"), str)}
    selected: set[str] = set()

    for sid, row in by_id.items():
        if flt.session_ids and sid not in flt.session_ids:
            continue
        if flt.interactive_only and categories.get(sid, CATEGORY_INTERACTIVE) != CATEGORY_INTERACTIVE:
            continue
        if _title_excluded(sid, by_id, flt.exclude_titles):
            continue
        if flt.since_ms is not None and not _matches_since(row, flt.since_ms):
            continue
        selected.add(sid)

    with_ancestors: set[str] = set(selected)
    for sid in selected:
        with_ancestors |= _ancestor_chain(sid, by_id)

    return [r for r in rows if str(r.get("id") or "") in with_ancestors]
