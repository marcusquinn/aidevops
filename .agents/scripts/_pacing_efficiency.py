#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Empirical worker efficiency and anti-herding signals for budget-paced routing."""

from __future__ import annotations

from collections import Counter
import json
import os
from pathlib import Path
import sqlite3
from typing import Any

from _pacing_io import (
    extract_provider,
    finite_float,
    home_dir,
)

_EXCLUDED_EFFICIENCY_RESULTS = frozenset({
    "rate_limit",
    "rate_limit_fast",
    "quota_exceeded",
    "watchdog_stall_continue",
    "service_interruption_continue",
})


def _read_tail_lines(path: Path, max_bytes: int = 512 * 1024) -> list[str]:
    try:
        size = path.stat().st_size
        with path.open("rb") as fh:
            if size > max_bytes:
                fh.seek(size - max_bytes)
                fh.readline()
            return fh.read().decode("utf-8", errors="ignore").splitlines()
    except OSError:
        return []


def _parse_worker_metric_row(raw: str, eff_cutoff: float) -> dict[str, Any] | None:
    if not raw.startswith("{"):
        return None
    try:
        row = json.loads(raw)
    except json.JSONDecodeError:
        return None
    if not isinstance(row, dict) or row.get("role") != "worker":
        return None
    return row if (finite_float(row.get("ts")) or 0.0) >= eff_cutoff else None


def load_metrics_signals(
    now_s: float,
    cfg: dict[str, float],
) -> tuple[dict[str, float], Counter[str]]:
    """Read tail of headless-runtime-metrics.jsonl for efficiency & anti-herding."""
    metrics_env = os.environ.get("AIDEVOPS_HEADLESS_METRICS_FILE", "").strip()
    metrics_path = Path(metrics_env) if metrics_env else (
        home_dir() / ".aidevops" / "logs" / "headless-runtime-metrics.jsonl"
    )
    if not metrics_path.is_file():
        return {}, Counter()

    eff_cutoff = now_s - cfg.get("efficiency_window_days", 14.0) * 86400.0
    herd_cutoff = now_s - cfg.get("anti_herd_window_seconds", 600.0)
    recent_dispatches: Counter[str] = Counter()
    outcomes: dict[str, list[int]] = {}
    for raw in _read_tail_lines(metrics_path)[-600:]:
        row = _parse_worker_metric_row(raw, eff_cutoff)
        if row is None:
            continue
        model = str(row.get("model") or "")
        provider = str(row.get("provider") or extract_provider(model))
        result = str(row.get("result") or "")
        if (finite_float(row.get("ts")) or 0.0) >= herd_cutoff and provider:
            recent_dispatches[provider] += 1
        if model and result not in _EXCLUDED_EFFICIENCY_RESULTS:
            bucket = outcomes.setdefault(model, [0, 0])
            bucket[1] += 1
            if result in ("success", "handoff", "post_pr_handoff") and int(row.get("exit_code") or 0) == 0:
                bucket[0] += 1

    efficiency = {
        model: round(max(0.60, min(1.20, 0.55 + 0.60 * (succ / total))), 4)
        for model, (succ, total) in outcomes.items()
        if total >= 5
    }
    return efficiency, recent_dispatches


def load_last_provider(state_db: Path | None, role: str, tier: str) -> str:
    if not state_db or not state_db.is_file():
        return ""
    try:
        conn = sqlite3.connect(f"file:{state_db}?mode=ro", uri=True, timeout=1.5)
        try:
            cur = conn.cursor()
            for key in (f"{role}:{tier}", role):
                row = cur.execute("SELECT last_provider FROM provider_rotation WHERE role = ?", (key,)).fetchone()
                if row and row[0]:
                    return str(row[0])
        finally:
            conn.close()
    except sqlite3.Error:
        pass
    return ""
