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

from dataclasses import dataclass
import json
import os
from pathlib import Path
import subprocess  # nosec B404 -- TimeoutExpired class only; execution is delegated to _agy_consultant_io.run_agy
from typing import Any

from _agy_consultant_format import (
    build_parser,
    format_consult_text,
    format_status_text,
    read_prompt_arg,
)
import _agy_consultant_io as _io
from _agy_consultant_io import (
    ANSI_RE,
    CANONICAL_TIERS,
    DEFAULT_MIN_QUOTA,
    SAFE_ID_RE,
    VALID_EFFORTS,
    VALID_MODES,
    VALID_PROVIDER_GROUPS,
    default_cache_path,
    default_cli_data_dir,
    env_int,
    extract_json_object,
    invalidate_cache,
)
from _agy_consultant_probe import (
    compute_recommended_max_tier,
    parse_models_output,
    parse_usage_payload,
    probe_status,
    resolve_group_tier_models,
    resolve_tier_models,
)
from _agy_consultant_routing import select_model
from _agy_consultant_seed import (
    build_consult_prompt,
    build_image_prompt,
    normalize_agent_slug,
    resolve_agent_seed,
)

DEFAULT_TIMEOUT_SECONDS = 180
DEFAULT_MAX_OUTPUT_CHARS = 12_000
MAX_PROMPT_CHARS = 32_000

__all__ = [
    "CANONICAL_TIERS",
    "ConsultEnv",
    "ConsultRequest",
    "VALID_EFFORTS",
    "build_consult_prompt",
    "compute_recommended_max_tier",
    "consult",
    "main",
    "normalize_agent_slug",
    "parse_models_output",
    "parse_usage_payload",
    "probe_status",
    "resolve_agent_seed",
    "resolve_group_tier_models",
    "resolve_tier_models",
]


@dataclass(frozen=True)
class ConsultRequest:
    prompt: str
    tier: str = "standard"
    agent: str = "Build+"
    model: str = ""
    effort: str = ""
    resume: str = ""
    cwd: str = ""
    timeout_seconds: int | None = None
    max_output_chars: int | None = None
    force: bool = False
    mode: str = "consult"
    provider_group: str = "gemini"
    default_agent: bool = False
    output_dir: str = ""


@dataclass(frozen=True)
class ConsultEnv:
    agy_bin: str = ""
    cache_path: Path | None = None
    agents_dir: Path | None = None
    plugin_dir: Path | None = None
    cli_data_dir: Path | None = None


def _quota_group_for_model(model: str) -> str:
    lower = (model or "").lower()
    return "third_party" if lower.startswith(("claude-", "gpt-")) else "gemini"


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
    ptr = f" Full transcript: {transcript_path}" if transcript_path else ""
    suffix = f"\n\n[Truncated to {max_chars} chars for context efficiency.{ptr}]"
    return cleaned[: max(0, max_chars - len(suffix))].rstrip() + suffix, True


def _validate_request(req: ConsultRequest) -> tuple[str, str | None]:
    clean_prompt = str(req.prompt or "").strip()
    checks = (
        (not clean_prompt, "prompt is required"),
        (len(clean_prompt) > MAX_PROMPT_CHARS, f"prompt exceeds {MAX_PROMPT_CHARS} chars; pass file paths instead"),
        (req.tier not in CANONICAL_TIERS, f"invalid tier '{req.tier}'; expected one of {', '.join(CANONICAL_TIERS)}"),
        (req.mode not in VALID_MODES, f"invalid mode '{req.mode}'; expected one of {', '.join(VALID_MODES)}"),
        (req.provider_group not in VALID_PROVIDER_GROUPS, f"invalid provider_group '{req.provider_group}'; expected one of {', '.join(VALID_PROVIDER_GROUPS)}"),
        (bool(req.effort) and req.effort not in VALID_EFFORTS, f"invalid effort '{req.effort}'; expected one of {', '.join(VALID_EFFORTS)}"),
        (bool(req.resume) and not SAFE_ID_RE.fullmatch(req.resume), "invalid resume conversation_id"),
        ("\x00" in str(req.output_dir or ""), "invalid output_dir"),
    )
    error = next((msg for failed, msg in checks if failed), None)
    return ("" if error else clean_prompt), error


def _check_consult_quota(
    status: dict[str, Any],
    selected_model: str,
    force: bool,
) -> tuple[str, float | None, dict[str, Any] | None]:
    group_key = _quota_group_for_model(selected_model)
    min_remaining = ((status.get("groups") or {}).get(group_key) or {}).get("min_remaining_fraction")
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


def _resolve_consult_limits(req: ConsultRequest) -> tuple[int, int]:
    timeout = (
        env_int("AIDEVOPS_AGY_TIMEOUT", DEFAULT_TIMEOUT_SECONDS, 10, 600)
        if req.timeout_seconds is None
        else max(10, min(600, int(req.timeout_seconds)))
    )
    max_chars = (
        env_int("AIDEVOPS_AGY_MAX_OUTPUT_CHARS", DEFAULT_MAX_OUTPUT_CHARS, 500, 100_000)
        if req.max_output_chars is None
        else max(500, min(100_000, int(req.max_output_chars)))
    )
    return timeout, max_chars


def _build_consult_argv(
    agy_bin: str,
    final_prompt: str,
    timeout: int,
    flags: dict[str, str],
) -> list[str]:
    agy_mode = flags.get("agy_mode") or "plan"
    argv = [agy_bin, "--mode", agy_mode, "--output-format", "json", "--print-timeout", f"{timeout}s"]
    for opt, key in (("--model", "model"), ("--effort", "effort"), ("--agent", "agy_agent"), ("--resume", "resume")):
        val = flags.get(key) or ""
        if val:
            argv.extend([opt, val])
    argv.append(f"--print={final_prompt}")
    return argv


def _format_consult_error(
    proc: subprocess.CompletedProcess[str],
    parsed: dict[str, Any] | None,
    resolved_cache: Path,
    meta: tuple[str, str],
) -> dict[str, Any]:
    candidates = ((parsed or {}).get("error"), (parsed or {}).get("response"), proc.stderr, proc.stdout)
    err_text = next((str(item) for item in candidates if item), f"agy exited {proc.returncode}")
    err_clean = ANSI_RE.sub("", err_text).strip()[:600]
    if any(token in err_clean.lower() for token in ("quota", "limit", "429", "auth", "login", "token")):
        invalidate_cache(resolved_cache)
    return {"ok": False, "error": err_clean, "exit_code": proc.returncode, "model": meta[0], "tier": meta[1]}


def _prepare_consult(
    req: ConsultRequest,
    env: ConsultEnv,
) -> tuple[dict[str, Any] | None, dict[str, Any] | None]:
    clean_prompt, validation_error = _validate_request(req)
    if validation_error:
        return None, {"ok": False, "error": validation_error}
    resolved_cache = env.cache_path or default_cache_path()
    status = probe_status(agy_bin=env.agy_bin, cache_path=resolved_cache)
    if not status.get("installed") or not status.get("authenticated"):
        return None, {"ok": False, "error": status.get("reason") or "agy is unavailable", "status": status}
    selected_model, effective_tier = select_model(
        status, req.tier, req.model.strip(), provider_group=req.provider_group, mode=req.mode,
    )
    group_key, min_remaining, quota_error = _check_consult_quota(status, selected_model, req.force)
    if quota_error:
        return None, quota_error
    workdir = str(Path(req.cwd).expanduser().resolve()) if req.cwd else os.getcwd()
    if not os.path.isdir(workdir):
        return None, {"ok": False, "error": f"workdir does not exist: {workdir}"}
    return {
        "clean_prompt": clean_prompt,
        "resolved_cache": resolved_cache,
        "agy_bin": str(status["agy_bin"]),
        "selected_model": selected_model,
        "effective_tier": effective_tier,
        "group_key": group_key,
        "min_remaining": min_remaining,
        "workdir": workdir,
    }, None


def consult(request: ConsultRequest, env: ConsultEnv | None = None) -> dict[str, Any]:
    """Run a bounded read-only `agy` consultant invocation with quota & seed alignment."""
    runtime = env or ConsultEnv()
    plan, err = _prepare_consult(request, runtime)
    if err is not None or plan is None:
        return err or {"ok": False, "error": "consultation preparation failed"}

    seed = resolve_agent_seed(request.agent, agents_dir=runtime.agents_dir, plugin_dir=runtime.plugin_dir)
    resolved_output_dir = str(Path(request.output_dir).expanduser().resolve()) if request.output_dir.strip() else ""
    final_prompt = (
        build_image_prompt(plan["clean_prompt"], plan["workdir"], resolved_output_dir, request.resume)
        if request.mode == "image"
        else build_consult_prompt(plan["clean_prompt"], seed, plan["workdir"], plan["effective_tier"], request.resume)
    )
    timeout, max_chars = _resolve_consult_limits(request)
    use_default = bool(request.resume or request.default_agent or request.mode == "image")
    effective_agy_agent = "" if use_default else seed["agy_agent"]
    argv = _build_consult_argv(
        plan["agy_bin"],
        final_prompt,
        timeout,
        {
            "agy_mode": "accept-edits" if request.mode == "image" else "plan",
            "model": plan["selected_model"],
            "effort": request.effort,
            "agy_agent": effective_agy_agent,
            "resume": request.resume,
        },
    )
    try:
        proc = _io.run_agy(argv, cwd=plan["workdir"], timeout=timeout + 15)
    except (subprocess.TimeoutExpired, OSError) as exc:
        msg = f"agy consultation timed out after {timeout}s" if isinstance(exc, subprocess.TimeoutExpired) else f"failed to invoke agy: {exc}"
        return {"ok": False, "error": msg}

    parsed = extract_json_object(proc.stdout)
    if proc.returncode != 0 or not parsed or parsed.get("status") != "SUCCESS":
        return _format_consult_error(
            proc, parsed, plan["resolved_cache"], (plan["selected_model"], plan["effective_tier"]),
        )

    conversation_id = str(parsed.get("conversation_id") or request.resume or "")
    transcript_path = _transcript_path_for(conversation_id, cli_data_dir=runtime.cli_data_dir)
    response_text, truncated = _truncate_response(str(parsed.get("response") or ""), max_chars, transcript_path)
    return {
        "ok": True,
        "conversation_id": conversation_id,
        "model": plan["selected_model"],
        "requested_tier": request.tier,
        "effective_tier": plan["effective_tier"],
        "effort": request.effort,
        "agent": seed["requested_agent"],
        "domain_slug": seed["slug"],
        "agy_agent": effective_agy_agent,
        "mode": request.mode,
        "seed_file": seed["seed_file"],
        "resumed": bool(request.resume),
        "duration_seconds": parsed.get("duration_seconds"),
        "num_turns": parsed.get("num_turns"),
        "usage": parsed.get("usage") or {},
        "quota_group": plan["group_key"],
        "quota_remaining_fraction": plan["min_remaining"],
        "transcript_path": transcript_path,
        "truncated": truncated,
        "response": response_text,
    }


def main(argv: list[str] | None = None) -> int:
    args = build_parser(__doc__).parse_args(argv)
    if args.command == "status":
        result = probe_status(refresh=args.refresh)
        print(json.dumps(result, indent=2) if args.json else format_status_text(result))
        return 0 if result.get("available") else 1

    request = ConsultRequest(
        prompt=read_prompt_arg(args),
        tier=args.tier,
        agent=args.agent,
        model=args.model,
        effort=args.effort,
        resume=args.resume,
        cwd=args.cwd,
        timeout_seconds=args.timeout,
        max_output_chars=args.max_output_chars,
        force=args.force,
        mode=args.mode,
        provider_group=args.provider_group,
        default_agent=args.default_agent,
        output_dir=args.output_dir,
    )
    result = consult(request)
    print(json.dumps(result, indent=2) if args.json else format_consult_text(result))
    return 0 if result.get("ok") else 1


if __name__ == "__main__":
    raise SystemExit(main())
