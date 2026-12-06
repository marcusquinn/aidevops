#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Resolve the repository a `git init` would create or reinitialise (GH#41602).

`git init [<directory>]` acts on its explicit destination, not on the caller's
working directory. Classify that destination, never `$PWD`, and fail closed in
both directions: a canonical destination is refused whatever the caller's
directory is, and any vector whose destination cannot be resolved
unambiguously is refused with a reason that says so.
"""

from __future__ import annotations

import os
import re
from pathlib import Path

from canonical_git_management import is_managed_root, is_registered_common_dir
from canonical_git_repository import is_canonical

# Environment that redirects where Git writes; same set the clone guard rejects.
_REDIRECT_ENV = (
    "GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_INDEX_FILE",
    "GIT_OBJECT_DIRECTORY", "GIT_CONFIG_PARAMETERS", "GIT_CONFIG_COUNT",
    "GIT_TEMPLATE_DIR", "GIT_CONFIG_GLOBAL", "GIT_CONFIG_SYSTEM",
)
# A null-device config file can only remove configuration, so hermetic
# sandboxes that set it are not redirects (GH#41755).
_NULL_CONFIG_ENV = frozenset({"GIT_CONFIG_GLOBAL", "GIT_CONFIG_SYSTEM"})
_PATH_OPTIONS = frozenset({"--template", "--separate-git-dir"})
_VALUE_OPTIONS = _PATH_OPTIONS | {"-b", "--initial-branch", "--object-format", "--ref-format"}
_FLAG_OPTIONS = frozenset({"-q", "--quiet", "--bare", "--no-bare", "--shared"})
_SHELL_SYNTAX = re.compile(r"^~|[$`*?\[\]{}]")


class _Unresolvable(Exception):
    """The init target cannot be determined unambiguously."""


def _require(condition: bool, detail: str) -> None:
    if not condition:
        raise _Unresolvable(detail)


def _redirects(name: str) -> bool:
    """Whether inherited variable `name` can change what `git init` writes."""
    value = os.environ.get(name)
    return bool(value) and not (name in _NULL_CONFIG_ENV and value == os.devnull)


def _base_dir(cwd: str, prefix: list[str]) -> Path:
    """Apply successive `-C` options; any other global option is unsupported."""
    pairs = list(zip(prefix[0::2], prefix[1::2]))
    _require(
        len(prefix) % 2 == 0 and all(option == "-C" for option, _ in pairs),
        "only '-C' global options are supported",
    )
    base = Path(os.path.join(cwd, *[value for _, value in pairs])).resolve()
    _require(base.is_dir(), "the '-C' path is not a directory")
    return base


def _parse_init_args(args: list[str]) -> tuple[str, list[str]]:
    """Return (destination, auxiliary paths); raise on any unknown option."""
    positional: list[str] = []
    paths: list[str] = []
    remaining = iter(args)
    for arg in remaining:
        name, equals, value = arg.partition("=")
        if arg == "--":
            positional.extend(remaining)
        elif not arg.startswith("-"):
            positional.append(arg)
        elif name in _VALUE_OPTIONS:
            value = value if equals else next(remaining, "")
            _require(bool(value), f"option '{name}' has no value")
            paths.extend([value] * (name in _PATH_OPTIONS))
        else:
            _require(
                arg in _FLAG_OPTIONS or (name == "--shared" and bool(value)),
                f"unsupported option '{arg}'",
            )
    _require(len(positional) <= 1, "more than one directory argument")
    return (positional[0] if positional else ""), paths


def _is_canonical_path(real_git_path: str, path: Path) -> bool:
    """Whether path is, or lies inside, a canonical checkout or its Git metadata."""
    #aidevops:trust-boundary: a path-ancestry check and a native probe from the
    # nearest existing ancestor must both clear the path; either one refuses.
    ancestry = (path, *path.parents)
    if any(is_managed_root(str(p)) or is_registered_common_dir(str(p)) for p in ancestry):
        return True
    anchor = next(p for p in ancestry if p.exists())
    return is_canonical(real_git_path, str(anchor), [])


def classify_init(
    real_git_path: str, cwd: str, prefix: list[str], args: list[str],
    check_unresolved: bool,
) -> tuple[bool, str]:
    """Classify `git init` by the repository it would create or reinitialise."""
    try:
        _require(
            not any(_redirects(name) for name in _REDIRECT_ENV),
            "inherited Git environment redirects the repository",
        )
        base = _base_dir(cwd, prefix)
        destination, auxiliary = _parse_init_args(args)
        literals = [destination, *auxiliary]
        _require(
            not (check_unresolved and any(_SHELL_SYNTAX.search(v) for v in literals)),
            "unresolved shell syntax in the target path",
        )
        targets = [(base / value).resolve() for value in literals]
        _require(
            not targets[0].exists() or targets[0].is_dir(),
            "the destination exists and is not a directory",
        )
        # A `.git` symlink or gitfile can redirect init's writes (or move a linked
        # worktree's shared storage) into a repository this check never inspected.
        dot_git = targets[0] / ".git"
        _require(
            not (dot_git.is_symlink() or dot_git.is_file()),
            "the destination's '.git' is a link or gitfile",
        )
        for target in targets:
            if _is_canonical_path(real_git_path, target):
                return False, f"canonical worktree mutation via 'git init' targeting {target}"
    except (_Unresolvable, OSError, RuntimeError, ValueError) as error:
        return False, f"unresolvable Git repository target for 'git init': {error}"
    return True, "init at an explicit destination outside canonical checkouts"
