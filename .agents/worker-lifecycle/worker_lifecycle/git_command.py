"""Run the framework's native Git for lifecycle callers.

A low-level module: it knows nothing about plans, journals or cleanup policy,
so eligibility, cleanup and retirement modules can all import it directly.
"""

from __future__ import annotations

from pathlib import Path

from .interrupted_removal import native_timeout
from .preservation import _run
from .wip_ref import native_git


def git(*arguments: str) -> str:
    """Run one native Git command and return its stripped output; failures raise."""
    # Reuse the framework resolver, not a PATH shim or a second resolver policy.
    executable = native_git()
    # Native removal of a large tree outlives ordinary helper calls (GH#37326).
    return _run([executable, *arguments], native_timeout(arguments))


def common_directory(path: Path) -> str:
    """The absolute common Git directory of a checkout or linked worktree.

    Returned as Git prints it: maintenance scopes use this exact string as a key.
    """
    return git("-C", str(path), "rev-parse", "--path-format=absolute", "--git-common-dir")
