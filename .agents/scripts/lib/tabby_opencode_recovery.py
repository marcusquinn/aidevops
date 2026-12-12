# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Read-only Tabby ``tabsRecovery`` adapter for OpenCode V1 -> V2 tab migration (GH#42718).

Scope is deliberately limited to recovery data: it extracts local-tab leaves
(profile name, cwd, title, launch string), classifies each tab against known V1
sessions and never writes Tabby configuration or Chromium storage. Storage
input is always copied to a private temporary snapshot before it is scanned.
"""

from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import tempfile
from typing import Any, NamedTuple

SESSION_ID_RE = re.compile(r"^ses_[A-Za-z0-9]{6,128}$")
_TOKEN_RE = re.compile(r"[A-Za-z0-9]{6,}")
_TITLE_PREFIX_RE = re.compile(r"^\s*(?:OC\s*\|\s*)", re.IGNORECASE)
_TITLE_KEYS = ("tabCustomTitle", "customTitle", "tabTitle", "title")
_MIN_TITLE_LEN = 8
_KEY = b"tabsRecovery"

CONFIDENT_KINDS = frozenset({"exact", "suffix"})


class TabLeaf(NamedTuple):
    """One local terminal tab found in the recovery tree (private data)."""

    ref: str
    position: int
    profile: str
    cwd: str
    title: str
    launch: str
    runtime: str
    in_split: bool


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


def _decode_value(raw: bytes, start: int) -> Any | None:
    """Decode the JSON value following a localStorage key at *start*."""
    window = raw[start : start + 8_000_000]
    body = window[1:] if window[:1] in (b"\x00", b"\x01") else window
    for encoding in ("utf-8", "utf-16-le"):
        value = _json_prefix(body.decode(encoding, errors="ignore"))
        if value is not None:
            return value
    return None


def _json_prefix(text: str) -> Any | None:
    """Parse the first JSON array/object that starts within 64 characters."""
    for opener in ("[", "{"):
        idx = text.find(opener)
        if not 0 <= idx < 64:
            continue
        try:
            value, _ = json.JSONDecoder().raw_decode(text[idx:])
        except ValueError:
            continue
        if isinstance(value, (list, dict)):
            return value
    return None


def scan_storage_bytes(blobs: list[bytes]) -> Any | None:
    """Return the last parseable ``tabsRecovery`` value across *blobs* (oldest first)."""
    found: Any | None = None
    for blob in blobs:
        pos = blob.find(_KEY)
        while pos != -1:
            value = _decode_value(blob, pos + len(_KEY))
            if value is not None:
                found = value
            pos = blob.find(_KEY, pos + len(_KEY))
    return found


def load_recovery_from_storage(storage_dir: Path) -> Any | None:
    """Scan a copy of a Chromium localStorage LevelDB directory (never the original)."""
    if not storage_dir.is_dir() or storage_dir.is_symlink():
        return None
    files = sorted(
        (p for p in storage_dir.iterdir() if p.suffix in (".log", ".ldb") and p.is_file() and not p.is_symlink()),
        key=lambda p: (p.stat().st_mtime, p.name),
    )
    with tempfile.TemporaryDirectory(prefix="tabby-recovery-snap-") as tmp:
        os.chmod(tmp, 0o700)
        blobs: list[bytes] = []
        for src in files:
            copy = Path(tmp) / src.name
            shutil.copyfile(src, copy)
            blobs.append(copy.read_bytes())
        return scan_storage_bytes(blobs)


def load_recovery(recovery_json: str, storage_dir: str) -> Any:
    """Load tabsRecovery from an exported JSON file or a storage snapshot; fail closed."""
    if recovery_json:
        path = Path(recovery_json).expanduser()
        if path.is_symlink() or not path.is_file():
            raise ValueError("recovery JSON file not found")
        data = json.loads(path.read_text(encoding="utf-8"))
        if isinstance(data, dict) and "tabsRecovery" in data:
            data = data["tabsRecovery"]
        if isinstance(data, str):
            data = json.loads(data)
        return data
    if storage_dir:
        value = load_recovery_from_storage(Path(storage_dir).expanduser())
        if value is None:
            raise ValueError(
                "no readable tabsRecovery value in the storage snapshot; "
                "export it and pass --recovery-json"
            )
        return value
    raise ValueError("provide --recovery-json or --tabby-storage")


def _launch_string(profile: dict[str, Any], token: dict[str, Any]) -> str:
    options = profile.get("options") if isinstance(profile.get("options"), dict) else {}
    args = options.get("args") if isinstance(options.get("args"), list) else []
    parts = [str(options.get("command") or ""), *[str(a) for a in args], str(token.get("command") or "")]
    env = options.get("env") if isinstance(options.get("env"), dict) else {}
    override = str(env.get("AIDEVOPS_OPENCODE_PROFILE") or "")
    return " ".join(p for p in (*parts, f"AIDEVOPS_OPENCODE_PROFILE={override}" if override else "") if p)


def classify_runtime(launch: str) -> str:
    """Return ``v1``, ``v2`` or ``other`` for a tab's saved launch string."""
    if re.search(r"\bopencode2\b|AIDEVOPS_OPENCODE_PROFILE=v2\b", launch):
        return "v2"
    if re.search(r"\bopencode\b", launch):
        return "v1"
    return "other"


def _title_of(token: dict[str, Any]) -> str:
    for key in _TITLE_KEYS:
        value = token.get(key)
        if isinstance(value, str) and value.strip():
            return value.strip()
    return ""


def _cwd_of(token: dict[str, Any], profile: dict[str, Any]) -> str:
    state = token.get("savedState") if isinstance(token.get("savedState"), dict) else {}
    options = profile.get("options") if isinstance(profile.get("options"), dict) else {}
    for candidate in (token.get("cwd"), state.get("cwd"), options.get("cwd")):
        if isinstance(candidate, str) and candidate:
            return candidate
    return ""


def _walk(node: Any, out: list[tuple[dict[str, Any], bool]], in_split: bool) -> None:
    if isinstance(node, list):
        for child in node:
            _walk(child, out, in_split)
        return
    if not isinstance(node, dict):
        return
    if isinstance(node.get("profile"), dict) and "split" not in str(node.get("type") or ""):
        out.append((node, in_split))
        return
    nested = in_split or "split" in str(node.get("type") or "")
    for key in ("tabs", "children", "recoveryState", "tab", "root"):
        if key in node:
            _walk(node[key], out, nested)


def extract_tabs(recovery: Any) -> list[TabLeaf]:
    """Flatten the recovery tree to ordered local-tab leaves (splits included)."""
    raw: list[tuple[dict[str, Any], bool]] = []
    _walk(recovery, raw, False)
    leaves: list[TabLeaf] = []
    for index, (token, in_split) in enumerate(raw, start=1):
        profile = token["profile"]
        cwd, title = _cwd_of(token, profile), _title_of(token)
        name = str(profile.get("name") or "")
        digest = hashlib.sha256(f"{index}\0{name}\0{cwd}\0{title}".encode()).hexdigest()[:6]
        launch = _launch_string(profile, token)
        leaves.append(TabLeaf(f"t{index}-{digest}", index, name, cwd, title, launch, classify_runtime(launch), in_split))
    return leaves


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
    title = tab.title.casefold()
    hits: dict[str, SessionRow] = {}
    for token in tokens:
        for row in sessions:
            if row.id.endswith(token) and token != row.id and len(token) < len(row.id):
                same_dir = _real(row.directory) == _real(tab.cwd)
                named = os.path.basename(row.directory).casefold() in title
                if same_dir or named:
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
