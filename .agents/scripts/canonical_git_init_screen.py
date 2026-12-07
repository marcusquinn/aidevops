#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Screen Git metadata, template trees and path variables for `git init` (GH#41744).

Split from `canonical_git_init.py` to keep each module small. Every check
fails closed by raising `Unresolvable`.
"""

from __future__ import annotations

import os
from pathlib import Path


class Unresolvable(Exception):
    """The init target cannot be determined unambiguously."""


def require(condition: bool, detail: str) -> None:
    if not condition:
        raise Unresolvable(detail)


# Variables that name a path Git writes to or copies from. They are classified
# as init targets (GH#41744).
PATH_ENV = (
    "GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_INDEX_FILE",
    "GIT_OBJECT_DIRECTORY", "GIT_TEMPLATE_DIR",
)
_GIT_DIR_ENTRIES = ("config", "commondir", "gitdir", "HEAD", "hooks")


def _require_plain_template(template: Path) -> None:
    """Refuse a template tree holding links, which init would copy into the new repository."""
    #aidevops:trust-boundary: a copied symlink or gitfile could later redirect
    # init's config writes into a canonical repository.
    require(not template.is_symlink(), "the template directory is a symlink")
    if not template.is_dir():
        return
    for root, dirs, files in os.walk(template):
        for entry in (*dirs, *files):
            require(
                not (Path(root) / entry).is_symlink() and entry != ".git",
                "the template tree contains a symlink or gitfile",
            )


def _require_plain_git_dir(git_dir: Path) -> None:
    """Refuse a Git directory whose control entries are symlinks.

    Init rewrites `config` in place, so a symlinked entry writes through to
    whatever it names, which may be canonical storage.
    """
    #aidevops:trust-boundary: symlinked control entries are refused outright.
    if not git_dir.is_dir():
        return
    for name in _GIT_DIR_ENTRIES:
        require(
            not (git_dir / name).is_symlink(),
            f"the Git directory entry '{name}' is a symlink",
        )
    hooks = git_dir / "hooks"
    if hooks.is_dir():
        require(
            not any(h.is_symlink() for h in hooks.iterdir()),
            "a hooks entry is a symlink",
        )


def _commondir_target(git_dir: Path) -> list[Path]:
    """Resolve a `commondir` indirection inside a Git directory to a write target."""
    try:
        text = (git_dir / "commondir").read_text(encoding="utf-8").strip()
    except OSError:
        return []
    return [(git_dir / text).resolve()] if text else []


def _env_git_dirs(name: str, base: Path, destination: Path) -> list[Path]:
    """Resolve one Git-directory variable against both possible base directories."""
    value = os.environ.get(name)
    return [(root / value).resolve() for root in (base, destination)] if value else []


def env_path_targets(base: Path, destination: Path) -> list[Path]:
    """Resolve inherited path variables to the locations they redirect init to.

    Git resolves a relative value from the directory it runs in, which is the
    destination when one is given, so both candidates are classified.
    """
    #aidevops:trust-boundary: each set value becomes a target for the canonical
    # check; a relative value is checked against both possible bases.
    # GIT_INDEX_FILE names a file; the ancestry check covers its directory.
    resolved = [
        (root / os.environ[name]).resolve()
        for name in PATH_ENV if os.environ.get(name)
        for root in (base, destination)
    ]
    # An outside GIT_DIR can name canonical storage through `commondir`.
    for name in ("GIT_DIR", "GIT_COMMON_DIR"):
        for git_dir in _env_git_dirs(name, base, destination):
            _require_plain_git_dir(git_dir)
            if name == "GIT_DIR":
                # The resolved common directory is another Git directory init
                # writes into, so it needs the same screening (GH#41744).
                for common in _commondir_target(git_dir):
                    _require_plain_git_dir(common)
                    resolved.append(common)
    return resolved


def screen_init_sources(base: Path, destination: Path, bare: bool, templates: list[str]) -> None:
    """Refuse link-bearing Git metadata or template trees that init would write or copy."""
    # The destination root is Git metadata only for a bare repository; for a
    # normal init Git writes into `<destination>/.git`.
    if bare:
        _require_plain_git_dir(destination)
    _require_plain_git_dir(destination / ".git")
    for template in templates:
        _require_plain_template((base / template).resolve())
    env_template = os.environ.get("GIT_TEMPLATE_DIR")
    if env_template:
        for root in (base, destination):
            _require_plain_template((root / env_template).resolve())
