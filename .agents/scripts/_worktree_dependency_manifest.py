# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Fail-closed parsing of dependency inventories and workspace membership."""

from pathlib import Path
import re


class Rejected(ValueError):
    """A dependency snapshot cannot safely be provisioned."""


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


def workspace_pattern(line):
    match = re.fullmatch(r"\s+-\s+(['\"]?)(!?[a-zA-Z0-9_./*?@-]+)\1\s*(?:#.*)?", line)
    if not match:
        raise Rejected("unsupported-workspace-pattern")
    pattern = match[2]
    if pattern.lstrip("!").startswith("/") or ".." in Path(pattern).parts:
        raise Rejected("invalid-workspace-pattern")
    return pattern


PACKAGES_HEADER_RE = re.compile(r"^(?:packages|'packages'|\"packages\")[ \t]*:[ \t]*(?:#.*)?$")
PACKAGES_KEY_RE = re.compile(r"^(?:packages|'packages'|\"packages\")[ \t]*:")
TOP_LEVEL_KEY_RE = re.compile(r"^(?:[A-Za-z0-9_.-]+|'[^'\n]+'|\"[^\"\n]+\")[ \t]*:")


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
    section = False
    for line in config.decode("utf-8").splitlines():
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        if PACKAGES_HEADER_RE.fullmatch(line):
            saw_packages = True
            seen_top_key = True
            section = True
            continue
        if PACKAGES_KEY_RE.match(line):
            raise Rejected("unsupported-workspace-pattern")
        if line[0] in (" ", "\t"):
            if not seen_top_key:
                raise Rejected("unsupported-workspace-pattern")
            if section:
                patterns.append(workspace_pattern(line))
            continue
        section = False
        if not TOP_LEVEL_KEY_RE.match(line):
            raise Rejected("unsupported-workspace-pattern")
        seen_top_key = True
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


def required_dependencies(manifest):
    required = set(manifest.get("dependencies", {})) | set(manifest.get("devDependencies", {}))
    required -= set(manifest.get("optionalDependencies", {}))
    if any(not re.fullmatch(r"(?:@[a-zA-Z0-9_.-]+/)?[a-zA-Z0-9_.-]+", key)
           or key in {".", ".."} for key in required):
        raise Rejected("invalid-dependency-name")
    return required
