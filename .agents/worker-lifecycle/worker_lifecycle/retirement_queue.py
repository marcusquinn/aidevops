"""Pass-scoped retirement queue for the registry cleanup pass (GH#42463).

The pass first reviews every ready row, then retires from a queue. While it
reviews, `retirement.retire_worktree` stops before the expensive steps (WIP
preservation for a new plan; preservation re-verification, relocation and
removal for a journaled one) and reports the row as queued. A queued result
authorizes nothing: the retirement phase runs the ordinary path again, with
every guard, right before mutation. Outside a review no gate is set, so the
targeted commands retire directly.
"""

from __future__ import annotations

from collections.abc import Iterator
from contextlib import contextmanager
from contextvars import ContextVar

QUEUED = "retirement-queued"
_REVIEWING: ContextVar[bool] = ContextVar("lifecycle_cleanup_reviewing", default=False)


@contextmanager
def reviewing() -> Iterator[None]:
    """Queue retirements instead of running them for the duration of a review."""
    token = _REVIEWING.set(True)
    try:
        yield
    finally:
        _REVIEWING.reset(token)


def queued(generation: str) -> dict[str, object] | None:
    """Return the queued result during a review, or None to retire now."""
    if not _REVIEWING.get():
        return None
    return {"generation_id": generation, "status": QUEUED, "cleanup_authorized": False}
