# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Read-only Tabby ``tabsRecovery`` adapter for OpenCode V1 -> V2 tab migration (GH#42718).

Scope is deliberately limited to recovery data: it extracts local-tab leaves
(profile name, cwd, title, launch string), classifies each tab against known V1
sessions and never writes Tabby configuration or Chromium storage. Input must
be an exported logical tabsRecovery value, never a scan of raw LevelDB records.
"""

from __future__ import annotations

import json
import os
from pathlib import Path
import re
from typing import Any, NamedTuple

from tabby_recovery_storage import load_recovery  # noqa: F401  (re-exported)
from tabby_recovery_tabs import TabLeaf, extract_tabs  # noqa: F401  (re-exported)

SESSION_ID_RE = re.compile(r"^ses_[A-Za-z0-9]{6,128}$")
_TOKEN_RE = re.compile(r"[A-Za-z0-9]{6,}")
_TITLE_PREFIX_RE = re.compile(r"^\s*(?:OC\s*\|\s*)", re.IGNORECASE)
_MIN_TITLE_LEN = 8

CONFIDENT_KINDS = frozenset({"exact", "suffix"})


class SessionRow(NamedTuple):
    """A root V1 session from an active DB or a sealed archive."""

    id: str
    directory: str
    title: str
    archived: bool
    source: str


def _real(path: str) -> str:
    if not path:
        return ""
    try:
        return os.path.realpath(os.path.expanduser(path)).rstrip("/")
    except OSError:
        return path.rstrip("/")


def normalise_title(title: str) -> str:
    """Strip the OpenCode title prefix and any truncation ellipsis."""
    text = _TITLE_PREFIX_RE.sub("", title or "").strip()
    text = re.sub(r"(?:\u2026|\.{3})\s*$", "", text).strip()
    return text.casefold()


def _read_marker(recovery_root: Path, cwd: str) -> tuple[str, str] | None:
    """Return (session_id, runtime) when *cwd* is a recovery marker directory."""
    real_cwd = Path(_real(cwd))
    if real_cwd.parent != Path(_real(str(recovery_root))) or not SESSION_ID_RE.match(real_cwd.name):
        return None
    marker = real_cwd / "recovery.json"
    try:
        if marker.is_symlink() or not marker.is_file():
            return (real_cwd.name, "missing")
        data = json.loads(marker.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return (real_cwd.name, "missing")
    if not isinstance(data, dict) or data.get("session_id") != real_cwd.name:
        return (real_cwd.name, "missing")
    return (real_cwd.name, "v2" if data.get("runtime") == "v2" else "v1")


def _candidate(row: SessionRow) -> dict[str, Any]:
    return {"id": row.id, "archived": row.archived, "directory_name": os.path.basename(row.directory)}


def _suffix_match(tab: TabLeaf, sessions: list[SessionRow]) -> list[SessionRow]:
    tokens = set(_TOKEN_RE.findall(tab.title))
    hits: dict[str, SessionRow] = {}
    for token in tokens:
        for row in sessions:
            if row.id.endswith(token) and token != row.id and len(token) < len(row.id):
                same_dir = _real(row.directory) == _real(tab.cwd)
                if same_dir:
                    hits[row.id] = row
    return list(hits.values())


def _title_match(tab: TabLeaf, sessions: list[SessionRow]) -> list[SessionRow]:
    want = normalise_title(tab.title)
    if len(want) < _MIN_TITLE_LEN or not tab.cwd:
        return []
    cwd = _real(tab.cwd)
    return [
        row for row in sessions
        if _real(row.directory) == cwd and row.title.casefold().startswith(want)
    ]


def classify_tab(tab: TabLeaf, sessions: list[SessionRow], recovery_root: Path) -> dict[str, Any]:
    """Classify one tab; never infers a session from the directory alone."""
    base: dict[str, Any] = {"ref": tab.ref, "position": tab.position, "profile": tab.profile,
                            "runtime": tab.runtime, "in_split": tab.in_split, "candidates": []}
    if tab.runtime == "other":
        return {**base, "kind": "unrelated"}
    if tab.runtime == "v1" and (
        not re.search(r"\baidevops\s+opencode\b", tab.launch)
        or "--tabby-shell" not in tab.launch
        or "AIDEVOPS_OPENCODE_PROFILE=v1" in tab.launch
        or re.search(r"--(?:shared-db|session(?:-id)?)\b", tab.launch)
    ):
        return {**base, "kind": "unsupported-launch"}
    marker = _read_marker(recovery_root, tab.cwd) if tab.cwd else None
    if marker is not None:
        return {**base, **_marker_result(marker, {row.id: row for row in sessions})}
    if tab.runtime == "v2":
        return {**base, "kind": "already-v2"}
    return {**base, **_text_result(tab, sessions)}


def _marker_result(marker: tuple[str, str], by_id: dict[str, SessionRow]) -> dict[str, Any]:
    sid, runtime = marker
    if runtime == "v2":
        return {"kind": "already-v2", "candidates": [{"id": sid, "archived": False}]}
    if runtime == "v1" and sid in by_id:
        return {"kind": "exact", "candidates": [_candidate(by_id[sid])]}
    return {"kind": "stale-marker"}


def _text_result(tab: TabLeaf, sessions: list[SessionRow]) -> dict[str, Any]:
    suffix = _suffix_match(tab, sessions)
    if len(suffix) == 1:
        kind = "archive" if suffix[0].archived else "suffix"
        return {"kind": kind, "candidates": [_candidate(suffix[0])]}
    titled = _title_match(tab, sessions)
    if titled:
        return {"kind": "title", "candidates": [_candidate(r) for r in titled]}
    return {"kind": "none"}


def mark_duplicates(classified: list[dict[str, Any]]) -> None:
    """Flag tabs whose single candidate session is shared with an earlier tab."""
    seen: dict[str, str] = {}
    for item in classified:
        if len(item["candidates"]) != 1 or item["kind"] not in (CONFIDENT_KINDS | {"archive"}):
            continue
        sid = item["candidates"][0]["id"]
        if sid in seen:
            item["duplicate_of"] = seen[sid]
        else:
            seen[sid] = item["ref"]
