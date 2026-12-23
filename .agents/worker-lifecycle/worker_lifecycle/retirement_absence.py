"""Terminally reconcile a journaled retirement whose every path is gone (GH#42299).

A `retirement-planned` generation whose source, private `.lifecycle-retire-*`
container, relocated tree and `.git/worktrees/<name>` admin directory have all
disappeared (for a trash-rename plan, GH#42504: source, trash entry and admin
directory) cannot be finished by `retirement._finish` (its container checks
raise `FileNotFoundError` every pass) and is never accepted by
`absence.reconcile_absence` (which defers to the plan). This module owns that
case. It deletes nothing: one journal event plus the release of the closed
admission, in one writer transaction.
"""

from __future__ import annotations

from collections.abc import Callable
from pathlib import Path
import stat
import subprocess  # nosec B404 # classify helper exceptions, never execute error argv
from uuid import UUID

from .absence import _absent
from .retirement import TRASH_RENAME, _preserved
from .retirement_journal import (
    event_id as _event_id, generation_lock as _lock, read_event as _event,
)
from .storage import LifecycleRegistry, StoreConflict
from .wip_ref import git_ref_receipt, preservation_fields

PLANNED_ABSENCE_TYPE = "retirement-absence-reconciled"
PLANNED_ABSENCE_OUTCOME = "planned-retirement-absent"
# A runner-side Git resolver failure says nothing about the preservation itself.
_TRANSIENT_PRESERVATION_CODES = frozenset({
    "native-git-unavailable", "native-git-resolver-unavailable",
})


def _source_parent_confirmed(path: Path, covers: Callable[[Path], bool] | None) -> bool:
    """The canonical source parent exists, or a retired-parent rule covers the path."""
    try:
        mode = path.parent.lstat().st_mode
    except FileNotFoundError:
        return covers is not None and covers(path)
    return stat.S_ISDIR(mode) and path.parent.resolve(strict=True) == path.parent


def _planned_paths(path: Path, plan: dict) -> tuple[Path, ...]:
    """Every path a plan may still hold data in, for its removal mode.

    A trash-rename plan (GH#42504) holds the source, its trash entry and the Git
    admin dir; a pre-GH#42504 plan holds the source, its private container and
    tree, and the Git admin dir.
    """
    admin = Path(plan["git_directory"])
    if plan.get("removal_mode") == TRASH_RENAME:
        return (path, Path(plan["trash_target"]), admin)
    container = Path(plan["container"])
    return (path, container, container / "tree", admin)


def _planned_paths_absent(
    path: Path, plan: dict, covers: Callable[[Path], bool] | None,
) -> bool:
    """Every path the plan may hold data in is gone (`_planned_paths`)."""
    paths = _planned_paths(path, plan)
    # `_absent` accepts only FileNotFoundError: links and access errors are present.
    return all(_absent(item) for item in paths) and _source_parent_confirmed(path, covers)


def _unverified(plan: dict, failure: str) -> dict[str, object]:
    return {
        "preservation": "unverified", "needs_attention": True,
        "planned_preservation_id": plan.get("preservation_id"),
        "preservation_failure": failure[:80],
    }


def _preservation_claim(store: LifecycleRegistry, plan: dict) -> dict[str, object]:
    """Claim verified preservation only while the planned receipt still resolves.

    `retirement._preserved` re-checks the `wip-preserved` receipt: the pinned
    `refs/aidevops/wip/<generation>` commit and its metadata (GH#42502), or a
    legacy archive's manifest, contents and wip-base ref pin. A definitive
    refusal records ``unverified`` plus ``needs_attention``; timeouts, access
    errors and an unavailable Git resolver propagate so the next pass retries
    instead of recording a false negative.
    """
    try:
        receipt = _preserved(store, plan, Path(plan["output_root"]))
    except (FileNotFoundError, NotADirectoryError, KeyError, TypeError,
            subprocess.CalledProcessError) as error:
        return _unverified(plan, type(error).__name__)
    except ValueError as error:
        code = str(error.args[0]) if error.args else ""
        if code in _TRANSIENT_PRESERVATION_CODES:
            raise
        return _unverified(plan, code if isinstance(error, StoreConflict)
                           else type(error).__name__)
    verified = preservation_fields(receipt)
    if not git_ref_receipt(receipt):
        verified["wip_base_ref"] = receipt["base_ref"]
    return {
        "preservation": "verified", "preservation_id": plan["preservation_id"],
        **verified, "common_repository_required": True,
    }


def _plan(store: LifecycleRegistry, path: Path, generation: str) -> dict:
    plan = _event(store, _event_id(generation, "planned"))
    if (plan is None or plan.get("type") != "retirement-planned"
            or plan.get("generation_id") != generation
            or plan.get("source") != str(path)):
        raise StoreConflict("retirement-parameters-changed")
    return plan


def _commit(
    store: LifecycleRegistry, plan: dict, absent: Callable[[], bool],
    claim: dict[str, object],
) -> dict | None:
    """Re-check absence, journal the outcome and release the closed admission together."""
    path, generation = Path(plan["source"]), plan["generation_id"]
    removing = _event(store, _event_id(generation, "removing")) is not None
    with store.connection(write=True) as connection:
        if not absent():
            return None
        admission = connection.execute(
            "SELECT path,state FROM generation_admissions WHERE generation_id=?",
            (generation,),
        ).fetchone()
        if (admission is None or admission["path"] != str(path)
                or admission["state"] != "closed"):
            raise StoreConflict("retirement-admission-changed")
        evidence = {
            "generation_id": generation, "cleanup_authorized": False,
            "type": PLANNED_ABSENCE_TYPE, "status": "source-absent-reconciled",
            "outcome": PLANNED_ABSENCE_OUTCOME, "path": str(path),
            "git_directory": plan["git_directory"],
            "removal_journaled": removing, **claim,
        }
        if plan.get("removal_mode") == TRASH_RENAME:
            evidence.update(removal_mode=TRASH_RENAME, trash_target=plan["trash_target"])
        else:
            evidence["container"] = plan["container"]
        store._event(connection, _event_id(generation, "absence-reconciled"), evidence)
        released = connection.execute(
            "DELETE FROM generation_admissions "
            "WHERE generation_id=? AND path=? AND state='closed'",
            (generation, str(path)),
        )
        if released.rowcount != 1:
            raise StoreConflict("retirement-admission-changed")
    return evidence


def reconcile_planned_absence(
    store: LifecycleRegistry, path: Path, generation: str,
    covers: Callable[[Path], bool] | None = None,
) -> dict | None:
    """Terminally reconcile a planned retirement with every path confirmed absent.

    Applies only when the plan exists, `retired` does not, and the source, the
    private container, its tree and the Git admin dir are all confirmed absent
    under an existing canonical source parent (or one ``covers`` accepts, as
    `absence.RetiredParents.covers`). The event shares the absence terminal
    slot, so replays return the stored outcome and terminal lock sweeps apply.
    Returns None when the rule does not apply; `retirement._finish` then keeps
    its existing behaviour for any partially present state.
    """
    generation = str(UUID(generation))
    with _lock(store, generation):
        previous = _event(store, _event_id(generation, "absence-reconciled"))
        if previous is not None:
            if previous.get("path") != str(path):
                raise StoreConflict("absence-path-changed")
            return previous
        plan = _plan(store, path, generation)

        def absent() -> bool:
            return _planned_paths_absent(path, plan, covers)

        if _event(store, _event_id(generation, "retired")) is not None or not absent():
            return None
        return _commit(store, plan, absent, _preservation_claim(store, plan))


def report_unverified_reconciliations(report: dict) -> None:
    """Surface reconciled plans without verified preservation in a pass report.

    Their admission is released, so no hold entry can carry the attention; the
    journaled outcome keeps ``needs_attention`` durably.
    """
    unverified = sum(1 for result in report["results"]
                     if result.get("outcome") == PLANNED_ABSENCE_OUTCOME
                     and result.get("needs_attention"))
    if not unverified:
        return
    key = f"{PLANNED_ABSENCE_OUTCOME}/preservation-unverified"
    report["needs_attention"] = report.get("needs_attention", 0) + unverified
    reasons = dict(report.get("needs_attention_reasons", {}))
    reasons[key] = reasons.get(key, 0) + unverified
    report["needs_attention_reasons"] = dict(sorted(reasons.items()))
