# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Expected-route lookup and finding builders for Buzz doctor V2 telemetry (GH#42864)."""

from __future__ import annotations

import json
import os
from pathlib import Path
import re
from typing import Any

from buzz_doctor_worktrees import expand_path

POLICY_BLOCK_RE = re.compile(r"(?:^|\n|\b)BLOCKED(?:\s+by\b|\s*:)", re.IGNORECASE)
HIGH_ERROR_RATE_THRESHOLD = 0.30
HIGH_ERROR_MIN_CALLS = 5
HIGH_POLICY_BLOCK_THRESHOLD = 3
HIGH_INSTRUCTION_RELOAD_THRESHOLD = 3


def classify_tool_status(status: Any, error_text: str) -> tuple[int, int, int]:
    if status == "completed":
        return 1, 0, 0
    if status == "error":
        blocked = 1 if POLICY_BLOCK_RE.search(error_text) else 0
        return 1, 1, blocked
    return 0, 0, 0


def is_anomalous_tool_counts(total: int, failed: int, blocked: int) -> bool:
    if blocked >= HIGH_POLICY_BLOCK_THRESHOLD:
        return True
    return total >= HIGH_ERROR_MIN_CALLS and (failed / total) >= HIGH_ERROR_RATE_THRESHOLD


def _read_regular_json(path: Path) -> dict[str, Any] | None:
    try:
        if path.is_symlink() or not path.is_file():
            return None
        parsed = json.loads(path.read_text(encoding="utf-8"))
        return parsed if isinstance(parsed, dict) else None
    except (OSError, ValueError):
        return None


def _v2_config_path(home: Path) -> Path:
    env_candidates = (
        ("AIDEVOPS_OPENCODE_V2_CONFIG", ()),
        ("AIDEVOPS_OPENCODE_V2_CONFIG_DIR", ("opencode.json",)),
        ("AIDEVOPS_OPENCODE_V2_CONFIG_HOME", ("opencode", "opencode.json")),
        ("AIDEVOPS_OPENCODE_V2_ROOT", ("config", "opencode", "opencode.json")),
    )
    for var_name, suffix in env_candidates:
        raw = os.environ.get(var_name, "").strip()
        if raw:
            return expand_path(raw).joinpath(*suffix)
    return home / ".aidevops" / "runtimes" / "opencode-v2" / "config" / "opencode" / "opencode.json"


def load_expected_v2_defaults(home: Path) -> tuple[str, str]:
    cfg = _read_regular_json(_v2_config_path(home))
    if cfg is None:
        return "", ""
    agent = str(cfg.get("default_agent") or "Build+").strip()
    model = str(cfg.get("model") or "").strip()
    if model:
        return agent, model
    agents = cfg.get("agents")
    profile = agents.get(agent) if isinstance(agents, dict) else None
    return agent, str(profile.get("model") or "").strip() if isinstance(profile, dict) else ""


def load_member_model_pins(home: Path) -> dict[str, str]:
    configured = os.environ.get("AIDEVOPS_TEAM_MODEL_PINS_FILE", "").strip()
    pin_path = expand_path(configured) if configured else home / ".config" / "aidevops" / "buzz-model-pins.json"
    doc = _read_regular_json(pin_path)
    if not doc or doc.get("version") != 1 or not isinstance(doc.get("pins"), dict):
        return {}
    return {
        k.strip().lower(): v.strip()
        for k, v in doc["pins"].items()
        if isinstance(k, str) and isinstance(v, str) and k.strip() and v.strip()
    }


def _tool_anomaly_finding(member: str, bucket: dict[str, Any], window_hours: int) -> dict[str, Any] | None:
    if not is_anomalous_tool_counts(bucket["tool_calls"], bucket["tool_errors"], bucket["policy_blocks"]):
        return None
    return {
        "category": "telemetry",
        "severity": "warning",
        "target": member,
        "summary": (
            f"V2 Buzz member {member} had {bucket['tool_errors']}/{bucket['tool_calls']} "
            f"failed tool calls ({bucket['policy_blocks']} policy-blocked) in the last {window_hours}h"
        ),
        "repairable": False,
        "action": "Review recent tool refusals in the shared OpenCode V2 database for this Buzz member",
    }


def _route_drift_finding(member: str, bucket: dict[str, Any], window_hours: int) -> dict[str, Any] | None:
    exp_model = bucket["expected_model"]
    exp_agent = bucket["expected_agent"]
    obs_models = bucket["observed_models"]
    obs_agents = bucket["observed_agents"]
    if not (
        (exp_model and any(m != exp_model for m in obs_models))
        or (exp_agent and any(a != exp_agent for a in obs_agents))
    ):
        return None
    return {
        "category": "telemetry",
        "severity": "warning",
        "target": member,
        "summary": (
            f"V2 Buzz member {member} executed root turns on unexpected route "
            f"(observed models={','.join(obs_models) or 'none'}, "
            f"agents={','.join(obs_agents) or 'none'}; "
            f"expected {exp_agent or 'any'}/{exp_model or 'any'}) in the last {window_hours}h"
        ),
        "repairable": False,
        "action": "Restart this Buzz agent so OpenCode V2 ACP binds the configured route, or check `aidevops buzz model-pin list`",
    }


def _instruction_reload_finding(member: str, bucket: dict[str, Any], window_hours: int) -> dict[str, Any] | None:
    if bucket["instruction_reloads"] < HIGH_INSTRUCTION_RELOAD_THRESHOLD:
        return None
    return {
        "category": "telemetry",
        "severity": "warning",
        "target": member,
        "summary": (
            f"V2 Buzz member {member} recorded {bucket['instruction_reloads']} "
            f"instruction reloads in the last {window_hours}h"
        ),
        "repairable": False,
        "action": "Verify <v2-config>/opencode/AGENTS.md is a stable non-symlink file via `aidevops setup`",
    }


def finalize_v2_findings(
    buckets: dict[str, dict[str, Any]], window_hours: int
) -> tuple[list[dict[str, Any]], dict[str, dict[str, Any]]]:
    findings: list[dict[str, Any]] = []
    public_members: dict[str, dict[str, Any]] = {}
    for member, bucket in sorted(buckets.items()):
        bucket["observed_models"] = sorted(bucket.pop("_observed_models"))
        bucket["observed_agents"] = sorted(bucket.pop("_observed_agents"))
        session_tokens = bucket.pop("_session_tokens")
        if bucket["input_tokens"] == 0 and session_tokens > 0:
            bucket["input_tokens"] = session_tokens
        public_members[member] = bucket
        for builder in (_tool_anomaly_finding, _route_drift_finding, _instruction_reload_finding):
            item = builder(member, bucket, window_hours)
            if item is not None:
                findings.append(item)
    return findings, public_members


def cold_start_findings_for_agent(
    agent: str, entry: dict[str, Any], summary: dict[str, Any], window_hours: int
) -> list[dict[str, Any]]:
    findings: list[dict[str, Any]] = []
    if entry["missing_mcp"] > 0:
        findings.append(
            {
                "category": "telemetry",
                "severity": "error",
                "target": agent,
                "summary": (
                    f"V2 Buzz agent {agent} had {entry['missing_mcp']} cold ACP start(s) without "
                    f"`mcp connected server=buzz` in the last {window_hours}h"
                ),
                "repairable": False,
                "action": (
                    "Inspect `~/.aidevops/runtimes/opencode-v2/data/opencode/log/opencode.log` "
                    "for plugin load failures or slow cold starts and restart the Buzz agent"
                ),
            }
        )
    latest_ms = entry["latest_latency_ms"]
    if latest_ms is not None and latest_ms >= summary["warn_threshold_ms"]:
        bound_s = summary["session_open_bound_ms"] / 1000
        findings.append(
            {
                "category": "telemetry",
                "severity": "warning",
                "target": agent,
                "summary": (
                    f"V2 Buzz agent {agent} cold-start session/new latency was "
                    f"{latest_ms / 1000:.1f}s (>= 50% of {bound_s:.0f}s "
                    f"session-open bound) in the last {window_hours}h"
                ),
                "repairable": False,
                "action": (
                    "Inspect `~/.aidevops/runtimes/opencode-v2/data/opencode/log/opencode.log` "
                    "for slow location boot or plugin watchers during ACP cold start"
                ),
            }
        )
    return findings
