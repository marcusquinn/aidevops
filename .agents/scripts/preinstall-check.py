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
import datetime as dt
import json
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
    check_pyproject_toml,
    check_rust_build_rs,
    check_setup_py,
    check_shell_or_script,
    is_script_candidate,
)

SCHEMA_VERSION = "aidevops.preinstall-check/v1"


def decide(state: CheckState) -> str:
    if any(f["severity"] == "high" for f in state.findings):
        return "block"
    if state.skipped or not state.coverage:
        return "insufficient"
    return "warn" if state.findings else "clean"


def _exit_code_for_decision(decision: str) -> int:
    return {"block": 2, "insufficient": 3}.get(decision, 0)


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
    name = file_path.name
    if name == "package.json":
        check_package_json(file_path, rel_path, max_bytes, state)
    elif name == "setup.py":
        check_setup_py(file_path, rel_path, max_bytes, state)
    elif name == "pyproject.toml":
        check_pyproject_toml(file_path, rel_path, max_bytes, state)
    elif name == "build.rs":
        check_rust_build_rs(file_path, rel_path, max_bytes, state)
    elif is_script_candidate(file_path):
        check_shell_or_script(file_path, rel_path, max_bytes, state)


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
                try:
                    resolved = candidate.resolve(strict=True)
                except OSError:
                    state.skipped.append(f"broken_symlink:{rel_path}")
                    continue
                if resolved != resolved_root and resolved_root not in resolved.parents:
                    state.add_finding(
                        "symlink_escapes_root",
                        "high",
                        "Symlink target resolves outside the inspected package root",
                        rel_path,
                    )
                continue
            if candidate.is_file():
                _inspect_single_file(candidate, rel_path, max_bytes, state)
    state.add_coverage("static_tree_walk")


def _apply_external_scanners(entries: list[str], state: CheckState) -> None:
    for raw in entries:
        if "=" not in raw:
            state.skipped.append(f"invalid_external_scanner_arg:{raw}")
            continue
        name, status = (part.strip() for part in raw.split("=", 1))
        if not name or not status:
            state.skipped.append(f"invalid_external_scanner_arg:{raw}")
            continue
        if status == "ok":
            state.add_coverage(f"external:{name}")
        elif status == "warn":
            state.add_coverage(f"external:{name}")
            state.add_finding(
                f"external_scanner_warn:{name}",
                "medium",
                f"External scanner '{name}' reported warning findings",
            )
        elif status == "block":
            state.add_coverage(f"external:{name}")
            state.add_finding(
                f"external_scanner_block:{name}",
                "high",
                f"External scanner '{name}' reported blocking findings",
            )
        else:
            state.skipped.append(f"external_scanner_{status}:{name}")


def _parse_today(today_arg: str) -> dt.date:
    if today_arg:
        return dt.date.fromisoformat(today_arg)
    return dt.datetime.now(dt.timezone.utc).date()


def _apply_suppressions(
    suppressions_path: Path,
    today: dt.date,
    state: CheckState,
) -> None:
    if not suppressions_path.is_file() or suppressions_path.is_symlink():
        state.skipped.append(f"suppressions_unreadable:{suppressions_path}")
        return
    try:
        parsed: Any = json.loads(suppressions_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        state.skipped.append(f"suppressions_parse_error:{exc}")
        return
    raw_entries = parsed.get("suppressions") if isinstance(parsed, dict) else None
    if not isinstance(raw_entries, list):
        state.skipped.append("suppressions_invalid_schema")
        return

    active_rules: list[dict[str, str]] = []
    for item in raw_entries:
        if not isinstance(item, dict):
            state.skipped.append("suppressions_invalid_entry")
            continue
        rule_id = str(item.get("id") or "").strip()
        expires_raw = str(item.get("expires") or "").strip()
        reason = str(item.get("reason") or "").strip()
        path_filter = str(item.get("path") or "").strip()
        if not rule_id or not expires_raw or not reason:
            state.skipped.append(f"suppressions_incomplete_entry:{rule_id or 'unknown'}")
            continue
        try:
            expires_date = dt.date.fromisoformat(expires_raw)
        except ValueError:
            state.skipped.append(f"suppressions_invalid_date:{rule_id}:{expires_raw}")
            continue
        if expires_date < today:
            state.add_finding(
                "expired_suppression",
                "medium",
                f"Suppression for '{rule_id}' expired on {expires_raw} and was not applied",
                path_filter,
                reason,
            )
            continue
        active_rules.append(
            {"id": rule_id, "path": path_filter, "reason": reason, "expires": expires_raw}
        )

    remaining: list[dict[str, str]] = []
    for finding in state.findings:
        if finding["id"] == "expired_suppression":
            remaining.append(finding)
            continue
        matched = next(
            (
                rule
                for rule in active_rules
                if rule["id"] == finding["id"]
                and (not rule["path"] or rule["path"] == finding.get("file", ""))
            ),
            None,
        )
        if matched is not None:
            state.suppressed.append(
                {
                    "id": finding["id"],
                    "file": finding.get("file", ""),
                    "reason": matched["reason"],
                    "expires": matched["expires"],
                }
            )
        else:
            remaining.append(finding)
    state.findings = remaining


def _emit_report(report: dict[str, Any], json_output: bool) -> None:
    if json_output:
        print(json.dumps(report, indent=2))
        return
    print(
        f"Decision: {report['decision']} "
        f"(findings={len(report['findings'])}, skipped={len(report['skipped'])})"
    )
    for item in report["findings"]:
        location = f" [{item['file']}]" if item.get("file") else ""
        print(f"  [{item['severity'].upper()}] {item['id']}{location}: {item['message']}")
    for item in report["skipped"]:
        print(f"  [SKIPPED] {item}")
    for item in report["suppressed"]:
        print(f"  [SUPPRESSED until {item['expires']}] {item['id']}: {item['reason']}")


def main(argv: list[str] | None = None) -> int:
    args = parse_args(sys.argv[1:] if argv is None else argv)
    target = Path(args.target)
    state = CheckState()

    if target.is_symlink() or not target.exists():
        state.add_finding(
            "target_invalid",
            "high",
            f"Target does not exist or is a symlink: {target}",
        )
        report: dict[str, Any] = {
            "schema": SCHEMA_VERSION,
            "target": os.fspath(target),
            "decision": "block",
            "findings": state.findings,
            "coverage": state.coverage,
            "skipped": state.skipped,
            "suppressed": state.suppressed,
        }
        _emit_report(report, args.json_output)
        return 2

    max_bytes = max(1024, args.max_file_bytes)
    max_files = max(1, args.max_files)
    if target.is_dir():
        _walk_directory(target, max_bytes, max_files, state)
    elif target.is_file():
        _inspect_single_file(target, target.name, max_bytes, state)
        state.add_coverage("static_single_file")
    else:
        state.skipped.append("unsupported_target_type")

    _apply_external_scanners(args.external_scanner, state)

    if args.suppressions:
        try:
            today = _parse_today(args.today)
        except ValueError:
            state.skipped.append(f"invalid_today_date:{args.today}")
        else:
            _apply_suppressions(Path(args.suppressions), today, state)

    decision = decide(state)
    report = {
        "schema": SCHEMA_VERSION,
        "target": os.fspath(target),
        "decision": decision,
        "findings": state.findings,
        "coverage": state.coverage,
        "skipped": state.skipped,
        "suppressed": state.suppressed,
    }
    _emit_report(report, args.json_output)
    return _exit_code_for_decision(decision)


if __name__ == "__main__":
    raise SystemExit(main())
