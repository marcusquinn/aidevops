#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Quota-aware, context-efficient Antigravity (agy) consultant helper.

Provides zero-token account/quota probing (`status`) and read-only-by-default
tiered consultation (`consult`) over the `agy` CLI so OpenCode remains the
central session master while selectively delegating advisory work to
Antigravity models with domain/main-agent seed alignment.
"""

from __future__ import annotations

import argparse
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import re
import shutil
import subprocess  # nosec B404 -- explicit argv list to resolved agy binary only, never a shell
import sys
import tempfile
import time
from typing import Any

CANONICAL_TIERS = ("simple", "standard", "thinking")
VALID_EFFORTS = ("low", "medium", "high", "xhigh", "max")
SAFE_ID_RE = re.compile(r"^[A-Za-z0-9_-]{1,128}$")
MODEL_LINE_RE = re.compile(r"^([a-z0-9][a-z0-9._-]{2,80})\s+(.+?)\s*$")
ANSI_RE = re.compile(r"\x1b\[[0-9;?]*[ -/]*[@-~]")
SPINNER_RE = re.compile(r"^[\r\s⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏]+")

DEFAULT_CACHE_TTL = 300
DEFAULT_MIN_QUOTA = 0.10
DEFAULT_STANDARD_QUOTA = 0.25
DEFAULT_TIMEOUT_SECONDS = 180
DEFAULT_MAX_OUTPUT_CHARS = 12_000
MAX_PROMPT_CHARS = 32_000

_TIER_PREFERENCES: dict[str, tuple[str, ...]] = {
    "simple": (
        "gemini-4-hydrogen-medium",
        "gemini-4-hydrogen-low",
        "gemini-4-carbon-low",
        "gemini-3.8-flash-low",
        "gemini-3-flash-low",
    ),
    "standard": (
        "gemini-4-carbon-high",
        "gemini-4-carbon-medium",
        "gemini-4-neon-medium",
        "gemini-4-hydrogen-high",
        "gemini-pro-orchestrator",
    ),
    "thinking": (
        "gemini-4-neon-xhigh",
        "gemini-4-neon-high",
        "gemini-pro-orchestrator-neon",
        "gemini-4-carbon-high",
    ),
}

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


def _env_float(name: str, default: float) -> float:
    raw = os.environ.get(name, "").strip()
    if not raw:
        return default
    try:
        value = float(raw)
    except ValueError:
        return default
    return max(0.0, min(1.0, value))


def _env_int(name: str, default: int, minimum: int, maximum: int) -> int:
    raw = os.environ.get(name, "").strip()
    if not raw:
        return default
    try:
        value = int(raw)
    except ValueError:
        return default
    return max(minimum, min(maximum, value))


def default_cache_path() -> Path:
    override = os.environ.get("AIDEVOPS_AGY_STATUS_CACHE", "").strip()
    if override:
        return Path(override).expanduser()
    tmp_root = Path(
        os.environ.get("AIDEVOPS_TEMP_DIR")
        or (Path.home() / ".aidevops" / ".agent-workspace" / "tmp")
    )
    return tmp_root / "agy-consultant-status.json"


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


def default_cli_data_dir() -> Path:
    override = os.environ.get("ANTIGRAVITY_CLI_DATA_DIR", "").strip()
    if override:
        return Path(override).expanduser()
    return Path.home() / ".gemini" / "antigravity-cli"


def _atomic_write_json(path: Path, payload: dict[str, Any]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    fd, tmp_name = tempfile.mkstemp(prefix=f".{path.name}.", dir=str(path.parent))
    tmp_path = Path(tmp_name)
    try:
        os.chmod(tmp_path, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            json.dump(payload, handle, indent=2, sort_keys=True)
            handle.write("\n")
        os.replace(tmp_path, path)
    except OSError:
        tmp_path.unlink(missing_ok=True)
        raise


def _read_cache(cache_path: Path, ttl_seconds: int) -> dict[str, Any] | None:
    if ttl_seconds <= 0 or not cache_path.is_file():
        return None
    try:
        data = json.loads(cache_path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None
    if not isinstance(data, dict):
        return None
    checked_at = data.get("checked_at_epoch")
    if not isinstance(checked_at, (int, float)):
        return None
    if time.time() - float(checked_at) > ttl_seconds:
        return None
    return data


def _invalidate_cache(cache_path: Path) -> None:
    try:
        cache_path.unlink(missing_ok=True)
    except OSError:
        pass


def _find_agy_bin(explicit: str = "") -> str | None:
    candidate = explicit or os.environ.get("AIDEVOPS_AGY_BIN", "").strip() or "agy"
    resolved = shutil.which(candidate)
    if resolved:
        return resolved
    path_candidate = Path(candidate).expanduser()
    if path_candidate.is_file() and os.access(path_candidate, os.X_OK):
        return str(path_candidate)
    return None


def _run_agy(
    argv: list[str],
    *,
    cwd: str | None = None,
    timeout: int = 30,
    env: dict[str, str] | None = None,
) -> subprocess.CompletedProcess[str]:
    run_env = dict(os.environ if env is None else env)
    # Prevent a read-only consultant from inheriting OpenCode session-bus identity.
    run_env.pop("AIDEVOPS_OPENCODE_SESSION_ID", None)
    run_env.pop("OPENCODE_SESSION_ID", None)
    # nosemgrep: python.lang.security.audit.dangerous-subprocess-use-audit.dangerous-subprocess-use-audit,python.django.security.injection.command.subprocess-injection.subprocess-injection
    return subprocess.run(  # nosec B603 nosemgrep -- argv is explicit list invoking resolved agy binary, shell=False.
        argv,
        cwd=cwd,
        env=run_env,
        capture_output=True,
        text=True,
        timeout=timeout,
        check=False,
    )


def _extract_json_object(raw: str) -> dict[str, Any] | None:
    text = ANSI_RE.sub("", raw or "").strip()
    if not text:
        return None
    try:
        parsed = json.loads(text)
        return parsed if isinstance(parsed, dict) else None
    except ValueError:
        pass
    # Some CLI builds emit status lines before the trailing JSON payload.
    for line in reversed(text.splitlines()):
        stripped = line.strip()
        if not stripped.startswith("{"):
            continue
        try:
            parsed = json.loads(stripped)
            if isinstance(parsed, dict):
                return parsed
        except ValueError:
            continue
    return None


def parse_usage_payload(payload: dict[str, Any]) -> dict[str, dict[str, Any]]:
    """Extract normalized 5h/weekly quota buckets per model group from `agy usage --json`."""
    groups_raw = (payload.get("command") or {}).get("data", {}).get("groups", [])
    groups: dict[str, dict[str, Any]] = {}
    if not isinstance(groups_raw, list):
        return groups
    for group in groups_raw:
        if not isinstance(group, dict):
            continue
        name = str(group.get("name") or "").strip()
        key = "gemini" if "gemini" in name.lower() else "third_party"
        buckets: dict[str, dict[str, Any]] = {}
        min_remaining: float | None = None
        for bucket in group.get("buckets") or []:
            if not isinstance(bucket, dict):
                continue
            window = str(bucket.get("window") or bucket.get("id") or "").strip()
            fraction = bucket.get("remaining_fraction")
            if isinstance(fraction, (int, float)):
                clamped = max(0.0, min(1.0, float(fraction)))
                buckets[window] = {
                    "id": str(bucket.get("id") or ""),
                    "remaining_fraction": round(clamped, 4),
                    "remaining_pct": round(clamped * 100, 1),
                    "reset_time": str(bucket.get("reset_time") or ""),
                }
                min_remaining = clamped if min_remaining is None else min(min_remaining, clamped)
        groups[key] = {
            "name": name,
            "buckets": buckets,
            "min_remaining_fraction": round(min_remaining, 4) if min_remaining is not None else None,
        }
    return groups


def parse_models_output(raw: str) -> list[dict[str, str]]:
    """Parse `agy models` stdout into [{id, label}] entries, stripping spinner/ANSI noise."""
    cleaned = ANSI_RE.sub("", raw or "")
    models: list[dict[str, str]] = []
    seen: set[str] = set()
    for chunk in cleaned.replace("\r", "\n").splitlines():
        line = SPINNER_RE.sub("", chunk).strip()
        if not line or line.lower().startswith("fetching available models"):
            continue
        match = MODEL_LINE_RE.match(line)
        if not match:
            continue
        model_id, label = match.group(1), match.group(2).strip()
        if model_id in seen:
            continue
        seen.add(model_id)
        models.append({"id": model_id, "label": label})
    return models


def _heuristic_tier_model(tier: str, ids: list[str]) -> str:
    gemini_ids = [item for item in ids if item.startswith("gemini-")]
    pool = gemini_ids or ids
    if not pool:
        return ""
    if tier == "simple":
        patterns = ("hydrogen", "flash", "-low")
    elif tier == "standard":
        patterns = ("carbon", "-medium", "orchestrator")
    else:
        patterns = ("neon-xhigh", "neon-high", "neon", "-xhigh", "-high")
    for token in patterns:
        for model_id in pool:
            if token in model_id:
                return model_id
    return pool[0]


def resolve_tier_models(models: list[dict[str, str]]) -> dict[str, str]:
    """Map canonical aidevops tiers (simple/standard/thinking) to live `agy` model slugs."""
    ids = [entry["id"] for entry in models if entry.get("id")]
    id_set = set(ids)
    resolved: dict[str, str] = {}
    for tier in CANONICAL_TIERS:
        env_override = os.environ.get(f"AIDEVOPS_AGY_MODEL_{tier.upper()}", "").strip()
        if env_override and (not id_set or env_override in id_set):
            resolved[tier] = env_override
            continue
        picked = next((cand for cand in _TIER_PREFERENCES[tier] if cand in id_set), "")
        resolved[tier] = picked or _heuristic_tier_model(tier, ids)
    return resolved


def compute_recommended_max_tier(
    min_remaining: float | None,
    *,
    min_quota: float,
    standard_quota: float,
) -> tuple[bool, str, str]:
    """Return `(budget_ok, recommended_max_tier, reason)` from remaining quota fraction."""
    if min_remaining is None:
        return True, "standard", "quota bucket unavailable; defaulting to standard ceiling"
    if min_remaining < min_quota:
        return (
            False,
            "none",
            f"remaining quota {min_remaining * 100:.1f}% is below minimum floor {min_quota * 100:.0f}%",
        )
    if min_remaining < standard_quota:
        return (
            True,
            "standard",
            f"remaining quota {min_remaining * 100:.1f}% is below {standard_quota * 100:.0f}%; capping recommendation to standard",
        )
    return True, "thinking", "healthy quota"


def probe_status(
    *,
    refresh: bool = False,
    agy_bin: str = "",
    cache_path: Path | None = None,
    ttl_seconds: int | None = None,
) -> dict[str, Any]:
    """Return cached or freshly probed availability, quota, and live tier->model mapping."""
    resolved_cache = cache_path or default_cache_path()
    ttl = DEFAULT_CACHE_TTL if ttl_seconds is None else ttl_seconds
    if not refresh:
        cached = _read_cache(resolved_cache, ttl)
        if cached is not None:
            return {**cached, "cached": True}

    min_quota = _env_float("AIDEVOPS_AGY_MIN_QUOTA", DEFAULT_MIN_QUOTA)
    standard_quota = max(min_quota, _env_float("AIDEVOPS_AGY_STANDARD_QUOTA", DEFAULT_STANDARD_QUOTA))
    now_epoch = int(time.time())
    checked_iso = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")

    binary = _find_agy_bin(agy_bin)
    if not binary:
        return {
            "available": False,
            "installed": False,
            "authenticated": False,
            "reason": "agy binary not found on PATH",
            "recommended_max_tier": "none",
            "tier_models": {tier: "" for tier in CANONICAL_TIERS},
            "groups": {},
            "models": [],
            "checked_at": checked_iso,
            "checked_at_epoch": now_epoch,
            "cached": False,
        }

    try:
        usage_proc = _run_agy([binary, "usage", "--json"], timeout=20)
    except (OSError, subprocess.TimeoutExpired) as exc:
        return {
            "available": False,
            "installed": True,
            "authenticated": False,
            "agy_bin": binary,
            "reason": f"agy usage probe failed: {exc}",
            "recommended_max_tier": "none",
            "tier_models": {tier: "" for tier in CANONICAL_TIERS},
            "groups": {},
            "models": [],
            "checked_at": checked_iso,
            "checked_at_epoch": now_epoch,
            "cached": False,
        }

    usage_json = _extract_json_object(usage_proc.stdout)
    authenticated = usage_proc.returncode == 0 and bool(usage_json) and usage_json.get("status") == "SUCCESS"
    if not authenticated:
        detail = (usage_proc.stderr or usage_proc.stdout or "").strip()[:240]
        return {
            "available": False,
            "installed": True,
            "authenticated": False,
            "agy_bin": binary,
            "reason": f"agy account not authenticated or usage failed: {detail or f'exit {usage_proc.returncode}'}",
            "recommended_max_tier": "none",
            "tier_models": {tier: "" for tier in CANONICAL_TIERS},
            "groups": {},
            "models": [],
            "checked_at": checked_iso,
            "checked_at_epoch": now_epoch,
            "cached": False,
        }

    groups = parse_usage_payload(usage_json)
    models: list[dict[str, str]] = []
    try:
        models_proc = _run_agy([binary, "models"], timeout=20)
        if models_proc.returncode == 0:
            models = parse_models_output(models_proc.stdout)
    except (OSError, subprocess.TimeoutExpired):
        models = []

    tier_models = resolve_tier_models(models)
    gemini_min = (groups.get("gemini") or {}).get("min_remaining_fraction")
    budget_ok, max_tier, budget_reason = compute_recommended_max_tier(
        gemini_min,
        min_quota=min_quota,
        standard_quota=standard_quota,
    )

    status = {
        "available": budget_ok,
        "installed": True,
        "authenticated": True,
        "agy_bin": binary,
        "reason": budget_reason,
        "recommended_max_tier": max_tier,
        "min_quota_floor": min_quota,
        "standard_quota_threshold": standard_quota,
        "groups": groups,
        "tier_models": tier_models,
        "models": models,
        "checked_at": checked_iso,
        "checked_at_epoch": now_epoch,
        "cached": False,
    }
    try:
        _atomic_write_json(resolved_cache, status)
    except OSError:
        pass
    return status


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


def resolve_agent_seed(
    agent_name: str,
    *,
    agents_dir: Path | None = None,
    plugin_dir: Path | None = None,
) -> dict[str, str]:
    """Resolve OpenCode main-agent name to canonical aidevops seed file & Antigravity mainAgent."""
    base_agents = agents_dir or default_agents_dir()
    base_plugin = plugin_dir or default_agy_plugin_dir()
    slug = normalize_agent_slug(agent_name)
    label = (agent_name or "Build+").strip() or "Build+"

    seed_path = _safe_child_path(base_agents, f"{slug}.md")
    role_summary = ""
    if seed_path is not None:
        try:
            text = seed_path.read_text(encoding="utf-8")
            meta = _parse_frontmatter_scalars(text)
            role_summary = meta.get("description", "")
            if not role_summary:
                body = _FRONTMATTER_RE.sub("", text).lstrip()
                for line in body.splitlines():
                    cleaned = line.strip().lstrip("#").strip()
                    if cleaned and not cleaned.startswith("<!--"):
                        role_summary = cleaned
                        break
        except OSError:
            role_summary = ""

    agy_agent = ""
    plugin_agent_path = _safe_child_path(base_plugin / "agents", f"aidevops-{slug}.md")
    if plugin_agent_path is not None:
        try:
            plugin_meta = _parse_frontmatter_scalars(plugin_agent_path.read_text(encoding="utf-8"))
            if plugin_meta.get("mainAgent", "").lower() == "true":
                agy_agent = plugin_meta.get("name") or f"aidevops-{slug}"
        except OSError:
            agy_agent = ""

    return {
        "requested_agent": label,
        "slug": slug,
        "seed_file": str(seed_path) if seed_path else "",
        "role_summary": role_summary[:200],
        "agy_agent": agy_agent,
    }


def build_consult_prompt(
    prompt: str,
    seed: dict[str, str],
    *,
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


def _quota_group_for_model(model: str) -> str:
    lower = (model or "").lower()
    if lower.startswith(("claude-", "gpt-")):
        return "third_party"
    return "gemini"


def _select_model(
    status: dict[str, Any],
    *,
    tier: str,
    explicit_model: str,
) -> tuple[str, str]:
    if explicit_model:
        return explicit_model, tier
    tier_models = status.get("tier_models") or {}
    effective_tier = tier
    max_tier = str(status.get("recommended_max_tier") or "thinking")
    if effective_tier == "thinking" and max_tier == "standard":
        effective_tier = "standard"
    model = str(tier_models.get(effective_tier) or "")
    if not model:
        model = next((str(v) for v in tier_models.values() if v), "")
    return model, effective_tier


def _transcript_path_for(conversation_id: str, cli_data_dir: Path | None = None) -> str:
    if not conversation_id or not SAFE_ID_RE.fullmatch(conversation_id):
        return ""
    base = cli_data_dir or default_cli_data_dir()
    candidate = base / "brain" / conversation_id / ".system_generated" / "logs" / "transcript.jsonl"
    return str(candidate) if candidate.is_file() else ""


def _truncate_response(text: str, max_chars: int, transcript_path: str) -> tuple[str, bool]:
    cleaned = (text or "").strip()
    if max_chars <= 0 or len(cleaned) <= max_chars:
        return cleaned, False
    suffix = f"\n\n[Truncated to {max_chars} chars for context efficiency."
    if transcript_path:
        suffix += f" Full transcript: {transcript_path}"
    suffix += "]"
    keep = max(0, max_chars - len(suffix))
    return cleaned[:keep].rstrip() + suffix, True


def _validate_consult_inputs(prompt: str, tier: str, effort: str, resume: str) -> tuple[str, str | None]:
    clean_prompt = str(prompt or "").strip()
    if not clean_prompt:
        return "", "prompt is required"
    if len(clean_prompt) > MAX_PROMPT_CHARS:
        return "", f"prompt exceeds {MAX_PROMPT_CHARS} chars; pass file paths instead"
    if tier not in CANONICAL_TIERS:
        return "", f"invalid tier '{tier}'; expected one of {', '.join(CANONICAL_TIERS)}"
    if effort and effort not in VALID_EFFORTS:
        return "", f"invalid effort '{effort}'; expected one of {', '.join(VALID_EFFORTS)}"
    if resume and not SAFE_ID_RE.fullmatch(resume):
        return "", "invalid resume conversation_id"
    return clean_prompt, None


def _check_consult_quota(
    status: dict[str, Any],
    selected_model: str,
    force: bool,
) -> tuple[str, float | None, dict[str, Any] | None]:
    group_key = _quota_group_for_model(selected_model)
    group_info = (status.get("groups") or {}).get(group_key) or {}
    min_remaining = group_info.get("min_remaining_fraction")
    min_quota = float(status.get("min_quota_floor") or DEFAULT_MIN_QUOTA)
    if not force and isinstance(min_remaining, (int, float)) and min_remaining < min_quota:
        return group_key, min_remaining, {
            "ok": False,
            "error": (
                f"agy {group_key} quota too low ({min_remaining * 100:.1f}% remaining, "
                f"floor {min_quota * 100:.0f}%); pass force=true to override"
            ),
            "quota_remaining_fraction": min_remaining,
            "group": group_key,
        }
    return group_key, min_remaining, None


def _resolve_consult_limits(timeout_seconds: int | None, max_output_chars: int | None) -> tuple[int, int]:
    timeout = (
        _env_int("AIDEVOPS_AGY_TIMEOUT", DEFAULT_TIMEOUT_SECONDS, 10, 600)
        if timeout_seconds is None
        else max(10, min(600, int(timeout_seconds)))
    )
    max_chars = (
        _env_int("AIDEVOPS_AGY_MAX_OUTPUT_CHARS", DEFAULT_MAX_OUTPUT_CHARS, 500, 100_000)
        if max_output_chars is None
        else max(500, min(100_000, int(max_output_chars)))
    )
    return timeout, max_chars


def _build_consult_argv(
    agy_bin: str,
    *,
    final_prompt: str,
    timeout: int,
    selected_model: str,
    effort: str,
    agy_agent: str,
    resume: str,
) -> list[str]:
    argv = [
        agy_bin,
        "--mode",
        "plan",
        "--output-format",
        "json",
        "--print-timeout",
        f"{timeout}s",
    ]
    if selected_model:
        argv.extend(["--model", selected_model])
    if effort:
        argv.extend(["--effort", effort])
    if agy_agent and not resume:
        argv.extend(["--agent", agy_agent])
    if resume:
        argv.extend(["--resume", resume])
    argv.append(f"--print={final_prompt}")
    return argv


def _format_consult_error(
    proc: subprocess.CompletedProcess[str],
    parsed: dict[str, Any] | None,
    *,
    resolved_cache: Path,
    selected_model: str,
    effective_tier: str,
) -> dict[str, Any]:
    err_text = (
        (parsed or {}).get("error")
        or (parsed or {}).get("response")
        or proc.stderr
        or proc.stdout
        or f"agy exited {proc.returncode}"
    )
    err_clean = ANSI_RE.sub("", str(err_text)).strip()[:600]
    if any(token in err_clean.lower() for token in ("quota", "limit", "429", "auth", "login", "token")):
        _invalidate_cache(resolved_cache)
    return {
        "ok": False,
        "error": err_clean,
        "exit_code": proc.returncode,
        "model": selected_model,
        "tier": effective_tier,
    }


def consult(
    *,
    prompt: str,
    tier: str = "standard",
    agent: str = "Build+",
    model: str = "",
    effort: str = "",
    resume: str = "",
    cwd: str = "",
    timeout_seconds: int | None = None,
    max_output_chars: int | None = None,
    force: bool = False,
    agy_bin: str = "",
    cache_path: Path | None = None,
    agents_dir: Path | None = None,
    plugin_dir: Path | None = None,
    cli_data_dir: Path | None = None,
) -> dict[str, Any]:
    """Run a bounded read-only `agy` consultant invocation with quota & seed alignment."""
    clean_prompt, validation_error = _validate_consult_inputs(prompt, tier, effort, resume)
    if validation_error:
        return {"ok": False, "error": validation_error}

    resolved_cache = cache_path or default_cache_path()
    status = probe_status(agy_bin=agy_bin, cache_path=resolved_cache)
    if not status.get("installed") or not status.get("authenticated"):
        return {
            "ok": False,
            "error": status.get("reason") or "agy is unavailable",
            "status": status,
        }

    selected_model, effective_tier = _select_model(status, tier=tier, explicit_model=model.strip())
    group_key, min_remaining, quota_error = _check_consult_quota(status, selected_model, force)
    if quota_error:
        return quota_error

    workdir = str(Path(cwd).expanduser().resolve()) if cwd else os.getcwd()
    if not os.path.isdir(workdir):
        return {"ok": False, "error": f"workdir does not exist: {workdir}"}

    seed = resolve_agent_seed(agent, agents_dir=agents_dir, plugin_dir=plugin_dir)
    final_prompt = build_consult_prompt(clean_prompt, seed, cwd=workdir, tier=effective_tier, resume=resume)
    timeout, max_chars = _resolve_consult_limits(timeout_seconds, max_output_chars)
    argv = _build_consult_argv(
        str(status["agy_bin"]),
        final_prompt=final_prompt,
        timeout=timeout,
        selected_model=selected_model,
        effort=effort,
        agy_agent=seed["agy_agent"],
        resume=resume,
    )

    try:
        proc = _run_agy(argv, cwd=workdir, timeout=timeout + 15)
    except subprocess.TimeoutExpired:
        return {"ok": False, "error": f"agy consultation timed out after {timeout}s"}
    except OSError as exc:
        return {"ok": False, "error": f"failed to invoke agy: {exc}"}

    parsed = _extract_json_object(proc.stdout)
    if proc.returncode != 0 or not parsed or parsed.get("status") != "SUCCESS":
        return _format_consult_error(
            proc,
            parsed,
            resolved_cache=resolved_cache,
            selected_model=selected_model,
            effective_tier=effective_tier,
        )

    conversation_id = str(parsed.get("conversation_id") or resume or "")
    transcript_path = _transcript_path_for(conversation_id, cli_data_dir=cli_data_dir)
    response_text, truncated = _truncate_response(str(parsed.get("response") or ""), max_chars, transcript_path)

    return {
        "ok": True,
        "conversation_id": conversation_id,
        "model": selected_model,
        "requested_tier": tier,
        "effective_tier": effective_tier,
        "effort": effort,
        "agent": seed["requested_agent"],
        "domain_slug": seed["slug"],
        "agy_agent": seed["agy_agent"],
        "seed_file": seed["seed_file"],
        "resumed": bool(resume),
        "duration_seconds": parsed.get("duration_seconds"),
        "num_turns": parsed.get("num_turns"),
        "usage": parsed.get("usage") or {},
        "quota_group": group_key,
        "quota_remaining_fraction": min_remaining,
        "transcript_path": transcript_path,
        "truncated": truncated,
        "response": response_text,
    }


def _format_status_text(status: dict[str, Any]) -> str:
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
        f"tiers: {tier_str}",
    ]
    if status.get("reason") and status["reason"] != "healthy quota":
        lines.append(f"note: {status['reason']}")
    return "\n".join(lines)


def _format_consult_text(result: dict[str, Any]) -> str:
    if not result.get("ok"):
        return f"agy consultation failed: {result.get('error')}"
    usage = result.get("usage") or {}
    meta = [
        f"model={result.get('model') or 'default'}",
        f"tier={result.get('effective_tier')}",
        f"agent={result.get('agent')}",
        f"conv={result.get('conversation_id')}",
    ]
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
    lines.append("")
    lines.append(result.get("response") or "")
    return "\n".join(lines)


def _read_prompt_arg(args: argparse.Namespace) -> str:
    if args.prompt_file:
        return Path(args.prompt_file).read_text(encoding="utf-8")
    if args.prompt == "-":
        return sys.stdin.read()
    return args.prompt or ""


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)

    p_status = sub.add_parser("status", help="Check agy installation, authentication, quota, and tier models")
    p_status.add_argument("--json", action="store_true", help="Emit JSON output")
    p_status.add_argument("--refresh", action="store_true", help="Bypass cached status")

    p_consult = sub.add_parser("consult", help="Run a read-only agy consultant subagent query")
    p_consult.add_argument("--prompt", default="", help="Prompt text, or '-' to read from stdin")
    p_consult.add_argument("--prompt-file", default="", help="File containing prompt text")
    p_consult.add_argument("--tier", choices=CANONICAL_TIERS, default="standard", help="Canonical workload tier")
    p_consult.add_argument("--agent", default="Build+", help="Active OpenCode main agent name or domain slug")
    p_consult.add_argument("--model", default="", help="Explicit agy model slug override")
    p_consult.add_argument("--effort", choices=("",) + VALID_EFFORTS, default="", help="Explicit reasoning effort override")
    p_consult.add_argument("--resume", default="", help="Existing agy conversation_id for follow-up turn")
    p_consult.add_argument("--cwd", default="", help="Workspace/worktree directory")
    p_consult.add_argument("--timeout", type=int, default=None, help="Print timeout in seconds (10-600)")
    p_consult.add_argument("--max-output-chars", type=int, default=None, help="Response truncation cap")
    p_consult.add_argument("--force", action="store_true", help="Proceed even when quota is below floor")
    p_consult.add_argument("--json", action="store_true", help="Emit JSON output")
    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    if args.command == "status":
        result = probe_status(refresh=args.refresh)
        if args.json:
            print(json.dumps(result, indent=2))
        else:
            print(_format_status_text(result))
        return 0 if result.get("available") else 1

    prompt_text = _read_prompt_arg(args)
    result = consult(
        prompt=prompt_text,
        tier=args.tier,
        agent=args.agent,
        model=args.model,
        effort=args.effort,
        resume=args.resume,
        cwd=args.cwd,
        timeout_seconds=args.timeout,
        max_output_chars=args.max_output_chars,
        force=args.force,
    )
    if args.json:
        print(json.dumps(result, indent=2))
    else:
        print(_format_consult_text(result))
    return 0 if result.get("ok") else 1


if __name__ == "__main__":
    raise SystemExit(main())
