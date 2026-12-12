#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Private OpenCode snapshot exception for the canonical Git guard."""

from __future__ import annotations

from collections.abc import Iterator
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


def _v2_inventory(storage: Path) -> dict[str, os.stat_result] | None:
    """Inventory without following links; missing or changing members fail closed."""
    def reject_error(error: OSError) -> None:
        raise error

    entries = {}
    try:
        entries["."] = storage.lstat()
        for base, directories, files in os.walk(storage, onerror=reject_error):
            for name in directories + files:
                path = Path(base) / name
                info = path.lstat()
                if not (stat.S_ISDIR(info.st_mode) or stat.S_ISREG(info.st_mode)):
                    return None
                entries[str(path.relative_to(storage))] = info
    except OSError:
        return None
    return entries


def _v2_private_members(entries: dict[str, os.stat_result]) -> bool:
    """Only complete, in-store index inode groups may have multiple links.

    Git replaces these indexes by lock-and-rename, never by modifying the linked
    inode. Count *all* links: an otherwise convincing internal pair with one
    additional external alias must still be denied. No object/config/lock links.
    """
    groups: dict[tuple[int, int], list[str]] = {}
    for name, info in entries.items():
        if stat.S_ISREG(info.st_mode):
            groups.setdefault((info.st_dev, info.st_ino), []).append(name)
    for names in groups.values():
        if any(entries[name].st_nlink != len(names) for name in names):
            return False
        if len(names) > 1 and not all(
            name == "index" or re.fullmatch(r"index\.opencode-[0-9]+-[0-9]+-[a-z0-9]+", name)
            for name in names
        ):
            return False
    return True


def _v2_snapshot_is_private(
    real_git_path: str, cwd: str, prefix: list[str], identity: tuple[str, ...]
) -> bool:
    """Prove v2 index, lock and object destinations on every invocation."""
    common, git_dir, top = identity
    root = _snapshot_root()
    storage = Path(git_dir)
    if not root or root not in storage.parents or storage.name == ".git":
        return False
    if storage.resolve() != storage or Path(common) != storage:
        return False
    if is_registered_common_dir(str(storage)):
        return False
    canonical = git_output(real_git_path, top, "rev-parse", "--path-format=absolute", "--git-common-dir")
    if not canonical or Path(canonical).resolve() == storage:
        return False
    selected = os.environ.get("GIT_INDEX_FILE", "")
    index = Path(selected) if selected else storage / "index"
    if index.parent != storage or (index.name != "index" and not re.fullmatch(
        r"index\.opencode-[0-9]+-[0-9]+-[a-z0-9]+", index.name
    )):
        return False
    # Effective settings include global config and includes, not just local config.
    # Filters/fsmonitor can execute arbitrary writers; partial clones can fetch
    # into another repository through alternates. Neither is a private capture.
    config = git_output(real_git_path, cwd, *prefix, "config", "--null", "--list")
    if not config:
        return False
    for record in config.split("\0"):
        key, _, value = record.partition("\n")
        key = key.lower()
        if (key.startswith("filter.") or key == "extensions.partialclone"
                or (key.startswith("remote.") and key.endswith(".promisor"))
                or (key == "core.fsmonitor" and value.lower() != "false")):
            return False
    before = _v2_inventory(storage)
    if before is None or not _v2_private_members(before):
        return False
    # A missing temporary index is legitimate on first capture. lstat inventory
    # also covers its prospective .lock and objects, rejecting symlink escapes.
    # Recheck identities/membership rather than caching approval across captures.
    after = _v2_inventory(storage)
    def fingerprints(entries: dict[str, os.stat_result]) -> dict[str, tuple[int, ...]]:
        # Reading the directories can itself change atime; it is not identity.
        return {name: (info.st_dev, info.st_ino, info.st_mode, info.st_nlink,
                       info.st_size, info.st_mtime_ns, info.st_ctime_ns)
                for name, info in entries.items()}

    return after is not None and fingerprints(before) == fingerprints(after) and storage.resolve() == storage


def is_isolated_opencode_snapshot(
    real_git_path: str, cwd: str, prefix: list[str], subcommand: str, args: list[str]
) -> bool:
    """Permit index/object maintenance, never checkout writes, in private snapshots."""
    safe_args = {
        "add": ([], ["."], ["--all"], ["--all", "--sparse"]),
        "write-tree": ([],),
        "gc": ([], ["--prune=7.days"]),
        "prune": ([],),
        "update-index": (
            ["--force-remove", "-z", "--stdin"],
            ["--add", "--remove", "--replace", "-z", "--stdin"],
            ["--no-split-index"],
        ),
    }
    if args not in safe_args.get(subcommand, ()):
        return False
    #aidevops:trust-boundary -- explicit private Git storage is not a checkout edit.
    v2 = subcommand == "update-index" or (subcommand == "write-tree" and bool(os.environ.get("GIT_INDEX_FILE")))
    blocked = tuple(name for name in _SNAPSHOT_BLOCKED_ENV if not (v2 and name == "GIT_INDEX_FILE"))
    if any(os.environ.get(name) for name in blocked) or not _snapshot_git_dir(prefix):
        return False
    identity = tuple(
        git_output(real_git_path, cwd, *prefix, "rev-parse", "--path-format=absolute", flag)
        for flag in ("--git-common-dir", "--git-dir", "--show-toplevel")
    )
    if not all(identity):
        return False
    if v2:
        return _v2_snapshot_is_private(real_git_path, cwd, prefix, identity)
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
