#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Read-only, byte-capped static pre-install security checker (GH#43404).

Inspects untrusted third-party repositories, MCP servers, skills, and packages
for install-time execution hooks (npm lifecycle scripts, Python setup.py /
pyproject.toml custom build backends, Rust build.rs) and shell download-and-
execute patterns without executing any target code.

Emits structured JSON matching model-artifact-check.py's fail-closed contract:
`decision`: `clean|warn|block|insufficient`, `findings`, `coverage`, `skipped`.
Unknown or incomplete coverage is never reported as `clean`.
"""

from __future__ import annotations

import argparse
import os
import sys
from pathlib import Path
from typing import Any

from _preinstall_analyzers import (
    DEFAULT_MAX_FILE_BYTES,
    DEFAULT_MAX_FILES,
    SKIP_DIR_NAMES,
    CheckState,
    check_package_json,
    check_shell_or_script,
    is_script_candidate,
)
from _preinstall_build_analyzers import (
    check_pyproject_toml,
    check_rust_build_rs,
    check_setup_py,
)
from _preinstall_policy import (
    apply_external_scanners,
    apply_suppressions,
    decide,
    emit_report,
    exit_code_for_decision,
    parse_today,
)

SCHEMA_VERSION = "aidevops.preinstall-check/v1"


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Read-only, byte-capped static pre-install security checker."
    )
    parser.add_argument("target", help="Path to a repository directory or manifest/script file")
    parser.add_argument(
        "--max-file-bytes",
        type=int,
        default=DEFAULT_MAX_FILE_BYTES,
        help="Maximum bytes to read per file before marking insufficient",
    )
    parser.add_argument(
        "--max-files",
        type=int,
        default=DEFAULT_MAX_FILES,
        help="Maximum files to traverse before marking insufficient",
    )
    parser.add_argument(
        "--external-scanner",
        action="append",
        default=[],
        metavar="NAME=STATUS",
        help="Record external scanner outcome (ok|warn|block|missing|skipped|error)",
    )
    parser.add_argument(
        "--suppressions",
        default="",
        help="Optional JSON file of expiring suppressions ({suppressions:[{id,path?,reason,expires}]})",
    )
    parser.add_argument(
        "--today",
        default="",
        help="Optional UTC date override (YYYY-MM-DD) for deterministic expiry checks",
    )
    parser.add_argument("--json", action="store_true", dest="json_output", help="Emit JSON report")
    return parser.parse_args(argv)


def _inspect_single_file(
    file_path: Path,
    rel_path: str,
    max_bytes: int,
    state: CheckState,
) -> None:
    handlers = {
        "package.json": check_package_json,
        "setup.py": check_setup_py,
        "pyproject.toml": check_pyproject_toml,
        "build.rs": check_rust_build_rs,
    }
    handler = handlers.get(file_path.name)
    if handler is not None:
        handler(file_path, rel_path, max_bytes, state)
    elif is_script_candidate(file_path):
        check_shell_or_script(file_path, rel_path, max_bytes, state)


def _check_symlink_entry(
    candidate: Path,
    rel_path: str,
    resolved_root: Path,
    state: CheckState,
) -> None:
    try:
        resolved = candidate.resolve(strict=True)
    except OSError:
        state.skipped.append(f"broken_symlink:{rel_path}")
        return
    if resolved != resolved_root and resolved_root not in resolved.parents:
        state.add_finding(
            "symlink_escapes_root",
            "high",
            "Symlink target resolves outside the inspected package root",
            rel_path,
        )


def _walk_directory(
    root: Path,
    max_bytes: int,
    max_files: int,
    state: CheckState,
) -> None:
    resolved_root = root.resolve()
    seen_files = 0
    for dirpath, dirnames, filenames in os.walk(root, followlinks=False):
        dirnames[:] = sorted(d for d in dirnames if d not in SKIP_DIR_NAMES)
        current_dir = Path(dirpath)
        for filename in sorted(filenames):
            seen_files += 1
            if seen_files > max_files:
                state.skipped.append(f"max_files_cap_exceeded:{max_files}")
                return
            candidate = current_dir / filename
            rel_path = os.fspath(candidate.relative_to(root))
            if candidate.is_symlink():
                _check_symlink_entry(candidate, rel_path, resolved_root, state)
            elif candidate.is_file():
                _inspect_single_file(candidate, rel_path, max_bytes, state)
    state.add_coverage("static_tree_walk")


def _build_report(target: Path, decision: str, state: CheckState) -> dict[str, Any]:
    return {
        "schema": SCHEMA_VERSION,
        "target": os.fspath(target),
        "decision": decision,
        "findings": state.findings,
        "coverage": state.coverage,
        "skipped": state.skipped,
        "suppressed": state.suppressed,
    }


def _inspect_target(target: Path, max_bytes: int, max_files: int, state: CheckState) -> None:
    if target.is_dir():
        _walk_directory(target, max_bytes, max_files, state)
    elif target.is_file():
        _inspect_single_file(target, target.name, max_bytes, state)
        state.add_coverage("static_single_file")
    else:
        state.skipped.append("unsupported_target_type")


def main(argv: list[str] | None = None) -> int:
    args = parse_args(sys.argv[1:] if argv is None else argv)
    target = Path(args.target)
    state = CheckState()

    if target.is_symlink() or not target.exists():
        state.add_finding("target_invalid", "high", f"Target does not exist or is a symlink: {target}")
        emit_report(_build_report(target, "block", state), args.json_output)
        return 2

    _inspect_target(target, max(1024, args.max_file_bytes), max(1, args.max_files), state)
    apply_external_scanners(args.external_scanner, state)

    if args.suppressions:
        try:
            today = parse_today(args.today)
        except ValueError:
            state.skipped.append(f"invalid_today_date:{args.today}")
        else:
            apply_suppressions(Path(args.suppressions), today, state)

    decision = decide(state)
    emit_report(_build_report(target, decision, state), args.json_output)
    return exit_code_for_decision(decision)


if __name__ == "__main__":
    raise SystemExit(main())
