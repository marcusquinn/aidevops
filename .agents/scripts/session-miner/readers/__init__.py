# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Pluggable per-harness session readers for session-miner (GH#42118).

A reader turns one harness's on-disk history into a stream of
``NormalizedSession`` objects. Readers open every store strictly read-only,
prune by repository scope and watermark before yielding, and fail open when
their harness is absent.

Adding a harness (for example Codex CLI JSONL under ``~/.codex/sessions/``)
means writing one ``HarnessReader`` subclass and calling ``register_reader``.
"""

from __future__ import annotations

import os
import subprocess  # nosec B404 -- fixed repo-controlled helper, literal arguments
from pathlib import Path
from typing import Any, Iterator, Optional

from harness_schema import NormalizedSession, ReadOptions

PROBE_CHANGED = "changed"
PROBE_UNCHANGED = "unchanged"
PROBE_ABSENT = "absent"

VAULT_HISTORY_HELPER = Path(__file__).resolve().parents[2] / "vault-managed-session-history-helper.sh"

# Transcript mtimes can lag the events inside them (copied or restored files), so
# pruning keeps a one-hour margin; per-record watermark filters stay exact.
MTIME_PRUNE_SLACK_MS = 3_600_000


class VaultDenied(Exception):
    """A Vault-managed session/history read was denied for a runtime."""

    def __init__(self, message: str, returncode: int) -> None:
        super().__init__(message)
        self.message = message
        self.returncode = returncode


def vault_gate(runtime: str) -> Optional[Path]:
    """Gate a read of *runtime* history through the Vault helper.

    Returns the managed history path the helper prints (``None`` when Vault
    gating is not active) and raises ``VaultDenied`` when the read is refused.
    Gating is active only when ``AIDEVOPS_VAULT_MANAGED_SESSION_HISTORY`` is set
    and the helper is present, exactly as for OpenCode history.
    """
    if not VAULT_HISTORY_HELPER.exists() or "AIDEVOPS_VAULT_MANAGED_SESSION_HISTORY" not in os.environ:
        return None
    # The command is a repo-controlled helper path plus a registry runtime name; no
    # user input reaches the argv vector. Keep the annotation so external Bandit
    # B603 checks do not block safe Vault gating.
    result = subprocess.run(  # nosec B603
        [str(VAULT_HISTORY_HELPER), "require-read", runtime],
        check=False,
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    if result.returncode != 0:
        message = result.stderr.strip() or "VAULT_LOCKED: managed session/history read denied"
        raise VaultDenied(message, result.returncode)
    printed = result.stdout.strip()
    return Path(printed) if printed else None


class HarnessReader:
    """Base class for harness readers; subclasses override the three methods."""

    name = ""

    def default_sources(self) -> list[Path]:
        """Return existing default source locations for this harness."""
        return []

    def probe(self, source: Path, since_ms: Optional[int]) -> str:
        """Cheaply report ``changed``, ``unchanged`` or ``absent`` for *source*."""
        return PROBE_ABSENT

    def iter_sessions(
        self,
        source: Path,
        repo_dir: Optional[str] = None,
        since_ms: Optional[int] = None,
        options: Optional[ReadOptions] = None,
    ) -> Iterator[NormalizedSession]:
        """Yield in-scope sessions from *source*, oldest first."""
        raise NotImplementedError


_REGISTRY: dict[str, HarnessReader] = {}
_BUILTINS_LOADED = False


def register_reader(reader: HarnessReader) -> None:
    """Register (or replace) a harness reader under ``reader.name``."""
    _REGISTRY[reader.name] = reader


def _load_builtin_readers() -> None:
    global _BUILTINS_LOADED
    if _BUILTINS_LOADED:
        return
    _BUILTINS_LOADED = True
    from readers.antigravity_reader import AntigravityReader
    from readers.claude_code_reader import ClaudeCodeReader
    from readers.opencode_reader import OpenCodeReader

    for reader in (OpenCodeReader(), AntigravityReader(), ClaudeCodeReader()):
        _REGISTRY.setdefault(reader.name, reader)


def available_harnesses() -> list[str]:
    """Names of all registered harness readers."""
    _load_builtin_readers()
    return sorted(_REGISTRY)


def get_reader(name: str) -> HarnessReader:
    """Return the reader registered for *name* (raises ``KeyError`` if unknown)."""
    _load_builtin_readers()
    return _REGISTRY[name]


def as_session_stream(
    source: Any,
    repo_dir: Optional[str] = None,
    since_ms: Optional[int] = None,
    options: Optional[ReadOptions] = None,
) -> Iterator[NormalizedSession]:
    """Return a session stream for an iterable of sessions or an OpenCode connection.

    Extractors accept either a ready ``NormalizedSession`` iterable or a legacy
    ``sqlite3.Connection`` (wrapped by the OpenCode reader) so existing callers
    and tests keep working.
    """
    import sqlite3

    if isinstance(source, sqlite3.Connection):
        from readers.opencode_reader import iter_sessions_from_conn

        return iter_sessions_from_conn(source, repo_dir=repo_dir, since_ms=since_ms, options=options)
    return iter(source)
