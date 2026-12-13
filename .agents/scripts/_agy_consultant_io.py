#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Low-level environment, cache, and subprocess I/O for agy consultant."""

from __future__ import annotations

import json
import os
from pathlib import Path
import re
import shutil
import subprocess  # nosec B404 -- explicit argv list to resolved agy binary only, never a shell
import tempfile
import time
from typing import Any

CANONICAL_TIERS = ("simple", "standard", "thinking")
VALID_EFFORTS = ("low", "medium", "high", "xhigh", "max")
VALID_MODES = ("consult", "image")
VALID_PROVIDER_GROUPS = ("gemini", "third_party", "auto")
SAFE_ID_RE = re.compile(r"^[A-Za-z0-9_-]{1,128}$")
ANSI_RE = re.compile(r"\x1b\[[0-9;?]*[ -/]*[@-~]")

DEFAULT_CACHE_TTL = 300
DEFAULT_MIN_QUOTA = 0.10
DEFAULT_STANDARD_QUOTA = 0.25


def env_float(name: str, default: float) -> float:
    raw = os.environ.get(name, "").strip()
    if not raw:
        return default
    try:
        return max(0.0, min(1.0, float(raw)))
    except ValueError:
        return default


def env_int(name: str, default: int, minimum: int, maximum: int) -> int:
    raw = os.environ.get(name, "").strip()
    if not raw:
        return default
    try:
        return max(minimum, min(maximum, int(raw)))
    except ValueError:
        return default


def default_cache_path() -> Path:
    override = os.environ.get("AIDEVOPS_AGY_STATUS_CACHE", "").strip()
    if override:
        return Path(override).expanduser()
    tmp_root = Path(
        os.environ.get("AIDEVOPS_TEMP_DIR")
        or (Path.home() / ".aidevops" / ".agent-workspace" / "tmp")
    )
    return tmp_root / "agy-consultant-status.json"


def default_cli_data_dir() -> Path:
    override = os.environ.get("ANTIGRAVITY_CLI_DATA_DIR", "").strip()
    if override:
        return Path(override).expanduser()
    return Path.home() / ".gemini" / "antigravity-cli"


def atomic_write_json(path: Path, payload: dict[str, Any]) -> None:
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


def read_cache(cache_path: Path, ttl_seconds: int) -> dict[str, Any] | None:
    if ttl_seconds <= 0 or not cache_path.is_file():
        return None
    try:
        data = json.loads(cache_path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None
    checked_at = data.get("checked_at_epoch") if isinstance(data, dict) else None
    is_fresh = isinstance(checked_at, (int, float)) and (time.time() - float(checked_at) <= ttl_seconds)
    return data if is_fresh else None


def invalidate_cache(cache_path: Path) -> None:
    try:
        cache_path.unlink(missing_ok=True)
    except OSError:
        pass


def find_agy_bin(explicit: str = "") -> str | None:
    candidate = explicit or os.environ.get("AIDEVOPS_AGY_BIN", "").strip() or "agy"
    resolved = shutil.which(candidate)
    if resolved:
        return resolved
    path_candidate = Path(candidate).expanduser()
    return str(path_candidate) if (path_candidate.is_file() and os.access(path_candidate, os.X_OK)) else None


def run_agy(
    argv: list[str],
    cwd: str | None = None,
    timeout: int = 30,
    env: dict[str, str] | None = None,
) -> subprocess.CompletedProcess[str]:
    run_env = dict(os.environ if env is None else env)
    # Prevent a read-only consultant from inheriting OpenCode session-bus identity
    # or registering ephemeral presence on the shared session bus.
    run_env.pop("AIDEVOPS_OPENCODE_SESSION_ID", None)
    run_env.pop("OPENCODE_SESSION_ID", None)
    run_env["AIDEVOPS_SESSION_BUS_DISABLE"] = "1"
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


def extract_json_object(raw: str) -> dict[str, Any] | None:
    text = ANSI_RE.sub("", raw or "").strip()
    if not text:
        return None
    candidates = [text] + [ln.strip() for ln in reversed(text.splitlines()) if ln.strip().startswith("{")]
    for candidate in candidates:
        try:
            parsed = json.loads(candidate)
            if isinstance(parsed, dict):
                return parsed
        except ValueError:
            continue
    return None


def compute_recommended_max_tier(
    min_remaining: float | None,
    min_quota: float,
    standard_quota: float,
) -> tuple[bool, str, str]:
    """Return `(budget_ok, recommended_max_tier, reason)` from remaining quota fraction."""
    if min_remaining is None:
        return True, "standard", "quota bucket unavailable; defaulting to standard ceiling"
    if min_remaining < min_quota:
        msg = f"remaining quota {min_remaining * 100:.1f}% is below minimum floor {min_quota * 100:.0f}%"
        return False, "none", msg
    if min_remaining < standard_quota:
        msg = (
            f"remaining quota {min_remaining * 100:.1f}% is below {standard_quota * 100:.0f}%; "
            "capping recommendation to standard"
        )
        return True, "standard", msg
    return True, "thinking", "healthy quota"
