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

from collections.abc import Callable, Iterator
from contextlib import contextmanager
from contextvars import ContextVar
from dataclasses import dataclass
import math
import time
from typing import Any, TypeVar
from uuid import uuid4

QUEUED = "retirement-queued"
_REVIEWING: ContextVar[bool] = ContextVar("lifecycle_cleanup_reviewing", default=False)
Result = TypeVar("Result")


@dataclass(frozen=True)
class PassSteps:
    """Per-row steps of a cleanup pass: advance the cursor, decide, record."""

    begin: Callable[[dict], None]
    examine: Callable[[dict], "tuple[dict, str]"]
    settle: Callable[[dict, dict, str], None]
    flush: Callable[[], None] = lambda: None


@contextmanager
def reviewing() -> Iterator[None]:
    """Queue retirements instead of running them for the duration of a review."""
    token = _REVIEWING.set(True)
    try:
        yield
    finally:
        _REVIEWING.reset(token)


def record_observation(store: Any, row: dict, observation: Any) -> None:
    """Persist one run observation, except a live run during a review.

    A review is read-only: a run that is still alive needs no write
    transaction. An ended or unknown run is always persisted, and every
    retirement-phase refresh keeps the established behaviour.
    """
    if observation.status == "alive" and _REVIEWING.get():
        return
    if not store.refresh_unchanged(row["run_id"], row["version"], observation):
        store.observe(str(uuid4()), row["run_id"], row["version"], observation)


def retirement_turn(generation: str, retire: Callable[[], Result]) -> Result | dict:
    """Run ``retire`` now, or return the queued result during a review."""
    if _REVIEWING.get():
        return {"generation_id": generation, "status": QUEUED, "cleanup_authorized": False}
    return retire()


def _review_deadline(deadline: float) -> float:
    """Reserve half of a finite remaining budget for retiring queued rows (GH#43003)."""
    if not math.isfinite(deadline):
        return deadline
    now = time.monotonic()
    return now + max(0.0, deadline - now) * 0.5


def review_then_retire(rows: list[dict], deadline: float, steps: PassSteps, report: dict) -> None:
    """Review ``rows`` until ``deadline``, then retire the queue in order.

    Once at least one row is queued, review yields at half the remaining finite
    budget so multiple queued rows can retire within the same pass instead of
    starving behind an already-expired deadline (GH#43003). Hold-only passes
    (empty queue) keep the full budget. The first queued row always starts, so
    a pass makes progress even when one slow review overruns its share. The
    review's ``never_bound`` marker carries over to the retirement result, and
    rows not reached are ``retirement_deferred``.
    """
    review_deadline = _review_deadline(deadline)
    queue: list[tuple[dict, dict]] = []
    try:
        with reviewing():
            for row in rows:
                now = time.monotonic()
                if now >= deadline or (queue and now >= review_deadline):
                    break
                steps.begin(row)
                report["examined"] += 1
                result, kind = steps.examine(row)
                report["never_bound_authorized"] += result.get("never_bound") == "authorized"
                if result.get("status") == QUEUED:
                    queue.append((row, result))
                else:
                    steps.settle(row, result, kind)
    finally:
        # One cursor write per review, before any retirement starts.
        steps.flush()
    report["retirement_queued"], report["retirement_deferred"] = len(queue), 0
    for index, (row, review) in enumerate(queue):
        if index and time.monotonic() >= deadline:
            report["retirement_deferred"] = len(queue) - index
            break
        result, kind = steps.examine(row)
        if "never_bound" in review:
            result.setdefault("never_bound", review["never_bound"])
        steps.settle(row, result, kind)
