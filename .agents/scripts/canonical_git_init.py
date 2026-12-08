#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Resolve the repository a `git init` would create or reinitialise (GH#41602).

`git init [<directory>]` acts on its explicit destination, not on the caller's
working directory. Classify that destination, never `$PWD`, and fail closed in
both directions: a canonical destination is refused whatever the caller's
directory is, and any vector whose destination cannot be resolved
unambiguously is refused with a reason that says so. Global `-c` options do
not move the destination and are accepted once screened (GH#41733).
"""

from __future__ import annotations

from collections.abc import Iterator
import os
import re
import shlex
from pathlib import Path

from canonical_git_invocation import without_neutral_flags
from canonical_git_init_screen import (
    PATH_ENV as _PATH_ENV,
    Unresolvable as _Unresolvable,
    consume_short_cluster as _consume_short_cluster,
    env_path_targets,
    require as _require,
    resolve_init_base as _base_dir,
    screen_init_sources,
)
from canonical_git_init_env import REDIRECT_CONFIG as _REDIRECT_CONFIG, redirects as _redirects
from canonical_git_management import is_managed_root, is_registered_common_dir
from canonical_git_repository import is_canonical

# Environment that redirects where Git writes; same set the clone guard rejects.
_REDIRECT_ENV = (
    "GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_INDEX_FILE",
    "GIT_OBJECT_DIRECTORY", "GIT_CONFIG_PARAMETERS", "GIT_CONFIG_COUNT",
    "GIT_TEMPLATE_DIR", "GIT_CONFIG_GLOBAL", "GIT_CONFIG_SYSTEM",
)
_PATH_OPTIONS = frozenset({"--template", "--separate-git-dir"})
_VALUE_OPTIONS = _PATH_OPTIONS | {"-b", "--initial-branch", "--object-format", "--ref-format"}
_FLAG_OPTIONS = frozenset({"-q", "--quiet", "--bare", "--no-bare", "--shared"})
# A line break means the parser kept a backslash continuation that the shell
# removes, so the screened text is not what Git receives.
_SHELL_SYNTAX = re.compile(r"^~|[$`*?\[\]{}\n\r]")
def _split_prefix(prefix: list[str]) -> tuple[list[str], list[str]]:
    """Return (`-C` values, `-c` entries); other non-neutral global options are unsupported."""
    # GH#41749: target-neutral flags such as npm's --no-replace-objects never move
    # the destination, so they must not make init unresolvable.
    prefix = without_neutral_flags(prefix)
    pairs = list(zip(prefix[0::2], prefix[1::2]))
    _require(
        len(prefix) % 2 == 0 and all(option in ("-C", "-c") for option, _ in pairs),
        "only '-C' and '-c' global options are supported",
    )
    config = [value for option, value in pairs if option == "-c"]
    #aidevops:trust-boundary: `-c` never moves init's destination, but a key
    # that sources template or included content stays refused (GH#41733).
    for entry in config:
        key = entry.partition("=")[0]
        _require(
            not _REDIRECT_CONFIG.fullmatch(key),
            f"config '{key}' can change what 'git init' writes",
        )
    return [value for option, value in pairs if option == "-C"], config


def _consume_option(
    arg: str, remaining: Iterator[str], paths: list[str], bare: bool,
) -> bool:
    """Validate one `git init` option token and return updated `bare` state."""
    name, equals, value = arg.partition("=")
    if name in _VALUE_OPTIONS:
        value = value if equals else next(remaining, "")
        _require(bool(value), f"option '{name}' has no value")
        paths.extend([value] * (name in _PATH_OPTIONS))
        return bare
    if not arg.startswith("--") and len(arg) > 2:
        _consume_short_cluster(arg, remaining)
        return bare
    _require(
        arg in _FLAG_OPTIONS or (name == "--shared" and bool(value)),
        f"unsupported option '{arg}'",
    )
    return True if arg == "--bare" else (False if arg == "--no-bare" else bare)


def _parse_init_args(args: list[str]) -> tuple[str, list[str], bool]:
    """Return (destination, auxiliary paths, bare); raise on any unknown option."""
    positional: list[str] = []
    paths: list[str] = []
    bare = False
    remaining = iter(args)
    for arg in remaining:
        if arg == "--":
            positional.extend(remaining)
        elif not arg.startswith("-"):
            positional.append(arg)
        else:
            bare = _consume_option(arg, remaining, paths, bare)
    _require(len(positional) <= 1, "more than one directory argument")
    return (positional[0] if positional else ""), paths, bare


def resolve_init_target(cwd: str, prefix: list[str], args: list[str]) -> Path | None:
    """Return the resolved destination path for a safe `git init` `-C` target, or None."""
    try:
        directories, _ = _split_prefix(prefix)
        destination, _, _ = _parse_init_args(args)
        candidates = [*directories, *([destination] if destination else [])]
        if not directories or any(_SHELL_SYNTAX.search(v) for v in candidates):
            return None
        target = (_base_dir(cwd, directories) / destination).resolve()
        return target if target.is_absolute() else None
    except (_Unresolvable, OSError, RuntimeError, ValueError):
        return None


def auxiliary_templates(args: list[str]) -> list[str]:
    """Values of `--template` in init args."""
    found: list[str] = []
    remaining = iter(args)
    for arg in remaining:
        if arg == "--":
            break
        name, equals, value = arg.partition("=")
        if name in _VALUE_OPTIONS:
            value = value if equals else next(remaining, "")
            if name == "--template" and value:
                found.append(value)
    return found


def _is_canonical_path(real_git_path: str, path: Path) -> bool:
    """Whether path is, or lies inside, a canonical checkout or its Git metadata."""
    #aidevops:trust-boundary: a path-ancestry check and a native probe from the
    # nearest existing ancestor must both clear the path; either one refuses.
    ancestry = (path, *path.parents)
    if any(is_managed_root(str(p)) or is_registered_common_dir(str(p)) for p in ancestry):
        return True
    anchor = next(p for p in ancestry if p.is_dir())
    return is_canonical(real_git_path, str(anchor), [])


def classify_init(
    real_git_path: str, cwd: str, prefix: list[str], args: list[str],
    check_unresolved: bool,
) -> tuple[bool, str]:
    """Classify `git init` by the repository it would create or reinitialise."""
    try:
        _require(
            not any(_redirects(name) for name in _REDIRECT_ENV if name not in _PATH_ENV),
            "inherited Git environment redirects the repository",
        )
        directories, config = _split_prefix(prefix)
        base = _base_dir(cwd, directories)
        destination, auxiliary, bare = _parse_init_args(args)
        literals = [destination, *auxiliary]
        # A shell expansion inside a `-c` entry could still introduce a screened key.
        _require(
            not (check_unresolved
                 and any(_SHELL_SYNTAX.search(v) for v in [*literals, *config])),
            "unresolved shell syntax in the target path or config",
        )
        targets = [(base / value).resolve() for value in literals]
        env_targets = env_path_targets(base, targets[0])
        screen_init_sources(base, targets[0], bare, auxiliary_templates(args))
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
        for target in [*targets, *env_targets]:
            if _is_canonical_path(real_git_path, target):
                return False, f"canonical worktree mutation via 'git init' targeting {target}"
    except (_Unresolvable, OSError, RuntimeError, ValueError) as error:
        return False, f"unresolvable Git repository target for 'git init': {error}"
    return True, "init at an explicit destination outside canonical checkouts"
