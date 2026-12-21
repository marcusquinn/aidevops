#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Shared I/O, parsing, and config helpers for budget-paced provider routing."""

from __future__ import annotations

from datetime import datetime
import json
import math
import os
from pathlib import Path
from typing import Any

DEFAULT_PACING_CONFIG: dict[str, float] = {
    "base_reserve_pct": 10.0,
    "interactive_reserve_max_pct": 40.0,
    "five_hour_guard_pct": 15.0,
    "affinity_window_days": 14.0,
    "affinity_ttl_seconds": 3600.0,
    "efficiency_window_days": 14.0,
    "anti_herd_window_seconds": 600.0,
}

WEEK_HOURS = 168.0
FRESH_UNUSED_EFFECTIVE_HOURS = 48.0
FRESH_RESET_EFFECTIVE_HOURS = 48.0
FLAT_SUBSCRIPTION_PROVIDERS = frozenset({"opencode-go", "zai-coding-plan"})


def home_dir() -> Path:
    return Path(os.environ.get("HOME") or str(Path.home()))


def extract_provider(model: str) -> str:
    return model.split("/", 1)[0] if "/" in model else model


def parse_iso_epoch(raw: Any) -> float:
    if not isinstance(raw, str):
        return 0.0
    text = raw.strip()
    if not text:
        return 0.0
    if text.endswith("Z"):
        text = text[:-1] + "+00:00"
    try:
        return datetime.fromisoformat(text).timestamp()
    except ValueError:
        return 0.0


def to_epoch_seconds(value: Any) -> float:
    try:
        num = float(value)
    except (TypeError, ValueError):
        return 0.0
    if not math.isfinite(num) or num <= 0:
        return 0.0
    return num / 1000.0 if num >= 1e12 else num


def finite_float(value: Any) -> float | None:
    if isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(float(value)):
        return float(value)
    return None


def read_json_dict(path: Path) -> dict[str, Any]:
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
        return data if isinstance(data, dict) else {}
    except (OSError, json.JSONDecodeError):
        return {}


def atomic_write_json(path: Path, payload: dict[str, Any]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(f".tmp.{os.getpid()}")
    fd = os.open(str(tmp), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            json.dump(payload, fh, indent=2, sort_keys=True)
            fh.write("\n")
        os.replace(tmp, path)
    except OSError:
        try:
            tmp.unlink(missing_ok=True)
        except OSError:
            pass


def routing_table_paths(explicit: Path | None = None) -> list[Path]:
    paths: list[Path] = [explicit] if explicit else []
    env_table = os.environ.get("AIDEVOPS_MODEL_ROUTING_TABLE", "").strip()
    if env_table:
        paths.append(Path(env_table))
    scripts_dir = Path(__file__).resolve().parent
    paths.append(scripts_dir.parent / "custom" / "configs" / "model-routing-table.json")
    paths.append(scripts_dir.parent / "configs" / "model-routing-table.json")
    return [p for p in paths if p.is_file()]


def _merge_pacing_overrides(cfg: dict[str, float], raw: dict[str, Any]) -> None:
    for key in cfg:
        val = finite_float(raw.get(key))
        if val is not None and val >= 0:
            cfg[key] = val


def load_pacing_config(routing_table_path: Path | None = None) -> dict[str, float]:
    cfg = dict(DEFAULT_PACING_CONFIG)
    for path in routing_table_paths(routing_table_path):
        raw = (read_json_dict(path).get("settings") or {}).get("pacing")
        if isinstance(raw, dict):
            _merge_pacing_overrides(cfg, raw)
            break
    return cfg


def load_tier_candidates(tier: str, routing_table_path: Path | None = None) -> list[str]:
    for path in routing_table_paths(routing_table_path):
        models = ((read_json_dict(path).get("tiers") or {}).get(tier) or {}).get("models")
        if isinstance(models, list) and models:
            return [str(m) for m in models if isinstance(m, str) and "/" in m]
    return []
