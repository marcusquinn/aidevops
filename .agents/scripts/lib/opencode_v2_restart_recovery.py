#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""CLI entrypoint for OpenCode V2 pre-restart snapshot, health verification, and failure reporting (GH#43709)."""

from __future__ import annotations

import argparse
from pathlib import Path
import sys

try:
    from .opencode_v2_restart_health import HealthCheckConfig, parse_timeout, verify_health
    from .opencode_v2_restart_io import (
        clear_failure_advisory,
        default_advisories_dir,
        default_bus_dir,
        default_toast_dir,
        emit_failure_toast,
        write_failure_advisory,
    )
    from .opencode_v2_restart_snapshot import CaptureRequest, capture_snapshot, clear_snapshot
except ImportError:
    from opencode_v2_restart_health import HealthCheckConfig, parse_timeout, verify_health
    from opencode_v2_restart_io import (
        clear_failure_advisory,
        default_advisories_dir,
        default_bus_dir,
        default_toast_dir,
        emit_failure_toast,
        write_failure_advisory,
    )
    from opencode_v2_restart_snapshot import CaptureRequest, capture_snapshot, clear_snapshot

__all__ = [
    "CaptureRequest",
    "HealthCheckConfig",
    "capture_snapshot",
    "clear_failure_advisory",
    "clear_snapshot",
    "emit_failure_toast",
    "main",
    "verify_health",
    "write_failure_advisory",
]


def _build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)

    cap = sub.add_parser("capture")
    cap.add_argument("--state-home", type=Path, required=True)
    cap.add_argument("--old-pid", type=int, required=True)
    cap.add_argument("--old-start-token", default="")
    cap.add_argument("--reason", default="service_restart")
    cap.add_argument("--bus-dir", type=Path, default=None)

    clr = sub.add_parser("clear-snapshot")
    clr.add_argument("--state-home", type=Path, required=True)
    clr.add_argument("--restart-id", required=True)

    ver = sub.add_parser("verify-health")
    ver.add_argument("--state-home", type=Path, required=True)
    ver.add_argument("--restart-rc", type=int, required=True)
    ver.add_argument("--reason", default="service_restart")
    ver.add_argument("--timeout", type=float, default=None)
    ver.add_argument("--toast-dir", type=Path, default=None)
    ver.add_argument("--advisories-dir", type=Path, default=None)

    fail = sub.add_parser("record-failure")
    fail.add_argument("--reason", default="service_restart")
    fail.add_argument("--detail", required=True)
    fail.add_argument("--toast-dir", type=Path, default=None)
    fail.add_argument("--advisories-dir", type=Path, default=None)
    return parser


def _cmd_capture(args: argparse.Namespace) -> int:
    rid = capture_snapshot(
        CaptureRequest(
            state_home=args.state_home,
            old_pid=args.old_pid,
            reason=args.reason,
            bus_dir=args.bus_dir or default_bus_dir(),
            old_start_token=args.old_start_token,
        )
    )
    if rid:
        print(rid)
        return 0
    return 1


def _cmd_clear_snapshot(args: argparse.Namespace) -> int:
    clear_snapshot(args.state_home, args.restart_id)
    return 0


def _cmd_verify_health(args: argparse.Namespace) -> int:
    return verify_health(
        HealthCheckConfig(
            state_home=args.state_home,
            restart_rc=args.restart_rc,
            reason=args.reason,
            timeout_s=parse_timeout(args.timeout),
            toast_dir=args.toast_dir or default_toast_dir(),
            advisories_dir=args.advisories_dir or default_advisories_dir(),
        )
    )


def _cmd_record_failure(args: argparse.Namespace) -> int:
    emit_failure_toast(args.toast_dir or default_toast_dir(), "OpenCode V2 service restart failed", args.detail)
    write_failure_advisory(args.advisories_dir or default_advisories_dir(), args.reason, args.detail)
    return 0


_COMMANDS = {
    "capture": _cmd_capture,
    "clear-snapshot": _cmd_clear_snapshot,
    "verify-health": _cmd_verify_health,
    "record-failure": _cmd_record_failure,
}


def main(argv: list[str] | None = None) -> int:
    args = _build_parser().parse_args(argv)
    handler = _COMMANDS.get(args.command)
    return handler(args) if handler is not None else 1


if __name__ == "__main__":
    sys.exit(main())
