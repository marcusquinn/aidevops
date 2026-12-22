# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Session boundaries for chronologically ordered, deduplicated cache receipts."""

from bisect import bisect_right
from collections import namedtuple

Previous = namedtuple("Previous", "model stamp day finish version tokens")
GAPS = ("under_60s", "1_to_5m", "5_to_30m", "30m_plus")


def request_groups(row, previous, compactions, total):
    session, _, model, fresh, read, write, stamp, day, finish, version, parent, population, _ = row
    group = {"population": "child" if parent and parent != session else (
        "headless" if population == "headless" else "unclassified_root")}
    if not session:
        return {**group, "turn": "unknown"}

    prior = previous.get(session)
    tokens = fresh + read + write
    previous[session] = Previous(model, stamp, day, finish, version, tokens)
    if not prior:
        return {**group, "turn": "first_in_window"}

    group["turn"] = {"stop": "after_stop", "tool-calls": "after_tool"}.get(prior.finish, "other")
    group["adapter"] = "same" if version == prior.version else "changed"
    if model and prior.model:
        group["model"] = "same" if model == prior.model else "changed"
    if bisect_right(compactions, stamp) > bisect_right(compactions, prior.stamp):
        group["checkpoint"] = "observed_compaction"
    elif prior.finish == "stop" and group.get("model") == "same":
        # Upper bound only: shared token count does not prove byte equality.
        total["followup_overlap_not_read"] += max(0, min(prior.tokens, tokens) - read)
    if day is not None and prior.day is not None:
        seconds = round((day - prior.day) * 86400, 3)
        group["completion_gap"] = GAPS[bisect_right((60, 300, 1800), seconds)]
    return group
