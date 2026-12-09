"""Terminal reconciliation of journaled retirements whose paths are all gone (GH#42299)."""

from __future__ import annotations

from collections.abc import Callable
from pathlib import Path
import stat
import subprocess  # nosec B404 # classify helper exceptions, never execute error argv
from uuid import UUID

from .retirement import _event, _event_id, _lock, _preserved
from .storage import LifecycleRegistry, StoreConflict


PLANNED_ABSENCE_TYPE = "retirement-absence-reconciled"
PLANNED_ABSENCE_OUTCOME = "planned-retirement-absent"
# A runner-side Git resolver failure says nothing about the preservation itself.
_TRANSIENT_PRESERVATION_CODES = frozenset({
    "native-git-unavailable", "native-git-resolver-unavailable",
})


def _missing(path: Path) -> bool:
    """Confirmed absence only: dangling links, replacements and access errors are present."""
    try:
        path.lstat()
    except FileNotFoundError:
        return True
    return False


def _source_parent_confirmed(path: Path, covers: Callable[[Path], bool] | None) -> bool:
    """The canonical source parent exists, or a retired-parent rule covers the path."""
    try:
        mode = path.parent.lstat().st_mode
    except FileNotFoundError:
        return covers is not None and covers(path)
    return stat.S_ISDIR(mode) and path.parent.resolve(strict=True) == path.parent


def _planned_paths_absent(
    path: Path, plan: dict, covers: Callable[[Path], bool] | None,
) -> bool:
    """Source, private container, private tree and Git admin dir are all gone."""
    container = Path(plan["container"])
    paths = (path, container, container / "tree", Path(plan["git_directory"]))
    return all(_missing(item) for item in paths) and _source_parent_confirmed(path, covers)


def _preservation_claim(store: LifecycleRegistry, plan: dict) -> dict[str, object]:
    """Claim verified preservation only while the planned receipt still resolves.

    `_preserved` re-checks the archive manifest, archive contents and the
    wip-base ref pin. A definitive refusal records ``unverified`` plus
    ``needs_attention``; timeouts, access errors and an unavailable Git resolver
    propagate so the next pass retries instead of recording a false negative.
    """
    try:
        receipt = _preserved(store, plan, Path(plan["output_root"]))
    except (FileNotFoundError, NotADirectoryError, KeyError, TypeError,
            subprocess.CalledProcessError) as error:
        failure = type(error).__name__
    except ValueError as error:
        code = str(error.args[0]) if error.args else ""
        if code in _TRANSIENT_PRESERVATION_CODES:
            raise
        failure = code if isinstance(error, StoreConflict) else type(error).__name__
    else:
        return {
            "preservation": "verified", "preservation_id": plan["preservation_id"],
            "archive": receipt["archive"], "wip_base_ref": receipt["base_ref"],
            "common_repository_required": True,
        }
    return {
        "preservation": "unverified", "needs_attention": True,
        "planned_preservation_id": plan.get("preservation_id"),
        "preservation_failure": failure[:80],
    }


def reconcile_planned_absence(
    store: LifecycleRegistry, path: Path, generation: str,
    covers: Callable[[Path], bool] | None = None,
) -> dict | None:
    """Terminally reconcile a journaled retirement whose every path is gone (GH#42299).

    Applies only when the plan exists, `retired` does not, and the source, the
    private container, its tree and the Git admin dir are all confirmed absent
    under an existing source parent (or one ``covers`` accepts). It deletes
    nothing: it journals one outcome and releases the closed admission in one
    writer transaction, re-checking absence inside it. It shares the absence
    event slot, so replays return the stored outcome and terminal lock sweeps
    apply. Returns None when the rule does not apply; `_finish` then keeps its
    existing behaviour for any partially present state.
    """
    generation = str(UUID(generation))
    key = _event_id(generation, "absence-reconciled")
    with _lock(store, generation):
        previous = _event(store, key)
        if previous is not None:
            if previous.get("path") != str(path):
                raise StoreConflict("absence-path-changed")
            return previous
        plan = _event(store, _event_id(generation, "planned"))
        if (plan is None or plan.get("type") != "retirement-planned"
                or plan.get("generation_id") != generation
                or plan.get("source") != str(path)):
            raise StoreConflict("retirement-parameters-changed")
        if (_event(store, _event_id(generation, "retired")) is not None
                or not _planned_paths_absent(path, plan, covers)):
            return None
        claim = _preservation_claim(store, plan)
        removing = _event(store, _event_id(generation, "removing")) is not None
        with store.connection(write=True) as connection:
            if not _planned_paths_absent(path, plan, covers):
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
                "container": plan["container"], "git_directory": plan["git_directory"],
                "removal_journaled": removing, **claim,
            }
            store._event(connection, key, evidence)
            released = connection.execute(
                "DELETE FROM generation_admissions "
                "WHERE generation_id=? AND path=? AND state='closed'",
                (generation, str(path)),
            )
            if released.rowcount != 1:
                raise StoreConflict("retirement-admission-changed")
        return evidence


def report_unverified_reconciliations(report: dict) -> None:
    """Surface reconciled plans without verified preservation once (GH#42299).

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
