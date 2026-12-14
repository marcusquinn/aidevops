#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""CLI argument parsing and compact human-readable formatting for agy consultant."""

from __future__ import annotations

import argparse
from pathlib import Path
import sys
from typing import Any

from _agy_consultant_io import CANONICAL_TIERS, VALID_EFFORTS, VALID_MODES, VALID_PROVIDER_GROUPS


def format_status_text(status: dict[str, Any]) -> str:
    if not status.get("installed"):
        return f"agy consultant: unavailable ({status.get('reason')})"
    if not status.get("authenticated"):
        return f"agy consultant: installed, not authenticated ({status.get('reason')})"
    groups = status.get("groups") or {}
    quota_parts = []
    for key in ("gemini", "third_party"):
        grp = groups.get(key)
        if not grp:
            continue
        buckets = grp.get("buckets") or {}
        b5 = (buckets.get("5h") or {}).get("remaining_pct")
        bw = (buckets.get("weekly") or {}).get("remaining_pct")
        label = "Gemini" if key == "gemini" else "3P"
        quota_parts.append(f"{label} 5h={b5}% weekly={bw}%")
    tiers = status.get("tier_models") or {}
    tier_str = ", ".join(f"{t}={tiers.get(t) or 'none'}" for t in CANONICAL_TIERS)
    lines = [
        f"agy consultant: {'available' if status.get('available') else 'quota-limited'} "
        f"(max_tier={status.get('recommended_max_tier')}, cached={status.get('cached')})",
        f"quota: {'; '.join(quota_parts) or 'unknown'}",
        f"tiers(gemini): {tier_str}",
    ]
    tp_tiers = (status.get("tier_models_by_group") or {}).get("third_party") or {}
    if any(tp_tiers.values()):
        tp_str = ", ".join(f"{t}={tp_tiers.get(t) or 'none'}" for t in CANONICAL_TIERS)
        lines.append(f"tiers(3P): {tp_str}")
    if status.get("reason") and status["reason"] != "healthy quota":
        lines.append(f"note: {status['reason']}")
    return "\n".join(lines)


def format_consult_text(result: dict[str, Any]) -> str:
    if not result.get("ok"):
        return f"agy consultation failed: {result.get('error')}"
    usage = result.get("usage") or {}
    meta = [
        f"model={result.get('model') or 'default'}",
        f"tier={result.get('effective_tier')}",
        f"agent={result.get('agent')}",
        f"conv={result.get('conversation_id')}",
    ]
    if result.get("mode") and result.get("mode") != "consult":
        meta.append(f"mode={result['mode']}")
    if result.get("quota_group"):
        meta.append(f"group={result['quota_group']}")
    if result.get("num_turns"):
        meta.append(f"turns={result['num_turns']}")
    if usage.get("total_tokens"):
        meta.append(f"tokens={usage['total_tokens']}")
    if isinstance(result.get("quota_remaining_fraction"), (int, float)):
        meta.append(f"quota_min={result['quota_remaining_fraction'] * 100:.0f}%")
    lines = [f"[agy consultant: {' | '.join(meta)}]"]
    if result.get("seed_file"):
        lines.append(f"seed: {result['seed_file']}")
    if result.get("transcript_path"):
        lines.append(f"transcript: {result['transcript_path']}")
    lines.extend(["", result.get("response") or ""])
    return "\n".join(lines)


def read_prompt_arg(args: argparse.Namespace) -> str:
    if args.prompt_file:
        return Path(args.prompt_file).read_text(encoding="utf-8")
    if args.prompt == "-":
        return sys.stdin.read()
    return args.prompt or ""


def build_parser(description: str | None = None) -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=description)
    sub = parser.add_subparsers(dest="command", required=True)

    p_status = sub.add_parser("status", help="Check agy installation, authentication, quota, and tier models")
    p_status.add_argument("--json", action="store_true", help="Emit JSON output")
    p_status.add_argument("--refresh", action="store_true", help="Bypass cached status")

    p_consult = sub.add_parser("consult", help="Run a read-only agy consultant subagent query")
    p_consult.add_argument("--prompt", default="", help="Prompt text, or '-' to read from stdin")
    p_consult.add_argument("--prompt-file", default="", help="File containing prompt text")
    p_consult.add_argument("--tier", choices=CANONICAL_TIERS, default="standard", help="Canonical workload tier")
    p_consult.add_argument("--mode", choices=VALID_MODES, default="consult", help="Capability mode: consult (read-only) or image (Nano Banana)")
    p_consult.add_argument("--provider-group", choices=VALID_PROVIDER_GROUPS, default="gemini", help="Quota pool: gemini, third_party, or auto")
    p_consult.add_argument("--agent", default="Build+", help="Active OpenCode main agent name or domain slug")
    p_consult.add_argument("--default-agent", action="store_true", help="Use Antigravity default agent so built-in research/image-generator are available")
    p_consult.add_argument("--output-dir", default="", help="Optional target output directory for --mode image")
    p_consult.add_argument("--model", default="", help="Explicit agy model slug override")
    p_consult.add_argument("--effort", choices=("",) + VALID_EFFORTS, default="", help="Explicit reasoning effort override")
    p_consult.add_argument("--resume", default="", help="Existing agy conversation_id for follow-up turn")
    p_consult.add_argument("--cwd", default="", help="Workspace/worktree directory")
    p_consult.add_argument("--timeout", type=int, default=None, help="Print timeout in seconds (10-600)")
    p_consult.add_argument("--max-output-chars", type=int, default=None, help="Response truncation cap")
    p_consult.add_argument("--force", action="store_true", help="Proceed even when quota is below floor")
    p_consult.add_argument("--json", action="store_true", help="Emit JSON output")
    return parser
