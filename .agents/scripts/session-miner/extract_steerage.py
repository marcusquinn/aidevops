#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Steerage extraction helpers for session-miner."""

import hashlib
import re
import sys
from typing import Any, Optional

from extract_shared import sanitize_path
from harness_schema import (
    NormalizedMessage,
    NormalizedSession,
    ReadOptions,
    newer_than,
    session_in_scope,
)
from readers import as_session_stream

# Re-exported for callers that fetch OpenCode text parts directly; the SQL lives
# in the OpenCode reader, not in this harness-agnostic extractor.
from readers.opencode_reader import fetch_text_parts as fetch_text_parts


STEERAGE_PATTERNS = {
    "correction": [
        r"\bno[,.]?\s+(don'?t|do not|never|stop)\b",
        r"\bthat'?s\s+(wrong|incorrect|not right|not what)\b",
        r"\bactually[,.]?\s",
        r"\binstead[,.]?\s",
        r"\bshould\s+(have|be|use|do)\b",
        r"\bwhy\s+(did you|are you|would you)\b",
    ],
    "preference": [
        r"\b(i\s+)?prefer\b",
        r"\balways\s+(use|do|check|run|make)\b",
        r"\bnever\s+(use|do|create|make|add|commit)\b",
        r"\bdon'?t\s+(ever|always|just)\b",
        r"\buse\s+\w+\s+instead\s+of\b",
    ],
    "guidance": [
        r"\bmake\s+sure\s+(to|that|you)\b",
        r"\bremember\s+(to|that)\b",
        r"\bimportant[:\s]",
        r"\bcritical[:\s]",
        r"\brule[:\s]",
        r"\bconvention[:\s]",
        r"\bstandard[:\s]",
    ],
    "workflow": [
        r"\bbefore\s+(you|doing|making|editing|committing)\b",
        r"\bafter\s+(you|doing|making|editing|committing)\b",
        r"\bfirst[,.]?\s+(check|read|run|verify)\b",
        r"\bthe\s+process\s+is\b",
        r"\bthe\s+workflow\s+is\b",
    ],
    "quality": [
        r"\btest(s|ing)?\s+(first|before|after)\b",
        r"\blint\b",
        r"\bverif(y|ied|ication)\b",
        r"\bclean\s+up\b",
        r"\bself-improvement\b",
        r"\btake\s+every\s+.+\s+opportunity\b",
    ],
}

COMPILED_PATTERNS = {
    category: [re.compile(pattern, re.IGNORECASE) for pattern in patterns]
    for category, patterns in STEERAGE_PATTERNS.items()
}

_AUTOMATED_PREFIXES = (
    "/full-loop",
    '"You are the supervisor',
    "Continue if you have next steps",
    "Review the following potential duplicate",
    "Analyze the changes made since",
    "<file>",
    "diff --git",
)
_SYNTHETIC_WRAPPER_PREFIXES = (
    "Read and execute the complete seed prompt",
    '"Read and execute the complete seed prompt',
    "Called the Read tool with the following input:",
    "<path>",
    "<system-reminder>",
    "<!-- ops:start",
    "<!-- aidevops:",
    "[aidevops session-bus]",
)
_QUOTED_PAYLOAD_PREFIXES = (">", "```", "BEGIN PROMPT", "BEGIN INSTRUCTIONS")
_LINE_NUMBERED_EXCERPT = re.compile(r"(?:^|\n)\s*\d+:\s")
_DIRECTIVE_CONTEXT = re.compile(
    r"\b(always|never|please|must|should|remember|make sure|before|after|first|do not|don't)\b"
    r"|^(run|use|avoid|skip|lint|test|verify)\b",
    re.IGNORECASE,
)


def is_doc_or_code_excerpt(text: str) -> bool:
    """Return True when *text* looks like line-numbered Read-tool/doc output."""
    return bool(_LINE_NUMBERED_EXCERPT.search(text))


def is_automated_or_short(text: Optional[str]) -> bool:
    """Return True if *text* should be skipped (None, too short, or templated)."""
    if not text or len(text) < 20:
        return True
    stripped = text.lstrip()
    prefixes = _AUTOMATED_PREFIXES + _SYNTHETIC_WRAPPER_PREFIXES + _QUOTED_PAYLOAD_PREFIXES
    return any(stripped.startswith(prefix) for prefix in prefixes)


def _sentence_windows(text: str) -> list[str]:
    """Return bounded, human-authored sentence or paragraph windows from *text*."""
    windows: list[str] = []
    for paragraph in re.split(r"\n\s*\n", text):
        paragraph = paragraph.strip()
        if not paragraph or paragraph.startswith(_QUOTED_PAYLOAD_PREFIXES) or is_doc_or_code_excerpt(paragraph):
            continue
        sentences = re.split(r"(?<=[.!?])\s+(?=[A-Z])", paragraph)
        for sentence in sentences:
            cleaned = sentence.strip()
            if cleaned and not is_doc_or_code_excerpt(cleaned):
                windows.append(cleaned)
    return windows


def extract_guidance_windows(text: str) -> list[dict[str, Any]]:
    """Return classified atomic guidance windows rather than a whole user turn."""
    if is_automated_or_short(text):
        return []

    windows: list[dict[str, Any]] = []
    for window in _sentence_windows(text):
        classifications = classify_steerage(window)
        # Broad quality keywords such as "lint" are useful only in a directive,
        # otherwise long explanatory turns would become false steerage signals.
        is_correction = any(item["category"] == "correction" for item in classifications)
        if classifications and (is_correction or _DIRECTIVE_CONTEXT.search(window)):
            windows.append({"text": window[:1000], "classifications": classifications})
    return windows


def classify_steerage(text: str) -> list[dict[str, Any]]:
    """Classify user text into steerage categories with matched patterns."""
    if not text or len(text) < 15:
        return []

    matches = []
    for category, patterns in COMPILED_PATTERNS.items():
        for pattern in patterns:
            match = pattern.search(text)
            if match is None:
                continue
            matches.append({
                "category": category,
                "matched": match.group(0),
                "position": match.start(),
            })
            break
    return matches


def _preceding_assistant_text(session: NormalizedSession, message: NormalizedMessage) -> str:
    """Return the latest assistant text before *message* (up to 500 chars), or ``""``."""
    for candidate in reversed(session.messages):
        if candidate.role != "assistant" or candidate.timestamp_ms >= message.timestamp_ms:
            continue
        texts = candidate.text_parts(include_synthetic=True)
        if texts:
            return texts[0][:500]
    return ""


def _build_steerage_record(
    session: NormalizedSession, message: NormalizedMessage, window: dict[str, Any], source_text: str,
) -> dict:
    """Build a provenance-aware steerage record for one atomic guidance window."""
    return {
        "type": "steerage",
        "session_id": session.session_id,
        "message_id": message.message_id,
        "session_title": session.title or "",
        "session_dir": sanitize_path(session.directory or ""),
        "timestamp": message.timestamp_ms,
        "user_text": window["text"],
        "source_hash": hashlib.sha256(source_text.encode("utf-8")).hexdigest(),
        "classifications": window["classifications"],
        "preceding_context": _preceding_assistant_text(session, message),
    }


class SteerageCollector:
    """Accumulates steerage signals over a stream of normalized sessions."""

    needs = ReadOptions(include_text=True, include_assistant_text=True)

    def __init__(
        self, limit: Optional[int] = None, repo_dir: Optional[str] = None,
        since_ms: Optional[int] = None,
    ) -> None:
        self.limit = limit
        self.repo_dir = repo_dir
        self.since_ms = since_ms
        self.records: list[dict] = []
        self._seen_texts: set[int] = set()

    def feed(self, session: NormalizedSession) -> None:
        """Collect steerage records from one session's user messages."""
        if not session_in_scope(session, self.repo_dir):
            return
        for message in session.messages:
            if message.role != "user" or not newer_than(message.timestamp_ms, self.since_ms):
                continue
            for text in message.text_parts():
                if is_automated_or_short(text):
                    continue
                text_hash = hash(text[:200])
                if text_hash in self._seen_texts:
                    continue
                self._seen_texts.add(text_hash)
                for window in extract_guidance_windows(text):
                    self.records.append(_build_steerage_record(session, message, window, text))

    def finish(self) -> list[dict]:
        """Return records in time order, honouring the per-category limit."""
        records = sorted(self.records, key=lambda record: record["timestamp"] or 0)
        if self.limit:
            records = records[: self.limit]
        print(f"  Found {len(records)} steerage signals", file=sys.stderr)
        return records


def extract_steerage(
    source: Any, limit: Optional[int] = None, repo_dir: Optional[str] = None,
    since_ms: Optional[int] = None,
) -> list[dict]:
    """Extract user steerage signals from normalized sessions (or an OpenCode connection)."""
    print("Extracting user steerage signals...", file=sys.stderr)
    collector = SteerageCollector(limit=limit, repo_dir=repo_dir, since_ms=since_ms)
    for session in as_session_stream(source, repo_dir, since_ms, collector.needs):
        collector.feed(session)
    return collector.finish()


