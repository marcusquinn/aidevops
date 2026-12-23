"""Resolve an absent public path to its unfinished journaled retirement."""

from pathlib import Path

from .retirement_journal import event_id as _event_id, read_event as _event
from .storage import LifecycleRegistry


def planned_generation(store: LifecycleRegistry, path: Path) -> str:
    """Resolve only an unambiguous unfinished retirement at an absent source."""
    with store.connection() as connection:
        generations = [row["generation_id"] for row in connection.execute(
            "SELECT generation_id FROM generations WHERE path=?", (str(path),),
        )]
    matches = []
    for generation in generations:
        plan = _event(store, _event_id(generation, "planned"))
        if plan is None:
            continue
        identity = (plan.get("type"), plan.get("source"), plan.get("generation_id"))
        # A trash-rename plan (GH#42504) names its trash entry, not a container.
        if all((identity == ("retirement-planned", str(path), generation),
                isinstance(plan.get("container", plan.get("trash_target")), str),
                _event(store, _event_id(generation, "retired")) is None)):
            matches.append(generation)
    if len(matches) != 1:
        raise ValueError("retirement-plan-ambiguous" if matches else "retirement-plan-missing")
    return matches[0]
