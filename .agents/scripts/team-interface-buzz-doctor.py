#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Diagnose and safely self-repair Buzz Desktop agent health (GH#42095)."""

from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import sys
from typing import Any

SCRIPT_DIR = Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

from buzz_doctor_runtime import (  # noqa: E402
    apply_safe_repairs,
    check_acp_processes,
    check_plugin_version,
)
from buzz_doctor_telemetry import (  # noqa: E402
    check_shard_telemetry,
    deduplicate_alert_state,
)
from buzz_doctor_worktrees import (  # noqa: E402
    check_registry_reuse,
    expand_path,
    parse_worktree_members,
    parse_worktree_status,
    run_worktree_helper,
)

DEFAULT_WINDOW_HOURS = 24


def _collect_worktree_findings(
    summary_only: bool,
) -> tuple[list[dict[str, Any]], list[str], dict[str, str], bool]:
    wt_rc, wt_out, wt_err = run_worktree_helper(["status"], timeout=3.0 if summary_only else 5.0)
    wt_findings, worktrees, has_unlocked = parse_worktree_status(wt_out)
    member_by_worktree = parse_worktree_members(wt_out)
    if wt_rc not in {0, 1} and wt_err:
        wt_findings.append(
            {
                "category": "worktrees",
                "severity": "warning",
                "target": "team-interface-buzz-worktree.sh",
                "summary": f"worktree status check failed: {wt_err.strip()}",
                "repairable": False,
                "action": "Run `aidevops buzz worktrees status`",
            }
        )
    return wt_findings, worktrees, member_by_worktree, has_unlocked


def run_doctor(fix: bool, summary_only: bool, window_hours: int) -> dict[str, Any]:
    home = Path.home()
    agents_dir = expand_path(
        os.environ.get("AIDEVOPS_BUZZ_AGENTS_DIR", str(home / ".aidevops" / "agents"))
    )
    wt_findings, worktrees, member_by_worktree, has_unlocked = _collect_worktree_findings(summary_only)
    proc_findings, repair_targets = check_acp_processes(agents_dir)
    plugin_findings = check_plugin_version(home, agents_dir)

    repairs: list[str] = []
    if fix and not summary_only and (has_unlocked or repair_targets):
        repairs = apply_safe_repairs(has_unlocked, repair_targets)
        if has_unlocked:
            _, wt_out, _ = run_worktree_helper(["status"], timeout=5.0)
            wt_findings, worktrees, _ = parse_worktree_status(wt_out)
            member_by_worktree = parse_worktree_members(wt_out)
        if repair_targets and not os.environ.get("AIDEVOPS_BUZZ_DOCTOR_PROCESS_FIXTURE", "").strip():
            proc_findings, _ = check_acp_processes(agents_dir)

    registry_findings = [] if summary_only else check_registry_reuse(worktrees, home)
    telemetry_findings, telemetry_stats = (
        ([], {})
        if summary_only
        else check_shard_telemetry(
            home,
            window_hours,
            worktrees=worktrees,
            member_by_worktree=member_by_worktree,
            agents_dir=agents_dir,
        )
    )
    findings = [*wt_findings, *registry_findings, *proc_findings, *plugin_findings, *telemetry_findings]
    deduplicated = False if summary_only else deduplicate_alert_state(home, findings)
    return {
        "schema_version": 1,
        "ok": len(findings) == 0,
        "fix_applied": fix,
        "repairs": repairs,
        "findings": findings,
        "alert_deduplicated": deduplicated,
        "telemetry": telemetry_stats,
    }


def _print_summary(report: dict[str, Any]) -> None:
    findings = report["findings"]
    if not findings:
        print("Buzz health: ok")
        return
    categories = sorted({item["category"] for item in findings})
    print(
        f"Buzz health: {len(findings)} attention item(s) "
        f"({', '.join(categories)}; run: aidevops buzz doctor)"
    )


def _print_v2_cold_start(report: dict[str, Any]) -> None:
    cold_start = report.get("telemetry", {}).get("v2_cold_start")
    if not isinstance(cold_start, dict):
        return
    agents = cold_start.get("agents")
    if not isinstance(agents, dict) or not agents:
        return
    bound_s = cold_start.get("session_open_bound_ms", 60_000) / 1000
    warn_s = cold_start.get("warn_threshold_ms", 30_000) / 1000
    print(f"V2 ACP cold-start latency (bound: {bound_s:.0f}s, warn >= {warn_s:.0f}s):")
    for agent, info in sorted(agents.items()):
        latest_ms = info.get("latest_latency_ms")
        status = info.get("latest_status", "unknown")
        missing = int(info.get("missing_mcp", 0) or 0)
        if isinstance(latest_ms, int):
            suffix = f", {missing} missing mcp" if missing else ""
            print(f"  - {agent}: {latest_ms / 1000:.1f}s (latest, {status}{suffix})")
        elif missing:
            print(f"  - {agent}: missing `mcp connected server=buzz` ({missing} failed start(s))")
        else:
            print(f"  - {agent}: cold start in progress")


def _print_human(report: dict[str, Any]) -> None:
    if report["repairs"]:
        print("Repairs applied:")
        for line in report["repairs"]:
            print(f"  - {line}")
    findings = report["findings"]
    if not findings:
        print("Buzz doctor: healthy (0 issues detected)")
        _print_v2_cold_start(report)
        return
    print(f"Buzz doctor: {len(findings)} issue(s) need attention")
    for item in findings:
        print(f"  [{item['severity']}] ({item['category']}) {item['summary']}")
        print(f"    -> {item['action']}")
    _print_v2_cold_start(report)
    if report["alert_deduplicated"]:
        print("Note: identical findings were already reported in the previous check.")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        prog="aidevops buzz doctor",
        description="Inspect Buzz agent worktrees, ACP processes, lifecycle registry, plugin version, and shard error rates.",
    )
    parser.add_argument(
        "--fix",
        action="store_true",
        help="Apply safe bounded repairs (relock unlocked homes, SIGTERM dead-cwd/stale-bundle ACP processes).",
    )
    parser.add_argument("--json", action="store_true", help="Emit machine-readable JSON output.")
    parser.add_argument(
        "--summary",
        action="store_true",
        help="Emit a fast single-line status summary for `aidevops buzz status`.",
    )
    parser.add_argument(
        "--window-hours",
        type=int,
        default=DEFAULT_WINDOW_HOURS,
        help="Telemetry lookback window in hours (default: 24).",
    )
    args = parser.parse_args(argv)
    window_hours = max(1, min(args.window_hours, 168))
    report = run_doctor(fix=args.fix, summary_only=args.summary, window_hours=window_hours)
    if args.summary:
        _print_summary(report)
        return 0
    if args.json:
        print(json.dumps(report, indent=2, sort_keys=True))
    else:
        _print_human(report)
    return 0 if report["ok"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
