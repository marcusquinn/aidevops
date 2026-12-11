# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Antigravity conversation transcript filesystem discovery."""

from __future__ import annotations

import os
from pathlib import Path

from gh_signature_metrics.antigravity_db import decode_workspace_uris, query_summary_rows
from gh_signature_metrics.common import (
    RECENT_WINDOW_SECONDS,
    file_mtime_ms,
    is_regular_file,
    is_safe_id,
    strip_prefix,
)


def antigravity_roots(harness: str) -> list[Path]:
    roots: list[Path] = []
    env_dir = os.environ.get("ANTIGRAVITY_APP_DATA_DIR", "").strip()
    if env_dir:
        roots.append(Path(env_dir).expanduser())
    home = Path.home()
    preferred = {
        "antigravity-cli": [home / ".gemini" / "antigravity-cli", home / ".gemini" / "antigravity"],
        "antigravity-ide": [home / ".gemini" / "antigravity-ide", home / ".gemini" / "antigravity"],
    }.get(harness, [home / ".gemini" / "antigravity", home / ".gemini" / "antigravity-cli"])
    for cand in preferred:
        if cand not in roots:
            roots.append(cand)
    return [root for root in roots if root.is_dir() and not root.is_symlink()]


def transcript_for(root: Path, conv_id: str) -> Path | None:
    if not is_safe_id(conv_id):
        return None
    conv_dir = root / "brain" / conv_id
    if not conv_dir.is_dir() or conv_dir.is_symlink():
        return None
    tr = conv_dir / ".system_generated" / "logs" / "transcript.jsonl"
    return tr if is_regular_file(tr) else None


def _best_candidate(
    candidates: list[tuple[int, Path, str, Path]],
) -> tuple[Path, str, Path] | None:
    if not candidates:
        return None
    best = max(candidates, key=lambda item: item[0])
    return (best[1], best[2], best[3])


def _find_by_dir(roots: list[Path], target_dirs: list[str]) -> tuple[Path, str, Path] | None:
    if not target_dirs:
        return None
    target_set = set(target_dirs)
    matches: list[tuple[int, Path, str, Path]] = []
    for root in roots:
        for conv_id, raw_uris, _mod in query_summary_rows(root / "conversation_summaries.db"):
            cid = str(conv_id or "").strip()
            tr = transcript_for(root, cid)
            if tr is not None and any(d in target_set for d in decode_workspace_uris(str(raw_uris or ""))):
                matches.append((file_mtime_ms(tr), root, cid, tr))
    return _best_candidate(matches)


def _brain_transcripts(root: Path, cutoff_ms: int) -> list[tuple[int, Path, str, Path]]:
    brain = root / "brain"
    if not brain.is_dir() or brain.is_symlink():
        return []
    try:
        entries = [e for e in brain.iterdir() if e.is_dir() and not e.is_symlink()]
    except OSError:
        return []
    found: list[tuple[int, Path, str, Path]] = []
    for entry in entries:
        tr = transcript_for(root, entry.name)
        mtime = file_mtime_ms(tr) if tr is not None else 0
        if tr is not None and mtime >= cutoff_ms:
            found.append((mtime, root, entry.name, tr))
    return found


def _find_recent(roots: list[Path], now_ms: int) -> tuple[Path, str, Path] | None:
    cutoff_ms = now_ms - (RECENT_WINDOW_SECONDS * 1000)
    matches = [item for root in roots for item in _brain_transcripts(root, cutoff_ms)]
    return _best_candidate(matches)


def locate_antigravity(
    harness: str, explicit_id: str, target_dirs: list[str], now_ms: int,
) -> tuple[Path, str, Path] | None:
    roots = antigravity_roots(harness)
    if not roots:
        return None
    raw_id = explicit_id or os.environ.get("ANTIGRAVITY_CONVERSATION_ID", "") or os.environ.get("AGY_SESSION_ID", "")
    conv_id = strip_prefix(raw_id.strip(), ("agy_app_", "agy_cli_", "agy_"))
    if conv_id:
        for root in roots:
            tr = transcript_for(root, conv_id)
            if tr is not None:
                return (root, conv_id, tr)
        return (roots[0], conv_id, roots[0] / "brain" / conv_id / ".system_generated" / "logs" / "transcript.jsonl")
    return _find_by_dir(roots, target_dirs) or _find_recent(roots, now_ms)
