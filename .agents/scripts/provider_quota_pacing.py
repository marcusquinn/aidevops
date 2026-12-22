#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Interactive-preserving, budget-paced provider and model scheduler.

Scores healthy same-tier candidates for background workers and Pulse using
dual-window quota headroom, rolling 14-day interactive affinity reserve floors,
empirical worker efficiency, and soft anti-herding spread.
"""

from __future__ import annotations

import argparse
from collections import Counter
from dataclasses import dataclass
import json
import math
from pathlib import Path
import time
from typing import Any

from _pacing_affinity import snapshot_interactive_affinity
from _pacing_efficiency import load_last_provider, load_metrics_signals
from _pacing_io import (
    DEFAULT_PACING_CONFIG,
    WEEK_HOURS,
    extract_provider,
    finite_float,
    load_pacing_config,
    load_tier_candidates,
)
from _pacing_policy import (
    filter_candidates_by_allowlist,
    load_pacing_provider_policy,
)
from _pacing_quotas import provider_quota_snapshot

__all__ = [
    "DEFAULT_PACING_CONFIG",
    "PacingContext",
    "ScoreOptions",
    "load_metrics_signals",
    "score_candidates",
    "snapshot_interactive_affinity",
]


@dataclass(frozen=True)
class ScoreOptions:
    role: str = "worker"
    routing_table_path: Path | None = None
    state_db: Path | None = None
    refresh_affinity: bool = False


@dataclass(frozen=True)
class PacingContext:
    cfg: dict[str, float]
    affinity_map: dict[str, float]
    efficiency_map: dict[str, float]
    recent_dispatches: Counter[str]
    last_provider: str
    candidate_count: int
    has_telemetry: bool
    fallback_only_providers: frozenset[str] = frozenset()
    provider_weights: dict[str, float] | None = None


def _has_live_telemetry(
    quotas: dict[str, dict[str, Any]],
    affinity_map: dict[str, float],
    efficiency_map: dict[str, float],
    recent_dispatches: Counter[str],
) -> bool:
    has_quota = any(q.get("known") and q.get("source") != "flat_subscription" for q in quotas.values())
    return bool(has_quota or affinity_map or efficiency_map or recent_dispatches)


def _compute_raw_pace(
    q: dict[str, Any],
    reserve_pct: float,
    affinity: float,
    five_h_guard: float,
) -> tuple[float, bool, bool]:
    active_seats = max(0, int(q.get("active_seats") or 1))
    if q.get("source") == "oauth_exhausted" or active_seats == 0:
        return 0.0, True, False
    if q.get("source") == "flat_subscription":
        return max(0.15, 0.85 * (1.0 - 0.40 * affinity)), False, False

    weekly_pct = float(q.get("weekly_pct") if q.get("known") else 50.0)
    hours_left = float(q.get("weekly_hours_left") or (WEEK_HOURS / 2.0))
    burnable = weekly_pct - reserve_pct
    if burnable <= 0.0:
        return 0.01 * max(0.0, weekly_pct) / 100.0, True, False

    pace = burnable / max(1.0, hours_left)
    if active_seats > 1:
        pace *= 1.0 + 0.35 * math.log2(active_seats)
    five_h_pct = finite_float(q.get("five_h_pct"))
    five_h_active = bool(q.get("five_h_active")) and five_h_pct is not None
    five_h_guarded = five_h_active and float(five_h_pct) <= five_h_guard  # type: ignore[arg-type]
    if five_h_guarded:
        pace *= 0.10
    elif five_h_active and five_h_pct is not None:
        pace *= 0.75 + 0.25 * max(0.0, min(1.0, five_h_pct / 100.0))
    return pace, False, five_h_guarded


def _score_one_candidate(idx: int, model: str, q: dict[str, Any], ctx: PacingContext) -> dict[str, Any]:
    provider = extract_provider(model)
    affinity = float(ctx.affinity_map.get(provider, 0.0))
    eff = float(ctx.efficiency_map.get(model, 1.0))
    recent = int(ctx.recent_dispatches.get(provider, 0))
    base_floor = ctx.cfg["base_reserve_pct"]
    fallback_only = provider in ctx.fallback_only_providers
    weight = float((ctx.provider_weights or {}).get(provider, 1.0))
    if not ctx.has_telemetry:
        return {
            "model": model, "provider": provider, "index": idx, "score": round(1.0 * weight, 6),
            "reserve_pct": base_floor, "interactive_affinity": affinity,
            "efficiency": eff, "recent_dispatches": recent, "quota": q,
            "reserve_protected": False, "five_h_guarded": False,
            "fallback_only": fallback_only, "weight": weight,
        }
    hours_left = float(q.get("weekly_hours_left") or (WEEK_HOURS / 2.0))
    t_rem = max(0.0, min(1.0, hours_left / WEEK_HOURS))
    reserve_pct = round(min(70.0, base_floor + affinity * ctx.cfg["interactive_reserve_max_pct"] * t_rem), 2)
    raw_pace, reserve_protected, five_h_guarded = _compute_raw_pace(
        q, reserve_pct, affinity, ctx.cfg["five_hour_guard_pct"],
    )
    anti_herd = 1.0 / (1.0 + 0.35 * recent)
    if ctx.last_provider and provider == ctx.last_provider and ctx.candidate_count > 1:
        anti_herd *= 0.85
    return {
        "model": model, "provider": provider, "index": idx,
        "score": round(raw_pace * eff * anti_herd * weight, 6),
        "reserve_pct": reserve_pct, "interactive_affinity": affinity,
        "efficiency": eff, "recent_dispatches": recent, "quota": q,
        "reserve_protected": reserve_protected, "five_h_guarded": five_h_guarded,
        "fallback_only": fallback_only, "weight": weight,
    }


def score_candidates(
    candidates: list[str],
    tier: str,
    now_s: float | None = None,
    options: ScoreOptions | None = None,
) -> list[dict[str, Any]]:
    """Score and rank candidates from highest to lowest budget-paced fitness."""
    opts = options or ScoreOptions()
    now = time.time() if now_s is None else now_s
    cfg = load_pacing_config(opts.routing_table_path)
    fallback_only_providers, provider_weights = load_pacing_provider_policy(opts.routing_table_path)
    affinity_map = snapshot_interactive_affinity(now, cfg, refresh=opts.refresh_affinity).get("affinity") or {}
    efficiency_map, recent_dispatches = load_metrics_signals(now, cfg)
    quotas = {cand: provider_quota_snapshot(extract_provider(cand), now) for cand in candidates}
    ctx = PacingContext(
        cfg=cfg,
        affinity_map=affinity_map,
        efficiency_map=efficiency_map,
        recent_dispatches=recent_dispatches,
        last_provider=load_last_provider(opts.state_db, opts.role, tier),
        candidate_count=len(candidates),
        has_telemetry=_has_live_telemetry(quotas, affinity_map, efficiency_map, recent_dispatches),
        fallback_only_providers=fallback_only_providers,
        provider_weights=provider_weights,
    )
    scored = [_score_one_candidate(idx, model, quotas[model], ctx) for idx, model in enumerate(candidates)]
    scored.sort(key=lambda item: (item["fallback_only"], item["reserve_protected"], item["five_h_guarded"], -item["score"], item["index"]))
    return scored


def _format_candidate_row(row: dict[str, Any]) -> str:
    q = row["quota"]
    known = bool(q.get("known"))
    w_pct = q.get("weekly_pct")
    w_str = f"{w_pct:.1f}%" if known and w_pct is not None else "unknown"
    f_pct = q.get("five_h_pct")
    f_str = f"{f_pct:.1f}%" if f_pct is not None else "-"
    hrs = f"{q.get('weekly_hours_left', 0):.0f}h" if known else "-"
    weight = float(row.get("weight", 1.0))
    weight_str = f" weight={weight:.2f}" if weight != 1.0 else ""
    flags = [
        tag
        for cond, tag in (
            (row.get("fallback_only"), "fallback-only"),
            (row["reserve_protected"], "reserve-protected"),
            (row["five_h_guarded"], "5h-guarded"),
        )
        if cond
    ]
    flag_str = f" [{','.join(flags)}]" if flags else ""
    return (
        f"    {row['model']}: score={row['score']:.3f} weekly={w_str} ({hrs}) "
        f"5h={f_str} seats={q.get('active_seats', 1)} "
        f"interactive={row['interactive_affinity']:.2f} reserve={row['reserve_pct']:.1f}% "
        f"eff={row['efficiency']:.2f} recent10m={row['recent_dispatches']}{weight_str}{flag_str}"
    )


def _format_status_human(tier_results: dict[str, list[dict[str, Any]]]) -> str:
    lines = ["Budget-paced provider routing snapshot:"]
    for tier, rows in tier_results.items():
        lines.append(f"  Tier [{tier}]:")
        lines.extend(_format_candidate_row(row) for row in rows)
    return "\n".join(lines)


def _build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Budget-paced provider/model selector")
    sub = parser.add_subparsers(dest="cmd", required=True)
    sel = sub.add_parser("select", help="Select best candidate from comma-separated healthy list")
    sel.add_argument("--tier", default="standard")
    sel.add_argument("--role", default="worker")
    sel.add_argument("--candidates", required=True)
    sel.add_argument("--state-db", default="")
    sel.add_argument("--routing-table", default="")
    sel.add_argument("--json", action="store_true")

    st = sub.add_parser("status", help="Inspect live quota, interactive affinity, and pacing scores")
    st.add_argument("--tier", default="")
    st.add_argument("--role", default="worker")
    st.add_argument("--state-db", default="")
    st.add_argument("--routing-table", default="")
    st.add_argument("--all", action="store_true", help="Ignore AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST and include all routing-table candidates")
    st.add_argument("--refresh-affinity", action="store_true")
    st.add_argument("--json", action="store_true")
    return parser


def _status_tier_candidates(tier: str, rt_path: Path | None, include_all: bool) -> list[str]:
    cands = load_tier_candidates(tier, rt_path)
    return cands if include_all else filter_candidates_by_allowlist(cands)


def main(argv: list[str] | None = None) -> int:
    args = _build_parser().parse_args(argv)
    rt_path = Path(args.routing_table) if args.routing_table else None
    db_path = Path(args.state_db) if args.state_db else None
    if args.cmd == "select":
        candidates = [c.strip() for c in args.candidates.split(",") if c.strip()]
        if not candidates:
            return 1
        opts = ScoreOptions(role=args.role, routing_table_path=rt_path, state_db=db_path)
        ranked = score_candidates(candidates, args.tier, options=opts)
        print(json.dumps({"selected": ranked[0]["model"], "ranked": ranked}, indent=2) if args.json else ranked[0]["model"])
        return 0

    tiers = [args.tier] if args.tier else ["simple", "standard", "thinking"]
    results = {
        t: score_candidates(
            cands,
            t,
            options=ScoreOptions(
                role=args.role,
                routing_table_path=rt_path,
                state_db=db_path,
                refresh_affinity=(args.refresh_affinity and idx == 0),
            ),
        )
        for idx, t in enumerate(tiers)
        if (cands := _status_tier_candidates(t, rt_path, args.all))
    }
    print(json.dumps({"tiers": results}, indent=2) if args.json else _format_status_human(results))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
