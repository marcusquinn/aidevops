#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Rolling interactive provider affinity snapshot for budget-paced routing."""

from __future__ import annotations

from collections import Counter
from datetime import datetime, timezone
from itertools import islice
import os
from pathlib import Path
import re
import sqlite3
from typing import Any

from _pacing_io import (
    atomic_write_json,
    finite_float,
    home_dir,
    read_json_dict,
)

NON_INTERACTIVE_TITLE_MARKERS = (
    "supervisor pulse",
    "sandboxed triage",
    "/full-loop",
    "/review-issue-pr",
    "worker:",
    "canary",
)
NON_INTERACTIVE_TITLE_PREFIXES = (
    "issue #",
    "pr #",
    "gh#",
    "review pr #",
    "post-pr",
    "merge pass",
    "routine:",
    "auto-dispatch",
    "enrichment analysis:",
)
_MODEL_FIELD_RE = re.compile(r'"model(?:_id)?"\s*:\s*"([^"]+)"')

_SQL_V2_BY_TYPE = """
SELECT COALESCE(json_extract(m.data, '$.model.providerID'), json_extract(m.data, '$.providerID')),
       s.title, COUNT(*)
FROM session_message m
JOIN session_v2 s ON s.id = m.session_id
WHERE m.time_created >= ?
  AND m.type = 'assistant'
  AND COALESCE(json_extract(m.data, '$.model.providerID'), json_extract(m.data, '$.providerID')) IS NOT NULL
GROUP BY 1, 2
"""

_SQL_V2_BY_ROLE = """
SELECT COALESCE(json_extract(m.data, '$.model.providerID'), json_extract(m.data, '$.providerID')),
       s.title, COUNT(*)
FROM session_message m
JOIN session_v2 s ON s.id = m.session_id
WHERE m.time_created >= ?
  AND json_extract(m.data, '$.role') = 'assistant'
  AND COALESCE(json_extract(m.data, '$.model.providerID'), json_extract(m.data, '$.providerID')) IS NOT NULL
GROUP BY 1, 2
"""

_SQL_V1 = """
SELECT COALESCE(json_extract(m.data, '$.providerID'), json_extract(m.data, '$.model.providerID')),
       s.title, COUNT(*)
FROM message m
JOIN session s ON s.id = m.session_id
WHERE m.time_created >= ?
  AND json_extract(m.data, '$.role') = 'assistant'
  AND COALESCE(json_extract(m.data, '$.providerID'), json_extract(m.data, '$.model.providerID')) IS NOT NULL
GROUP BY 1, 2
"""


def _is_interactive_title(title: str) -> bool:
    low = (title or "").strip().lower()
    if not low or low.startswith(NON_INTERACTIVE_TITLE_PREFIXES):
        return False
    return not any(marker in low for marker in NON_INTERACTIVE_TITLE_MARKERS)


def _select_opencode_query(cur: sqlite3.Cursor) -> str:
    tables = {row[0] for row in cur.execute("SELECT name FROM sqlite_master WHERE type='table'")}
    if "session_message" in tables and "session_v2" in tables:
        cols = {row[1] for row in cur.execute("PRAGMA table_info(session_message)")}
        return _SQL_V2_BY_TYPE if "type" in cols else _SQL_V2_BY_ROLE
    if "message" in tables and "session" in tables:
        return _SQL_V1
    return ""


def _scan_opencode_db_interactive(db_path: Path, cutoff_ms: int) -> Counter[str]:
    counts: Counter[str] = Counter()
    if not db_path.is_file():
        return counts
    try:
        conn = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True, timeout=2.0)
    except sqlite3.Error:
        return counts
    try:
        cur = conn.cursor()
        sql = _select_opencode_query(cur)
        rows = cur.execute(sql, (cutoff_ms,)).fetchall() if sql else []
        for provider_id, title, cnt in rows:
            if provider_id and _is_interactive_title(str(title or "")):
                counts[str(provider_id)] += int(cnt or 0)
    except sqlite3.Error:
        pass
    finally:
        conn.close()
    return counts


def _recent_files(paths: list[Path], cutoff_s: float) -> list[tuple[float, Path]]:
    found: list[tuple[float, Path]] = []
    for path in paths:
        try:
            if path.is_file() and (mtime := path.stat().st_mtime) >= cutoff_s:
                found.append((mtime, path))
        except OSError:
            continue
    return found


def _list_dir(path: Path) -> list[Path]:
    try:
        return list(path.iterdir()) if path.is_dir() else []
    except OSError:
        return []


def _collect_agy_transcripts(cutoff_s: float) -> list[Path]:
    gemini_dir = home_dir() / ".gemini"
    cli_root = Path(os.environ.get("ANTIGRAVITY_CLI_DATA_DIR", "").strip() or (gemini_dir / "antigravity-cli")).expanduser()
    brain_roots = (gemini_dir / "antigravity" / "brain", cli_root / "brain")
    raw = [c / ".system_generated" / "logs" / "transcript.jsonl" for root in brain_roots for c in _list_dir(root)]
    raw.extend(f for f in _list_dir(cli_root / "conversations") if f.suffix in (".json", ".jsonl"))
    recent = sorted(_recent_files(raw, cutoff_s), key=lambda item: item[0], reverse=True)
    return [p for _, p in recent[:120]]


def _tally_agy_transcript(path: Path, counts: Counter[str]) -> None:
    try:
        with path.open("r", encoding="utf-8", errors="ignore") as fh:
            for raw_line in islice(fh, 400):
                match = _MODEL_FIELD_RE.search(raw_line)
                if not match:
                    continue
                model_val = match.group(1).lower()
                if model_val.startswith(("claude-", "gpt-")) or "/claude-" in model_val or "/gpt-" in model_val:
                    counts["agy-3p"] += 1
                elif "gemini" in model_val:
                    counts["agy-gemini"] += 1
    except OSError:
        return


def _normalize_family_affinity(
    family_counts: Counter[str],
    total_all: int,
    affinity: dict[str, float],
) -> None:
    family_total = sum(family_counts.values())
    if family_total <= 0 or total_all <= 0:
        return
    for prov, cnt in family_counts.items():
        score = max(cnt / total_all, 0.70 * (cnt / family_total))
        affinity[prov] = round(min(1.0, score), 4)


def snapshot_interactive_affinity(
    now_s: float,
    cfg: dict[str, float],
    refresh: bool = False,
) -> dict[str, Any]:
    """Compute or load cached 14-day interactive affinity per provider pool."""
    cache_env = os.environ.get("AIDEVOPS_INTERACTIVE_AFFINITY_FILE", "").strip()
    cache_path = Path(cache_env) if cache_env else (
        home_dir() / ".aidevops" / ".agent-workspace" / "state" / "interactive-affinity.json"
    )
    if not refresh and cache_path.is_file():
        cached = read_json_dict(cache_path)
        ts = finite_float(cached.get("computed_at_epoch")) or 0.0
        if ts > 0 and (now_s - ts) < cfg.get("affinity_ttl_seconds", 3600.0) and isinstance(cached.get("affinity"), dict):
            return cached

    window_days = cfg.get("affinity_window_days", 14.0)
    cutoff_s = now_s - window_days * 86400.0
    cutoff_ms = int(cutoff_s * 1000.0)
    oc_counts = _scan_opencode_db_interactive(
        home_dir() / ".aidevops" / "runtimes" / "opencode-v2" / "data" / "opencode" / "opencode.db",
        cutoff_ms,
    ) + _scan_opencode_db_interactive(
        home_dir() / ".local" / "share" / "opencode" / "opencode.db",
        cutoff_ms,
    )
    agy_counts: Counter[str] = Counter()
    for path in _collect_agy_transcripts(cutoff_s):
        _tally_agy_transcript(path, agy_counts)

    total_all = sum(oc_counts.values()) + sum(agy_counts.values())
    affinity: dict[str, float] = {}
    _normalize_family_affinity(oc_counts, total_all, affinity)
    _normalize_family_affinity(agy_counts, total_all, affinity)
    snapshot = {
        "computed_at": datetime.fromtimestamp(now_s, tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "computed_at_epoch": int(now_s),
        "window_days": window_days,
        "counts": {**dict(oc_counts), **dict(agy_counts)},
        "affinity": affinity,
    }
    try:
        atomic_write_json(cache_path, snapshot)
    except OSError:
        pass
    return snapshot
