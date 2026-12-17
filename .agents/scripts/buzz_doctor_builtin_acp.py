# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Detect Buzz Desktop built-in ACP (buzz.acp) OpenCode processes (GH#42180)."""

from __future__ import annotations

import re
from typing import Any

BUZZ_PARENT_RE = re.compile(
    r"(?:buzz\.app|xyz\.block\.buzz|buzz[-_]desktop|buzz[-_]app|buzzodz|buzz\.acp|(?:^|/)buzz(?:\s|$))",
    re.IGNORECASE,
)
OPENCODE_ACP_RE = re.compile(r"(?:^|[\s/])opencode(?:2|-cli)?(?:\s+\S+)*\s+acp(?:\s|$)")


def is_aidevops_acp_wrapper(command: str) -> bool:
    return (
        "team-interface-acp-cwd-proxy.mjs" in command
        or "aidevops-buzz-acp" in command
        or "aidevops buzz acp" in command
    )


def is_builtin_buzz_acp_opencode(proc: dict[str, Any]) -> bool:
    cmd = str(proc.get("command") or "")
    parent_cmd = str(proc.get("parent_command") or "")
    if is_aidevops_acp_wrapper(cmd) or not OPENCODE_ACP_RE.search(cmd):
        return False
    if not parent_cmd or is_aidevops_acp_wrapper(parent_cmd):
        return False
    return bool(BUZZ_PARENT_RE.search(parent_cmd))


def attach_parent_commands(rows: list[dict[str, Any]]) -> list[dict[str, Any]]:
    by_pid = {
        int(row["pid"]): str(row.get("command") or "")
        for row in rows
        if isinstance(row.get("pid"), int)
    }
    enriched: list[dict[str, Any]] = []
    for row in rows:
        item = dict(row)
        if not item.get("parent_command"):
            ppid = item.get("ppid")
            if isinstance(ppid, int) and ppid in by_pid:
                item["parent_command"] = by_pid[ppid]
        enriched.append(item)
    return enriched


def inspect_builtin_buzz_acp(proc: dict[str, Any], cwd_arg: str | None) -> dict[str, Any] | None:
    pid = proc.get("pid")
    if not isinstance(pid, int) or pid <= 1 or not is_builtin_buzz_acp_opencode(proc):
        return None
    agent_name = str(proc.get("agent") or "").strip()
    label_parts = [part for part in (agent_name, f"cwd={cwd_arg}" if cwd_arg else "") if part]
    detail = f" ({', '.join(label_parts)})" if label_parts else ""
    return {
        "category": "processes",
        "severity": "warning",
        "target": f"pid:{pid}",
        "summary": (
            f"Buzz built-in ACP (buzz.acp) OpenCode process pid={pid}{detail} runs outside the "
            "aidevops plugin (auto-allows permission prompts and skips worktree/health guards)"
        ),
        "repairable": False,
        "action": (
            "Switch this agent in Buzz Desktop from the built-in ACP type (buzz.acp) to "
            "the aidevops plugin agent type (report-only; not auto-repaired)"
        ),
    }
