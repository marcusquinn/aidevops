# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Read-only discovery of out-of-repo path references for repository layout migrations."""

from __future__ import annotations

import argparse
from pathlib import Path
from typing import Any

from lib.opencode_v2_jsonc import read_regular_jsonc
from repo_layout_common import MigrationError
from repo_layout_ref_match import (
    buzz_app_data_dirs,
    compile_text_patterns,
    custom_agent_dir,
    opencode_config_candidates,
    scheduler_dirs,
)
from repo_layout_ref_scanners import (
    make_reference_record,
    read_bounded_json,
    scan_custom_dir,
    scan_plist,
    scan_text_file,
    walk_structured,
)


def _scan_opencode_configs(
    paths: list[Path],
    ordered_mappings: list[tuple[str, str]],
    home: Path,
) -> list[dict[str, str]]:
    """Find moved-path references (including file:// plugins) in OpenCode configs."""
    found: list[dict[str, str]] = []
    for path in paths:
        data = read_regular_jsonc(path)
        if data is None:
            continue
        hits: list[tuple[str, str, str]] = []
        walk_structured(data, "", ordered_mappings, home, hits)
        for location, source, destination in hits:
            found.append(make_reference_record("opencode-config", path, location, source, destination))
    return found


def _buzz_store_targets(app_dir: Path) -> list[Path]:
    targets = [app_dir / "agents/identities.json", app_dir / "agents/managed-agents.json"]
    harnesses = app_dir / "custom_harnesses"
    if harnesses.is_dir() and not harnesses.is_symlink():
        targets.extend(sorted(harnesses.glob("*.json")))
    return targets


def _scan_buzz_state(
    app_dirs: list[Path],
    ordered_mappings: list[tuple[str, str]],
    home: Path,
) -> list[dict[str, str]]:
    """Find moved-path references in Buzz Desktop agent/harness JSON stores."""
    found: list[dict[str, str]] = []
    for app_dir in app_dirs:
        for target in _buzz_store_targets(app_dir):
            data = read_bounded_json(target)
            if data is None:
                continue
            hits: list[tuple[str, str, str]] = []
            walk_structured(data, "", ordered_mappings, home, hits)
            for location, source, destination in hits:
                found.append(make_reference_record("buzz-agent-state", target, location, source, destination))
    return found


def _scan_schedulers(
    directories: list[Path],
    ordered_mappings: list[tuple[str, str]],
    home: Path,
) -> list[dict[str, str]]:
    """Scan user launchd plists and systemd unit files for moved paths."""
    patterns = compile_text_patterns(ordered_mappings, home)
    found: list[dict[str, str]] = []
    for directory in directories:
        for plist in sorted(directory.glob("*.plist")):
            found.extend(scan_plist(plist, ordered_mappings, home))
        for unit in sorted(directory.glob("*.service")):
            found.extend(scan_text_file(unit, "scheduler-unit", patterns))
    return found


def discover_external_references(
    args: argparse.Namespace,
    mappings: dict[str, str],
    home: Path | None = None,
) -> list[dict[str, str]]:
    """Inventory sanitized out-of-repo path references to planned moves."""
    if not mappings:
        return []
    resolved_home = home if home is not None else Path.home()
    ordered = sorted(mappings.items(), key=lambda item: (-len(item[0]), item[0]))
    collected: list[dict[str, str]] = []
    collected.extend(
        _scan_opencode_configs(
            opencode_config_candidates(getattr(args, "opencode_config", None), resolved_home),
            ordered,
            resolved_home,
        )
    )
    collected.extend(
        _scan_buzz_state(
            buzz_app_data_dirs(getattr(args, "buzz_app_data_dir", None), resolved_home),
            ordered,
            resolved_home,
        )
    )
    collected.extend(
        scan_custom_dir(
            custom_agent_dir(getattr(args, "custom_dir", None), resolved_home),
            ordered,
            resolved_home,
        )
    )
    collected.extend(
        _scan_schedulers(
            scheduler_dirs(getattr(args, "launch_agents_dir", None), resolved_home),
            ordered,
            resolved_home,
        )
    )
    unique = {
        (item["category"], item["path"], item["location"], item["matched_source"]): item
        for item in collected
    }
    return [unique[key] for key in sorted(unique)]


def external_reference_summary(plan: dict[str, Any]) -> dict[str, Any]:
    """Return plan/receipt summary fields for discovered external references."""
    refs = list(plan.get("external_references", []))
    return {
        "external_references_acknowledged": bool(plan.get("external_references_acknowledged", False)),
        "external_references_count": len(refs),
        "manual_follow_up": refs,
        "manual_follow_up_required": bool(refs),
    }


def assert_external_references_acknowledged(plan: dict[str, Any]) -> None:
    """Fail closed at apply when out-of-repo references were not explicitly acknowledged."""
    refs = plan.get("external_references", [])
    if not refs or plan.get("external_references_acknowledged", False):
        return
    preview = ", ".join(
        f"{item['category']}:{item['path']} ({item['location']})" for item in refs[:5]
    )
    extra = f" (+{len(refs) - 5} more)" if len(refs) > 5 else ""
    raise MigrationError(
        "Unacknowledged out-of-repo path references block apply: "
        f"{preview}{extra}. Update those references first, or re-run plan with "
        "--allow-external-references to record them as manual follow-ups."
    )
