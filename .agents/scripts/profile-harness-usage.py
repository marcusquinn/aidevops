#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""CLI entrypoint for multi-harness profile README usage and session collection."""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

_SCRIPT_DIR = str(Path(__file__).resolve().parent)
if _SCRIPT_DIR not in sys.path:
    sys.path.insert(0, _SCRIPT_DIR)

from profile_harness_metrics import (  # noqa: E402
    collect_combined_usage,
    collect_external_sessions,
)


def _parse_args(argv: list[str] | None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Collect multi-harness usage for profile README.")
    sub = parser.add_subparsers(dest="command", required=True)

    usage_cmd = sub.add_parser("usage", help="Emit merged 7d/30d/all model usage and harness summary JSON.")
    usage_cmd.add_argument("--home", default="", help="Override home directory (default: Path.home()).")
    usage_cmd.add_argument("--obs-rollup-db", default="", help="Path to profile-usage-rollup.db.")
    usage_cmd.add_argument("--cache-db", default="", help="Path to profile-harness-rollup.db.")
    usage_cmd.add_argument(
        "--exclude-opencode-v2",
        action="store_true",
        help="Exclude opencode-v2 rows (used when OpenCode DB fallback already includes V2).",
    )

    sess_cmd = sub.add_parser("sessions", help="Emit non-OpenCode harness session timing rows as JSON.")
    sess_cmd.add_argument("--home", default="", help="Override home directory (default: Path.home()).")
    sess_cmd.add_argument("--cache-db", default="", help="Path to profile-harness-rollup.db.")

    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = _parse_args(argv)
    home = Path(args.home).expanduser() if args.home else Path.home()
    cache_db = Path(args.cache_db).expanduser() if args.cache_db else None
    if args.command == "usage":
        obs_rollup = Path(args.obs_rollup_db).expanduser() if args.obs_rollup_db else None
        payload = collect_combined_usage(
            home,
            obs_rollup_db=obs_rollup,
            cache_db=cache_db,
            exclude_opencode_v2=args.exclude_opencode_v2,
        )
        print(json.dumps(payload, separators=(",", ":")))
        return 0
    if args.command == "sessions":
        sessions = collect_external_sessions(home, cache_db=cache_db)
        print(json.dumps(sessions, separators=(",", ":")))
        return 0
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
