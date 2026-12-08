# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Detect and extract persistent instruction candidates from session messages."""

import hashlib
import re
import sys
from typing import Any, Mapping, Optional

from extract_shared import sanitize_path as _sanitize_path
from extract_steerage import (
    is_automated_or_short as _is_automated_or_short,
    is_doc_or_code_excerpt as _is_doc_or_code_excerpt,
)
from harness_schema import (
    NormalizedMessage,
    NormalizedSession,
    ReadOptions,
    newer_than,
    session_in_scope,
)
from readers import as_session_stream


# Design: high precision over recall. Better to miss a candidate than to flood
# with false positives. Only flag generalizable patterns, not task-specific
# directions that reference particular files, PRs, or one-off commands.
INSTRUCTION_REDACTION_PLACEHOLDER = "[REDACTED secret-adjacent instruction candidate]"
INSTRUCTION_SECRET_ADJACENT_PATTERN = re.compile(
    r"\b(credential(?:s)?|password(?:s)?|token(?:s)?|api\s*key(?:s)?|secret(?:s)?|"
    r"authorization|bearer|private\s+key(?:s)?)\b",
    re.IGNORECASE,
)


def redact_instruction_candidate_text(text: str) -> str:
    """Return display-safe text for instruction-candidate snippets."""
    if INSTRUCTION_SECRET_ADJACENT_PATTERN.search(text):
        return INSTRUCTION_REDACTION_PLACEHOLDER
    return text


# Patterns that signal persistent/generalizable guidance
INSTRUCTION_SIGNAL_PATTERNS = [
    # Explicit save-to-instructions requests
    r"\badd\s+(this|that)\s+to\s+(AGENTS\.md|build\.txt|the\s+style\s+guide|the\s+instructions?|the\s+rules?)\b",
    r"\bupdate\s+(AGENTS\.md|build\.txt|the\s+style\s+guide|the\s+instructions?|the\s+rules?)\b",
    r"\bremember\s+(this|that)\s+(rule|convention|preference|pattern|going\s+forward)\b",
    # Persistent directive language
    r"\bfrom\s+now\s+on\b",
    r"\bgoing\s+forward\b",
    r"\bin\s+future\s+sessions?\b",
    r"\balways\s+(?:use|do|check|run|make|prefer|ensure|include|add|put|write|format|start|end|begin|avoid|skip|omit)\b",
    r"\bnever\s+(?:use|do|create|make|add|commit|include|put|write|format|start|end|begin|guess|assume|hardcode)\b",
    r"\bdon'?t\s+ever\s+\w+\b",
    # Convention/rule declarations
    r"\bthe\s+(?:rule|convention|standard|pattern|policy|practice)\s+is\b",
    r"\bour\s+(?:rule|convention|standard|pattern|policy|practice)\s+is\b",
    r"\bwe\s+(?:always|never|prefer|use|avoid)\b",
    r"\bprefer\s+\w+\s+over\b",
    r"\buse\s+\w+\s+instead\s+of\b",
]

# Patterns that indicate task-specific (non-generalizable) directions — these
# are strong disqualifiers. If any match, the candidate is suppressed.
TASK_SPECIFIC_DISQUALIFIERS = [
    # References to specific files by path. Instruction files (AGENTS.md,
    # build.txt) are exempt: "update AGENTS.md" is an explicit persistent-
    # guidance request matched by INSTRUCTION_SIGNAL_PATTERNS, not a one-off edit.
    r"(?:fix|edit|update|change|revert|delete|remove)\s+(?:the\s+)?(?:file\s+)?['\"]?(?!(?:AGENTS\.md|build\.txt)(?![\w.\-]))[\w./\-]+\.\w{1,6}['\"]?",
    # References to specific PRs, issues, commits
    r"\b(?:PR|pull\s+request|issue|commit|branch)\s+#?\d+\b",
    r"\bGH#\d+\b",
    r"\bt\d{3,}\b",  # task IDs like t1876
    # Undo/revert commands (one-off, not persistent)
    r"\b(?:undo|revert|rollback|reset)\s+(?:that|this|the\s+last)\b",
    # References to "this" specific instance without generalizing
    r"\bthis\s+(?:specific|particular|one)\b",
    # Imperative commands about the current task only
    r"\bfor\s+(?:this|the\s+current)\s+(?:task|issue|PR|commit|session)\b",
]

# Compiled versions
_INSTRUCTION_COMPILED = [re.compile(p, re.IGNORECASE) for p in INSTRUCTION_SIGNAL_PATTERNS]
_DISQUALIFIER_COMPILED = [re.compile(p, re.IGNORECASE) for p in TASK_SPECIFIC_DISQUALIFIERS]

# Target file heuristics — map content keywords to likely instruction files.
# All categories now route to .agents/AGENTS.md "Framework Rules" since
# prompts/build.txt was consolidated into AGENTS.md (t2878).
_TARGET_FILE_RULES: list[tuple[re.Pattern, str, str]] = [
    (re.compile(r"\b(?:shell|bash|script|\.sh|shellcheck|function|local\s+var)\b", re.IGNORECASE),
     ".agents/AGENTS.md", "code_style"),
    (re.compile(r"\b(?:AGENTS\.md|agent|subagent|prompt|instruction|build\.txt)\b", re.IGNORECASE),
     ".agents/AGENTS.md", "agent_instructions"),
    (re.compile(r"\b(?:git|commit|branch|PR|worktree|merge|push|pull)\b", re.IGNORECASE),
     ".agents/AGENTS.md", "git_workflow"),
    (re.compile(r"\b(?:style|format|markdown|emoji|tone|concise|verbose)\b", re.IGNORECASE),
     ".agents/AGENTS.md", "style"),
    (re.compile(r"\b(?:security|secret|credential|token|key|password)\b", re.IGNORECASE),
     ".agents/AGENTS.md", "security"),
    (re.compile(r"\b(?:test|lint|quality|verify|check|validate)\b", re.IGNORECASE),
     ".agents/AGENTS.md", "quality"),
    (re.compile(r"\b(?:AGENTS\.md|workflow|process|lifecycle|routine)\b", re.IGNORECASE),
     ".agents/AGENTS.md", "workflow"),
]
_TARGET_FILE_DEFAULT = (".agents/AGENTS.md", "general")


def _infer_target_file(text: str) -> tuple[str, str]:
    """Infer the most likely instruction file and category for a candidate."""
    for pattern, target_file, category in _TARGET_FILE_RULES:
        if pattern.search(text):
            return target_file, category
    return _TARGET_FILE_DEFAULT


def _score_instruction_candidate(text: str) -> float:
    """Score a text for instruction-candidate confidence (0.0–1.0).

    Higher score = more likely to be a generalizable persistent instruction.
    Returns 0.0 if any disqualifier matches (task-specific direction).
    """
    # Hard disqualifiers — task-specific, not generalizable
    for pattern in _DISQUALIFIER_COMPILED:
        if pattern.search(text):
            return 0.0

    # Count signal pattern matches
    signal_count = sum(1 for p in _INSTRUCTION_COMPILED if p.search(text))
    if signal_count == 0:
        return 0.0

    # Boost for explicit save-to-instructions requests (first 2 patterns)
    explicit_save = any(p.search(text) for p in _INSTRUCTION_COMPILED[:2])
    base_score = min(0.5 + (signal_count * 0.15), 0.95)
    if explicit_save:
        base_score = min(base_score + 0.2, 0.99)

    return round(base_score, 2)


def classify_instruction_candidate(text: str) -> Optional[dict[str, Any]]:
    """Classify user text as a potential instruction candidate.

    Returns a dict with confidence and target_file, or None if not a candidate.
    Conservative: only returns results with confidence >= 0.5.
    """
    if not text or len(text) < 20:
        return None

    confidence = _score_instruction_candidate(text)
    if confidence < 0.5:
        return None

    target_file, category = _infer_target_file(text)
    return {
        "confidence": confidence,
        "target_file": target_file,
        "category": category,
    }


def _mark_instruction_text_seen(text: str, seen_texts: set[int]) -> bool:
    """Record text dedup state and return True when this text is new."""
    text_hash = hash(text[:200])
    if text_hash in seen_texts:
        return False
    seen_texts.add(text_hash)
    return True


def _build_instruction_candidate_record(
    row: Mapping[str, Any], text: str,
) -> Optional[dict[str, Any]]:
    """Build a normalized instruction-candidate record for one message text."""
    classification = classify_instruction_candidate(text)
    if classification is None:
        return None

    explicit_persistence = any(pattern.search(text) for pattern in _INSTRUCTION_COMPILED[:2])
    fingerprint = re.sub(
        r"\b(always|never|prefer|please|should|must|do not|don't|use)\b", "", text.lower(),
    )
    fingerprint = re.sub(r"[^\w\s]", "", fingerprint)
    fingerprint = re.sub(r"\s+", " ", fingerprint).strip()[:200]
    polarity = "negative" if re.search(r"\b(never|avoid|do not|don't|skip)\b", text, re.IGNORECASE) else "positive"
    return {
        "type": "instruction_candidate",
        "session_id": row["session_id"],
        "message_id": row["message_id"],
        "session_title": row["session_title"] or "",
        "session_dir": _sanitize_path(row["session_dir"] or ""),
        "timestamp": row["msg_time"],
        "text": text[:2000],
        "display_text": redact_instruction_candidate_text(text[:2000]),
        "source_hash": hashlib.sha256(text.encode("utf-8")).hexdigest(),
        "fingerprint": fingerprint,
        "polarity": polarity,
        "explicit_persistence": explicit_persistence,
        "confidence": classification["confidence"],
        "target_file": classification["target_file"],
        "category": classification["category"],
    }


def extract_instruction_windows(text: str) -> list[str]:
    """Return atomic local windows eligible for instruction-candidate scoring."""
    if _is_automated_or_short(text):
        return []
    windows = []
    for paragraph in re.split(r"\n\s*\n", text):
        paragraph = paragraph.strip()
        if not paragraph or paragraph.startswith((">", "```", "BEGIN PROMPT", "BEGIN INSTRUCTIONS")):
            continue
        if _is_doc_or_code_excerpt(paragraph):
            continue
        for sentence in re.split(r"(?<=[.!?])\s+(?=[A-Z])", paragraph):
            window = sentence.strip()
            if (
                window
                and not window.startswith((">", "```", "BEGIN PROMPT", "BEGIN INSTRUCTIONS"))
                and not _is_doc_or_code_excerpt(window)
            ):
                windows.append(window[:1000])
    return windows


def _extract_message_instruction_candidates(
    row: Mapping[str, Any], texts: list[str], seen_texts: set[int],
) -> list[dict[str, Any]]:
    """Extract all instruction candidates from one user message's text parts."""
    records: list[dict[str, Any]] = []
    for text in texts:
        if _is_automated_or_short(text):
            continue
        if not _mark_instruction_text_seen(text, seen_texts):
            continue

        for window in extract_instruction_windows(text):
            record = _build_instruction_candidate_record(row, window)
            if record is not None:
                records.append(record)

    return records


def _message_row(session: NormalizedSession, message: NormalizedMessage) -> dict[str, Any]:
    """Return the provenance row used to build candidate records for *message*."""
    return {
        "session_id": session.session_id,
        "message_id": message.message_id,
        "session_title": session.title,
        "session_dir": session.directory,
        "msg_time": message.timestamp_ms,
    }


class InstructionCollector:
    """Accumulates instruction candidates over a stream of normalized sessions."""

    needs = ReadOptions(include_text=True)

    def __init__(
        self, limit: Optional[int] = None, repo_dir: Optional[str] = None,
        since_ms: Optional[int] = None,
    ) -> None:
        self.limit = limit
        self.repo_dir = repo_dir
        self.since_ms = since_ms
        self.candidates: list[dict] = []
        self._seen_texts: set[int] = set()

    def feed(self, session: NormalizedSession) -> None:
        """Collect candidates from one session's user messages."""
        if not session_in_scope(session, self.repo_dir):
            return
        for message in session.messages:
            if message.role != "user" or not newer_than(message.timestamp_ms, self.since_ms):
                continue
            self.candidates.extend(_extract_message_instruction_candidates(
                _message_row(session, message), message.text_parts(), self._seen_texts,
            ))

    def finish(self) -> list[dict]:
        """Return candidates in time order, honouring the per-category limit."""
        candidates = sorted(self.candidates, key=lambda record: record["timestamp"] or 0)
        if self.limit:
            candidates = candidates[: self.limit]
        print(f"  Found {len(candidates)} instruction candidates", file=sys.stderr)
        return candidates


def extract_instruction_candidates(
    source: Any, limit: Optional[int] = None, repo_dir: Optional[str] = None,
    since_ms: Optional[int] = None,
) -> list[dict]:
    """Extract instruction candidate signals from user messages.

    Identifies user utterances that appear to be persistent rules or conventions
    that should be captured in instruction files (AGENTS.md, build.txt, etc.).

    Conservative detection: high precision over recall. Task-specific directions
    (referencing particular files, PRs, or one-off commands) are filtered out.
    *source* is an iterable of ``NormalizedSession`` (or a legacy OpenCode
    ``sqlite3.Connection``, wrapped by the OpenCode reader).

    Returns:
        List of instruction candidate records with text, confidence, target_file,
        session context, and category.
    """
    print("Extracting instruction candidates...", file=sys.stderr)
    collector = InstructionCollector(limit=limit, repo_dir=repo_dir, since_ms=since_ms)
    for session in as_session_stream(source, repo_dir, since_ms, collector.needs):
        collector.feed(session)
    return collector.finish()


