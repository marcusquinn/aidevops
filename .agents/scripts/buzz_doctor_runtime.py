# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Live ACP process, plugin version, and bounded repair helpers for Buzz doctor (GH#42095)."""

from __future__ import annotations

import json
import os
from pathlib import Path
import re
import signal
import subprocess
from typing import Any

from buzz_doctor_worktrees import expand_path, run_worktree_helper

PLUGIN_VERSION_RE = re.compile(
    r'^const PLUGIN_VERSION = "([0-9]+\.[0-9]+\.[0-9]+)";$', re.MULTILINE
)
BUNDLE_SEGMENT_RE = re.compile(r"/runtime-bundles/([^/\s]+)/")
BUZZ_PARENT_RE = re.compile(
    r"(?:buzz\.app|xyz\.block\.buzz|buzz[-_]desktop|buzz[-_]app|buzzodz|buzz\.acp|(?:^|/)buzz(?:\s|$))",
    re.IGNORECASE,
)
OPENCODE_ACP_RE = re.compile(r"(?:^|[\s/])opencode(?:\s+\S+)*\s+acp(?:\s|$)")


def _read_plugin_version(plugin_path: Path) -> str | None:
    try:
        text = plugin_path.read_text(encoding="utf-8")
    except OSError:
        return None
    match = PLUGIN_VERSION_RE.search(text)
    return match.group(1) if match else None


def _active_bundle_id(agents_dir: Path) -> str | None:
    try:
        resolved = str(agents_dir.resolve())
    except OSError:
        return None
    match = BUNDLE_SEGMENT_RE.search(f"{resolved}/")
    return match.group(1) if match else None


def _extract_cwd_arg(command: str) -> str | None:
    parts = command.split()
    for idx, arg in enumerate(parts):
        if arg == "--cwd" and idx + 1 < len(parts):
            return parts[idx + 1]
        if arg.startswith("--cwd="):
            return arg.split("=", 1)[1]
    return None


def _is_aidevops_acp_wrapper(command: str) -> bool:
    return (
        "team-interface-acp-cwd-proxy.mjs" in command
        or "aidevops-buzz-acp" in command
        or "aidevops buzz acp" in command
    )


def _is_raw_opencode_acp_command(command: str) -> bool:
    return not _is_aidevops_acp_wrapper(command) and bool(OPENCODE_ACP_RE.search(command))


def _is_buzz_parent_command(parent_command: str) -> bool:
    if not parent_command or _is_aidevops_acp_wrapper(parent_command):
        return False
    return bool(BUZZ_PARENT_RE.search(parent_command))


def _is_buzz_acp_command(command: str) -> bool:
    if "team-interface-acp-cwd-proxy.mjs" in command:
        return True
    return "opencode" in command and " acp " in f" {command} " and "--cwd" in command


def _is_relevant_acp_process(proc: dict[str, Any]) -> bool:
    cmd = str(proc.get("command") or "")
    if _is_buzz_acp_command(cmd):
        return True
    return _is_raw_opencode_acp_command(cmd) and _is_buzz_parent_command(
        str(proc.get("parent_command") or "")
    )


def _parse_raw_ps_row(line: str, current_uid: int) -> dict[str, Any] | None:
    parts = line.strip().split(None, 3)
    if len(parts) < 4:
        return None
    try:
        pid = int(parts[0])
        ppid = int(parts[1])
        uid = int(parts[2])
    except ValueError:
        return None
    if uid != current_uid or pid == os.getpid():
        return None
    return {"pid": pid, "ppid": ppid, "uid": uid, "command": parts[3]}


def _attach_parent_commands(rows: list[dict[str, Any]]) -> list[dict[str, Any]]:
    by_pid = {
        int(row["pid"]): str(row.get("command") or "")
        for row in rows
        if isinstance(row.get("pid"), int)
    }
    enriched: list[dict[str, Any]] = []
    for row in rows:
        item = dict(row)
        if not item.get("parent_command"):
            ppid = item.get("ppid")
            if isinstance(ppid, int) and ppid in by_pid:
                item["parent_command"] = by_pid[ppid]
        enriched.append(item)
    return enriched


def list_buzz_acp_processes() -> list[dict[str, Any]]:
    fixture_path = os.environ.get("AIDEVOPS_BUZZ_DOCTOR_PROCESS_FIXTURE", "").strip()
    if fixture_path:
        try:
            raw = json.loads(Path(fixture_path).read_text(encoding="utf-8"))
            rows = [row for row in raw if isinstance(row, dict)]
            return _attach_parent_commands(rows)
        except (OSError, json.JSONDecodeError, TypeError):
            return []
    ps_bin = "/bin/ps" if Path("/bin/ps").is_file() else "ps"
    try:
        proc = subprocess.run(  # nosec B603 -- fixed system ps executable
            [ps_bin, "-axo", "pid=,ppid=,uid=,command="],
            capture_output=True,
            text=True,
            timeout=3.0,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return []
    if proc.returncode != 0:
        return []
    current_uid = os.getuid()
    all_rows = [
        row
        for line in proc.stdout.splitlines()
        if (row := _parse_raw_ps_row(line, current_uid)) is not None
    ]
    return [row for row in _attach_parent_commands(all_rows) if _is_relevant_acp_process(row)]


def _inspect_builtin_buzz_acp(proc: dict[str, Any]) -> dict[str, Any] | None:
    pid = proc.get("pid")
    cmd = str(proc.get("command") or "")
    parent_cmd = str(proc.get("parent_command") or "")
    if not isinstance(pid, int) or pid <= 1:
        return None
    if not (_is_raw_opencode_acp_command(cmd) and _is_buzz_parent_command(parent_cmd)):
        return None
    agent_name = str(proc.get("agent") or "").strip()
    cwd_arg = proc.get("cwd") if isinstance(proc.get("cwd"), str) else _extract_cwd_arg(cmd)
    label_parts = [part for part in (agent_name, f"cwd={cwd_arg}" if cwd_arg else "") if part]
    detail = f" ({', '.join(label_parts)})" if label_parts else ""
    return {
        "category": "processes",
        "severity": "warning",
        "target": f"pid:{pid}",
        "summary": (
            f"Buzz built-in ACP (buzz.acp) OpenCode process pid={pid}{detail} runs outside the "
            "aidevops plugin (auto-allows permission prompts and skips worktree/health guards)"
        ),
        "repairable": False,
        "action": (
            "Switch this agent in Buzz Desktop from the built-in ACP type (buzz.acp) to "
            "the aidevops plugin agent type (report-only; not auto-repaired)"
        ),
    }


def _inspect_acp_process(
    proc: dict[str, Any], active_bundle: str | None
) -> tuple[dict[str, Any], dict[str, Any]] | None:
    pid = proc.get("pid")
    cmd = str(proc.get("command") or "")
    if not isinstance(pid, int) or pid <= 1 or not _is_buzz_acp_command(cmd):
        return None
    if _is_raw_opencode_acp_command(cmd) and _is_buzz_parent_command(
        str(proc.get("parent_command") or "")
    ):
        return None
    cwd_arg = proc.get("cwd") if isinstance(proc.get("cwd"), str) else _extract_cwd_arg(cmd)
    reasons: list[str] = []
    if cwd_arg and not Path(cwd_arg).is_dir():
        reasons.append(f"dead-cwd ({cwd_arg})")
    bundle_match = BUNDLE_SEGMENT_RE.search(cmd)
    if active_bundle and bundle_match and bundle_match.group(1) != active_bundle:
        reasons.append(f"stale-bundle ({bundle_match.group(1)} != active {active_bundle})")
    if not reasons:
        return None
    detail = ", ".join(reasons)
    finding = {
        "category": "processes",
        "severity": "error" if "dead-cwd" in detail else "warning",
        "target": f"pid:{pid}",
        "summary": f"Buzz ACP process pid={pid} needs restart: {detail}",
        "repairable": True,
        "action": "aidevops buzz doctor --fix (sends SIGTERM so Buzz respawns on the active runtime)",
    }
    return finding, {"pid": pid, "command": cmd, "reasons": reasons}


def check_acp_processes(agents_dir: Path) -> tuple[list[dict[str, Any]], list[dict[str, Any]]]:
    active_bundle = _active_bundle_id(agents_dir)
    findings: list[dict[str, Any]] = []
    repair_targets: list[dict[str, Any]] = []
    for proc in list_buzz_acp_processes():
        builtin_finding = _inspect_builtin_buzz_acp(proc)
        if builtin_finding is not None:
            findings.append(builtin_finding)
            continue
        inspected = _inspect_acp_process(proc, active_bundle)
        if inspected is not None:
            findings.append(inspected[0])
            repair_targets.append(inspected[1])
    return findings, repair_targets


def check_plugin_version(home: Path, agents_dir: Path) -> list[dict[str, Any]]:
    deployed_dir = expand_path(
        os.environ.get("AIDEVOPS_BUZZ_PLUGIN_DIR", str(home / ".aidevops" / "plugins" / "buzz-aidevops"))
    )
    deployed_file = deployed_dir / "plugin.js"
    deployed_ver = _read_plugin_version(deployed_file)
    source_ver = _read_plugin_version(agents_dir / "plugins" / "buzz-aidevops" / "plugin.js")
    if not source_ver or deployed_ver == source_ver:
        return []
    if not deployed_ver:
        return [
            {
                "category": "plugin",
                "severity": "warning",
                "target": str(deployed_file),
                "summary": f"Buzz plugin is not deployed at {deployed_file} (bundle has {source_ver})",
                "repairable": False,
                "action": "Run `aidevops update` to deploy the stable Buzz plugin folder",
            }
        ]
    return [
        {
            "category": "plugin",
            "severity": "warning",
            "target": str(deployed_file),
            "summary": f"Deployed Buzz plugin ({deployed_ver}) differs from active bundle ({source_ver})",
            "repairable": False,
            "action": "Run `aidevops update`, then press Update in Buzz Settings -> Plugins -> aidevops",
        }
    ]


def _signal_acp_target(target: dict[str, Any], fixture_mode: bool) -> str | None:
    pid = target["pid"]
    reasons = ", ".join(target["reasons"])
    if fixture_mode:
        return f"would send SIGTERM to Buzz ACP pid={pid} ({reasons})"
    # Re-verify PID still belongs to a matching Buzz ACP process before signaling.
    if not any(row.get("pid") == pid for row in list_buzz_acp_processes()):
        return None
    try:
        os.kill(pid, signal.SIGTERM)
        return f"sent SIGTERM to Buzz ACP pid={pid} ({reasons})"
    except OSError as exc:
        return f"could not signal Buzz ACP pid={pid}: {exc}"


def apply_safe_repairs(has_unlocked: bool, repair_targets: list[dict[str, Any]]) -> list[str]:
    actions: list[str] = []
    if has_unlocked:
        rc, _out, err = run_worktree_helper(["maintain"], timeout=10.0)
        if rc in {0, 1}:
            actions.append("relocked unlocked Buzz agent worktrees via team-interface-buzz-worktree.sh maintain")
        else:
            actions.append(f"worktree maintain failed: {err.strip() or f'exit {rc}'}")
    fixture_mode = bool(os.environ.get("AIDEVOPS_BUZZ_DOCTOR_PROCESS_FIXTURE", "").strip())
    for target in repair_targets:
        outcome = _signal_acp_target(target, fixture_mode)
        if outcome:
            actions.append(outcome)
    return actions
