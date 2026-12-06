#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Resolve the repository a `git init` would create or reinitialise (GH#41602).

`git init [<directory>]` acts on its explicit destination, not on the caller's
working directory. Classify that destination, never `$PWD`. The decision is
fail-closed in both directions:

- a canonical destination is refused whatever the caller's directory is;
- any vector whose destination cannot be resolved unambiguously is refused
  with a reason that says so, never treated as safe.
"""

from __future__ import annotations

import os
import re
from pathlib import Path

from canonical_git_management import is_managed_root, is_registered_common_dir
from canonical_git_repository import is_canonical

# Environment that redirects where Git writes; same set the clone guard rejects.
_REDIRECT_ENV = (
    "GIT_DIR",
    "GIT_WORK_TREE",
    "GIT_COMMON_DIR",
    "GIT_INDEX_FILE",
    "GIT_OBJECT_DIRECTORY",
    "GIT_CONFIG_PARAMETERS",
    "GIT_CONFIG_COUNT",
    "GIT_TEMPLATE_DIR",
    "GIT_CONFIG_GLOBAL",
    "GIT_CONFIG_SYSTEM",
)
# Global flags that cannot change which repository init writes to.
_HARMLESS_GLOBAL_FLAGS = frozenset({"--no-pager", "-P", "--no-optional-locks"})
_INIT_VALUE_OPTIONS = frozenset(
    {"-b", "--initial-branch", "--object-format", "--ref-format",
     "--template", "--separate-git-dir"}
)
_INIT_PATH_OPTIONS = frozenset({"--template", "--separate-git-dir"})
_INIT_FLAG_OPTIONS = frozenset({"-q", "--quiet", "--bare", "--no-bare", "--shared"})
_SHELL_SYNTAX = re.compile(r"[$`*?\[\]{}]")


class _Unresolvable(Exception):
    """The init target cannot be determined unambiguously."""


def _unresolvable(detail: str) -> tuple[bool, str]:
    return False, f"unresolvable Git repository target for 'git init': {detail}"


def _resolve_base(cwd: str, prefix: list[str]) -> Path:
    """Apply `-C` pairs; accept only options that cannot redirect the target."""
    base = cwd
    remaining = iter(prefix)
    for option in remaining:
        if option in _HARMLESS_GLOBAL_FLAGS:
            continue
        value = next(remaining, None)
        if option == "-C" and value is not None:
            base = os.path.join(base, value)
        elif option == "-c" and value and re.fullmatch(
            r"init\.defaultbranch=[A-Za-z0-9._/-]+", value, re.IGNORECASE
        ):
            continue
        else:
            raise _Unresolvable(f"global option '{option}' is not supported")
    resolved = Path(base).expanduser().resolve()
    if not resolved.is_dir():
        raise _Unresolvable("the working directory '-C' path is not a directory")
    return resolved


def _parse_init_args(args: list[str]) -> tuple[str, list[str], str]:
    """Return (destination, auxiliary paths, separate git dir); fail on unknowns."""
    positional: list[str] = []
    auxiliary: list[str] = []
    separate = ""
    terminated = False
    remaining = iter(args)
    for arg in remaining:
        if terminated or not arg.startswith("-") or arg == "-":
            positional.append(arg)
        elif arg == "--":
            terminated = True
        else:
            option, equals, value = arg.partition("=")
            if option in _INIT_VALUE_OPTIONS:
                value = value if equals else next(remaining, "")
                if not value:
                    raise _Unresolvable(f"option '{option}' has no value")
                if option in _INIT_PATH_OPTIONS:
                    auxiliary.append(value)
                if option == "--separate-git-dir":
                    separate = value
            elif option == "--shared" and equals and value:
                continue
            elif arg in _INIT_FLAG_OPTIONS:
                continue
            else:
                raise _Unresolvable(f"unsupported option '{arg}'")
    if len(positional) > 1:
        raise _Unresolvable("more than one directory argument")
    return (positional[0] if positional else ""), auxiliary, separate


def _path_is_protected(path: Path) -> bool:
    """Checkout ancestry and registered separate Git metadata ancestry."""
    return any(
        is_managed_root(str(parent)) or is_registered_common_dir(str(parent))
        for parent in (path, *path.parents)
    )


def _nearest_existing(path: Path) -> Path:
    for candidate in (path, *path.parents):
        if candidate.exists():
            return candidate
    raise _Unresolvable("no existing ancestor directory")


def _is_empty_or_absent(path: Path) -> bool:
    return not path.exists() or (path.is_dir() and next(path.iterdir(), None) is None)


def _check_literal(value: str, check_unresolved: bool) -> None:
    if check_unresolved and (value.startswith("~") or _SHELL_SYNTAX.search(value)):
        raise _Unresolvable("unresolved shell syntax in the target path")


def _refuse_canonical(path: Path) -> tuple[bool, str]:
    return False, f"canonical worktree mutation via 'git init' targeting {path}"


def classify_init(
    real_git_path: str, cwd: str, prefix: list[str], args: list[str],
    check_unresolved: bool,
) -> tuple[bool, str]:
    """Classify `git init` by the repository it would create or reinitialise."""
    #aidevops:trust-boundary: this may only allow a destination proven absent or
    # non-canonical. Every unknown option, redirecting environment or ambiguous
    # path refuses; a canonical destination refuses whatever the caller's $PWD.
    if any(os.environ.get(name) for name in _REDIRECT_ENV):
        return _unresolvable("inherited Git environment redirects the repository")
    try:
        base = _resolve_base(cwd, prefix)
        destination, auxiliary, separate = _parse_init_args(args)
        for value in (destination, *auxiliary):
            _check_literal(value, check_unresolved)
        target = (base / destination).resolve() if destination else base
        if target.exists() and not target.is_dir():
            raise _Unresolvable("the destination exists and is not a directory")
        anchor = _nearest_existing(target)
        if _path_is_protected(target) or is_canonical(real_git_path, str(anchor), []):
            return _refuse_canonical(target)
        for value in auxiliary:
            aux = (base / value).resolve()
            if _path_is_protected(aux) or is_canonical(
                real_git_path, str(_nearest_existing(aux)), []
            ):
                return _refuse_canonical(aux)
        if separate and not (
            _is_empty_or_absent(target) and _is_empty_or_absent((base / separate).resolve())
        ):
            raise _Unresolvable("--separate-git-dir needs absent or empty directories")
    except (_Unresolvable, OSError, RuntimeError, ValueError) as error:
        return _unresolvable(str(error) or "path resolution failed")
    return True, "init at an explicit destination outside canonical checkouts"
