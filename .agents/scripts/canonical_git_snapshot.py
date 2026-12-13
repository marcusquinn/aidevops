#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Private OpenCode snapshot exception for the canonical Git guard."""

from __future__ import annotations

from collections.abc import Iterator
import hashlib
import os
import re
import stat
from pathlib import Path

from canonical_git_management import is_registered_common_dir
from canonical_git_repository import git_output


_SNAPSHOT_BLOCKED_ENV = (
    "GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_INDEX_FILE",
    "GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES",
    "GIT_CONFIG_COUNT", "GIT_CONFIG_PARAMETERS",
)
_SAFE_SNAPSHOT_CONFIG = {
    "core.autocrlf=false", "core.longpaths=true", "core.fsmonitor=false",
}


def _parse_snapshot_option(option: str, remaining: Iterator[str]) -> tuple[bool, str]:
    """Validate one snapshot prefix option and return (valid, git_dir_value)."""
    result = (False, "")
    if option == "--git-dir":
        value = next(remaining, "")
        result = (bool(value), value)
    elif option in {"--work-tree", "-C"}:
        result = (bool(next(remaining, "")), "")
    elif option.startswith("--git-dir="):
        value = option.split("=", 1)[1]
        result = (bool(value), value)
    elif option.startswith("--work-tree="):
        result = (True, "")
    elif option == "-c":
        result = (next(remaining, "") in _SAFE_SNAPSHOT_CONFIG, "")
    return result


def _snapshot_git_dir(prefix: list[str]) -> str:
    """Validate snapshot prefix options and return the explicit --git-dir value."""
    git_dir = ""
    remaining = iter(prefix)
    for option in remaining:
        valid, value = _parse_snapshot_option(option, remaining)
        if not valid:
            return ""
        git_dir = value or git_dir
    return git_dir


def _entry_is_private(path: str) -> bool:
    """Reject symlinks and hardlinks; ignore entries pruned concurrently."""
    try:
        info = os.lstat(path)
    except FileNotFoundError:
        return True
    if stat.S_ISLNK(info.st_mode):
        return False
    return not (stat.S_ISREG(info.st_mode) and info.st_nlink > 1)


def _snapshot_has_private_files(storage: Path) -> bool:
    """Reject nested symlinks and shared files, including object fanout/pack paths."""
    def reject_walk_error(error: OSError) -> None:
        if not isinstance(error, FileNotFoundError):
            raise error

    try:
        return all(
            _entry_is_private(os.path.join(base, name))
            for base, directories, files in os.walk(storage, onerror=reject_walk_error)
            for name in directories + files
        )
    except OSError:
        return False


def _snapshot_root() -> Path | None:
    """Return the resolved OpenCode snapshot root if unredirected."""
    data_home = Path(os.environ.get("XDG_DATA_HOME") or Path.home() / ".local/share")
    if not data_home.is_absolute():
        return None
    root = data_home.resolve() / "opencode/snapshot"
    return root if root.resolve() == root else None


def _snapshot_storage_is_private(real_git_path: str, identity: tuple[str, ...]) -> bool:
    """Require unshared storage under the snapshot root, separate from the checkout."""
    common, git_dir, top = identity
    root = _snapshot_root()
    if not root:
        return False
    storage = Path(git_dir).resolve()
    canonical_common = git_output(
        real_git_path, top, "rev-parse", "--path-format=absolute", "--git-common-dir"
    )
    return all((
        root in storage.parents,
        storage.name != ".git",
        not is_registered_common_dir(str(storage)),
        Path(common).resolve() == storage,
        bool(canonical_common),
        Path(canonical_common).resolve() != storage,
    )) and _snapshot_has_private_files(storage)


_CAPTURE_ARGS = {
    ("update-index", "--add", "--remove", "--replace", "-z", "--stdin"),
    ("update-index", "--force-remove", "-z", "--stdin"),
    ("update-index", "--no-split-index"),
    ("write-tree",),
}
TEMP_INDEX = re.compile(r"index\.opencode-[0-9]{13}-[0-9]+-[a-z0-9]+")


def capture_target(argv: list[str]) -> tuple[Path, Path, str]:
    """Validate the exact v2.4.6 protocol. This is NOT permission to exec Git."""
    if (len(argv) < 5 or argv[0] != "--git-dir" or argv[2] != "--work-tree"
            or tuple(argv[4:]) not in _CAPTURE_ARGS):
        raise ValueError("unexpected capture operation")
    # No inherited Git indirection, config, trace destination or alternate.
    if any(key.startswith("GIT_") and key not in {
        "GIT_INDEX_FILE", "GIT_TERMINAL_PROMPT", "GIT_OPTIONAL_LOCKS", "GIT_PAGER",
    } for key in os.environ):
        raise ValueError("unexpected Git environment")
    root = _snapshot_root()
    work = Path.cwd()
    raw = Path(argv[1])
    if not root or str(work) != argv[3] or not raw.is_absolute() or ".." in raw.parts:
        raise ValueError("invalid capture roots")
    # Hash.fast is a path key, not an authentication primitive.
    key = hashlib.sha1(os.fsencode(work), usedforsecurity=False).hexdigest()
    store = root / raw.parent.name / raw.name
    initializing = raw.name != key
    if (not re.fullmatch(r"[0-9a-f]{40}(?:[0-9a-f]{24})?", raw.parent.name)
            or not re.fullmatch(key + r"(?:\.init-[0-9]+-[a-z0-9]+)?", raw.name)):
        raise ValueError("unexpected capture key")
    if raw.resolve(strict=True) != store or store.resolve(strict=True) != store:
        raise ValueError("redirected capture store")
    if (work in store.parents or store in work.parents or ".git" in store.parts
            or is_registered_common_dir(str(store))):
        raise ValueError("unverified capture store")
    index = Path(os.environ.get("GIT_INDEX_FILE", ""))
    seed = initializing and argv[4:] == ["update-index", "--no-split-index"]
    if (index.parent != raw or not index.is_absolute()
            or not (index.name == "index" if seed else TEMP_INDEX.fullmatch(index.name))
            or (initializing and not seed)):
        raise ValueError("unexpected private index")
    return store, work, index.name


def is_isolated_opencode_snapshot(
    real_git_path: str, cwd: str, prefix: list[str], subcommand: str, args: list[str]
) -> bool:
    """Permit index/object maintenance, never checkout writes, in private snapshots."""
    # V2 is execution-only via canonical_git_capture.py, never a reusable allow.
    safe_args = {
        "add": ([], ["."], ["--all"], ["--all", "--sparse"]),
        "write-tree": ([],),
        "gc": ([], ["--prune=7.days"]),
        "prune": ([],),
    }
    if args not in safe_args.get(subcommand, ()):
        return False
    #aidevops:trust-boundary -- explicit private Git storage is not a checkout edit.
    if any(os.environ.get(name) for name in _SNAPSHOT_BLOCKED_ENV) or not _snapshot_git_dir(prefix):
        return False
    identity = tuple(
        git_output(real_git_path, cwd, *prefix, "rev-parse", "--path-format=absolute", flag)
        for flag in ("--git-common-dir", "--git-dir", "--show-toplevel")
    )
    if not all(identity):
        return False
    # Filtered repacks can export packs outside objects/ without filesystem links.
    # Inspect effective config, including global settings and repository includes.
    if subcommand == "gc" and git_output(
        real_git_path, cwd, *prefix, "config", "--get", "gc.repackFilterTo"
    ):
        return False
    return _snapshot_storage_is_private(real_git_path, identity)


def is_isolated_opencode_snapshot_init(cwd: str, prefix: list[str], args: list[str]) -> bool:
    """Permit `git init` that bootstraps a private OpenCode snapshot store."""
    #aidevops:trust-boundary -- init target must lie strictly inside the snapshot root.
    if args not in ([], ["-q"], ["--quiet"], ["--bare"]):
        return False
    if any(os.environ.get(name) for name in (*_SNAPSHOT_BLOCKED_ENV, "GIT_TEMPLATE_DIR")):
        return False
    value = _snapshot_git_dir(prefix)
    root = _snapshot_root()
    if not value or not root:
        return False
    target = Path(os.path.join(cwd, value)).resolve()
    return all((
        root in target.parents,
        target.name != ".git",
        not is_registered_common_dir(str(target)),
    )) and (not target.exists() or _snapshot_has_private_files(target))
