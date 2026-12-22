"""Load the operator-owned repository scope for worktree cleanup."""

from __future__ import annotations

from dataclasses import dataclass
from functools import cached_property
import json
from pathlib import Path
import re
import subprocess  # nosec B404 # exception type only; Git execution is audited in retirement.py

from .absence import RetiredParents, retired_parents
from .permissions import FilePolicy, read_owned_file
from .persistent_agent import buzz_worktree_base
from .retirement import _git

# Group write is accepted only for the owner's user-private group (umask 002).
REPOSITORY_CONFIG = FilePolicy("unsafe-repository-config", max_size=1048576, private=False)


@dataclass(frozen=True)
class CleanupScope:
    repositories: dict[str, tuple[str, str]]
    root: Path
    # Repository configuration, for holds that read it (persistent Buzz base).
    config: Path | None = None

    # Resolved on first use and kept for the pass, not per reviewed row.
    @cached_property
    def retired(self) -> RetiredParents:
        return retired_parents(self.root, self.repositories, self.config)

    @cached_property
    def buzz_base(self) -> Path | None:
        return buzz_worktree_base(self.config)


def _repository_entries(config: Path) -> list:
    """Read a bounded operator-owned configuration without following links."""
    try:
        raw = read_owned_file(config, REPOSITORY_CONFIG)
    except (FileNotFoundError, PermissionError) as error:
        # GH#38667: name missing/unreadable configuration instead of a bare OSError.
        raise ValueError("repository-config-unavailable") from error
    configuration = json.loads(raw.decode("utf-8"))
    if not isinstance(configuration, dict):
        raise ValueError("invalid-repository-config")
    entries = configuration.get("initialized_repos")
    if not isinstance(entries, list):
        raise ValueError("invalid-repository-config")
    return entries


def _repository_scope(entry: dict, *, explicit: bool = False) -> tuple[str, str, str] | None:
    """Return the repository scope tuple for a registry entry, or None when excluded."""
    if not all((
        explicit or entry.get("maintenance", True) is True,
        entry.get("local_only", False) is False,
    )):
        return None
    slug, location = entry.get("slug"), entry.get("path")
    if (not isinstance(slug, str) or not isinstance(location, str)
            or not re.fullmatch(r"[\w.-]+/[\w.-]+", slug, flags=re.ASCII)):
        return None
    try:
        repo = Path(location).expanduser().resolve(strict=True)
        if not (repo / ".git").is_dir() or (repo / ".git").is_symlink():
            return None
        common = _git("-C", str(repo), "rev-parse", "--path-format=absolute",
                      "--git-common-dir")
        # Use an actual branch, not a guessed default or a SHA as a branch name.
        base = _git("-C", str(repo), "symbolic-ref", "--short", "HEAD")
    except (FileNotFoundError, subprocess.CalledProcessError):
        # Missing or detached registrations cannot establish repository scope.
        return None
    return common, slug, base


def repositories(config: Path, *, explicit: bool = False) -> dict[str, tuple[str, str]]:
    """Read registered scope; only automatic cleanup requires maintenance."""
    result: dict[str, tuple[str, str]] = {}
    for entry in _repository_entries(config):
        if not isinstance(entry, dict):
            raise ValueError("invalid-repository-entry")
        scope = _repository_scope(entry, explicit=explicit)
        if scope is None:
            continue
        common, slug, base = scope
        if common in result:
            raise ValueError("ambiguous-repository-config")
        result[common] = (slug, base)
    return result
