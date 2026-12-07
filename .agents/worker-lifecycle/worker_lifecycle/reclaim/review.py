# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""The idle exceptions to finished work: trees quiet long enough to be disposable.

Each shape in ``SHAPES`` names a worktree whose reference is still open (or absent)
yet whose Git state has been idle for the shape's threshold, re-checked at removal;
every other reclaim check still applies. Review worktrees
(``<repo>-pr<N>-review-<slug>``) are judged by PR N alone, a worker tree
(``<repo>-feature-auto-<timestamp>-gh<N>``) by its open issue, and a tree with no
reference by idleness alone. A redispatched worker creates a fresh tree, so an
idle one with nothing to lose costs nothing to remove, and a worker tree whose
own branch attempt merged at HEAD is finished at once even while its issue stays
open (``attempt.merged_attempt``, GH#41729). Unlisted shapes refuse
until the tree has been quiet for ``AGED_IDLE_SECONDS`` (``AGED``, GH#41686):
then ``evidence`` judges it by idleness alone, whatever its name or reference
state, and archives its local state instead of refusing. Its issue, branch or PR
and that archive are the durable record; the tree itself is a disposable cache.

Under disk or quota pressure the caller passes ``PRESSURE`` (GH#41728): each
name shape then uses its shorter ``pressured`` window, at judgement and at the
removal re-check alike. Pressure only ever shortens the idle wait; owner, lock
and nothing-to-lose checks are unchanged, ``AGED`` keeps its 30 days, and any
other mode value (absent, unknown, unreadable) keeps the normal windows.
"""

from __future__ import annotations

from collections.abc import Callable
from dataclasses import dataclass, replace
from pathlib import Path
import re
import time

from .host import metadata_directory, nothing_to_lose
from .owners import NOT_ENROLLED

IDLE_SECONDS = 2 * 60 * 60
WORKER_IDLE_SECONDS = 6 * 60 * 60
UNREFERENCED_IDLE_SECONDS = 72 * 60 * 60
AGED_IDLE_SECONDS = 30 * 24 * 60 * 60
# GH#41728: windows under disk or quota pressure. Retained footprint is roughly
# dispatch rate x idle window x tree size, so a short window keeps idle trees
# with nothing to lose from pushing the account into a hard limit.
PRESSURE_IDLE_SECONDS = 30 * 60
PRESSURE_WORKER_IDLE_SECONDS = 30 * 60
PRESSURE_UNREFERENCED_IDLE_SECONDS = 6 * 60 * 60
NORMAL = "normal"
PRESSURE = "pressure"


def idle_mode(value: str | None) -> str:
    """Normalise a caller's mode: only an exact ``pressure`` shortens windows."""
    return PRESSURE if value == PRESSURE else NORMAL


@dataclass(frozen=True)
class Shape:
    """One idle-exception shape; ``{repo}`` is the origin's repository name."""

    pattern: str
    kind: str | None  # reference kind judged ("pr", "gh"); None when unreferenced
    seconds: int
    reason: str
    active: str
    pressured: int | None = None  # window under pressure; None keeps ``seconds``

    def window(self, mode: str = NORMAL) -> int:
        """The idle window for ``mode``; pressure never lengthens it."""
        if idle_mode(mode) == PRESSURE and self.pressured is not None:
            return min(self.pressured, self.seconds)
        return self.seconds


SHAPES = (
    Shape(r"{repo}-pr(\d{{1,8}})-review-", "pr", IDLE_SECONDS,
          "review-idle", "review-active", PRESSURE_IDLE_SECONDS),
    Shape(r"{repo}-feature-auto-[0-9-]+-gh(\d{{1,8}})$", "gh", WORKER_IDLE_SECONDS,
          "worker-idle", "worker-active", PRESSURE_WORKER_IDLE_SECONDS),
    Shape(r"{repo}-feature-auto-[0-9-]+-\d+$", None, UNREFERENCED_IDLE_SECONDS,
          "unreferenced-idle", "unreferenced-active", PRESSURE_UNREFERENCED_IDLE_SECONDS),
)
# Not a name shape: ``evidence`` applies it after a reference-based refusal, so
# ``idle_shape`` never returns it and every younger tree keeps today's rules.
AGED = Shape("", None, AGED_IDLE_SECONDS, "aged-idle", "aged-active")
BY_REASON = {shape.reason: shape for shape in (*SHAPES, AGED)}
# Labels an aged tree trades for ``AGED``: their local state is never archived.
IDLE_REASONS = frozenset(shape.reason for shape in SHAPES)


def idle_windows(mode: str = NORMAL) -> dict[str, int]:
    """Each name shape's effective window in seconds, for the pass receipt."""
    return {shape.reason: shape.window(mode) for shape in SHAPES}


def idle_shape(name: str, slug: str, mode: str = NORMAL) -> tuple[Shape, int | None] | None:
    """The idle shape a worktree name has and the number it judges, or None.

    Anchored on the origin's repository name, so a tree that merely mentions a
    review or worker shape later in its name is not one. The returned shape's
    ``seconds`` is its window for ``mode`` (``Shape.window``, GH#41728).
    """
    repo = re.escape(slug.rsplit("/", 1)[-1].lower())
    for shape in SHAPES:
        match = re.match(shape.pattern.format(repo=repo), name.lower())
        if match:
            return (replace(shape, seconds=shape.window(mode)),
                    int(match.group(1)) if shape.kind else None)
    return None


def idle_seconds(path: Path) -> float | None:
    """Seconds since Git last moved HEAD or the index, or None when unreadable.

    Both live in the worktree's own metadata directory, so a checkout, commit,
    rebase or staging operation in this tree refreshes them.
    """
    metadata = metadata_directory(path)
    entries = [metadata / "HEAD", metadata / "index"] if metadata is not None else []
    times = []
    for entry in entries:
        try:
            times.append(entry.stat().st_mtime)
        except OSError:
            continue
    return time.time() - max(times) if times else None


def still_idle(path: Path, seconds: int = IDLE_SECONDS) -> bool:
    """Unreadable idleness refuses: only a measured quiet period qualifies."""
    idle = idle_seconds(path)
    return idle is not None and idle >= seconds


def aged(path: Path) -> bool:
    """Report a tree quiet for ``AGED_IDLE_SECONDS``; unreadable idleness never is."""
    return still_idle(path, AGED.seconds)


def aged_owner(owner: Callable[[Path], str | None]) -> Callable[[Path], str | None]:
    """Owner check for a tree judged aged: still aged, and no live owner.

    ``owner-not-enrolled`` (no enrolled generation and no live run bound to the
    path, ``owners.RegisteredOwners``) passes like runs that all ended. Every
    other owner reason still refuses, and unregistered processes stay the
    residual risk each pass reports. Used at judgement and at both removal
    stages, so any tree judged aged, whatever its reason, must still be aged
    when it goes (``aged-active`` otherwise).
    """
    def check(path: Path) -> str | None:
        reason = owner(path)
        if reason not in (None, NOT_ENROLLED):
            return reason
        return None if aged(path) else (reason or AGED.active)

    return check


def _never_merged() -> str | None:
    """Stand in for a caller with no merged-attempt proof: none ever applies."""
    return None


def unfinished(path: Path, found: list[tuple[str, int]],
               match: tuple[Shape, int | None] | None,
               reference_finished: Callable[[str, int], tuple[bool, str]],
               merged: Callable[[], str | None] = _never_merged,
               ) -> tuple[str | None, str]:
    """Name the first unfinished reference, or how the work counts as finished.

    ``match`` is ``idle_shape`` for this tree, already windowed for the pass's
    idle mode (GH#41728). An idle shape is judged by its own reference alone;
    one confirmed open, or absent for the unreferenced shape, qualifies once
    idle for its threshold.
    A worker tree whose issue is confirmed open is finished at once when
    ``merged`` names a merged-attempt proof (GH#41729). Every later evidence
    check still applies to it.
    """
    shape, own = match if match else (None, None)
    if shape is not None and shape.kind is None:
        quiet = not found and still_idle(path, shape.seconds)
        return (None, shape.reason) if quiet else ("reference-unknown", "")
    judged = ([(shape.kind, own)]
              if shape is not None and shape.kind is not None and own is not None
              else found)
    for kind, number in judged:
        finished, detail = reference_finished(kind, number)
        if not finished:
            return _open_reference(path, shape, (kind, number), detail, merged)
    return None, "work-finished"


def _open_reference(path: Path, shape: Shape | None, ref: tuple[str, int],
                    detail: str, merged: Callable[[], str | None],
                    ) -> tuple[str | None, str]:
    """An open reference blocks, unless its shape proves the tree's work is done.

    A worker tree's open issue gives way to a merged attempt for its branch, and
    any idle shape's open reference to a quiet period of the shape's threshold.
    Only a confirmed open reference qualifies: an unreadable one still refuses.
    """
    noun = "issue" if ref[0] == "gh" else "pr"
    if shape is None or detail != f"{noun}-{ref[1]}-open":
        return detail, ""
    proof = merged() if shape.kind == "gh" else None
    if proof is not None:
        return None, proof
    if still_idle(path, shape.seconds):
        return None, shape.reason
    return detail, ""


def idle_verifier(reason: str, mode: str = NORMAL) -> Callable[[Path], tuple[bool, str]]:
    """Removal-time re-check for an idle reason: still quiet, still nothing to lose.

    The quiet period is the shape's window for the pass ``mode`` that judged it.
    Any other reason gets the plain nothing-to-lose check.
    """
    shape = BY_REASON.get(reason)
    seconds = shape.window(mode) if shape is not None else 0

    def verify(path: Path, *, timeout: int = 60) -> tuple[bool, str]:
        if shape is not None and not still_idle(path, seconds):
            return False, shape.active
        return nothing_to_lose(path, timeout=timeout)

    return verify
