#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Harness-agnostic session/message/tool model for session-miner (GH#42118).

Per-harness reader adapters (``readers/``) translate OpenCode SQLite, Antigravity
and Claude Code transcripts into these dataclasses; the extractors only ever see
``NormalizedSession`` streams and never a harness-specific storage schema.
"""

from __future__ import annotations

from dataclasses import dataclass, field
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Iterable, Optional


HARNESSES = ("opencode", "antigravity", "claude-code", "codex")

STATUS_COMPLETED = "completed"
STATUS_ERROR = "error"

# Tool inputs are projected onto the canonical keys the extractors summarise.
# Bulk payloads (file contents, patches) are never carried through the model.
CANONICAL_INPUT_KEYS = ("command", "filePath", "pattern", "url")
_INPUT_VALUE_LIMIT = 1000


@dataclass(frozen=True)
class ReadOptions:
    """What a consumer needs from a reader, so readers can skip unused data."""

    include_text: bool = True
    include_assistant_text: bool = False
    include_tools: bool = False
    assistant_text_chars: int = 500

    def union(self, other: "ReadOptions") -> "ReadOptions":
        """Return options satisfying both *self* and *other*."""
        return ReadOptions(
            include_text=self.include_text or other.include_text,
            include_assistant_text=self.include_assistant_text or other.include_assistant_text,
            include_tools=self.include_tools or other.include_tools,
            assistant_text_chars=max(self.assistant_text_chars, other.assistant_text_chars),
        )


@dataclass
class NormalizedToolCall:
    """One tool invocation and its outcome (status is ``completed`` or ``error``)."""

    tool: str
    tool_input: dict[str, str]
    status: str
    error_text: str
    timestamp_ms: int
    message_id: str = ""
    call_id: str = ""
    model_id: str = ""


@dataclass(frozen=True)
class NormalizedTextPart:
    """One text part of a message; synthetic parts are tool/harness injected."""

    text: str
    synthetic: bool = False


@dataclass
class NormalizedMessage:
    """A user or assistant turn with its text parts and tool calls."""

    message_id: str
    role: str
    timestamp_ms: int
    model_id: str = ""
    parts: list[NormalizedTextPart] = field(default_factory=list)
    tool_calls: list[NormalizedToolCall] = field(default_factory=list)

    def text_parts(self, include_synthetic: bool = False) -> list[str]:
        """Return non-empty part texts, excluding synthetic parts by default."""
        return [
            part.text for part in self.parts
            if part.text and (include_synthetic or not part.synthetic)
        ]

    @property
    def text(self) -> str:
        """The human-authored text of the message (synthetic parts excluded)."""
        return "\n".join(self.text_parts())

    @property
    def synthetic(self) -> bool:
        """True when the message has text and every text part is synthetic."""
        texts = [part for part in self.parts if part.text]
        return bool(texts) and all(part.synthetic for part in texts)


@dataclass
class NormalizedSession:
    """A session with its time-ordered messages."""

    harness: str
    session_id: str
    directory: str
    title: str
    time_created_ms: int
    time_updated_ms: int
    messages: list[NormalizedMessage] = field(default_factory=list)
    is_child: bool = False

    def tool_calls(self) -> list[NormalizedToolCall]:
        """All tool calls in the session ordered by timestamp (stable)."""
        flat = [call for message in self.messages for call in message.tool_calls]
        flat.sort(key=lambda call: call.timestamp_ms)
        return flat


# --- Canonical tool names and inputs ---

_TOOL_NAME_MAP: dict[str, str] = {
    # Antigravity
    "run_command": "bash",
    "read_file": "read",
    "view_file": "read",
    "edit_file": "edit",
    "replace_file_content": "edit",
    "multi_replace_file_content": "edit",
    "write_file": "write",
    "write_to_file": "write",
    "search_web": "webfetch",
    "find_by_name": "glob",
    "grep_search": "grep",
    # Claude Code (matched after lower-casing)
    "multiedit": "edit",
    "notebookedit": "edit",
    "websearch": "webfetch",
}

_INPUT_SOURCE_KEYS: dict[str, tuple[str, ...]] = {
    "command": ("CommandLine", "command"),
    "filePath": (
        "Path", "TargetFile", "AbsolutePath", "filePath", "file_path", "notebook_path", "path",
    ),
    "pattern": ("Pattern", "Query", "pattern"),
    "url": ("url", "Url", "query", "Query"),
}

_TOOL_INPUT_KEYS: dict[str, tuple[str, ...]] = {
    "bash": ("command",),
    "read": ("filePath",),
    "edit": ("filePath",),
    "write": ("filePath",),
    "glob": ("pattern",),
    "grep": ("pattern",),
    "webfetch": ("url",),
}


def _unwrap_json_scalar(value: Any) -> Any:
    """Decode JSON-encoded scalar strings some harnesses wrap their args in."""
    if isinstance(value, str) and len(value) >= 2 and value[0] in ('"', "{", "["):
        import json  # local: only needed on this rare path

        try:
            return json.loads(value)
        except ValueError:
            return value
    return value


def canonical_tool_name(raw_name: Any) -> str:
    """Map a harness-specific tool name onto the canonical OpenCode-style name."""
    lower = str(raw_name or "unknown").strip().lower() or "unknown"
    return _TOOL_NAME_MAP.get(lower, lower)


def project_tool_input(raw_args: Any, tool: str) -> dict[str, str]:
    """Project raw tool arguments onto the canonical keys relevant to *tool*."""
    if not isinstance(raw_args, dict):
        return {}
    args = {str(key): _unwrap_json_scalar(value) for key, value in raw_args.items()}
    projected: dict[str, str] = {}
    for dest_key in _TOOL_INPUT_KEYS.get(tool, CANONICAL_INPUT_KEYS):
        value = next((args.get(key) for key in _INPUT_SOURCE_KEYS[dest_key] if args.get(key)), None)
        if value:
            projected[dest_key] = str(value)[:_INPUT_VALUE_LIMIT]
    return projected


def canonicalize_tool_call(raw_name: Any, raw_args: Any) -> tuple[str, dict[str, str]]:
    """Return ``(canonical_tool, canonical_input)`` for a harness tool call."""
    tool = canonical_tool_name(raw_name)
    return tool, project_tool_input(raw_args, tool)


# --- Time and scope helpers ---

def parse_timestamp_ms(value: Any, fallback_ms: int) -> int:
    """Parse an ISO-8601 string or epoch (s/ms) into epoch milliseconds."""
    if isinstance(value, (int, float)) and not isinstance(value, bool) and value > 0:
        return int(value * 1000) if value < 10_000_000_000 else int(value)
    if not isinstance(value, str) or not value.strip():
        return fallback_ms
    text = value.strip()
    if text.endswith("Z"):
        text = text[:-1] + "+00:00"
    try:
        parsed = datetime.fromisoformat(text)
    except ValueError:
        return fallback_ms
    if parsed.tzinfo is None:
        parsed = parsed.replace(tzinfo=timezone.utc)
    return int(parsed.timestamp() * 1000)


class EventClock:
    """Assigns strictly increasing timestamps so same-millisecond events stay ordered."""

    def __init__(self, fallback_ms: int) -> None:
        self.fallback_ms = fallback_ms
        self.first_ms: Optional[int] = None
        self.last_ms = 0

    def tick(self, raw_timestamp: Any) -> int:
        """Return the event time for *raw_timestamp* (never earlier than the previous tick + 1)."""
        stamp = max(parse_timestamp_ms(raw_timestamp, self.fallback_ms), self.last_ms + 1)
        self.last_ms = stamp
        self.first_ms = stamp if self.first_ms is None else min(self.first_ms, stamp)
        return stamp

    @property
    def created_ms(self) -> int:
        """Earliest event time (the fallback when no event was seen)."""
        return self.fallback_ms if self.first_ms is None else self.first_ms

    @property
    def updated_ms(self) -> int:
        """Latest event time (the fallback when no event was seen)."""
        return self.last_ms or self.fallback_ms


def directory_in_scope(directory: Optional[str], repo_dir: Optional[str]) -> bool:
    """Return True when *directory* is *repo_dir* or beneath it (or no scope set)."""
    if not repo_dir:
        return True
    normalized = str(Path(repo_dir).expanduser().absolute()).rstrip("/")
    if not normalized:
        return True
    if not directory:
        return False
    return directory == normalized or directory.startswith(normalized + "/")


def session_in_scope(session: NormalizedSession, repo_dir: Optional[str]) -> bool:
    """Return True when *session* belongs to the repository scope."""
    return directory_in_scope(session.directory, repo_dir)


def newer_than(timestamp_ms: Optional[int], since_ms: Optional[int]) -> bool:
    """Return True when *timestamp_ms* is strictly newer than the watermark."""
    if since_ms is None:
        return True
    return timestamp_ms is not None and timestamp_ms > since_ms


def merge_options(options: Iterable[ReadOptions]) -> ReadOptions:
    """Union several consumers' read options into one."""
    merged: Optional[ReadOptions] = None
    for option in options:
        merged = option if merged is None else merged.union(option)
    return merged if merged is not None else ReadOptions()
