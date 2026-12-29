# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Fail-closed parsing of pnpm-workspace.yaml membership for worktree provisioning."""

from pathlib import Path
import re

PACKAGES_HEADER_RE = re.compile(r"^(?:packages|'packages'|\"packages\")[ \t]*:[ \t]*(?:#.*)?$")
PACKAGES_KEY_RE = re.compile(r"^(?:packages|'packages'|\"packages\")[ \t]*:")
TOP_LEVEL_KEY_RE = re.compile(r"^(?:[A-Za-z0-9_.-]+|'[^'\n]+'|\"[^\"\n]+\")[ \t]*:")


class Rejected(ValueError):
    """A dependency snapshot cannot safely be provisioned."""


def workspace_pattern(line):
    match = re.fullmatch(r"\s+-\s+(['\"]?)(!?[a-zA-Z0-9_./*?@-]+)\1\s*(?:#.*)?", line)
    if not match:
        raise Rejected("unsupported-workspace-pattern")
    pattern = match[2]
    if pattern.lstrip("!").startswith("/") or ".." in Path(pattern).parts:
        raise Rejected("invalid-workspace-pattern")
    return pattern


def _step_workspace_line(line, saw_packages, seen_top_key, in_packages, patterns):
    if PACKAGES_HEADER_RE.fullmatch(line):
        return True, True, True
    if PACKAGES_KEY_RE.match(line):
        raise Rejected("unsupported-workspace-pattern")
    if line[0] in (" ", "\t"):
        if not seen_top_key:
            raise Rejected("unsupported-workspace-pattern")
        if in_packages:
            patterns.append(workspace_pattern(line))
        return saw_packages, seen_top_key, in_packages
    if not TOP_LEVEL_KEY_RE.match(line):
        raise Rejected("unsupported-workspace-pattern")
    return saw_packages, True, False


def workspace_patterns(config):
    """Parse only the supported YAML packages block, not unrelated settings.

    A settings-only pnpm-workspace.yaml (no packages: key) is valid for a
    single-package pnpm project (GH#43813) and yields no extra patterns; quoted
    or spaced packages keys, empty/inline packages declarations, indented root
    mappings, and flow-style root mappings fail closed.
    """
    patterns = []
    saw_packages = False
    seen_top_key = False
    in_packages = False
    for line in config.decode("utf-8").splitlines():
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        saw_packages, seen_top_key, in_packages = _step_workspace_line(
            line, saw_packages, seen_top_key, in_packages, patterns
        )
    if saw_packages and not patterns:
        raise Rejected("unsupported-workspace-pattern")
    return patterns


def workspace_members(worktree, patterns):
    """Expand inclusion and exclusion globs without admitting dependency trees."""
    members = {Path(".")}
    excluded = set()
    for pattern in patterns:
        for path in worktree.glob(pattern.lstrip("!")):
            relative = path.relative_to(worktree)
            if "node_modules" in relative.parts or ".git" in relative.parts:
                continue
            if (path / "package.json").is_file():
                (excluded if pattern.startswith("!") else members).add(relative)
    return (members - excluded) | {Path(".")}
