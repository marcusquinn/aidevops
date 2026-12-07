#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Batch agent collector, frontmatter converter, and write-if-changed deployer.

Mirrors _collect_agent_files and _convert_agent_frontmatter in agent-runtime.sh
byte-for-byte while avoiding per-line bash loops across all target runtimes.
"""

from itertools import islice
from pathlib import Path
import os
import re
import sys

EXCLUDED_DIRS = frozenset({
    "scripts", "reference", "prompts", "templates", "configs", "hooks",
    "plugins", "bundles", "loop-state", "advisories", "aidevops",
    "custom", "draft", "tests", "rules",
})
FM_STRIP_RE = re.compile(
    rb"(?m)^mode:[^\n]*\n|^subagents:[^\n]*\n(?:[ \t\v\f\r][^\n]*\n)*"
)


def is_agent_definition(path: Path) -> bool:
    """Return True if the first 30 lines contain a top-level name: field."""
    try:
        with path.open("rb") as fh:
            return any(raw.startswith(b"name:") for raw in islice(fh, 30))
    except OSError:
        return False


def convert_frontmatter(raw: bytes) -> bytes:
    """Strip aidevops-only mode: and indented subagents: frontmatter fields."""
    lines = raw.splitlines()
    if not lines:
        return b""
    if lines[0] != b"---":
        return b"\n".join(lines) + b"\n"
    end_idx = next(
        (idx for idx in range(1, len(lines)) if lines[idx] == b"---"),
        len(lines),
    )
    fm_body = b"\n".join(lines[1:end_idx]) + b"\n" if end_idx > 1 else b""
    cleaned_fm = FM_STRIP_RE.sub(b"", fm_body)
    tail = b"\n".join(lines[end_idx:]) + b"\n" if end_idx < len(lines) else b""
    return b"---\n" + cleaned_fm + tail


def iter_agent_paths(agents_source: Path):
    """Yield deployable non-symlink agent markdown paths under agents_source."""
    for root, dirs, files in os.walk(agents_source):
        root_path = Path(root)
        is_top = root_path == agents_source
        dirs[:] = sorted(d for d in dirs if not (is_top and d in EXCLUDED_DIRS))
        skip_name = "AGENTS.md" if is_top else "SKILL.md"
        for fname in sorted(files):
            if fname.endswith(".md") and fname != skip_name:
                fpath = root_path / fname
                if fpath.is_file() and (is_top or not fpath.is_symlink()):
                    yield fpath


def collect_converted_agents(agents_source: Path) -> list[tuple[str, bytes]]:
    """Collect and convert all deployable agent markdown files once in memory."""
    return [
        (
            fpath.relative_to(agents_source).as_posix(),
            convert_frontmatter(fpath.read_bytes()),
        )
        for fpath in iter_agent_paths(agents_source)
        if is_agent_definition(fpath)
    ]


def write_if_changed(target: Path, payload: bytes) -> None:
    """Write payload only when target is absent or differs byte-for-byte."""
    target.parent.mkdir(parents=True, exist_ok=True)
    try:
        if target.is_file() and target.read_bytes() == payload:
            return
    except OSError:
        pass
    target.write_bytes(payload)


def deploy_to_runtime(agent_dir: Path, converted: list[tuple[str, bytes]]) -> int:
    """Write converted agents into one runtime directory, skipping identical bytes."""
    agent_dir.mkdir(parents=True, exist_ok=True)
    for rel, payload in converted:
        write_if_changed(agent_dir / rel, payload)
    return len(converted)


def main(argv: list[str]) -> int:
    """CLI entrypoint: <agents_source> <targets_file>."""
    if len(argv) != 3:
        return 1
    converted = collect_converted_agents(Path(argv[1]))
    if not converted:
        return 2
    lines = Path(argv[2]).read_text(encoding="utf-8").splitlines()
    for line in filter(None, lines):
        runtime_id, display_name, agent_dir_str = line.split("|", 2)
        count = deploy_to_runtime(Path(agent_dir_str), converted)
        print(f"{runtime_id}|{display_name}|{agent_dir_str}|{count}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
