#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Interactive-preserving, budget-paced provider and model scheduler.

Scores healthy same-tier candidates for background workers and Pulse using:
  1. Live/cached dual-window quota headroom (7d + 5h) from Antigravity
     (`agy-consultant-status.json`) and OAuth pools (`oauth-pool.json`).
  2. Rolling 14-day interactive affinity profile (cached 1h) from OpenCode V2/V1
     databases and Antigravity App/CLI transcripts, producing a time-decayed
     background reserve floor:
       bg_reserve_pct = base_reserve_pct + I * interactive_reserve_max_pct * T_rem
     so heavily interactive pools are protected early in their reset cycle and
     gracefully freed for background work as their reset approaches.
  3. Rolling 14-day empirical worker efficiency (verified handoff/success rate
     from `headless-runtime-metrics.jsonl`, excluding quota/rate-limit events).
  4. Soft anti-herding spread using recent 10-minute dispatches and last-used
     provider so parallel worker bursts fan out across top-headroom pools.

Read-only with respect to credentials; never prints tokens, emails, or secrets.
"""

from __future__ import annotations

import argparse
from collections import Counter
from datetime import datetime, timezone
import json
import math
import os
from pathlib import Path
import sqlite3
import sys
import time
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
NON_INTERACTIVE_TITLE_MARKERS = (
    "supervisor pulse",
    "sandboxed triage",
    "/full-loop",
    "/review-issue-pr",
    "worker:",
    "canary",
)
NON_INTERACTIVE_TITLE_PREFIXES = (
    "issue #",
    "pr #",
    "gh#",
    "review pr #",
    "post-pr",
    "merge pass",
    "routine:",
    "auto-dispatch",
)


def _home() -> Path:
    return Path(os.environ.get("HOME") or str(Path.home()))


def _parse_iso_epoch(raw: Any) -> float:
    if not raw or not isinstance(raw, str):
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


def _to_epoch_seconds(value: Any) -> float:
    try:
        num = float(value)
    except (TypeError, ValueError):
        return 0.0
    if not math.isfinite(num) or num <= 0:
        return 0.0
    return num / 1000.0 if num >= 1e12 else num


def _finite_float(value: Any) -> float | None:
    if isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(float(value)):
        return float(value)
    return None


def _read_json(path: Path) -> dict[str, Any]:
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
        return data if isinstance(data, dict) else {}
    except (OSError, json.JSONDecodeError):
        return {}


def _atomic_write_json(path: Path, payload: dict[str, Any]) -> None:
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


def load_pacing_config(routing_table_path: Path | None = None) -> dict[str, float]:
    cfg = dict(DEFAULT_PACING_CONFIG)
    candidates: list[Path] = []
    if routing_table_path:
        candidates.append(routing_table_path)
    env_table = os.environ.get("AIDEVOPS_MODEL_ROUTING_TABLE", "").strip()
    if env_table:
        candidates.append(Path(env_table))
    scripts_dir = Path(__file__).resolve().parent
    candidates.extend([
        scripts_dir.parent / "custom" / "configs" / "model-routing-table.json",
        scripts_dir.parent / "configs" / "model-routing-table.json",
    ])
    for path in candidates:
        if not path.is_file():
            continue
        raw = (_read_json(path).get("settings") or {}).get("pacing")
        if isinstance(raw, dict):
            for key in cfg:
                val = _finite_float(raw.get(key))
                if val is not None and val >= 0:
                    cfg[key] = val
            break
    return cfg


def _extract_provider(model: str) -> str:
    return model.split("/", 1)[0] if "/" in model else model


def _agy_cache_path() -> Path:
    for env_key in ("AIDEVOPS_AGY_CACHE_FILE", "AIDEVOPS_AGY_STATUS_CACHE"):
        raw = os.environ.get(env_key, "").strip()
        if raw:
            return Path(raw).expanduser()
    tmp_env = os.environ.get("AIDEVOPS_TEMP_DIR", "").strip()
    tmp_root = Path(tmp_env).expanduser() if tmp_env else (_home() / ".aidevops" / ".agent-workspace" / "tmp")
    return tmp_root / "agy-consultant-status.json"


def _agy_pool_quota(provider: str, now_s: float) -> dict[str, Any]:
    cache_path = _agy_cache_path()
    status = _read_json(cache_path)
    if not status.get("installed") or not status.get("authenticated"):
        return {"known": False, "source": "agy_missing", "active_seats": 1}

    group_key = "third_party" if provider == "agy-3p" else "gemini"
    groups = status.get("groups") or {}
    if provider in ("agy", "antigravity"):
        tp_rem = ((groups.get("third_party") or {}).get("min_remaining_fraction"))
        gm_rem = ((groups.get("gemini") or {}).get("min_remaining_fraction"))
        group_key = "third_party" if (tp_rem or -1) >= (gm_rem or -1) else "gemini"
    grp = groups.get(group_key) or {}
    buckets = grp.get("buckets") or {}
    weekly = buckets.get("weekly") or {}
    five_h = buckets.get("5h") or {}

    w_pct = _finite_float(weekly.get("remaining_pct"))
    if w_pct is None:
        w_frac = _finite_float(weekly.get("remaining_fraction"))
        w_pct = round(w_frac * 100.0, 2) if w_frac is not None else None
    w_reset = _parse_iso_epoch(weekly.get("reset_time"))
    freshly_reset = False
    if w_reset > 0 and w_reset <= now_s:
        w_pct = 100.0
        w_reset = 0.0
        freshly_reset = True

    f_pct = _finite_float(five_h.get("remaining_pct"))
    if f_pct is None:
        f_frac = _finite_float(five_h.get("remaining_fraction"))
        f_pct = round(f_frac * 100.0, 2) if f_frac is not None else None
    f_reset = _parse_iso_epoch(five_h.get("reset_time"))
    if f_reset > 0 and f_reset <= now_s:
        f_pct = 100.0
        f_reset = 0.0

    if w_pct is None and f_pct is None:
        return {"known": False, "source": "agy_no_buckets", "active_seats": 1}

    hours_left = max(1.0, (w_reset - now_s) / 3600.0) if w_reset > now_s else (
        FRESH_RESET_EFFECTIVE_HOURS if freshly_reset else (
            FRESH_UNUSED_EFFECTIVE_HOURS if (w_pct is not None and w_pct >= 99.0) else WEEK_HOURS
        )
    )
    return {
        "known": True,
        "source": f"agy:{group_key}",
        "weekly_pct": w_pct if w_pct is not None else 100.0,
        "weekly_hours_left": round(hours_left, 2),
        "weekly_reset_known": w_reset > now_s,
        "freshly_reset": freshly_reset,
        "five_h_pct": f_pct,
        "five_h_active": f_reset > now_s or (f_pct is not None and f_pct < 100.0),
        "active_seats": 1,
    }


def _oauth_pool_quota(provider: str, now_s: float) -> dict[str, Any]:
    pool_env = os.environ.get("AIDEVOPS_OAUTH_POOL_FILE", "").strip()
    pool_path = Path(pool_env) if pool_env else (_home() / ".aidevops" / "oauth-pool.json")
    pool = _read_json(pool_path)
    accounts = pool.get(provider)
    if not isinstance(accounts, list) or not accounts:
        return {"known": False, "source": "no_pool", "active_seats": 1}

    now_ms = now_s * 1000.0
    eligible = [
        a for a in accounts
        if isinstance(a, dict)
        and a.get("status") != "auth-error"
        and (not a.get("cooldownUntil") or float(a.get("cooldownUntil") or 0) <= now_ms)
    ]
    if not eligible:
        return {
            "known": True,
            "source": "oauth_exhausted",
            "weekly_pct": 0.0,
            "weekly_hours_left": WEEK_HOURS,
            "weekly_reset_known": False,
            "freshly_reset": False,
            "five_h_pct": 0.0,
            "five_h_active": True,
            "active_seats": 0,
        }

    # Evaluate each eligible seat and pick the best seat's effective headroom
    # while carrying active_seats so multi-seat pools get bounded capacity credit.
    best_seat: dict[str, Any] | None = None
    best_rank = (-1.0, -1.0)
    known_any = False
    for seat in eligible:
        w_reset = _to_epoch_seconds(seat.get("usage7dResetAt")) or _to_epoch_seconds(seat.get("usageResetAt"))
        w_pct = _finite_float(seat.get("usage7dRemainingPct"))
        if w_pct is None:
            w_pct = _finite_float(seat.get("usageRemainingPct"))
        f_reset = _to_epoch_seconds(seat.get("usage5hResetAt"))
        f_pct = _finite_float(seat.get("usage5hRemainingPct"))
        f_live = f_reset > now_s and f_pct is not None

        if w_reset > 0 and w_reset <= now_s:
            known_any = True
            cand = {
                "weekly_pct": 100.0,
                "weekly_hours_left": FRESH_RESET_EFFECTIVE_HOURS,
                "weekly_reset_known": False,
                "freshly_reset": True,
                "five_h_pct": f_pct if f_live else 100.0,
                "five_h_active": f_live,
            }
            rank = (100.0 / FRESH_RESET_EFFECTIVE_HOURS, 100.0)
        elif w_reset > now_s:
            known_any = True
            hrs = max(1.0, (w_reset - now_s) / 3600.0)
            pct_val = w_pct if w_pct is not None else 50.0
            cand = {
                "weekly_pct": pct_val,
                "weekly_hours_left": round(hrs, 2),
                "weekly_reset_known": True,
                "freshly_reset": False,
                "five_h_pct": f_pct if f_live else None,
                "five_h_active": f_live,
            }
            rank = (pct_val / hrs, pct_val)
        elif f_live:
            known_any = True
            cand = {
                "weekly_pct": 50.0,
                "weekly_hours_left": WEEK_HOURS / 2.0,
                "weekly_reset_known": False,
                "freshly_reset": False,
                "five_h_pct": f_pct,
                "five_h_active": True,
            }
            rank = (50.0 / (WEEK_HOURS / 2.0), float(f_pct or 0.0))
        else:
            cand = {
                "weekly_pct": 50.0,
                "weekly_hours_left": WEEK_HOURS / 2.0,
                "weekly_reset_known": False,
                "freshly_reset": False,
                "five_h_pct": None,
                "five_h_active": False,
            }
            rank = (0.0, 50.0)

        if best_seat is None or rank > best_rank:
            best_seat = cand
            best_rank = rank

    assert best_seat is not None
    return {
        "known": known_any,
        "source": "oauth_pool" if known_any else "oauth_pool_unmeasured",
        **best_seat,
        "active_seats": len(eligible),
    }


def provider_quota_snapshot(provider: str, now_s: float) -> dict[str, Any]:
    if provider in ("agy", "antigravity", "agy-3p", "agy-gemini"):
        return _agy_pool_quota(provider, now_s)
    if provider in FLAT_SUBSCRIPTION_PROVIDERS:
        return {
            "known": True,
            "source": "flat_subscription",
            "weekly_pct": 100.0,
            "weekly_hours_left": WEEK_HOURS,
            "weekly_reset_known": False,
            "freshly_reset": False,
            "five_h_pct": None,
            "five_h_active": False,
            "active_seats": 1,
        }
    return _oauth_pool_quota(provider, now_s)


def _is_interactive_title(title: str) -> bool:
    low = (title or "").strip().lower()
    if not low:
        return False
    if low.startswith(NON_INTERACTIVE_TITLE_PREFIXES):
        return False
    return not any(marker in low for marker in NON_INTERACTIVE_TITLE_MARKERS)


def _scan_opencode_db_interactive(db_path: Path, cutoff_ms: int) -> Counter[str]:
    counts: Counter[str] = Counter()
    if not db_path.is_file():
        return counts
    try:
        conn = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True, timeout=2.0)
    except sqlite3.Error:
        return counts
    try:
        cur = conn.cursor()
        tables = {row[0] for row in cur.execute("SELECT name FROM sqlite_master WHERE type='table'")}
        if "session_message" in tables and "session_v2" in tables:
            cols = {row[1] for row in cur.execute("PRAGMA table_info(session_message)")}
            role_filter = "m.type = 'assistant'" if "type" in cols else "json_extract(m.data, '$.role') = 'assistant'"
            rows = cur.execute(
                f"""
                SELECT COALESCE(json_extract(m.data, '$.model.providerID'), json_extract(m.data, '$.providerID')),
                       s.title, COUNT(*)
                FROM session_message m
                JOIN session_v2 s ON s.id = m.session_id
                WHERE m.time_created >= ?
                  AND {role_filter}
                  AND COALESCE(json_extract(m.data, '$.model.providerID'), json_extract(m.data, '$.providerID')) IS NOT NULL
                GROUP BY 1, 2
                """,
                (cutoff_ms,),
            ).fetchall()
        elif "message" in tables and "session" in tables:
            rows = cur.execute(
                """
                SELECT COALESCE(json_extract(m.data, '$.providerID'), json_extract(m.data, '$.model.providerID')),
                       s.title, COUNT(*)
                FROM message m
                JOIN session s ON s.id = m.session_id
                WHERE m.time_created >= ?
                  AND json_extract(m.data, '$.role') = 'assistant'
                  AND COALESCE(json_extract(m.data, '$.providerID'), json_extract(m.data, '$.model.providerID')) IS NOT NULL
                GROUP BY 1, 2
                """,
                (cutoff_ms,),
            ).fetchall()
        else:
            rows = []
        for provider_id, title, cnt in rows:
            if provider_id and _is_interactive_title(str(title or "")):
                counts[str(provider_id)] += int(cnt or 0)
    except sqlite3.Error:
        pass
    finally:
        conn.close()
    return counts


def _scan_agy_interactive(cutoff_s: float) -> Counter[str]:
    counts: Counter[str] = Counter()
    gemini_dir = _home() / ".gemini"
    candidates: list[tuple[float, Path]] = []

    brain_dir = gemini_dir / "antigravity" / "brain"
    if brain_dir.is_dir():
        try:
            for conv in brain_dir.iterdir():
                log_file = conv / ".system_generated" / "logs" / "transcript.jsonl"
                if log_file.is_file():
                    mtime = log_file.stat().st_mtime
                    if mtime >= cutoff_s:
                        candidates.append((mtime, log_file))
        except OSError:
            pass

    cli_conv_dir = gemini_dir / "antigravity-cli" / "conversations"
    if cli_conv_dir.is_dir():
        try:
            for conv_file in cli_conv_dir.iterdir():
                if conv_file.suffix in (".json", ".jsonl") and conv_file.is_file():
                    mtime = conv_file.stat().st_mtime
                    if mtime >= cutoff_s:
                        candidates.append((mtime, conv_file))
        except OSError:
            pass

    # Cap scan to 120 most recent files so refresh stays <100ms.
    candidates.sort(key=lambda item: item[0], reverse=True)
    for _, path in candidates[:120]:
        try:
            with path.open("r", encoding="utf-8", errors="ignore") as fh:
                for idx, raw_line in enumerate(fh):
                    if idx >= 400:
                        break
                    if '"model"' not in raw_line and '"model_id"' not in raw_line:
                        continue
                    low = raw_line.lower()
                    if "claude-" in low or "gpt-" in low:
                        counts["agy-3p"] += 1
                    elif "gemini-" in low:
                        counts["agy-gemini"] += 1
        except OSError:
            continue
    return counts


def snapshot_interactive_affinity(
    now_s: float,
    cfg: dict[str, float],
    refresh: bool = False,
) -> dict[str, Any]:
    """Compute or load cached 14-day interactive affinity per provider pool."""
    cache_env = os.environ.get("AIDEVOPS_INTERACTIVE_AFFINITY_FILE", "").strip()
    cache_path = Path(cache_env) if cache_env else (
        _home() / ".aidevops" / ".agent-workspace" / "state" / "interactive-affinity.json"
    )
    ttl = cfg.get("affinity_ttl_seconds", 3600.0)
    if not refresh and cache_path.is_file():
        cached = _read_json(cache_path)
        ts = _finite_float(cached.get("computed_at_epoch")) or 0.0
        if ts > 0 and (now_s - ts) < ttl and isinstance(cached.get("affinity"), dict):
            return cached

    window_days = cfg.get("affinity_window_days", 14.0)
    cutoff_s = now_s - window_days * 86400.0
    cutoff_ms = int(cutoff_s * 1000.0)

    oc_counts: Counter[str] = Counter()
    oc_counts += _scan_opencode_db_interactive(
        _home() / ".aidevops" / "runtimes" / "opencode-v2" / "data" / "opencode" / "opencode.db",
        cutoff_ms,
    )
    oc_counts += _scan_opencode_db_interactive(
        _home() / ".local" / "share" / "opencode" / "opencode.db",
        cutoff_ms,
    )
    agy_counts = _scan_agy_interactive(cutoff_s)

    total_oc = sum(oc_counts.values())
    total_agy = sum(agy_counts.values())
    total_all = total_oc + total_agy

    affinity: dict[str, float] = {}
    if total_all > 0:
        for prov, cnt in oc_counts.items():
            global_share = cnt / total_all
            family_share = (cnt / total_oc) if total_oc > 0 else 0.0
            affinity[prov] = round(min(1.0, max(global_share, 0.70 * family_share)), 4)
        for prov, cnt in agy_counts.items():
            global_share = cnt / total_all
            family_share = (cnt / total_agy) if total_agy > 0 else 0.0
            affinity[prov] = round(min(1.0, max(global_share, 0.70 * family_share)), 4)

    snapshot = {
        "computed_at": datetime.fromtimestamp(now_s, tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "computed_at_epoch": int(now_s),
        "window_days": window_days,
        "counts": {**dict(oc_counts), **dict(agy_counts)},
        "affinity": affinity,
    }
    try:
        _atomic_write_json(cache_path, snapshot)
    except OSError:
        pass
    return snapshot


def load_metrics_signals(
    now_s: float,
    cfg: dict[str, float],
) -> tuple[dict[str, float], Counter[str]]:
    """Read tail of headless-runtime-metrics.jsonl for efficiency & anti-herding."""
    metrics_env = os.environ.get("AIDEVOPS_HEADLESS_METRICS_FILE", "").strip()
    metrics_path = Path(metrics_env) if metrics_env else (
        _home() / ".aidevops" / "logs" / "headless-runtime-metrics.jsonl"
    )
    efficiency: dict[str, float] = {}
    recent_dispatches: Counter[str] = Counter()
    if not metrics_path.is_file():
        return efficiency, recent_dispatches

    eff_cutoff = now_s - cfg.get("efficiency_window_days", 14.0) * 86400.0
    herd_cutoff = now_s - cfg.get("anti_herd_window_seconds", 600.0)
    try:
        # Read at most the last 512 KiB to stay fast on large historical logs.
        size = metrics_path.stat().st_size
        with metrics_path.open("rb") as fh:
            if size > 512 * 1024:
                fh.seek(size - 512 * 1024)
                fh.readline()
            lines = fh.read().decode("utf-8", errors="ignore").splitlines()
    except OSError:
        return efficiency, recent_dispatches

    outcomes: dict[str, list[int]] = {}  # model -> [success_or_handoff, total]
    for raw in lines[-600:]:
        if not raw.startswith("{"):
            continue
        try:
            row = json.loads(raw)
        except json.JSONDecodeError:
            continue
        if row.get("role") != "worker":
            continue
        ts = _finite_float(row.get("ts")) or 0.0
        if ts < eff_cutoff:
            continue
        model = str(row.get("model") or "")
        provider = str(row.get("provider") or _extract_provider(model))
        result = str(row.get("result") or "")
        if ts >= herd_cutoff and provider:
            recent_dispatches[provider] += 1
        if not model or result in ("rate_limit", "rate_limit_fast", "quota_exceeded", "watchdog_stall_continue", "service_interruption_continue"):
            continue
        bucket = outcomes.setdefault(model, [0, 0])
        bucket[1] += 1
        if result in ("success", "handoff", "post_pr_handoff") and int(row.get("exit_code") or 0) == 0:
            bucket[0] += 1

    for model, (succ, total) in outcomes.items():
        if total >= 5:
            rate = succ / total
            # Smooth multiplier in [0.60, 1.20]; 75% success = 1.00 neutral.
            efficiency[model] = round(max(0.60, min(1.20, 0.55 + 0.60 * rate)), 4)
    return efficiency, recent_dispatches


def load_last_provider(state_db: Path | None, role: str, tier: str) -> str:
    if not state_db or not state_db.is_file():
        return ""
    try:
        conn = sqlite3.connect(f"file:{state_db}?mode=ro", uri=True, timeout=1.5)
        try:
            cur = conn.cursor()
            for key in (f"{role}:{tier}", role):
                row = cur.execute(
                    "SELECT last_provider FROM provider_rotation WHERE role = ?",
                    (key,),
                ).fetchone()
                if row and row[0]:
                    return str(row[0])
        finally:
            conn.close()
    except sqlite3.Error:
        pass
    return ""


def score_candidates(
    candidates: list[str],
    tier: str,
    role: str = "worker",
    now_s: float | None = None,
    routing_table_path: Path | None = None,
    state_db: Path | None = None,
    refresh_affinity: bool = False,
) -> list[dict[str, Any]]:
    """Score and rank candidates from highest to lowest budget-paced fitness."""
    now = time.time() if now_s is None else now_s
    cfg = load_pacing_config(routing_table_path)
    affinity_snap = snapshot_interactive_affinity(now, cfg, refresh=refresh_affinity)
    affinity_map: dict[str, float] = affinity_snap.get("affinity") or {}
    efficiency_map, recent_dispatches = load_metrics_signals(now, cfg)
    last_provider = load_last_provider(state_db, role, tier)

    quotas = {cand: provider_quota_snapshot(_extract_provider(cand), now) for cand in candidates}
    any_telemetry = (
        any(q.get("known") and q.get("source") != "flat_subscription" for q in quotas.values())
        or bool(affinity_map)
        or bool(efficiency_map)
        or bool(recent_dispatches)
    )

    scored: list[dict[str, Any]] = []
    base_floor = cfg["base_reserve_pct"]
    r_max = cfg["interactive_reserve_max_pct"]
    five_h_guard = cfg["five_hour_guard_pct"]

    for idx, model in enumerate(candidates):
        provider = _extract_provider(model)
        q = quotas[model]
        affinity = float(affinity_map.get(provider, 0.0))
        eff = float(efficiency_map.get(model, 1.0))
        recent = int(recent_dispatches.get(provider, 0))

        if not any_telemetry:
            # Clean environment with zero quota/affinity/metrics telemetry:
            # preserve deterministic configured priority order.
            scored.append({
                "model": model,
                "provider": provider,
                "index": idx,
                "score": 1.0,
                "reserve_pct": base_floor,
                "interactive_affinity": affinity,
                "efficiency": eff,
                "recent_dispatches": recent,
                "quota": q,
                "reserve_protected": False,
                "five_h_guarded": False,
            })
            continue

        hours_left = float(q.get("weekly_hours_left") or (WEEK_HOURS / 2.0))
        t_rem = max(0.0, min(1.0, hours_left / WEEK_HOURS))
        reserve_pct = round(min(70.0, base_floor + affinity * r_max * t_rem), 2)
        weekly_pct = float(q.get("weekly_pct") if q.get("known") else 50.0)
        five_h_pct = _finite_float(q.get("five_h_pct"))
        five_h_active = bool(q.get("five_h_active"))
        five_h_guarded = five_h_active and five_h_pct is not None and five_h_pct <= five_h_guard
        active_seats = max(0, int(q.get("active_seats") or 1))

        reserve_protected = False
        if q.get("source") == "oauth_exhausted" or active_seats == 0:
            raw_pace = 0.0
            reserve_protected = True
        elif q.get("source") == "flat_subscription":
            # Flat-rate subscriptions absorb steady load without outbidding
            # expiring weekly subscriptions that have high burnable surplus.
            raw_pace = max(0.15, 0.85 * (1.0 - 0.40 * affinity))
        else:
            burnable = weekly_pct - reserve_pct
            if burnable <= 0.0:
                reserve_protected = True
                raw_pace = 0.01 * max(0.0, weekly_pct) / 100.0
            else:
                raw_pace = burnable / max(1.0, hours_left)
                if active_seats > 1:
                    raw_pace *= 1.0 + 0.35 * math.log2(active_seats)
                if five_h_guarded:
                    raw_pace *= 0.10
                elif five_h_active and five_h_pct is not None:
                    raw_pace *= 0.75 + 0.25 * max(0.0, min(1.0, five_h_pct / 100.0))

        anti_herd = 1.0 / (1.0 + 0.35 * recent)
        if last_provider and provider == last_provider and len(candidates) > 1:
            anti_herd *= 0.85

        final_score = round(raw_pace * eff * anti_herd, 6)
        scored.append({
            "model": model,
            "provider": provider,
            "index": idx,
            "score": final_score,
            "reserve_pct": reserve_pct,
            "interactive_affinity": affinity,
            "efficiency": eff,
            "recent_dispatches": recent,
            "quota": q,
            "reserve_protected": reserve_protected,
            "five_h_guarded": five_h_guarded,
        })

    scored.sort(key=lambda item: (item["reserve_protected"], item["five_h_guarded"], -item["score"], item["index"]))
    return scored


def _load_tier_candidates(tier: str, routing_table_path: Path | None = None) -> list[str]:
    paths: list[Path] = []
    if routing_table_path:
        paths.append(routing_table_path)
    env_table = os.environ.get("AIDEVOPS_MODEL_ROUTING_TABLE", "").strip()
    if env_table:
        paths.append(Path(env_table))
    scripts_dir = Path(__file__).resolve().parent
    paths.extend([
        scripts_dir.parent / "custom" / "configs" / "model-routing-table.json",
        scripts_dir.parent / "configs" / "model-routing-table.json",
    ])
    for path in paths:
        if not path.is_file():
            continue
        models = ((_read_json(path).get("tiers") or {}).get(tier) or {}).get("models")
        if isinstance(models, list) and models:
            return [str(m) for m in models if isinstance(m, str) and "/" in m]
    return []


def _format_status_human(tier_results: dict[str, list[dict[str, Any]]]) -> str:
    lines = ["Budget-paced provider routing snapshot:"]
    for tier, rows in tier_results.items():
        lines.append(f"  Tier [{tier}]:")
        for row in rows:
            q = row["quota"]
            w_str = f"{q.get('weekly_pct', '?'):.1f}%" if q.get("known") and q.get("weekly_pct") is not None else "unknown"
            f_str = f"{q.get('five_h_pct'):.1f}%" if q.get("five_h_pct") is not None else "-"
            hrs = f"{q.get('weekly_hours_left', 0):.0f}h" if q.get("known") else "-"
            flags = []
            if row["reserve_protected"]:
                flags.append("reserve-protected")
            if row["five_h_guarded"]:
                flags.append("5h-guarded")
            flag_str = f" [{','.join(flags)}]" if flags else ""
            lines.append(
                f"    {row['model']}: score={row['score']:.3f} weekly={w_str} ({hrs}) "
                f"5h={f_str} seats={q.get('active_seats', 1)} "
                f"interactive={row['interactive_affinity']:.2f} reserve={row['reserve_pct']:.1f}% "
                f"eff={row['efficiency']:.2f} recent10m={row['recent_dispatches']}{flag_str}"
            )
    return "\n".join(lines)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Budget-paced provider/model selector")
    sub = parser.add_subparsers(dest="cmd", required=True)

    sel = sub.add_parser("select", help="Select best candidate from comma-separated healthy list")
    sel.add_argument("--tier", default="standard")
    sel.add_argument("--role", default="worker")
    sel.add_argument("--candidates", required=True, help="Comma-separated healthy provider/model list")
    sel.add_argument("--state-db", default="")
    sel.add_argument("--routing-table", default="")
    sel.add_argument("--json", action="store_true")

    st = sub.add_parser("status", help="Inspect live quota, interactive affinity, and pacing scores")
    st.add_argument("--tier", default="", help="Single tier (default: simple, standard, thinking)")
    st.add_argument("--role", default="worker")
    st.add_argument("--state-db", default="")
    st.add_argument("--routing-table", default="")
    st.add_argument("--refresh-affinity", action="store_true")
    st.add_argument("--json", action="store_true")

    args = parser.parse_args(argv)
    rt_path = Path(args.routing_table) if args.routing_table else None
    db_path = Path(args.state_db) if args.state_db else None

    if args.cmd == "select":
        candidates = [c.strip() for c in args.candidates.split(",") if c.strip()]
        if not candidates:
            return 1
        ranked = score_candidates(
            candidates,
            tier=args.tier,
            role=args.role,
            routing_table_path=rt_path,
            state_db=db_path,
        )
        if args.json:
            print(json.dumps({"selected": ranked[0]["model"], "ranked": ranked}, indent=2))
        else:
            print(ranked[0]["model"])
        return 0

    tiers = [args.tier] if args.tier else ["simple", "standard", "thinking"]
    results: dict[str, list[dict[str, Any]]] = {}
    for idx, t in enumerate(tiers):
        cands = _load_tier_candidates(t, rt_path)
        if not cands:
            continue
        results[t] = score_candidates(
            cands,
            tier=t,
            role=args.role,
            routing_table_path=rt_path,
            state_db=db_path,
            refresh_affinity=(args.refresh_affinity and idx == 0),
        )
    if args.json:
        print(json.dumps({"tiers": results}, indent=2))
    else:
        print(_format_status_human(results))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
