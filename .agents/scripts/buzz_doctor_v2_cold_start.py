# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Correlate OpenCode V2 ACP cold-start events for Buzz doctor (GH#43457)."""

from __future__ import annotations

from dataclasses import dataclass, field
from pathlib import Path
import time
from typing import Any

from buzz_doctor_v2_findings import cold_start_findings_for_agent
from buzz_doctor_v2_log_parse import (
    MAX_LOG_READ_BYTES,
    build_worktree_matcher,
    empty_v2_cold_start_summary,
    load_session_open_bound_ms,
    match_worktree_member,
    parse_v2_log_event,
    read_regular_text,
    v2_log_path,
)

_SERVE_PAIR_MAX_DELTA_MS = 15_000
_MIN_PAIR_WINDOW_MS = 300_000


@dataclass
class _ScanContext:
    matchers: list[tuple[str, str]]
    pair_window_ms: int
    attempts: list[dict[str, Any]] = field(default_factory=list)
    connected_runs: set[str] = field(default_factory=set)


def _pending_by_run(attempts: list[dict[str, Any]], run_id: str) -> dict[str, Any] | None:
    if not run_id:
        return None
    return next(
        (a for a in reversed(attempts) if a["connected_ts_ms"] is None and run_id in {a["server_run"], a["acp_run"]}),
        None,
    )


def _handle_cli_starting(ctx: _ScanContext, event: dict[str, Any]) -> None:
    args, ts_ms, run_id = event["args"], event["ts_ms"], event["run_id"]
    if args == ["acp"]:
        ctx.attempts.append(
            {"start_ts_ms": ts_ms, "acp_run": run_id, "server_run": "", "member": "", "connected_ts_ms": None, "shutdown_seen": False}
        )
        return
    if not (run_id and args and args[0] == "serve" and "--stdio" in args):
        return
    target = next(
        (
            a
            for a in reversed(ctx.attempts)
            if a["connected_ts_ms"] is None
            and not a["server_run"]
            and 0 <= ts_ms - a["start_ts_ms"] <= _SERVE_PAIR_MAX_DELTA_MS
        ),
        None,
    )
    if target is not None:
        target["server_run"] = run_id


def _handle_location_booted(ctx: _ScanContext, event: dict[str, Any]) -> None:
    member = match_worktree_member(event["directory"], ctx.matchers)
    if not member:
        return
    ts_ms = event["ts_ms"]
    target = _pending_by_run(ctx.attempts, event["run_id"]) or next(
        (
            a
            for a in reversed(ctx.attempts)
            if a["connected_ts_ms"] is None
            and not a["member"]
            and 0 <= ts_ms - a["start_ts_ms"] <= ctx.pair_window_ms
        ),
        None,
    )
    if target is not None:
        target["member"] = member


def _handle_mcp_connected(ctx: _ScanContext, event: dict[str, Any]) -> None:
    run_id, ts_ms = event["run_id"], event["ts_ms"]
    if event["server"] != "buzz" or (run_id and run_id in ctx.connected_runs):
        return
    pending = [
        a for a in ctx.attempts if a["connected_ts_ms"] is None and 0 <= ts_ms - a["start_ts_ms"] <= ctx.pair_window_ms
    ]
    if not pending:
        return
    directory = event["directory"]
    member = match_worktree_member(directory, ctx.matchers)
    target = (
        _pending_by_run(pending, run_id)
        or (next((a for a in pending if a["member"] == member), None) if member else None)
        or next((a for a in pending if not a["member"]), pending[0])
    )
    target["connected_ts_ms"] = ts_ms
    target["member"] = member or target["member"] or (Path(directory).name if directory else "v2-acp")
    if run_id:
        ctx.connected_runs.add(run_id)


def _handle_shutdown(ctx: _ScanContext, event: dict[str, Any]) -> None:
    target = _pending_by_run(ctx.attempts, event["run_id"])
    if target is not None:
        target["shutdown_seen"] = True


_EVENT_HANDLERS = {
    "cli starting": _handle_cli_starting,
    "location services booted": _handle_location_booted,
    "mcp connected": _handle_mcp_connected,
    "shutdown started": _handle_shutdown,
}


def _summarize_agent(
    agent_attempts: list[dict[str, Any]], now_ms: int, bound_ms: int, warn_ms: int
) -> dict[str, Any]:
    latencies: list[int] = []
    missing_mcp = 0
    latest_status = "in_progress"
    last_idx = len(agent_attempts) - 1
    for idx, attempt in enumerate(agent_attempts):
        connected = attempt["connected_ts_ms"]
        if connected is not None:
            latency = max(0, connected - attempt["start_ts_ms"])
            latencies.append(latency)
            latest_status = "slow" if latency >= warn_ms else "ok"
        elif idx < last_idx or (now_ms - attempt["start_ts_ms"]) >= bound_ms or attempt["shutdown_seen"]:
            missing_mcp += 1
            latest_status = "missing_mcp"
        else:
            latest_status = "in_progress"
    return {
        "starts": len(agent_attempts),
        "connected": len(latencies),
        "missing_mcp": missing_mcp,
        "latest_latency_ms": latencies[-1] if latencies else None,
        "max_latency_ms": max(latencies) if latencies else None,
        "latest_status": latest_status,
    }


def scan_v2_cold_start_log(
    home: Path,
    window_hours: int,
    worktrees: list[str],
    member_by_worktree: dict[str, str] | None = None,
    agents_dir: Path | None = None,
) -> tuple[list[dict[str, Any]], dict[str, Any]]:
    bound_ms = load_session_open_bound_ms(home, agents_dir)
    summary = empty_v2_cold_start_summary(bound_ms)
    log_text = read_regular_text(v2_log_path(home), max_bytes=MAX_LOG_READ_BYTES)
    if log_text is None:
        return [], summary

    summary["log_scanned"] = True
    now_ms = int(time.time() * 1000)
    cutoff_ms = now_ms - window_hours * 3600 * 1000
    pair_window_ms = max(bound_ms * 3, _MIN_PAIR_WINDOW_MS)
    ctx = _ScanContext(build_worktree_matcher(worktrees, member_by_worktree), pair_window_ms)
    scan_floor_ms = cutoff_ms - pair_window_ms
    for line in log_text.splitlines():
        event = parse_v2_log_event(line, scan_floor_ms)
        if event is not None:
            _EVENT_HANDLERS[event["msg"]](ctx, event)

    by_agent: dict[str, list[dict[str, Any]]] = {}
    for attempt in ctx.attempts:
        connected = attempt["connected_ts_ms"]
        if attempt["start_ts_ms"] >= cutoff_ms or (connected is not None and connected >= cutoff_ms):
            by_agent.setdefault(attempt["member"] or "v2-acp", []).append(attempt)

    findings: list[dict[str, Any]] = []
    agents: dict[str, dict[str, Any]] = {}
    for agent in sorted(by_agent):
        entry = _summarize_agent(by_agent[agent], now_ms, bound_ms, summary["warn_threshold_ms"])
        agents[agent] = entry
        findings.extend(cold_start_findings_for_agent(agent, entry, summary, window_hours))

    summary.update(
        {
            "acp_starts": sum(item["starts"] for item in agents.values()),
            "connected_starts": sum(item["connected"] for item in agents.values()),
            "missing_mcp_starts": sum(item["missing_mcp"] for item in agents.values()),
            "agents": agents,
        }
    )
    return findings, summary
