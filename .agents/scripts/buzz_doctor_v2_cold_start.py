# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Read-only OpenCode V2 log cold-start latency scanner for Buzz doctor (GH#43457)."""

from __future__ import annotations

from dataclasses import dataclass
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import re
import time
from typing import Any

from buzz_doctor_worktrees import expand_path
from opencode_db_compat import v2_data_dir

DEFAULT_SESSION_OPEN_BOUND_MS = 60_000
WARN_BOUND_RATIO = 0.5
_MAX_LOG_READ_BYTES = 8 * 1024 * 1024
_SERVE_PAIR_MAX_DELTA_MS = 15_000
_MIN_PAIR_WINDOW_MS = 300_000

_TIMESTAMP_RE = re.compile(r"\btimestamp=(\S+)")
_RUN_RE = re.compile(r"\brun=([A-Za-z0-9._-]+)")
_MESSAGE_RE = re.compile(r'\b(?:message|msg)=("(?:[^"\\]|\\.)*"|\S+)')
_ARGS_RE = re.compile(r'\bargs=("\[(?:[^"\\]|\\.)*\]"|\[[^\s\]]*\])')
_SERVER_RE = re.compile(r"\bserver=([A-Za-z0-9._-]+)")
_DIRECTORY_RE = re.compile(r'\bdirectory=("\S+"|\S+)')
_CONST_MS_RE = re.compile(r"\bconst\s+([A-Z][A-Z0-9_]*_TIMEOUT_MS)\s*=\s*([0-9_]+)\s*;")
_SESSION_NEW_TIMEOUT_RE = re.compile(
    r'"session/new"[\s\S]{0,600}?\b([A-Z][A-Z0-9_]*_TIMEOUT_MS)\b'
)


@dataclass
class _ColdStartAttempt:
    start_ts_ms: int
    acp_run: str
    server_run: str = ""
    directory: str = ""
    member: str = ""
    connected_ts_ms: int | None = None
    shutdown_seen: bool = False


def empty_v2_cold_start_summary(
    bound_ms: int = DEFAULT_SESSION_OPEN_BOUND_MS,
) -> dict[str, Any]:
    return {
        "log_scanned": False,
        "session_open_bound_ms": bound_ms,
        "warn_threshold_ms": int(bound_ms * WARN_BOUND_RATIO),
        "acp_starts": 0,
        "connected_starts": 0,
        "missing_mcp_starts": 0,
        "agents": {},
    }


def v2_log_path(home: Path) -> Path:
    configured = os.environ.get("AIDEVOPS_OPENCODE_V2_LOG", "").strip()
    if configured:
        return expand_path(configured)
    return v2_data_dir(home) / "opencode" / "log" / "opencode.log"


def _read_regular_text(path: Path, max_bytes: int = 0) -> str | None:
    try:
        if path.is_symlink() or not path.is_file():
            return None
        if max_bytes <= 0:
            return path.read_text(encoding="utf-8", errors="replace")
        size = path.stat().st_size
        with path.open("rb") as handle:
            if size > max_bytes:
                handle.seek(size - max_bytes)
                handle.readline()  # discard partial leading line
            raw = handle.read()
        return raw.decode("utf-8", errors="replace")
    except OSError:
        return None


def load_session_open_bound_ms(home: Path, agents_dir: Path | None = None) -> int:
    candidates: list[Path] = []
    if agents_dir is not None:
        candidates.append(agents_dir / "plugins" / "buzz-aidevops" / "plugin.js")
    candidates.append(home / ".aidevops" / "plugins" / "buzz-aidevops" / "plugin.js")
    for plugin_path in candidates:
        text = _read_regular_text(plugin_path)
        if not text:
            continue
        constants = {
            name: int(raw_val.replace("_", ""))
            for name, raw_val in _CONST_MS_RE.findall(text)
            if raw_val.replace("_", "").isdigit()
        }
        session_match = _SESSION_NEW_TIMEOUT_RE.search(text)
        if session_match and session_match.group(1) in constants:
            return max(1_000, constants[session_match.group(1)])
        if "REQUEST_TIMEOUT_MS" in constants:
            return max(1_000, constants["REQUEST_TIMEOUT_MS"])
    return DEFAULT_SESSION_OPEN_BOUND_MS


def _canonical_path(raw: str) -> str:
    try:
        return os.path.realpath(raw)
    except OSError:
        return raw


def _build_worktree_matcher(
    worktrees: list[str], member_by_worktree: dict[str, str] | None
) -> list[tuple[str, str]]:
    mapping = member_by_worktree or {}
    entries = {
        _canonical_path(wt): mapping.get(_canonical_path(wt)) or mapping.get(wt) or Path(wt).name
        for wt in worktrees
        if wt
    }
    return sorted(entries.items(), key=lambda item: len(item[0]), reverse=True)


def _match_member(directory: str, matchers: list[tuple[str, str]]) -> str | None:
    if not directory:
        return None
    real_dir = _canonical_path(directory)
    for real_wt, member in matchers:
        if real_dir == real_wt or real_dir.startswith(real_wt + os.sep):
            return member
    return None


def _parse_timestamp_ms(line: str) -> int | None:
    match = _TIMESTAMP_RE.search(line)
    if not match:
        return None
    raw = match.group(1).strip()
    if raw.endswith("Z"):
        raw = raw[:-1] + "+00:00"
    try:
        dt = datetime.fromisoformat(raw)
    except ValueError:
        return None
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=timezone.utc)
    return int(dt.timestamp() * 1000)


def _unquote_token(raw: str) -> str:
    if len(raw) >= 2 and raw[0] == '"' and raw[-1] == '"':
        try:
            decoded = json.loads(raw)
            return decoded if isinstance(decoded, str) else raw[1:-1]
        except ValueError:
            return raw[1:-1]
    return raw


def _extract_message(line: str) -> str:
    match = _MESSAGE_RE.search(line)
    return _unquote_token(match.group(1)) if match else ""


def _extract_args(line: str) -> list[str]:
    match = _ARGS_RE.search(line)
    if not match:
        return []
    raw = match.group(1)
    if raw.startswith('"'):
        raw = _unquote_token(raw)
    try:
        parsed = json.loads(raw)
    except ValueError:
        return []
    return [str(item) for item in parsed] if isinstance(parsed, list) else []


def _extract_field(pattern: re.Pattern[str], line: str) -> str:
    match = pattern.search(line)
    return _unquote_token(match.group(1)) if match else ""


def _attach_serve_run(attempts: list[_ColdStartAttempt], ts_ms: int, run_id: str) -> None:
    if not run_id:
        return
    for attempt in reversed(attempts):
        if attempt.connected_ts_ms is not None or attempt.server_run:
            continue
        if 0 <= ts_ms - attempt.start_ts_ms <= _SERVE_PAIR_MAX_DELTA_MS:
            attempt.server_run = run_id
            return


def _attach_location_member(
    attempts: list[_ColdStartAttempt],
    ts_ms: int,
    run_id: str,
    directory: str,
    matchers: list[tuple[str, str]],
    bound_ms: int,
) -> None:
    member = _match_member(directory, matchers)
    if not member:
        return
    for attempt in reversed(attempts):
        if attempt.connected_ts_ms is not None:
            continue
        if run_id and run_id in {attempt.server_run, attempt.acp_run}:
            attempt.directory = directory
            attempt.member = member
            return
    for attempt in reversed(attempts):
        if attempt.connected_ts_ms is None and not attempt.member and 0 <= ts_ms - attempt.start_ts_ms <= bound_ms:
            attempt.directory = directory
            attempt.member = member
            return


def _find_attempt_for_connect(
    attempts: list[_ColdStartAttempt],
    ts_ms: int,
    run_id: str,
    member: str | None,
    pair_window_ms: int,
) -> _ColdStartAttempt | None:
    pending = [
        a for a in attempts if a.connected_ts_ms is None and 0 <= ts_ms - a.start_ts_ms <= pair_window_ms
    ]
    if not pending:
        return None
    if run_id:
        for attempt in reversed(pending):
            if run_id in {attempt.server_run, attempt.acp_run}:
                return attempt
    if member:
        for attempt in pending:
            if attempt.member == member:
                return attempt
    for attempt in pending:
        if not attempt.member:
            return attempt
    return pending[0]


def _mark_shutdown(attempts: list[_ColdStartAttempt], run_id: str) -> None:
    if not run_id:
        return
    for attempt in reversed(attempts):
        if attempt.connected_ts_ms is None and run_id in {attempt.server_run, attempt.acp_run}:
            attempt.shutdown_seen = True
            return


def _parse_cold_start_attempts(
    log_text: str,
    matchers: list[tuple[str, str]],
    cutoff_ms: int,
    bound_ms: int,
) -> list[_ColdStartAttempt]:
    pair_window_ms = max(bound_ms * 3, _MIN_PAIR_WINDOW_MS)
    scan_floor_ms = cutoff_ms - pair_window_ms
    attempts: list[_ColdStartAttempt] = []
    connected_runs: set[str] = set()

    for line in log_text.splitlines():
        if "timestamp=" not in line:
            continue
        ts_ms = _parse_timestamp_ms(line)
        if ts_ms is None or ts_ms < scan_floor_ms:
            continue
        msg = _extract_message(line)
        if not msg:
            continue
        run_id = _extract_field(_RUN_RE, line)
        if msg == "cli starting":
            args = _extract_args(line)
            if args == ["acp"]:
                attempts.append(_ColdStartAttempt(start_ts_ms=ts_ms, acp_run=run_id))
            elif args and args[0] == "serve" and "--stdio" in args:
                _attach_serve_run(attempts, ts_ms, run_id)
        elif msg == "location services booted":
            directory = _extract_field(_DIRECTORY_RE, line)
            _attach_location_member(attempts, ts_ms, run_id, directory, matchers, pair_window_ms)
        elif msg == "mcp connected" and _extract_field(_SERVER_RE, line) == "buzz":
            if run_id and run_id in connected_runs:
                continue
            directory = _extract_field(_DIRECTORY_RE, line)
            member = _match_member(directory, matchers)
            target = _find_attempt_for_connect(attempts, ts_ms, run_id, member, pair_window_ms)
            if target is None:
                continue
            target.connected_ts_ms = ts_ms
            if directory:
                target.directory = directory
            target.member = member or target.member or (Path(directory).name if directory else "v2-acp")
            if run_id:
                connected_runs.add(run_id)
        elif msg == "shutdown started":
            _mark_shutdown(attempts, run_id)

    return [
        attempt
        for attempt in attempts
        if attempt.start_ts_ms >= cutoff_ms
        or (attempt.connected_ts_ms is not None and attempt.connected_ts_ms >= cutoff_ms)
    ]


def _classify_agent_attempts(
    agent: str,
    agent_attempts: list[_ColdStartAttempt],
    now_ms: int,
    bound_ms: int,
    warn_ms: int,
    window_hours: int,
) -> tuple[dict[str, Any], list[dict[str, Any]]]:
    connected_latencies: list[int] = []
    missing_mcp = 0
    latest_status = "in_progress"
    total = len(agent_attempts)

    for idx, attempt in enumerate(agent_attempts):
        if attempt.connected_ts_ms is not None:
            latency = max(0, attempt.connected_ts_ms - attempt.start_ts_ms)
            connected_latencies.append(latency)
            latest_status = "slow" if latency >= warn_ms else "ok"
            continue
        has_later_start = idx < total - 1
        timed_out = (now_ms - attempt.start_ts_ms) >= bound_ms
        if has_later_start or timed_out or attempt.shutdown_seen:
            missing_mcp += 1
            latest_status = "missing_mcp"
        else:
            latest_status = "in_progress"

    latest_latency_ms = connected_latencies[-1] if connected_latencies else None
    max_latency_ms = max(connected_latencies) if connected_latencies else None
    entry: dict[str, Any] = {
        "starts": total,
        "connected": len(connected_latencies),
        "missing_mcp": missing_mcp,
        "latest_latency_ms": latest_latency_ms,
        "max_latency_ms": max_latency_ms,
        "latest_status": latest_status,
    }
    findings: list[dict[str, Any]] = []
    if missing_mcp > 0:
        findings.append(
            {
                "category": "telemetry",
                "severity": "error",
                "target": agent,
                "summary": (
                    f"V2 Buzz agent {agent} had {missing_mcp} cold ACP start(s) without "
                    f"`mcp connected server=buzz` in the last {window_hours}h"
                ),
                "repairable": False,
                "action": (
                    "Inspect `~/.aidevops/runtimes/opencode-v2/data/opencode/log/opencode.log` "
                    "for plugin load failures or slow cold starts and restart the Buzz agent"
                ),
            }
        )
    if latest_latency_ms is not None and latest_latency_ms >= warn_ms:
        findings.append(
            {
                "category": "telemetry",
                "severity": "warning",
                "target": agent,
                "summary": (
                    f"V2 Buzz agent {agent} cold-start session/new latency was "
                    f"{latest_latency_ms / 1000:.1f}s (>= 50% of {bound_ms / 1000:.0f}s "
                    f"session-open bound) in the last {window_hours}h"
                ),
                "repairable": False,
                "action": (
                    "Inspect `~/.aidevops/runtimes/opencode-v2/data/opencode/log/opencode.log` "
                    "for slow location boot or plugin watchers during ACP cold start"
                ),
            }
        )
    return entry, findings


def scan_v2_cold_start_log(
    home: Path,
    window_hours: int,
    worktrees: list[str],
    member_by_worktree: dict[str, str] | None,
    *,
    agents_dir: Path | None = None,
    now_ms: int | None = None,
) -> tuple[list[dict[str, Any]], dict[str, Any]]:
    bound_ms = load_session_open_bound_ms(home, agents_dir)
    summary = empty_v2_cold_start_summary(bound_ms)
    log_text = _read_regular_text(v2_log_path(home), max_bytes=_MAX_LOG_READ_BYTES)
    if log_text is None:
        return [], summary

    summary["log_scanned"] = True
    current_ms = int(time.time() * 1000) if now_ms is None else now_ms
    cutoff_ms = current_ms - window_hours * 3600 * 1000
    matchers = _build_worktree_matcher(worktrees, member_by_worktree)
    attempts = _parse_cold_start_attempts(log_text, matchers, cutoff_ms, bound_ms)
    if not attempts:
        return [], summary

    by_agent: dict[str, list[_ColdStartAttempt]] = {}
    for attempt in attempts:
        agent_key = attempt.member or "v2-acp"
        by_agent.setdefault(agent_key, []).append(attempt)

    warn_ms = summary["warn_threshold_ms"]
    findings: list[dict[str, Any]] = []
    agents_summary: dict[str, dict[str, Any]] = {}
    for agent_key in sorted(by_agent):
        entry, agent_findings = _classify_agent_attempts(
            agent_key,
            by_agent[agent_key],
            current_ms,
            bound_ms,
            warn_ms,
            window_hours,
        )
        agents_summary[agent_key] = entry
        findings.extend(agent_findings)

    summary.update(
        {
            "acp_starts": sum(item["starts"] for item in agents_summary.values()),
            "connected_starts": sum(item["connected"] for item in agents_summary.values()),
            "missing_mcp_starts": sum(item["missing_mcp"] for item in agents_summary.values()),
            "agents": agents_summary,
        }
    )
    return findings, summary
