#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Read-only session metrics CLI for non-OpenCode AI coding harnesses.

Extracts model, full token usage (including cache and reasoning), session start
timestamp, latest event timestamp, CLI version, and session type from local
transcripts/metadata for:
  - Antigravity App / Antigravity CLI (agy) / Antigravity IDE
  - Claude Code
  - Codex CLI
  - Gemini CLI

All files and SQLite databases are opened strictly read-only, symlinks are
never followed, and any missing or malformed data fails open with empty fields.
"""

from __future__ import annotations

import argparse
import sys
import time
from pathlib import Path

_SCRIPT_DIR = str(Path(__file__).resolve().parent)
if _SCRIPT_DIR not in sys.path:
    sys.path.insert(0, _SCRIPT_DIR)

from gh_signature_metrics.antigravity import collect_antigravity as _collect_antigravity  # noqa: E402
from gh_signature_metrics.claude import (  # noqa: E402
    collect_claude as _collect_claude,
    encode_claude_project_dir as _encode_claude_project_dir,
)
from gh_signature_metrics.codex import collect_codex as _collect_codex  # noqa: E402
from gh_signature_metrics.common import (  # noqa: E402
    HarnessMetrics,
    dir_candidates,
    sanitize_field,
)
from gh_signature_metrics.gemini import collect_gemini as _collect_gemini  # noqa: E402

__all__ = [
    "HarnessMetrics",
    "_collect_antigravity",
    "_encode_claude_project_dir",
    "collect_metrics",
    "main",
]


def collect_metrics(
    harness: str,
    explicit_id: str,
    target_dirs: list[str],
    since_ms: int,
    now_ms: int | None = None,
) -> HarnessMetrics:
    current_ms = int(time.time() * 1000) if now_ms is None else now_ms
    if harness in ("antigravity", "antigravity-cli", "antigravity-ide"):
        return _collect_antigravity(harness, explicit_id, target_dirs, since_ms, current_ms)
    if harness == "claude-code":
        return _collect_claude(explicit_id, target_dirs, since_ms, current_ms)
    if harness == "codex":
        return _collect_codex(explicit_id, target_dirs, since_ms, current_ms)
    if harness == "gemini-cli":
        return _collect_gemini(explicit_id, target_dirs, since_ms, current_ms)
    return HarnessMetrics()


def _parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Collect session metrics for AI coding harnesses.")
    parser.add_argument("--harness", required=True)
    parser.add_argument("--cwd", default="")
    parser.add_argument("--repo-root", default="")
    parser.add_argument("--main-worktree", default="")
    parser.add_argument("--session-id", default="")
    parser.add_argument("--since-ms", type=int, default=0)
    parser.add_argument("--resolve-session-id", action="store_true")
    parser.add_argument("--child-tokens", action="store_true")
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = _parse_args(sys.argv[1:] if argv is None else argv)
    metrics = collect_metrics(args.harness, args.session_id, dir_candidates(args), max(args.since_ms, 0))
    if args.resolve_session_id:
        if metrics.session_id:
            print(metrics.session_id)
        return 0
    if args.child_tokens:
        print(metrics.tokens if metrics.tokens > 0 else 0)
        return 0
    print(f"session_id={sanitize_field(metrics.session_id)}")
    print(f"model={sanitize_field(metrics.model)}")
    print(f"tokens={metrics.tokens if metrics.tokens > 0 else ''}")
    print(f"session_start_ms={metrics.session_start_ms if metrics.session_start_ms > 0 else ''}")
    print(f"latest_event_ms={metrics.latest_event_ms if metrics.latest_event_ms > 0 else ''}")
    print(f"cli_version={sanitize_field(metrics.cli_version)}")
    print(f"session_type={sanitize_field(metrics.session_type)}")
    print(f"cache_read_tokens={metrics.cache_read_tokens if metrics.has_cache_data else ''}")
    print(f"cache_write_tokens={metrics.cache_write_tokens if metrics.has_cache_data else ''}")
    print(f"prompt_tokens={metrics.prompt_tokens if metrics.has_cache_data and metrics.prompt_tokens > 0 else ''}")
    print(f"has_cache_data={'1' if metrics.has_cache_data else ''}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
