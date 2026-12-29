# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Fail-closed parsing of dependency inventories and workspace membership."""

import re

from _worktree_dependency_workspace import (
    Rejected, workspace_members, workspace_pattern, workspace_patterns,
)

__all__ = [
    "Rejected", "pnpm_inventory", "pnpm_package_key", "pnpm_package_lines",
    "required_dependencies", "workspace_members", "workspace_pattern", "workspace_patterns",
]


def pnpm_inventory(lock):
    """Accept only pnpm's simple v9 packages map, not arbitrary YAML features."""
    text = lock.decode("utf-8")
    if not re.search(r"(?m)^lockfileVersion: ['\"]?9\.0['\"]?$", text):
        raise Rejected("unsupported-pnpm-lock")
    packages = {pnpm_package_key(line) for line in pnpm_package_lines(text)}
    if not packages:
        raise Rejected("missing-pnpm-inventory")
    return packages


def pnpm_package_lines(text):
    section = False
    for line in text.splitlines():
        if line == "packages:":
            section = True
            continue
        if not section:
            continue
        if line and not line.startswith(" "):
            return
        if line.startswith("  ") and not line.startswith("   "):
            yield line


def pnpm_package_key(line):
    match = re.fullmatch(r"  ['\"]?(@?[a-zA-Z0-9_./-]+@[0-9][a-zA-Z0-9.+_-]*)['\"]?:", line)
    if not match:
        raise Rejected("unsupported-pnpm-package-key")
    return match[1]


def required_dependencies(manifest):
    required = set(manifest.get("dependencies", {})) | set(manifest.get("devDependencies", {}))
    required -= set(manifest.get("optionalDependencies", {}))
    if any(not re.fullmatch(r"(?:@[a-zA-Z0-9_.-]+/)?[a-zA-Z0-9_.-]+", key)
           or key in {".", ".."} for key in required):
        raise Rejected("invalid-dependency-name")
    return required
