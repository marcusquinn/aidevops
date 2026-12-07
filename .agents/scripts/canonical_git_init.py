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

import os
import re
import shlex
from pathlib import Path

from canonical_git_invocation import without_neutral_flags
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
# Variables that name a path Git writes to or copies from. They are classified
# as init targets (GH#41744).
_PATH_ENV = (
    "GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_INDEX_FILE",
    "GIT_OBJECT_DIRECTORY", "GIT_TEMPLATE_DIR",
)
_PATH_OPTIONS = frozenset({"--template", "--separate-git-dir"})
_VALUE_OPTIONS = _PATH_OPTIONS | {"-b", "--initial-branch", "--object-format", "--ref-format"}
_FLAG_OPTIONS = frozenset({"-q", "--quiet", "--bare", "--no-bare", "--shared"})
# A line break means the parser kept a backslash continuation that the shell
# removes, so the screened text is not what Git receives.
_SHELL_SYNTAX = re.compile(r"^~|[$`*?\[\]{}\n\r]")
# `-c` keys that change what init copies in or loads (GH#41733): parity with
# `--template` and GIT_TEMPLATE_DIR, includes that could set them, and
# `core.worktree` defensively. Git section and variable names are case-insensitive.
_REDIRECT_CONFIG = re.compile(
    r"init\.templatedir|core\.worktree|include\..*|includeif\..*", re.IGNORECASE
)
_CONFIG_FILE_RISK = re.compile(
    r"templatedir|worktree|^\s*\[\s*include", re.IGNORECASE | re.MULTILINE
)


_MAX_CONFIG_COUNT = 1000


class _Unresolvable(Exception):
    """The init target cannot be determined unambiguously."""


def _require(condition: bool, detail: str) -> None:
    if not condition:
        raise _Unresolvable(detail)


def _env_config_keys() -> list[str]:
    """Config keys injected through GIT_CONFIG_PARAMETERS / GIT_CONFIG_COUNT."""
    keys: list[str] = []
    try:
        keys.extend(t.partition("=")[0] for t in shlex.split(os.environ.get("GIT_CONFIG_PARAMETERS", "")))
    except ValueError:
        keys.append("<unparseable GIT_CONFIG_PARAMETERS>")
    count = os.environ.get("GIT_CONFIG_COUNT", "")
    if count.isdigit() and int(count) <= _MAX_CONFIG_COUNT:
        for i in range(int(count)):
            key = os.environ.get(f"GIT_CONFIG_KEY_{i}")
            if not key or f"GIT_CONFIG_VALUE_{i}" not in os.environ:
                keys.append("<missing indexed config entry>")
                break
            keys.append(key)
    elif count:
        keys.append("<invalid GIT_CONFIG_COUNT>")
    return keys


def _config_file_redirects(value: str) -> bool:
    """Whether a config file named by env sets a key that changes init's writes."""
    # Git resolves a relative path after `git init D` changes directory, so
    # screening from this process's directory would read a different file.
    if not os.path.isabs(value):
        return True
    try:
        # utf-8-sig drops a leading BOM, which Git ignores but the regex would not.
        text = Path(value).read_text(encoding="utf-8-sig", errors="replace")
    except OSError:
        return True
    return bool(_CONFIG_FILE_RISK.search(text))


def _redirects(name: str) -> bool:
    """Whether inherited variable `name` can change what `git init` writes.

    Session-injected config (signing, identity, safe.directory) does not move
    init's destination or template, so it is screened by key rather than refused
    wholesale (GH#41768).
    """
    value = os.environ.get(name)
    if not value or (name in _NULL_CONFIG_ENV and value == os.devnull):
        return False
    #aidevops:trust-boundary: only configuration proven free of template,
    # worktree and include keys is accepted; unreadable or unparseable is refused.
    if name in ("GIT_CONFIG_PARAMETERS", "GIT_CONFIG_COUNT"):
        return any(
            key.startswith("<") or _REDIRECT_CONFIG.fullmatch(key)
            for key in _env_config_keys()
        )
    if name in _NULL_CONFIG_ENV:
        return _config_file_redirects(value)
    return True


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


def _base_dir(cwd: str, directories: list[str]) -> Path:
    """Apply successive `-C` options to the caller's directory."""
    base = Path(os.path.join(cwd, *directories)).resolve()
    _require(base.is_dir(), "the '-C' path is not a directory")
    return base


def _parse_init_args(args: list[str]) -> tuple[str, list[str], bool]:
    """Return (destination, auxiliary paths, bare); raise on any unknown option."""
    positional: list[str] = []
    paths: list[str] = []
    bare = False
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
            if arg == "--bare":
                bare = True
            elif arg == "--no-bare":
                bare = False
    _require(len(positional) <= 1, "more than one directory argument")
    return (positional[0] if positional else ""), paths, bare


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


def _require_plain_template(template: Path) -> None:
    """Refuse a template tree holding links, which init would copy into the new repository."""
    #aidevops:trust-boundary: a copied symlink or gitfile could later redirect
    # init's config writes into a canonical repository.
    _require(not template.is_symlink(), "the template directory is a symlink")
    if not template.is_dir():
        return
    for root, dirs, files in os.walk(template):
        for entry in (*dirs, *files):
            _require(
                not (Path(root) / entry).is_symlink() and entry != ".git",
                "the template tree contains a symlink or gitfile",
            )


_GIT_DIR_ENTRIES = ("config", "commondir", "gitdir", "HEAD", "hooks")


def _require_plain_git_dir(git_dir: Path) -> None:
    """Refuse a Git directory whose control entries are symlinks.

    Init rewrites `config` in place, so a symlinked entry writes through to
    whatever it names, which may be canonical storage.
    """
    #aidevops:trust-boundary: symlinked control entries are refused outright.
    if not git_dir.is_dir():
        return
    for name in _GIT_DIR_ENTRIES:
        _require(
            not (git_dir / name).is_symlink(),
            f"the Git directory entry '{name}' is a symlink",
        )
    hooks = git_dir / "hooks"
    if hooks.is_dir():
        _require(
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


def _env_path_targets(base: Path, destination: Path) -> list[Path]:
    """Resolve inherited path variables to the locations they redirect init to.

    Git resolves a relative value from the directory it runs in, which is the
    destination when one is given, so both candidates are classified.
    """
    #aidevops:trust-boundary: each set value becomes a target for the canonical
    # check; a relative value is checked against both possible bases.
    # GIT_INDEX_FILE names a file; the ancestry check covers its directory.
    resolved = [
        (root / os.environ[name]).resolve()
        for name in _PATH_ENV if os.environ.get(name)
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


def _screen_init_sources(base: Path, destination: Path, bare: bool, args: list[str]) -> None:
    """Refuse link-bearing Git metadata or template trees that init would write or copy."""
    # The destination root is Git metadata only for a bare repository; for a
    # normal init Git writes into `<destination>/.git`.
    if bare:
        _require_plain_git_dir(destination)
    _require_plain_git_dir(destination / ".git")
    for template in auxiliary_templates(args):
        _require_plain_template((base / template).resolve())
    env_template = os.environ.get("GIT_TEMPLATE_DIR")
    if env_template:
        for root in (base, destination):
            _require_plain_template((root / env_template).resolve())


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
        env_targets = _env_path_targets(base, targets[0])
        _screen_init_sources(base, targets[0], bare, args)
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
