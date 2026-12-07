#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Batch agent collector, frontmatter converter, and write-if-changed deployer.

Mirrors _collect_agent_files and _convert_agent_frontmatter in agent-runtime.sh
byte-for-byte while avoiding per-line bash loops across all target runtimes.
"""

from pathlib import Path
import os
import sys

EXCLUDED_DIRS = frozenset({
    "scripts", "reference", "prompts", "templates", "configs", "hooks",
    "plugins", "bundles", "loop-state", "advisories", "aidevops",
    "custom", "draft", "tests", "rules",
})
ASCII_SPACE = (b" ", b"\t", b"\v", b"\f", b"\r")


def is_agent_definition(path: Path) -> bool:
    """Return True if the first 30 lines contain a top-level name: field."""
    try:
        with path.open("rb") as fh:
            for idx, raw in enumerate(fh):
                if idx >= 30:
                    return False
                if raw.startswith(b"name:"):
                    return True
    except OSError:
        return False
    return False


def convert_frontmatter(raw: bytes) -> bytes:
    """Strip aidevops-only mode: and indented subagents: frontmatter fields."""
    lines = raw.splitlines()
    if not lines:
        return b""
    in_fm = False
    fm_started = False
    in_skip = False
    out = []
    for idx, line in enumerate(lines, start=1):
        if idx == 1 and line == b"---":
            in_fm = fm_started = True
            out.append(line)
        elif fm_started and in_fm and line == b"---":
            in_fm = False
            out.append(line)
        elif not in_fm:
            out.append(line)
        elif line.startswith(b"mode:"):
            in_skip = False
        elif line.startswith(b"subagents:"):
            in_skip = True
        elif in_skip and line[:1] in ASCII_SPACE:
            continue
        else:
            in_skip = False
            out.append(line)
    return b"\n".join(out) + b"\n"


def collect_converted_agents(agents_source: Path) -> list[tuple[str, bytes]]:
    """Collect and convert all deployable agent markdown files once in memory."""
    converted: list[tuple[str, bytes]] = []
    top_entries = sorted(agents_source.iterdir(), key=lambda p: p.name)
    for entry in top_entries:
        if entry.is_file() and entry.name.endswith(".md") and entry.name != "AGENTS.md":
            if is_agent_definition(entry):
                converted.append((entry.name, convert_frontmatter(entry.read_bytes())))

    for entry in top_entries:
        if not entry.is_dir() or entry.name in EXCLUDED_DIRS:
            continue
        for root, dirs, files in os.walk(entry):
            dirs.sort()
            files.sort()
            for fname in files:
                if not fname.endswith(".md") or fname == "SKILL.md":
                    continue
                fpath = Path(root) / fname
                if fpath.is_symlink() or not fpath.is_file():
                    continue
                if is_agent_definition(fpath):
                    rel = fpath.relative_to(agents_source).as_posix()
                    converted.append((rel, convert_frontmatter(fpath.read_bytes())))
    return converted


def deploy_to_runtime(agent_dir: Path, converted: list[tuple[str, bytes]]) -> int:
    """Write converted agents into one runtime directory, skipping identical bytes."""
    agent_dir.mkdir(parents=True, exist_ok=True)
    count = 0
    for rel, payload in converted:
        target = agent_dir / rel
        target.parent.mkdir(parents=True, exist_ok=True)
        try:
            if target.is_file() and target.read_bytes() == payload:
                count += 1
                continue
        except OSError:
            pass
        target.write_bytes(payload)
        count += 1
    return count


def main(argv: list[str]) -> int:
    """CLI entrypoint: <agents_source> <targets_file>."""
    if len(argv) != 3:
        return 1
    agents_source = Path(argv[1])
    targets_file = Path(argv[2])
    converted = collect_converted_agents(agents_source)
    if not converted:
        return 2
    for line in targets_file.read_text(encoding="utf-8").splitlines():
        if not line:
            continue
        runtime_id, display_name, agent_dir_str = line.split("|", 2)
        count = deploy_to_runtime(Path(agent_dir_str), converted)
        print(f"{runtime_id}|{display_name}|{agent_dir_str}|{count}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
