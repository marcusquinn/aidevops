"""Reuse preflight answer for trees that are not the open generation at their path."""

from __future__ import annotations

from collections.abc import Callable
from pathlib import Path

from .launch_state import reuse_status
from .storage import StoreConflict

# Stable refusals meaning "this tree is not the open generation bound to its path".
EXCLUDED_REUSE_REASONS = frozenset({"generation-not-open", "generation-directory-mismatch"})


def reuse_status_or_excluded(
    state_dir: Path, worktree: Path,
    check: Callable[[Path, Path], dict[str, object]] = reuse_status,
) -> dict[str, object]:
    """Report a tree whose generation is not open at its own path as excluded.

    A private retirement container (`git worktree move` relocates the tree away
    from the path its marker binds) or a closed or unregistered generation can never
    be reused. That is a stable answer, not an evidence gap: failing the preflight
    made the dispatcher refuse the whole launch and re-queue the issue every cycle
    (GH#41374). Every other refusal stays an error, so unknown evidence still blocks.
    """
    try:
        return check(state_dir, worktree)
    except StoreConflict as error:
        if str(error) not in EXCLUDED_REUSE_REASONS:
            raise
        reason = str(error)
    return {"reuse": "excluded", "reason": reason, "cleanup_authorized": False}
