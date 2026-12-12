# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Flatten Tabby's ``tabsRecovery`` tree into ordered local-tab leaves (GH#42718)."""

from __future__ import annotations

import hashlib
import re
from typing import Any, NamedTuple

_TITLE_KEYS = ("tabCustomTitle", "customTitle", "tabTitle", "title")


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


def _dict_of(value: Any) -> dict[str, Any]:
    return value if isinstance(value, dict) else {}


def _list_of(value: Any) -> list[Any]:
    return value if isinstance(value, list) else []


def _launch_string(profile: dict[str, Any], token: dict[str, Any]) -> str:
    options = _dict_of(profile.get("options"))
    args = [str(a) for a in _list_of(options.get("args"))]
    override = str(_dict_of(options.get("env")).get("AIDEVOPS_OPENCODE_PROFILE") or "")
    parts = [str(options.get("command") or ""), *args, str(token.get("command") or "")]
    if override:
        parts.append(f"AIDEVOPS_OPENCODE_PROFILE={override}")
    return " ".join(p for p in parts if p)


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
    state = _dict_of(token.get("savedState"))
    options = _dict_of(profile.get("options"))
    for candidate in (token.get("cwd"), state.get("cwd"), options.get("cwd")):
        if isinstance(candidate, str) and candidate:
            return candidate
    return ""


def _walk(node: Any, out: list[tuple[dict[str, Any], bool]], in_split: bool) -> None:
    for child in _list_of(node):
        _walk(child, out, in_split)
    if not isinstance(node, dict):
        return
    is_split = "split" in str(node.get("type") or "")
    if isinstance(node.get("profile"), dict) and not is_split:
        out.append((node, in_split))
        return
    nested = in_split or is_split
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
        runtime = classify_runtime(launch)
        leaves.append(TabLeaf(f"t{index}-{digest}", index, name, cwd, title, launch, runtime, in_split))
    return leaves
