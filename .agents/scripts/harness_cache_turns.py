# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Session boundaries for chronologically ordered, deduplicated cache receipts."""

from bisect import bisect_right
from collections import namedtuple

Previous = namedtuple("Previous", "model stamp day finish version tokens stage")
GAPS = ("under_60s", "1_to_5m", "5_to_30m", "30m_plus")
STAGES = ("observed_compaction", "second_request", "third_request")


def checkpoint_stage(prior, compactions, stamp):
    if not prior:
        return None
    if bisect_right(compactions, stamp) > bisect_right(compactions, prior.stamp):
        return 0
    if prior.stage is not None and prior.stage + 1 < len(STAGES):
        return prior.stage + 1
    return None


def request_groups(row, previous, compactions, total, clients=None):
    session, _, model, fresh, read, write, stamp, day, finish, version, parent, population, _ = row
    group = {"population": "child" if parent and parent != session else (
        "headless" if population == "headless" else "unclassified_root")}
    if clients:
        group["client"] = clients.get(session, "unlabelled")
    if not session:
        return {**group, "turn": "unknown"}

    prior = previous.get(session)
    tokens = fresh + read + write
    stage = checkpoint_stage(prior, compactions, stamp)
    previous[session] = Previous(model, stamp, day, finish, version, tokens, stage)
    if not prior:
        return {**group, "turn": "first_in_window"}

    group["turn"] = {"stop": "after_stop", "tool-calls": "after_tool"}.get(prior.finish, "other")
    group["adapter"] = "same" if version == prior.version else "changed"
    if model and prior.model:
        group["model"] = "same" if model == prior.model else "changed"
    if stage is not None:
        group["checkpoint"] = STAGES[stage]
    if stage != 0 and prior.finish == "stop" and group.get("model") == "same":
        # Upper bound only: shared token count does not prove byte equality.
        total["followup_overlap_not_read"] += max(0, min(prior.tokens, tokens) - read)
    if day is not None and prior.day is not None:
        seconds = round((day - prior.day) * 86400, 3)
        group["completion_gap"] = GAPS[bisect_right((60, 300, 1800), seconds)]
    if prior.finish == "stop":
        group["followup_adapter"] = group["adapter"]
        if clients:
            group["followup_client"] = group["client"]
        if "completion_gap" in group:
            group["followup_gap"] = group["completion_gap"]
    return group
