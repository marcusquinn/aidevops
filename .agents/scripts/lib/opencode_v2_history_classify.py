# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Heuristic classification for V1 sessions during V2 history migration (GH#43211)."""

from __future__ import annotations

import os
from pathlib import Path
import sqlite3
from typing import Any
from urllib.parse import quote

from opencode_v2_history_values import _parse_json_obj

CATEGORY_INTERACTIVE = "interactive"
CATEGORY_LEDGER = "headless-ledger"
CATEGORY_SKILL_EVAL = "skill-eval"
CATEGORY_WORKSPACE = "agent-workspace"
CATEGORY_SCRATCH = "scratch-dir"
CATEGORY_HEADLESS_RUN = "headless-run"

_EVAL_MARKERS = ("skill-eval", "skill_eval", "eval-run", "eval_run", "eval-harness")
_TMP_ROOT = f"{os.sep}tmp"
_PRIVATE_TMP_ROOT = f"{os.sep}private{os.sep}tmp"
_SCRATCH_PREFIXES = (
    f"{_TMP_ROOT}{os.sep}",
    f"{_PRIVATE_TMP_ROOT}{os.sep}",
    f"{os.sep}var{os.sep}folders{os.sep}",
    f"{os.sep}private{os.sep}var{os.sep}folders{os.sep}",
)
_SCRATCH_EXACT = frozenset({_TMP_ROOT, _PRIVATE_TMP_ROOT})
_HEADLESS_TITLE_PREFIXES = (
    "opencode run",
    "pulse:",
    "[pulse",
    "headless:",
    "[aidevops-headless]",
)


def _default_ledger_path() -> Path:
    override = os.environ.get("OPENCODE_DB_HEADLESS_LEDGER", "").strip()
    if override:
        return Path(override).expanduser()
    runtime_dir = os.environ.get("AIDEVOPS_HEADLESS_RUNTIME_DIR", "").strip()
    if runtime_dir:
        return Path(runtime_dir).expanduser() / "state.db"
    return Path.home() / ".aidevops" / ".agent-workspace" / "headless-runtime" / "state.db"


def load_headless_ledger_ids() -> frozenset[str]:
    """Read known worker/provider session IDs from the headless runtime ledger read-only."""
    path = _default_ledger_path()
    if path.is_symlink() or not path.is_file():
        return frozenset()
    ids: set[str] = set()
    try:
        uri = f"file:{quote(str(path), safe='/')}?mode=ro"
        with sqlite3.connect(uri, uri=True, timeout=5.0) as conn:
            tables = {
                str(r[0])
                for r in conn.execute(
                    "SELECT name FROM sqlite_master WHERE type='table' "
                    "AND name IN ('worker_sessions', 'provider_sessions')"
                )
            }
            for table in ("worker_sessions", "provider_sessions"):
                if table in tables:
                    rows = conn.execute(f"SELECT session_id FROM {table}")  # nosec B608 - fixed allowlist
                    ids.update(str(r[0]) for r in rows if r and isinstance(r[0], str))
    except sqlite3.Error:
        return frozenset()
    return frozenset(ids)


def _workspace_roots() -> tuple[str, ...]:
    roots = [str((Path.home() / ".aidevops" / ".agent-workspace").resolve(strict=False)).rstrip("/")]
    for env_key in ("AIDEVOPS_WORKSPACE", "AIDEVOPS_WORK_DIR"):
        raw = os.environ.get(env_key, "").strip()
        if raw:
            roots.append(str(Path(raw).expanduser().resolve(strict=False)).rstrip("/"))
    return tuple(dict.fromkeys(r for r in roots if r))


def _is_headless_metadata(meta: dict[str, Any]) -> bool:
    return any((
        meta.get("headless") is True,
        meta.get("non_interactive") is True,
        str(meta.get("origin") or "").lower() == "worker",
        str(meta.get("mode") or "").lower() == "run",
        str(meta.get("source") or "").lower() in ("run", "opencode-run", "headless"),
    ))


def _is_workspace_dir(directory: str, workspace_roots: tuple[str, ...]) -> bool:
    norm = directory.rstrip("/")
    if "/.aidevops/.agent-workspace/" in directory or norm.endswith("/.aidevops/.agent-workspace"):
        return True
    return any(norm == root or directory.startswith(root + "/") for root in workspace_roots)


def _is_scratch_dir(directory: str, home_dir: str) -> bool:
    norm = directory.rstrip("/")
    in_home = bool(home_dir) and (norm == home_dir or directory.startswith(home_dir + "/"))
    return (not in_home) and (norm in _SCRATCH_EXACT or directory.startswith(_SCRATCH_PREFIXES))


def _classify_one(
    row: dict[str, Any],
    ledger_ids: frozenset[str],
    workspace_roots: tuple[str, ...],
    home_dir: str,
) -> str:
    sid = str(row.get("id") or "")
    parent_id = str(row.get("parent_id") or "")
    directory = str(row.get("directory") or "")
    title = str(row.get("title") or "")
    lower_dir, lower_title = directory.lower(), title.lower().strip()
    meta = _parse_json_obj(row.get("metadata"))
    checks = (
        (sid in ledger_ids or (bool(parent_id) and parent_id in ledger_ids), CATEGORY_LEDGER),
        (any(m in lower_dir or m in lower_title for m in _EVAL_MARKERS), CATEGORY_SKILL_EVAL),
        (_is_workspace_dir(directory, workspace_roots), CATEGORY_WORKSPACE),
        (_is_scratch_dir(directory, home_dir), CATEGORY_SCRATCH),
        (_is_headless_metadata(meta) or lower_title.startswith(_HEADLESS_TITLE_PREFIXES), CATEGORY_HEADLESS_RUN),
    )
    for matched, category in checks:
        if matched:
            return category
    return CATEGORY_INTERACTIVE


def classify_rows(
    rows: list[dict[str, Any]], ledger_ids: frozenset[str] | None = None
) -> dict[str, str]:
    """Classify every V1 session row and propagate automated categories to descendants."""
    effective_ledger = load_headless_ledger_ids() if ledger_ids is None else ledger_ids
    roots = _workspace_roots()
    home_dir = str(Path.home()).rstrip("/")
    by_id = {str(r["id"]): r for r in rows if isinstance(r.get("id"), str)}
    cats = {sid: _classify_one(row, effective_ledger, roots, home_dir) for sid, row in by_id.items()}

    for sid in list(by_id):
        if cats[sid] != CATEGORY_INTERACTIVE:
            continue
        chain: list[str] = []
        seen: set[str] = set()
        cur: Any = sid
        resolved = CATEGORY_INTERACTIVE
        while isinstance(cur, str) and cur in by_id and cur not in seen:
            if cats[cur] != CATEGORY_INTERACTIVE:
                resolved = cats[cur]
                break
            seen.add(cur)
            chain.append(cur)
            cur = by_id[cur].get("parent_id")
        if resolved != CATEGORY_INTERACTIVE:
            for member in chain:
                cats[member] = resolved
    return cats


def category_counts(categories: dict[str, str]) -> dict[str, int]:
    """Return sorted per-category session counts."""
    counts: dict[str, int] = {}
    for cat in categories.values():
        counts[cat] = counts.get(cat, 0) + 1
    return dict(sorted(counts.items()))
