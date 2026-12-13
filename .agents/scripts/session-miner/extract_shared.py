#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Shared helpers for session-miner extraction scripts."""

from pathlib import Path
from typing import Any, Optional


def normalize_repo_dir(repo_dir: Optional[str]) -> Optional[str]:
    """Return a normalized repository directory for session scoping."""
    if not repo_dir:
        return None

    normalized = str(Path(repo_dir).expanduser().absolute()).rstrip("/")
    return normalized or None


def repo_scope_clause(repo_dir: Optional[str], column: str = "s.directory") -> str:
    """Return a SQL fragment that scopes sessions to *repo_dir* when set."""
    if normalize_repo_dir(repo_dir) is None:
        return ""
    return f" AND ({column} = :repo_dir OR {column} LIKE :repo_dir_prefix)"


def repo_scope_params(repo_dir: Optional[str]) -> dict[str, str]:
    """Return SQLite parameters for repository-directory session scoping."""
    normalized = normalize_repo_dir(repo_dir)
    if normalized is None:
        return {}
    return {"repo_dir": normalized, "repo_dir_prefix": f"{normalized}/%"}


def time_scope_clause(since_ms: Optional[int], column: str) -> str:
    """Return a SQL fragment selecting rows strictly newer than *since_ms*."""
    if since_ms is None:
        return ""
    return f" AND {column} > :since_ms"


def session_scope_clause(since_ms: Optional[int], column: str = "s.id") -> str:
    """Prune inactive sessions before scanning their indexed messages or parts.

    Keep the exact time_scope_clause as well. Child writes can occur after
    their parent session's last update, with no guaranteed maximum lag, so
    include sessions with recent messages or parts regardless of parent time.
    With no watermark, preserve the full-history query.
    """
    if since_ms is None:
        return ""
    if column not in ("s.id", "p.session_id", "m.session_id"):
        raise ValueError("Unsupported session-scope column")
    # Only the allowlisted SQL identifier is interpolated; the watermark is bound.
    # IN already tests membership. A second deduplication with UNION can
    # force a session-ordered index walk over every part in older V1 stores.
    return (
        f" AND {column} IN (SELECT id FROM session"  # nosec B608
        " WHERE time_updated >= :since_ms"
        " UNION ALL SELECT session_id FROM message WHERE time_created > :since_ms"
        " UNION ALL SELECT session_id FROM part WHERE time_created > :since_ms)"
    )


def extraction_scope_params(repo_dir: Optional[str], since_ms: Optional[int]) -> dict[str, Any]:
    """Return the combined repository and high-water query parameters."""
    params: dict[str, Any] = repo_scope_params(repo_dir)
    if since_ms is not None:
        params["since_ms"] = since_ms
    return params


def sanitize_path(path: str) -> str:
    """Strip user-specific path components, keeping project-relevant parts."""
    if not path:
        return ""

    parts = Path(path).parts
    for index, part in enumerate(parts):
        if part == "Git" and index + 1 < len(parts):
            return "/".join(parts[index + 1:])

    return "/".join(parts[-2:]) if len(parts) >= 2 else path


def _summarize_file_tool(tool: str, tool_input: dict) -> str:
    """Summarize a file-based tool call (edit/read/write)."""
    file_path = tool_input.get("filePath", "")
    return f"{tool} {Path(file_path).name}" if file_path else tool


def _summarize_bash_tool(_tool: str, tool_input: dict) -> str:
    """Summarize a bash tool call."""
    command = tool_input.get("command", "")
    return f"bash: {command[:80].replace(chr(10), ' ')}" if command else "bash"


_TOOL_SUMMARIZERS: dict[str, Any] = {
    "edit": _summarize_file_tool,
    "read": _summarize_file_tool,
    "write": _summarize_file_tool,
    "bash": _summarize_bash_tool,
    "glob": lambda _tool, tool_input: f"glob: {tool_input.get('pattern', '')}",
    "grep": lambda _tool, tool_input: f"grep: {tool_input.get('pattern', '')}",
    "webfetch": lambda _tool, tool_input: f"fetch: {tool_input.get('url', '')[:80]}",
}


def summarize_tool_input(tool: str, tool_input: Any) -> str:
    """Create a brief summary of what a tool call was trying to do."""
    if not isinstance(tool_input, dict):
        return ""

    summarizer = _TOOL_SUMMARIZERS.get(tool)
    if summarizer is None:
        return tool

    return summarizer(tool, tool_input)
