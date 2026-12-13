#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Disconnect-burst grouping for opencode_v2_incident_report.py (GH#42835)."""

BURST_GAP = 1.0
AFTER_BURST = 30.0


def bursts(disconnects, starts):
    """Group disconnects <= BURST_GAP s apart; a burst spans >= 2 runs.

    Order and later start attempts are log observations, not causation or
    confirmed service replacements.
    """
    groups = []
    for event in disconnects:
        if groups and (event[0] - groups[-1][-1][0]).total_seconds() <= BURST_GAP:
            groups[-1].append(event)
        else:
            groups.append([event])
    burst = [g for g in groups if len({run for _, run, _ in g}) > 1]
    ends = [g[-1][0] for g in burst]
    return {
        "isolated_disconnections": sum(map(len, groups)) - sum(map(len, burst)),
        "simultaneous_disconnect_bursts": len(burst),
        "stall_first_bursts": sum(g[0][2] for g in burst),
        "reset_first_bursts": sum(not g[0][2] for g in burst),
        "peak_runs_per_burst": max((len({run for _, run, _ in g}) for g in burst), default=0),
        "start_attempts_within_window_after_burst": sum(
            any(0 <= (at - end).total_seconds() <= AFTER_BURST for end in ends) for at in starts),
        "burst_gap_seconds": BURST_GAP, "after_burst_window_seconds": AFTER_BURST,
    }
