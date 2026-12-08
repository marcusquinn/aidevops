# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Remove worktrees whose work is provably finished; refuse on any missing evidence.

This is an always-on interim pass of the pulse cleanup stage, not the cleanup
evidence collector that
``worker_lifecycle.cleanup_policy.decide_cleanup`` expects. It claims none of that
policy's six proofs and reports no ``cleanup_authorized``. Stage-1 removal is
archive-free by explicit operator decision, so the checks in
``worker_lifecycle.reclaim.evidence`` are the only protection and each fails closed.

Each candidate gets one decision (``reclaim.decision.classify``): ``remove``,
``archive`` (finished work with local state to preserve) or ``refuse``. Stage 1
removes ``remove`` trees as it judges them; ``archive`` trees are queued for
stage 2 (``reclaim.archive``, GH#38394), which runs after every candidate was
judged: archive with commits bundled, verify, journal, then remove. Dry runs
write nothing; applied removals are journaled as ``reclaim-authorized`` (or
``reclaim-archived``) then ``reclaim-removed`` (GH#38348).
Applied passes also persist a scan cursor and defer trees whose own state stays
unreadable (``reclaim.progress``, GH#38376); dry runs honour both but update neither.
"""

from __future__ import annotations

import argparse
from collections.abc import Iterator
from dataclasses import dataclass, field, replace
import json
import os
from pathlib import Path
import subprocess  # nosec B404 -- exception types only; this module starts no process here.
import sqlite3
import sys
import time

from .decision import (
    ARCHIVE, AUTHORIZED, REFUSE, REMOVE, REMOVED, cas_verify, classify, fingerprint, record,
)
from .archive import MIN_SECONDS, budget_skipped, stage_two
from .attempt import MERGED_ATTEMPT, merged_attempt_verifier
from .branch import prefetch_branch
from .delivered import DELIVERED, delivered_verifier, has_unpushed
from .evidence import derives_references, evidence, prefetch, references, repository
from .host import BUDGET_EXHAUSTED, common_directory, free_bytes, remove, run
from ..cleanup_quarantine import CleanupQuarantine
from ..enrollment import GenerationEnrollment
from ..retirement_containers import container_name
from ..storage import LifecycleRegistry
from .owners import RESIDUAL_RISK, OwnerCheck, default_state_dir, open_owners
from .progress import (
    deferred, listing, open_quarantine, ordered, read_cursor, remember, resume_at,
    save_progress,
)
from .review import NORMAL, aged_owner, idle_mode, idle_verifier, idle_windows

SCHEMA = "aidevops.worktree-reclaim-finished/v1"
# An enrolled tree's finished-work decision belongs to the lifecycle registry
# (``cleanup.finished_candidate``, GH#41980); reclaim reports it and decides nothing.
REGISTRY_OWNED = "registry-owned"
DEFER = "defer"
# Largest fraction of the remaining pass budget reference prefetch may spend.
PREFETCH_SHARE = 0.5
# Seconds stage 1 leaves for stage 2 once a tree is queued for archive: the
# archive admission floor plus slack for the judgement already in flight
# (GH#41398). Without it a backlog lets stage 1 spend the whole pass.
STAGE_TWO_RESERVE = MIN_SECONDS + 5
# Re-exported for callers and tests that treat this script as the entry point.
__all__ = ["SCHEMA", "evidence", "main", "references"]


@dataclass(frozen=True)
class Pass:
    """One pass's host observation and settings, read once and shared per path."""

    owner: OwnerCheck | None
    apply_removal: bool
    deadline: float
    limit: int = 0
    finished: dict = field(default_factory=dict)
    quarantine: CleanupQuarantine | None = None
    # ``archive`` trees judged in stage 1, in order, for stage 2.
    queued: list = field(default_factory=list)
    # Idle-shape windows for judgement and the removal re-check (GH#41728).
    idle_mode: str = NORMAL

    def remaining(self) -> int:
        """Report whole seconds left, so no child outlives the pass budget."""
        return max(int(self.deadline - time.monotonic()), 0)


def parse_arguments(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    default_base = Path(os.environ.get("AIDEVOPS_WORKTREE_BASE_DIR",
                                       Path.home() / "Git" / "_worktrees"))
    parser.add_argument("--base-dir", type=Path, default=default_base)
    parser.add_argument("--state-dir", type=Path, default=None,
                        help="lifecycle registry directory; the pulse passes its own")
    parser.add_argument("--apply", action="store_true",
                        help="remove authorized worktrees; default reports only")
    parser.add_argument("--budget-seconds", type=int, default=300)
    parser.add_argument("--limit", type=int, default=0, help="0 means no limit")
    # A free-form value, normalised below: an unknown or empty signal must fall
    # back to the normal windows, never stop the pass or shorten them.
    parser.add_argument("--idle-mode", default=NORMAL,
                        help="'pressure' shortens idle-shape windows under disk or "
                             "quota pressure; any other value keeps them")
    arguments = parser.parse_args(argv)
    arguments.idle_mode = idle_mode(arguments.idle_mode)
    # The registry records absolute generation paths, so candidates must match.
    arguments.base_dir = arguments.base_dir.absolute()
    arguments.state_dir = (arguments.state_dir or default_state_dir()).absolute()
    return arguments


def new_receipt(base_dir: Path, *, dry_run: bool, mode: str = NORMAL) -> dict:
    return {"schema": SCHEMA, "base_dir": str(base_dir), "dry_run": dry_run,
            "idle_mode": idle_mode(mode), "idle_windows": idle_windows(mode),
            "scanned": 0, "authorized": 0, "archive_queued": 0, "archived": 0, "removed": 0,
            "failed": 0, "refused": 0, "quarantine_deferred": 0, "registry_deferred": 0,
            "cursor_start": "", "resume_after": "",
            "reclaimed_bytes": 0, "budget_exhausted": False,
            "residual_risk": RESIDUAL_RISK, "results": []}


def registry_owned(path: Path, current: Pass, timeout: float = 10) -> bool:
    """True when the lifecycle registry has this tree enrolled, so it decides.

    Only a successful enrollment lookup defers. A damaged marker, an unreadable
    registry or a tree that is not enrolled falls through to the evidence pass,
    whose owner check refuses or judges it exactly as before. The answer is
    cached for the pass only when positive; a negative is re-observed at judgement.
    """
    store = getattr(current.owner, "store", None)
    if store is None:
        return False
    key = ("registry-owned", str(path))
    if current.finished.get(key):
        return True
    # A negative answer is never cached: adoption may enroll the tree between
    # prefetch and judgement, and a stale False would let reclaim judge it.
    try:
        GenerationEnrollment(store).inspect_retirement(path, timeout)
    except (ValueError, OSError, subprocess.SubprocessError, sqlite3.Error):
        return False
    current.finished[key] = True
    return True


def defer_to_registry(path: Path, receipt: dict) -> dict:
    """Report an enrolled tree as the registry's, with no removal decision of ours."""
    receipt["registry_deferred"] += 1
    verdict = {"path": str(path), "authorized": False, "finished": False,
               "reason": REGISTRY_OWNED, "decision": DEFER}
    receipt["results"].append(verdict)
    return verdict


def judge(path: Path, current: Pass, receipt: dict) -> dict:
    """Collect evidence and the three-way decision for one worktree; never writes.

    An enrolled tree is deferred to the registry first (``defer_to_registry``):
    reclaim neither judges nor removes it. The fingerprint of any other tree is
    taken before evidence is collected, so a change at any point after it
    (during judgement included) fails the removal-time CAS.
    """
    if registry_owned(path, current):
        return defer_to_registry(path, receipt)
    digest = fingerprint(path, remaining=current.remaining)
    verdict = evidence(path, current.owner, current.finished,
                       timeout=min(current.remaining(), 60), idle_mode=current.idle_mode)
    verdict["decision"], _ = classify(verdict)
    receipt["results"].append(verdict)
    if verdict["decision"] == REFUSE:
        receipt["refused"] += 1
    elif verdict["decision"] == ARCHIVE:
        # Archived and removed by stage 2 once every candidate was judged.
        receipt["archive_queued"] += 1
    else:
        receipt["authorized"] += 1
    if verdict["decision"] != REFUSE:
        verdict["fingerprint"] = digest
    return verdict


def reclaim_one(path: Path, current: Pass, receipt: dict) -> Path | None:
    """Judge one worktree and, when removable and applying, remove it.

    Removal is journaled before and after (``decision.record``) and refused when
    the evidence fingerprint changed since judgement. An applied pass also feeds
    the outcome to the unreadable backoff (``reclaim.progress``). Returns the
    repository needing a worktree prune, or None.
    """
    verdict = judge(path, current, receipt)
    if verdict["decision"] == ARCHIVE:
        # Stage 2 acts on it and feeds its own outcome to the backoff.
        current.queued.append((path, verdict))
        return None
    common = _act(path, verdict, current, receipt)
    if current.apply_removal:
        remember(current.quarantine, path, verdict)
    return common


def _act(path: Path, verdict: dict, current: Pass, receipt: dict) -> Path | None:
    """Remove one judged worktree when its decision and the pass allow it."""
    # A remove decision implies owners were observed; the check narrows the type.
    if (verdict["decision"] != REMOVE or not current.apply_removal
            or current.owner is None):
        return None
    if current.remaining() == 0:
        # Never start destructive work the budget can no longer cover.
        receipt["budget_exhausted"] = True
        verdict["removal"] = BUDGET_EXHAUSTED
        return None
    store: LifecycleRegistry | None = getattr(current.owner, "store", None)
    digest = verdict["fingerprint"]
    blocked = ("fingerprint-unavailable" if digest is None
               else "journal-unavailable" if store is None
               else record(store, AUTHORIZED, verdict, digest))
    if blocked is not None or store is None:
        verdict["removal"] = blocked or "journal-unavailable"
        receipt["failed"] += 1
        return None
    common = common_directory(path)
    # An idle tree was authorized for being quiet, and a delivered or merged-attempt
    # one for its proof, so removal re-checks that too.
    verify = (delivered_verifier(verdict["repository"], current.remaining)
              if verdict["reason"] in DELIVERED
              else merged_attempt_verifier(verdict["repository"], current.remaining)
              if verdict["reason"] == MERGED_ATTEMPT
              else idle_verifier(verdict["reason"], current.idle_mode))
    # An aged tree was judged with ``aged_owner``, so removal re-checks the same way.
    owner = aged_owner(current.owner) if verdict.get("aged") else current.owner
    removed, detail = remove(
        path, cas_verify(digest, verify, current.remaining, store), owner)
    verdict["removal"] = detail
    if detail == BUDGET_EXHAUSTED:
        # The pass ran out; the tree did not fail and is retried next pass.
        receipt["budget_exhausted"] = True
    if not removed:
        if detail != BUDGET_EXHAUSTED:
            receipt["failed"] += 1
        return None
    receipt["removed"] += 1
    # The tree is gone either way; an unrecorded outcome is reported, not hidden.
    unrecorded = record(store, REMOVED, verdict, digest)
    if unrecorded is not None:
        verdict["journal"] = unrecorded
    return common


def candidates(paths: list[Path], current: Pass, receipt: dict) -> Iterator[Path]:
    """Yield worktrees in cursor order until the budget or limit stops the pass.

    Deferred trees are skipped before the limit applies, so they cannot occupy
    it. ``resume_after`` names where the next pass starts: the last tree reached
    when the pass stopped early, or "" once the whole listing was covered.
    Once a tree is queued for archive, judging stops while ``STAGE_TWO_RESERVE``
    seconds remain so stage 2 can run; that voluntary stop is not exhaustion.
    """
    receipt["resume_after"] = receipt.get("cursor_start", "")
    for path in paths:
        if current.remaining() == 0:
            receipt["budget_exhausted"] = True
            return
        if current.queued and current.remaining() <= STAGE_TWO_RESERVE:
            return
        if current.limit and receipt["scanned"] >= current.limit:
            return
        if deferred(current.quarantine, path):
            receipt["quarantine_deferred"] += 1
            continue
        receipt["scanned"] += 1
        receipt["resume_after"] = path.name
        yield path
    receipt["resume_after"] = ""


def reclaimed_bytes(before: int | None, after: int | None, removed: int) -> int:
    """Report the pass-level free-space gain; unreadable or no removal means zero."""
    if before is None or after is None or removed == 0:
        return 0
    return max(after - before, 0)


def prefetch_references(paths: list[Path], current: Pass) -> None:
    """Resolve the references this pass will judge, in batches, before judging any.

    The order, deferral and limit the candidate generator applies are applied
    here too, so a limited run does not spend its budget resolving trees it will
    never reach. A failed batch leaves the cache untouched, so judgement falls
    back to per-reference queries.

    Prefetch gets at most ``PREFETCH_SHARE`` of the remaining budget: a stalled
    batch must not leave judgement no time to yield a tree, or the cursor would
    never advance and the tail would starve again (GH#38376). When the pass can
    fund stage 2 at all, prefetch also leaves ``STAGE_TWO_RESERVE`` untouched
    (GH#41398).
    """
    remaining = current.remaining()
    seconds = remaining * PREFETCH_SHARE
    if remaining > STAGE_TWO_RESERVE:
        seconds = min(seconds, remaining - STAGE_TWO_RESERVE)
    share = replace(current, deadline=time.monotonic() + seconds)
    wanted: dict[str, list[tuple[str, int]]] = {}
    examined = 0
    for path in paths:
        if share.remaining() == 0 or (current.limit and examined >= current.limit):
            break
        if deferred(current.quarantine, path):
            continue
        examined += 1
        _prefetch_one(path, current, share, wanted)
    prefetch(wanted, current.finished, remaining=share.remaining)


def _prefetch_one(path: Path, current: Pass, share: Pass,
                  wanted: dict[str, list[tuple[str, int]]]) -> None:
    """Queue a tree's name references, and warm the branch lookup when it has none.

    A named tree with unpushed commits also gets the branch lookup, which its
    merged-head delivery proof reads (GH#41421); the local count keeps clean
    trees from spending GitHub calls. An enrolled tree is the registry's to
    decide (GH#41980), so it spends none.
    """
    # The Git probe is bounded by what the prefetch share has left.
    if registry_owned(path, current, max(min(share.remaining(), 10), 1)):
        return
    slug = None if path.is_symlink() else repository(path, timeout=min(share.remaining(), 60))
    found = references(path.name)
    if slug and found:
        wanted.setdefault(slug, []).extend(found)
        if has_unpushed(path, timeout=int(min(share.remaining(), 60))):
            prefetch_branch(path, slug, current.finished,
                            timeout=int(min(share.remaining(), 60)))
    elif slug and derives_references(path, slug):
        prefetch_branch(path, slug, current.finished, timeout=int(min(share.remaining(), 60)))


def main() -> int:
    arguments = parse_arguments()
    receipt = new_receipt(arguments.base_dir, dry_run=not arguments.apply,
                          mode=arguments.idle_mode)
    if not arguments.base_dir.is_dir():
        receipt["reason"] = "base-dir-absent"
        print(json.dumps(receipt))
        return 0
    owner = open_owners(arguments.state_dir)
    current = Pass(owner=owner, apply_removal=arguments.apply,
                   deadline=time.monotonic() + max(arguments.budget_seconds, 1),
                   limit=arguments.limit, quarantine=open_quarantine(arguments.state_dir),
                   idle_mode=arguments.idle_mode)
    receipt["owner_observation"] = "registry" if owner else "unavailable"
    receipt["cursor_start"] = read_cursor(arguments.state_dir)
    # Private retirement containers belong to the registry retirement path, which
    # converges them; judging them here only inflated the refusals (GH#41958).
    universe = [path for path in listing(arguments.base_dir)
                if not container_name(path.name)]
    paths = ordered(universe, receipt["cursor_start"])
    repositories: set[Path] = set()
    free_before = free_bytes(arguments.base_dir)
    prefetch_references(paths, current)
    for path in candidates(paths, current, receipt):
        common = reclaim_one(path, current, receipt)
        if common is not None:
            repositories.add(common)
    repositories |= stage_two(current.queued, current, receipt)
    resume_at(paths, budget_skipped(current.queued), receipt)
    for common in repositories:
        run(["git", "--git-dir", str(common), "worktree", "prune"])
    receipt["reclaimed_bytes"] = reclaimed_bytes(
        free_before, free_bytes(arguments.base_dir), receipt["removed"])
    if arguments.apply:
        save_progress(arguments.state_dir, universe, current.quarantine, receipt)
    print(json.dumps(receipt))
    return 0


if __name__ == "__main__":
    sys.exit(main())
