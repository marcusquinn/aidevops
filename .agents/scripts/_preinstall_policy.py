# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Decision policy, external scanner intake, suppressions, and output formatting."""

from __future__ import annotations

import datetime as dt
import json
from pathlib import Path
from typing import Any

from _preinstall_analyzers import CheckState


def decide(state: CheckState) -> str:
    if any(f["severity"] == "high" for f in state.findings):
        return "block"
    if state.skipped or not state.coverage:
        return "insufficient"
    return "warn" if state.findings else "clean"


def exit_code_for_decision(decision: str) -> int:
    return {"block": 2, "insufficient": 3}.get(decision, 0)


def _apply_one_external_scanner(raw: str, state: CheckState) -> None:
    if "=" not in raw:
        state.skipped.append(f"invalid_external_scanner_arg:{raw}")
        return
    name, status = (part.strip() for part in raw.split("=", 1))
    if not name or not status:
        state.skipped.append(f"invalid_external_scanner_arg:{raw}")
        return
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


def apply_external_scanners(entries: list[str], state: CheckState) -> None:
    for raw in entries:
        _apply_one_external_scanner(raw, state)


def parse_today(today_arg: str) -> dt.date:
    if today_arg:
        return dt.date.fromisoformat(today_arg)
    return dt.datetime.now(dt.timezone.utc).date()


def _load_raw_suppressions(suppressions_path: Path, state: CheckState) -> list[Any] | None:
    if not suppressions_path.is_file() or suppressions_path.is_symlink():
        state.skipped.append(f"suppressions_unreadable:{suppressions_path}")
        return None
    try:
        parsed: Any = json.loads(suppressions_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        state.skipped.append(f"suppressions_parse_error:{exc}")
        return None
    raw_entries = parsed.get("suppressions") if isinstance(parsed, dict) else None
    if not isinstance(raw_entries, list):
        state.skipped.append("suppressions_invalid_schema")
        return None
    return raw_entries


def _parse_suppression_rule(
    item: Any,
    today: dt.date,
    state: CheckState,
) -> dict[str, str] | None:
    if not isinstance(item, dict):
        state.skipped.append("suppressions_invalid_entry")
        return None
    rule_id = str(item.get("id") or "").strip()
    expires_raw = str(item.get("expires") or "").strip()
    reason = str(item.get("reason") or "").strip()
    path_filter = str(item.get("path") or "").strip()
    if not rule_id or not expires_raw or not reason:
        state.skipped.append(f"suppressions_incomplete_entry:{rule_id or 'unknown'}")
        return None
    try:
        expires_date = dt.date.fromisoformat(expires_raw)
    except ValueError:
        state.skipped.append(f"suppressions_invalid_date:{rule_id}:{expires_raw}")
        return None
    if expires_date < today:
        state.add_finding(
            "expired_suppression",
            "medium",
            f"Suppression for '{rule_id}' expired on {expires_raw} and was not applied",
            path_filter,
            reason,
        )
        return None
    return {"id": rule_id, "path": path_filter, "reason": reason, "expires": expires_raw}


def _match_suppression(
    finding: dict[str, str],
    active_rules: list[dict[str, str]],
) -> dict[str, str] | None:
    if finding["id"] == "expired_suppression":
        return None
    file_path = finding.get("file", "")
    for rule in active_rules:
        if rule["id"] == finding["id"] and (not rule["path"] or rule["path"] == file_path):
            return rule
    return None


def apply_suppressions(
    suppressions_path: Path,
    today: dt.date,
    state: CheckState,
) -> None:
    raw_entries = _load_raw_suppressions(suppressions_path, state)
    if raw_entries is None:
        return
    active_rules: list[dict[str, str]] = []
    for item in raw_entries:
        rule = _parse_suppression_rule(item, today, state)
        if rule is not None:
            active_rules.append(rule)

    remaining: list[dict[str, str]] = []
    for finding in state.findings:
        matched = _match_suppression(finding, active_rules)
        if matched is None:
            remaining.append(finding)
            continue
        state.suppressed.append({
            "id": finding["id"],
            "file": finding.get("file", ""),
            "reason": matched["reason"],
            "expires": matched["expires"],
        })
    state.findings = remaining


def emit_report(report: dict[str, Any], json_output: bool) -> None:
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
