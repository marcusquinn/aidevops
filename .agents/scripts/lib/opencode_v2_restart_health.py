#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Post-restart health verification and failure reporting for OpenCode V2 (GH#43709)."""

from __future__ import annotations

from dataclasses import dataclass
import http.client
import os
from pathlib import Path
import time

try:
    from .opencode_v2_restart_io import clear_failure_advisory, emit_failure_toast, write_failure_advisory
    from .opencode_v2_restart_io import pid_alive
    from .opencode_v2_service_io import _get_local, load_loopback_service, read_regular_json
except ImportError:
    from opencode_v2_restart_io import clear_failure_advisory, emit_failure_toast, write_failure_advisory
    from opencode_v2_restart_io import pid_alive
    from opencode_v2_service_io import _get_local, load_loopback_service, read_regular_json

_DEFAULT_HEALTH_TIMEOUT_S = 5.0
_HEALTH_POLL_INTERVAL_S = 0.25


@dataclass(frozen=True)
class HealthCheckConfig:
    state_home: Path
    restart_rc: int
    reason: str
    timeout_s: float
    toast_dir: Path
    advisories_dir: Path


def parse_timeout(cli_value: float | None) -> float:
    if cli_value is not None:
        return max(0.0, cli_value)
    raw = os.environ.get("AIDEVOPS_OPENCODE_V2_HEALTH_TIMEOUT_SECONDS", "")
    try:
        return max(0.0, float(raw)) if raw else _DEFAULT_HEALTH_TIMEOUT_S
    except ValueError:
        return _DEFAULT_HEALTH_TIMEOUT_S


def _check_loopback_info(service_file: Path, expected_pid: int) -> tuple[bool, str]:
    endpoint = load_loopback_service(service_file)
    if endpoint is None:
        return False, "service.json URL failed loopback validation"
    url, headers = endpoint
    try:
        info = _get_local(url, headers, "/api/info")
    except (OSError, ValueError, http.client.HTTPException) as exc:
        return False, f"loopback /api/info unreachable ({exc.__class__.__name__})"
    if not isinstance(info, dict) or info.get("pid") != expected_pid:
        got_pid = info.get("pid") if isinstance(info, dict) else None
        return False, f"loopback /api/info pid mismatch (expected {expected_pid}, got {got_pid!r})"
    return True, "ok"


def _service_once_healthy(service_file: Path) -> tuple[bool, str]:
    data = read_regular_json(service_file)
    if data is None:
        return False, "service.json missing or unreadable after restart"
    pid = data.get("pid")
    if isinstance(pid, bool) or not isinstance(pid, int) or pid <= 1 or not pid_alive(pid):
        return False, f"service PID {pid!r} is not alive after restart"
    if os.environ.get("OPENCODE_V2_UPGRADE_SERVICE_PROBE_CMD"):
        return True, "ok"
    raw_url = data.get("url")
    if not isinstance(raw_url, str) or not raw_url.strip():
        return False, "service.json missing loopback URL after restart"
    return _check_loopback_info(service_file, pid)


def verify_health(config: HealthCheckConfig) -> int:
    """Verify V2 service health after restart; emit toast + advisory on failure, clear on success."""
    if config.restart_rc != 0:
        detail = f"opencode2 service restart exited with status {config.restart_rc}"
        emit_failure_toast(config.toast_dir, "OpenCode V2 service restart failed", f"{detail}; run 'opencode2 service restart'")
        write_failure_advisory(config.advisories_dir, config.reason, detail)
        return 1

    service_file = config.state_home / "opencode" / "service.json"
    deadline = time.monotonic() + max(0.0, config.timeout_s)
    last_error = "service health check did not pass"
    while True:
        healthy, last_error = _service_once_healthy(service_file)
        if healthy:
            clear_failure_advisory(config.advisories_dir)
            return 0
        if time.monotonic() >= deadline:
            break
        time.sleep(_HEALTH_POLL_INTERVAL_S)

    emit_failure_toast(
        config.toast_dir,
        "OpenCode V2 service unhealthy after restart",
        f"{last_error}; run 'opencode2 service status' or 'opencode2 service restart'",
    )
    write_failure_advisory(config.advisories_dir, config.reason, last_error)
    return 1
