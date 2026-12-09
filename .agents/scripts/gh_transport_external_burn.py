# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Per-window external/ungoverned REST burn estimation without schema changes.

Tracks governed paid responses finished inside each hourly quota window against
the first observed remaining balance in that window. The gap between total
observed remaining drop and governed paid completions estimates concurrent
ungoverned spend (writes, opaque native gh calls, or shared-token consumers) so
primary_wait paces governed GETs to keep combined burn within the hourly limit
(GH#42273).
"""

from __future__ import annotations

import json
import os
import tempfile
from pathlib import Path

HOURLY_RESOURCES = {"core": 3600, "graphql": 3600}
MIN_OBSERVED_SECONDS = 60.0
MAX_RESERVE_FRACTION = 0.75
STATE_FILENAME = "external-burn.json"


def _load_state(directory: Path) -> dict:
    path = directory / STATE_FILENAME
    try:
        if path.is_symlink() or not path.is_file():
            return {}
        data = json.loads(path.read_text(encoding="utf-8"))
        return data if isinstance(data, dict) else {}
    except (OSError, ValueError):
        return {}


def _save_state(directory: Path, state: dict) -> None:
    target = directory / STATE_FILENAME
    if target.is_symlink():
        return
    try:
        fd, tmp_name = tempfile.mkstemp(prefix=".external-burn.", dir=str(directory))
        try:
            os.fchmod(fd, 0o600)
            with os.fdopen(fd, "w", encoding="utf-8") as handle:
                json.dump(state, handle, sort_keys=True)
            os.replace(tmp_name, target)
        except BaseException:
            try:
                os.unlink(tmp_name)
            except OSError:
                pass
            raise
    except OSError:
        return


def record_governed_response(budget, resource: str, observation: tuple[int, float, float],
                             *, paid: bool) -> None:
    """Update per-window baseline and governed paid counter inside finish()."""
    remaining, reset, now = observation
    if resource not in HOURLY_RESOURCES or reset <= now:
        return
    directory = budget.path.parent
    state = _load_state(directory)
    key = f"{budget.scope}:{resource}"
    reset_int = int(reset)
    entry = state.get(key)
    if not isinstance(entry, dict) or entry.get("reset") != reset_int:
        # Baseline starts at the first response observed in this window; later
        # paid governed completions increment `paid` relative to start_remaining.
        state[key] = {
            "reset": reset_int,
            "start_ts": now,
            "start_remaining": int(remaining),
            "paid": 0,
        }
    elif paid:
        entry["paid"] = int(entry.get("paid", 0)) + 1
    else:
        return
    _save_state(directory, state)


def _valid_window_entry(budget, resource: str, reset: float, now: float) -> dict | None:
    window = HOURLY_RESOURCES.get(resource)
    time_left = reset - now
    if not window or time_left <= 0 or time_left > window:
        return None
    entry = _load_state(budget.path.parent).get(f"{budget.scope}:{resource}")
    if not isinstance(entry, dict) or entry.get("reset") != int(reset):
        return None
    if now - float(entry.get("start_ts", now)) < MIN_OBSERVED_SECONDS:
        return None
    return entry


def projected_ungoverned_points(budget, resource: str, row, reserved: int, now: float) -> float:
    """Estimate remaining ungoverned points needed before reset, capped safely."""
    if not row:
        return 0.0
    remaining, reset = int(row[0]), float(row[1])
    entry = _valid_window_entry(budget, resource, reset, now)
    if entry is None:
        return 0.0
    observed_elapsed = now - float(entry["start_ts"])
    observed_drop = max(0, int(entry.get("start_remaining", remaining)) - remaining)
    ungoverned_spent = max(0, observed_drop - int(entry.get("paid", 0)) - max(0, reserved))
    if ungoverned_spent <= 0:
        return 0.0
    available = max(0, remaining - max(0, reserved))
    projected = (ungoverned_spent / observed_elapsed) * (reset - now)
    return min(projected, available * MAX_RESERVE_FRACTION)
