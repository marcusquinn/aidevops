#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Zero-token preflight and pool-availability checks for headless agy workers."""

from __future__ import annotations

from dataclasses import dataclass
from pathlib import Path
import sys

from _agy_consultant_io import DEFAULT_MIN_QUOTA, VALID_PROVIDER_GROUPS
from _agy_consultant_probe import probe_status
from _agy_consultant_routing import select_model


@dataclass(frozen=True)
class PreflightOptions:
    agy_bin: str
    tier: str = "standard"
    explicit_model: str = ""
    provider_group: str = "auto"
    force_quota: bool = False
    provider_prefix: str = "agy"
    cache_path: Path | None = None


def _check_explicit_model_listed(status: dict, explicit_model: str, chosen_model: str) -> str:
    if not explicit_model:
        return ""
    available_ids = {
        m.get("id") for m in (status.get("models") or []) if isinstance(m, dict) and m.get("id")
    }
    if available_ids and chosen_model not in available_ids:
        return f"model_unavailable: {chosen_model} not listed by agy models"
    return ""


def _min_quota_floor(status: dict) -> float:
    raw = status.get("min_quota_floor")
    return DEFAULT_MIN_QUOTA if raw is None else float(raw)


def _check_pool_quota(status: dict, chosen_model: str, force_quota: bool) -> str:
    if force_quota:
        return ""
    group_key = "third_party" if chosen_model.lower().startswith(("claude-", "gpt-")) else "gemini"
    min_remaining = ((status.get("groups") or {}).get(group_key) or {}).get("min_remaining_fraction")
    min_quota = _min_quota_floor(status)
    if isinstance(min_remaining, (int, float)) and min_remaining < min_quota:
        return f"agy {group_key} quota too low ({min_remaining * 100:.1f}% < {min_quota * 100:.0f}% floor)"
    return ""


def headless_preflight(opts: PreflightOptions) -> tuple[int, str, str]:
    """Zero-token preflight returning ``(exit_code, formatted_model_id, error_message)``."""
    group_pref = opts.provider_group if opts.provider_group in VALID_PROVIDER_GROUPS else "auto"
    status = probe_status(agy_bin=opts.agy_bin, cache_path=opts.cache_path)
    if not status.get("installed") or not status.get("authenticated"):
        return 75, "", str(status.get("reason") or "agy is not authenticated")

    chosen_model, _ = select_model(
        status, opts.tier, opts.explicit_model, provider_group=group_pref, mode="consult",
    )
    if not chosen_model:
        return 75, "", "could not resolve an agy model"

    err = (
        _check_explicit_model_listed(status, opts.explicit_model, chosen_model)
        or _check_pool_quota(status, chosen_model, opts.force_quota)
    )
    return (75, "", err) if err else (0, f"{opts.provider_prefix}/{chosen_model}", "")


def headless_pool_available(
    agy_bin: str,
    provider_group: str = "auto",
    force_quota: bool = False,
    cache_path: Path | None = None,
) -> bool:
    """Return True when agy is authenticated and the requested pool is above floor."""
    rc, _, _, _ = probe_provider_health(
        agy_bin=agy_bin,
        provider_group=provider_group,
        force_quota=force_quota,
        cache_path=cache_path,
    )
    return rc == 0


def probe_provider_health(
    agy_bin: str,
    provider_group: str = "auto",
    force_quota: bool = False,
    cache_path: Path | None = None,
) -> tuple[int, str, str, int]:
    """Zero-token provider probe returning ``(exit_code, status, reason, models_count)``.

    Exit codes match ``model-availability-helper.sh``:
      0 = healthy, 1 = unavailable/uninstalled, 2 = quota below floor, 3 = unauthenticated.
    """
    status = probe_status(agy_bin=agy_bin, cache_path=cache_path)
    if not status.get("installed"):
        return 1, "unhealthy", str(status.get("reason") or "agy CLI not installed"), 0
    if not status.get("authenticated"):
        return 3, "key_invalid", str(status.get("reason") or "agy not authenticated"), 0
    models_count = len([m for m in (status.get("models") or []) if isinstance(m, dict) and m.get("id")])
    if force_quota:
        return 0, "healthy", f"agy {provider_group} ready (quota forced)", models_count
    min_quota = _min_quota_floor(status)
    groups = status.get("groups") or {}
    check_groups = [provider_group] if provider_group in ("gemini", "third_party") else ["third_party", "gemini"]
    ok = any(
        rem is None or (isinstance(rem, (int, float)) and rem >= min_quota)
        for rem in ((groups.get(grp) or {}).get("min_remaining_fraction") for grp in check_groups)
    )
    if not ok:
        return 2, "rate_limited", f"agy {provider_group} quota below {min_quota * 100:.0f}% floor", models_count
    return 0, "healthy", f"agy {provider_group} ready", models_count


def _cli_main(argv: list[str]) -> int:
    if len(argv) < 2:
        return 2
    cmd = argv[1]
    if cmd == "probe" and len(argv) >= 5:
        agy_bin, group, force_flag = argv[2], argv[3], argv[4]
        cache_raw = argv[5] if len(argv) >= 6 else ""
        rc, status_name, reason, models_count = probe_provider_health(
            agy_bin=agy_bin,
            provider_group=group,
            force_quota=(force_flag == "1"),
            cache_path=Path(cache_raw) if cache_raw else None,
        )
        safe_reason = reason.replace("|", "/").replace("\n", " ")
        print(f"{status_name}|{models_count}|{safe_reason}")
        return rc
    if cmd == "check-model" and len(argv) >= 7:
        agy_bin, group, prefix, model_id, force_flag = argv[2], argv[3], argv[4], argv[5], argv[6]
        cache_raw = argv[7] if len(argv) >= 8 else ""
        rc, _, err = headless_preflight(PreflightOptions(
            agy_bin=agy_bin,
            explicit_model=model_id,
            provider_group=group,
            provider_prefix=prefix,
            force_quota=(force_flag == "1"),
            cache_path=Path(cache_raw) if cache_raw else None,
        ))
        if rc != 0:
            print(err)
            return 1
        return 0
    return 2


if __name__ == "__main__":
    raise SystemExit(_cli_main(sys.argv))
