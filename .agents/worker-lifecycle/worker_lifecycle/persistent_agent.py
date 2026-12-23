"""Persistent Buzz agent worktree detection shared across lifecycle cleanup."""

from __future__ import annotations

import json
import os
from pathlib import Path
import re
import subprocess  # nosec B404 # classify Git exception types only; execution is via git_command
from typing import cast

from .enrollment import GenerationEnrollment
from .git_command import git
from .permissions import FilePolicy, read_owned_file
from .retirement_journal import event_id as _event_id, read_event as _event
from .storage import LifecycleRegistry

# Mirrors `aidevops_is_buzz_agent_branch` in `.agents/scripts/worktree-paths.sh`
# and `_clean_is_persistent_agent_worktree` in `.agents/scripts/worktree-clean-lib-skip.sh`.
BUZZ_BRANCH_PATTERN = re.compile(
    r"^buzz/[a-z0-9][a-z0-9-]{0,63}/[a-z0-9][a-z0-9-]{0,63}$",
)
_CONFIG_POLICY = FilePolicy("unsafe-repository-config", max_size=1048576, private=False)


def is_buzz_agent_branch(branch: str) -> bool:
    """Return True when ``branch`` (short name or refs/heads/*) is a Buzz agent home."""
    name = branch.removeprefix("refs/heads/")
    return bool(BUZZ_BRANCH_PATTERN.fullmatch(name))


def _configured_buzz_base(config: Path | None) -> Path:
    env_value = os.environ.get("AIDEVOPS_BUZZ_WORKTREE_BASE_DIR", "").strip()
    if env_value:
        return Path(env_value).expanduser()
    if config is not None:
        try:
            raw = read_owned_file(config, _CONFIG_POLICY)
            parsed = json.loads(raw.decode("utf-8"))
        except (OSError, ValueError):
            parsed = None
        if isinstance(parsed, dict):
            value = parsed.get("buzz_worktree_base_dir")
            if isinstance(value, str) and value.strip():
                return Path(value.strip()).expanduser()
    return Path.home() / "Git" / "_worktrees-buzz"


def buzz_worktree_base(config: Path | None = None) -> Path | None:
    """Return the configured persistent Buzz worktree base directory, or None."""
    expanded = _configured_buzz_base(config)
    if not expanded.is_absolute():
        return None
    try:
        return expanded.resolve(strict=False)
    except OSError:
        return expanded


def _path_inside_base(path: Path, base: Path | None) -> bool:
    if base is None:
        return False
    candidates = [path]
    try:
        resolved = path.resolve(strict=False)
    except OSError:
        resolved = path
    if resolved != path:
        candidates.append(resolved)
    bases = [base]
    try:
        resolved_base = base.resolve(strict=False)
    except OSError:
        resolved_base = base
    if resolved_base != base:
        bases.append(resolved_base)
    for candidate in candidates:
        for root in bases:
            if candidate != root and candidate.is_relative_to(root):
                return True
    return False


_RESOLVE: object = object()


def is_persistent_agent_worktree(
    path: Path, config: Path | None = None, branch: str | None = None,
    base: Path | None | object = _RESOLVE,
) -> bool:
    """Return True for persistent Buzz agent homes (GH#41521, GH#42082).

    Automatic registry cleanup never closes admission or retires these trees;
    Buzz maintenance (`team-interface-buzz-worktree.sh`) owns their lifecycle.
    A caller reviewing many rows passes the base it resolved once (``base``,
    which may itself be None for "no base"); otherwise it is resolved here.
    """
    resolved = buzz_worktree_base(config) if base is _RESOLVE else cast("Path | None", base)
    if _path_inside_base(path, resolved):
        return True
    if branch is None:
        try:
            branch = git("-C", str(path), "rev-parse", "--symbolic-full-name", "HEAD")
        except (OSError, ValueError, subprocess.SubprocessError):
            branch = ""
    return is_buzz_agent_branch(branch)


def persistent_agent_hold(
    store: LifecycleRegistry, config: Path, generation: str, path: Path,
    base: Path | None | object = _RESOLVE,
) -> str | None:
    """Hold persistent Buzz agent homes before automatic cleanup closes admission (GH#42082).

    Already-planned retirements (for example from explicit `release`) still
    resume, absent sources reconcile, and changed generations still raise.
    """
    if _event(store, _event_id(generation, "planned")) is not None:
        return None
    try:
        path.lstat()
    except FileNotFoundError:
        return None
    if not is_persistent_agent_worktree(path, config, base=base):
        return None
    if GenerationEnrollment(store).inspect(path) != generation:
        raise ValueError("cleanup-generation-changed")
    return "persistent-agent-worktree"
