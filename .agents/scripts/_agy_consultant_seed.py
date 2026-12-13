#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""OpenCode main-agent seed resolution and Turn-1 advisory envelope builder."""

from __future__ import annotations

import os
from pathlib import Path
import re

_AGENT_ALIASES: dict[str, str] = {
    "build+": "build-plus",
    "build": "build-plus",
    "general": "build-plus",
    "explore": "research",
    "3d modelling": "3d-modelling",
    "3d-modelling": "3d-modelling",
    "plan": "build-plus",
}

_FRONTMATTER_RE = re.compile(r"\A---\s*\n(.*?)\n---\s*\n?", re.DOTALL)


def default_agents_dir() -> Path:
    override = os.environ.get("AIDEVOPS_AGENTS_DIR", "").strip()
    if override:
        return Path(override).expanduser()
    return Path.home() / ".aidevops" / "agents"


def default_agy_plugin_dir() -> Path:
    config_root = Path(
        os.environ.get("ANTIGRAVITY_CONFIG_DIR") or (Path.home() / ".gemini" / "config")
    )
    return config_root / "plugins" / "aidevops"


def normalize_agent_slug(agent_name: str) -> str:
    raw = str(agent_name or "").strip().lower()
    if not raw:
        return "build-plus"
    if raw in _AGENT_ALIASES:
        return _AGENT_ALIASES[raw]
    slug = re.sub(r"[^a-z0-9]+", "-", raw).strip("-")
    return slug or "build-plus"


def _parse_frontmatter_scalars(text: str) -> dict[str, str]:
    match = _FRONTMATTER_RE.match(text)
    if not match:
        return {}
    scalars: dict[str, str] = {}
    for line in match.group(1).splitlines():
        if ":" not in line or line.startswith((" ", "\t", "-")):
            continue
        key, val = line.split(":", 1)
        scalars[key.strip()] = val.strip().strip('"').strip("'")
    return scalars


def _safe_child_path(root: Path, filename: str) -> Path | None:
    if not re.fullmatch(r"[a-z0-9][a-z0-9-]*\.md", filename):
        return None
    try:
        resolved_root = root.resolve()
        candidate = (resolved_root / filename).resolve()
        candidate.relative_to(resolved_root)
    except (OSError, ValueError):
        return None
    return candidate if candidate.is_file() else None


def _read_role_summary(seed_path: Path | None) -> str:
    if seed_path is None:
        return ""
    try:
        text = seed_path.read_text(encoding="utf-8")
    except OSError:
        return ""
    meta = _parse_frontmatter_scalars(text)
    if meta.get("description"):
        return meta["description"][:200]
    body = _FRONTMATTER_RE.sub("", text).lstrip()
    for line in body.splitlines():
        cleaned = line.strip().lstrip("#").strip()
        if cleaned and not cleaned.startswith("<!--"):
            return cleaned[:200]
    return ""


def _read_agy_main_agent(plugin_dir: Path, slug: str) -> str:
    plugin_agent_path = _safe_child_path(plugin_dir / "agents", f"aidevops-{slug}.md")
    if plugin_agent_path is None:
        return ""
    try:
        plugin_meta = _parse_frontmatter_scalars(plugin_agent_path.read_text(encoding="utf-8"))
    except OSError:
        return ""
    if plugin_meta.get("mainAgent", "").lower() != "true":
        return ""
    return plugin_meta.get("name") or f"aidevops-{slug}"


def resolve_agent_seed(
    agent_name: str,
    agents_dir: Path | None = None,
    plugin_dir: Path | None = None,
) -> dict[str, str]:
    """Resolve OpenCode main-agent name to canonical aidevops seed file & Antigravity mainAgent."""
    base_agents = agents_dir or default_agents_dir()
    base_plugin = plugin_dir or default_agy_plugin_dir()
    slug = normalize_agent_slug(agent_name)
    label = (agent_name or "Build+").strip() or "Build+"
    seed_path = _safe_child_path(base_agents, f"{slug}.md")
    return {
        "requested_agent": label,
        "slug": slug,
        "seed_file": str(seed_path) if seed_path else "",
        "role_summary": _read_role_summary(seed_path),
        "agy_agent": _read_agy_main_agent(base_plugin, slug),
    }


def build_image_prompt(prompt: str, cwd: str, output_dir: str = "", resume: str = "") -> str:
    """Wrap Turn-1 Nano Banana image-generation requests with strict output scoping."""
    clean_prompt = str(prompt or "").strip()
    if resume:
        return clean_prompt
    target_line = (
        f"- Output directory: {output_dir} (copy or save generated image files here without overwriting existing files)"
        if output_dir
        else "- Output directory: return the saved absolute image path(s) produced by image-generator"
    )
    return "\n".join([
        "[OpenCode Image Generation Subagent — Antigravity Nano Banana]",
        f"- Workspace: {cwd}",
        target_line,
        "- Contract: Use Antigravity's built-in `image-generator` (Nano Banana) subagent for this brief. "
        "Do NOT modify repository source code, git state, or unrelated files. Return the exact saved "
        "absolute file path(s) and a short summary of what was generated.",
        "",
        clean_prompt,
    ])


def build_consult_prompt(
    prompt: str,
    seed: dict[str, str],
    cwd: str,
    tier: str,
    resume: str = "",
) -> str:
    """Wrap Turn-1 prompts with compact domain seed alignment; keep resumed turns raw."""
    clean_prompt = str(prompt or "").strip()
    if resume:
        return clean_prompt
    lines = [
        "[OpenCode Consultant Subagent — Read-Only Advisory]",
        f"- Parent OpenCode agent: {seed['requested_agent']} (domain slug: {seed['slug']}, tier: {tier})",
    ]
    if seed["seed_file"]:
        lines.append(f"- Canonical domain seed guidance: {seed['seed_file']}")
    if seed["role_summary"]:
        lines.append(f"- Domain focus: {seed['role_summary']}")
    lines.extend([
        f"- Workspace: {cwd}",
        "- Contract: Stay strictly read-only (no file edits, git writes, or external mutations). "
        "Read the canonical domain seed guidance when domain rules apply. Use internal read-only "
        "subagents (e.g. research or domain specialists) only when genuinely helpful. Return a "
        "concise, structured answer (findings, trade-offs, recommendation, exact file paths).",
        "",
        clean_prompt,
    ])
    return "\n".join(lines)
