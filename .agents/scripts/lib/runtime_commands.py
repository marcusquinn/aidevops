#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Single-process command deployment and OpenCode parity check (GH#41894)."""

from dataclasses import dataclass
from datetime import datetime
import glob
import hashlib
import os
import shutil
import sys
import tempfile
from typing import Dict, List, Set, Tuple

from runtime_command_formats import (
    read_text_lines,
    render_for_runtime,
    strip_all_frontmatter,
)
from runtime_command_verify import (
    CMD_PREFIX,
    bare_alias_allowed,
    bytes_match,
    cmd_verify_opencode,
    is_non_regular_entry,
)

_BARE_ALIAS_RUNTIMES = frozenset(("opencode", "claude-code"))


@dataclass
class DeployContext:
    """Shared settings for one batch command deployment pass."""

    runtime_id: str
    cmd_dir: str
    main_src_dir: str
    skills_src_dir: str
    hardcoded: Set[str]
    legacy_table: Dict[str, Set[str]]
    backup_root: str


def _body_digest(file_path: str) -> str:
    lines = strip_all_frontmatter(read_text_lines(file_path))
    first, last = 0, len(lines) - 1
    while first <= last and lines[first] == "":
        first += 1
    while last >= first and lines[last] == "":
        last -= 1
    payload = "".join(f"{lines[idx]}\n" for idx in range(first, last + 1))
    return hashlib.sha256(payload.encode("utf-8", errors="surrogateescape")).hexdigest()


def _parse_legacy_table(raw_stdin: str) -> Dict[str, Set[str]]:
    table: Dict[str, Set[str]] = {}
    for raw_line in raw_stdin.splitlines():
        if ":" in raw_line:
            name, fps = raw_line.split(":", 1)
            table.setdefault(name, set()).update(fp for fp in fps.split("|") if fp)
    return table


def _write_if_changed(dest_path: str, content: bytes) -> None:
    parent = os.path.dirname(dest_path)
    if parent:
        os.makedirs(parent, exist_ok=True)
    if not os.path.islink(dest_path) and bytes_match(dest_path, content):
        return
    with open(dest_path, "wb") as handle:
        handle.write(content)


def _atomic_replace(dest_path: str, content: bytes) -> None:
    parent = os.path.dirname(dest_path) or "."
    fd, tmp_path = tempfile.mkstemp(prefix=".cmd-alias.", dir=parent)
    try:
        with os.fdopen(fd, "wb") as handle:
            handle.write(content)
        os.replace(tmp_path, dest_path)
    except Exception:
        try:
            os.unlink(tmp_path)
        except OSError:
            pass
        raise


def _backup_custom_alias(ctx: DeployContext, name: str, dest_path: str) -> None:
    if _body_digest(dest_path) in ctx.legacy_table.get(name, ()):
        return
    backup_dir = os.path.join(ctx.backup_root, ctx.runtime_id)
    stamp = datetime.now().strftime("%Y%m%dT%H%M%S")
    backup_file = os.path.join(backup_dir, f"{name}.md.{stamp}")
    os.makedirs(backup_dir, exist_ok=True)
    shutil.copy2(dest_path, backup_file)
    print(f"INFO\tBacked up replaced command {dest_path} -> {backup_file}")


def _deploy_bare_alias(ctx: DeployContext, name: str, content: bytes) -> None:
    if ctx.runtime_id not in _BARE_ALIAS_RUNTIMES:
        return
    if not bare_alias_allowed(name, ctx.main_src_dir, ctx.hardcoded):
        return
    dest_path = os.path.join(ctx.cmd_dir, f"{name}.md")
    if is_non_regular_entry(dest_path):
        print(f"WARN\tKeeping non-regular command entry {dest_path}; use /{CMD_PREFIX}{name}")
        return
    if os.path.isfile(dest_path):
        if bytes_match(dest_path, content):
            return
        _backup_custom_alias(ctx, name, dest_path)
    _atomic_replace(dest_path, content)


def _deploy_main_commands(ctx: DeployContext) -> Tuple[int, int]:
    if not os.path.isdir(ctx.main_src_dir):
        return 0, 0
    count, skipped = 0, 0
    for src_path in sorted(glob.glob(os.path.join(ctx.main_src_dir, "*.md"))):
        if not os.path.exists(src_path):
            continue
        cmd_name = os.path.splitext(os.path.basename(src_path))[0]
        try:
            rendered = render_for_runtime(ctx.runtime_id, src_path, ctx.cmd_dir, cmd_name)
            if rendered is not None:
                _write_if_changed(rendered[0], rendered[1])
            count += 1
        except FileNotFoundError:
            print(f"WARN\tSkipping main-agent command {cmd_name}: source disappeared")
            skipped += 1
    return count, skipped


def _deploy_skill_commands(ctx: DeployContext) -> Tuple[int, int]:
    if not os.path.isdir(ctx.skills_src_dir):
        return 0, 0
    count, skipped = 0, 0
    for src_path in sorted(glob.glob(os.path.join(ctx.skills_src_dir, "*.md"))):
        cmd_name = os.path.splitext(os.path.basename(src_path))[0]
        if not os.path.isfile(src_path) or cmd_name == "SKILL":
            continue
        try:
            rendered = render_for_runtime(ctx.runtime_id, src_path, ctx.cmd_dir, f"{CMD_PREFIX}{cmd_name}")
            if rendered is not None:
                _write_if_changed(rendered[0], rendered[1])
                _deploy_bare_alias(ctx, cmd_name, rendered[1])
            count += 1
        except FileNotFoundError:
            print(f"WARN\tSkipping command {cmd_name}: source disappeared")
            skipped += 1
    return count, skipped


def _cmd_deploy(argv: List[str]) -> int:
    if len(argv) != 6:
        print("ERROR\tdeploy expects 6 args", file=sys.stderr)
        return 2
    runtime_id, cmd_dir, main_src_dir, skills_src_dir, hardcoded_raw, backup_root = argv
    legacy = _parse_legacy_table(sys.stdin.read()) if runtime_id in _BARE_ALIAS_RUNTIMES else {}
    os.makedirs(cmd_dir, exist_ok=True)
    ctx = DeployContext(
        runtime_id=runtime_id,
        cmd_dir=cmd_dir,
        main_src_dir=main_src_dir,
        skills_src_dir=skills_src_dir,
        hardcoded=set(hardcoded_raw.split()),
        legacy_table=legacy,
        backup_root=backup_root,
    )
    main_count, main_skipped = _deploy_main_commands(ctx)
    skill_count, skill_skipped = _deploy_skill_commands(ctx)
    print(f"SUMMARY\t{main_count + skill_count}\t{main_skipped + skill_skipped}")
    return 0


def main(argv: List[str]) -> int:
    if len(argv) < 2:
        return 2
    handlers = {"deploy": _cmd_deploy, "verify-opencode": cmd_verify_opencode}
    handler = handlers.get(argv[1])
    return handler(argv[2:]) if handler else 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
