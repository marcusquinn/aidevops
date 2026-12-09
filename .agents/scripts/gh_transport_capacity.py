# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Capacity-based local REST admission, not a reserved slice of primary quota.

GitHub's secondary ceilings are 100 concurrent requests and 900 REST points/min.
This history covers supported one-point GETs only, not opaque native commands or
other machines. Server cooldowns remain authoritative for those shared consumers.
"""

import math
import os

from gh_transport_external_burn import projected_ungoverned_points


PRIMARY_PACING = "local primary pacing: time to reset divided by remaining quota"
# Short parallel bursts may run ahead of the even schedule by at most this many
# admissions at full quota. The allowance shrinks with the remaining share, so
# a scarce window is spaced strictly rather than spent in one burst.
PACING_BURST = 10
# GH#37570, GH#42273: low-volume, latency-sensitive reads (worker-bus relay and
# critical merge checks) opt in with AIDEVOPS_GH_ADMISSION_CLASS=delivery. The
# exemption covers only the even-spacing schedule while usable quota remains
# above the time-scaled quarter floor (with a small minimum floor so scarce
# windows still pace every caller). Background scanners opt in with
# AIDEVOPS_GH_ADMISSION_CLASS=background to run strictly on-schedule without
# stealing the burst window ahead of interactive/merge traffic.
DELIVERY_CLASS = "delivery"
BACKGROUND_CLASS = "background"
DELIVERY_FLOOR_DIVISOR = 4
WINDOW_SECONDS = {"core": 3600, "graphql": 3600, "search": 60, "code_search": 60}


def delivery_exempt(row, reserved, resource="core", now=None):
    """True when a delivery-class read may skip primary pacing."""
    if os.environ.get("AIDEVOPS_GH_ADMISSION_CLASS", "") != DELIVERY_CLASS:
        return False
    limit = row[4] if row[4] and row[4] > 0 else row[0]
    # Ceiling division: a 30-point search window needs 8 usable points, not 7.
    quarter = max(1, -(-limit // DELIVERY_FLOOR_DIVISOR))
    floor = quarter
    window = WINDOW_SECONDS.get(resource, 0)
    if now is not None and window > 0 and row[1] > now:
        left = min(window, row[1] - now)
        scaled = max(1, math.ceil(quarter * left / window))
        min_floor = min(quarter, max(1, limit // 100))
        floor = max(min_floor, scaled)
    return row[0] - reserved >= floor


def capacity_wait(budget, resource, row, reserved, now):
    """Return (reason, retry_at); caller holds the admission transaction."""
    budget.db.execute("DELETE FROM admission_history WHERE started<=?", (now - 60,))
    active = budget.db.execute(
        "SELECT COUNT(*) FROM reservation WHERE scope=? AND uncertain=0",
        (budget.scope,),
    ).fetchone()[0]
    if active >= 100:
        return "local REST concurrency at GitHub secondary ceiling", now + 0.1
    count, oldest = budget.db.execute(
        "SELECT COUNT(*),MIN(started) FROM admission_history WHERE scope=?",
        (budget.scope,),
    ).fetchone()
    if count >= 900:
        return "local REST points at GitHub secondary ceiling", oldest + 60
    if not row or row[1] <= now or row[2] > now:
        return "", now
    # Delivery reads leave the shared slot untouched; their spend still lowers
    # the server-reported remaining, which tightens the bulk interval.
    if delivery_exempt(row, reserved, resource, now):
        return "", now
    return primary_wait(budget, resource, row, reserved, now)


def _pacing_burst_ahead(available, limit):
    if os.environ.get("AIDEVOPS_GH_ADMISSION_CLASS", "") == BACKGROUND_CLASS:
        return 0
    return max(1, min(PACING_BURST, available, -(-available * PACING_BURST // limit))) - 1


def primary_wait(budget, resource, row, reserved, now):
    """Space admissions evenly: interval = seconds to reset / usable points.

    A GCRA-style schedule: pacing.retry_at holds the next on-schedule slot.
    Server-reported remaining already includes spend by ungoverned commands and
    other hosts on the same credential, and projected_ungoverned_points deducts
    their ongoing burn rate so governed GETs plus ungoverned traffic stay on
    the hourly budget without early overshoot (GH#42273). Idle time is not
    banked beyond the burst allowance; it lowers the interval instead because
    more points remain.
    """
    available = row[0] - reserved
    # Do not turn pacing into a final-point reserve. Atomic admission still
    # prevents overspend and secondary limits still apply above this boundary.
    if available <= 1:
        return "", now
    projected_external = projected_ungoverned_points(budget, resource, row, reserved, now)
    effective_available = max(1.0, available - projected_external)
    interval = (row[1] - now) / effective_available
    limit = row[4] if row[4] and row[4] > 0 else row[0]
    ahead = _pacing_burst_ahead(available, limit)
    saved = budget.db.execute(
        "SELECT reset,retry_at,remaining FROM pacing WHERE scope=? AND resource=?",
        (budget.scope, resource),
    ).fetchone()
    # A new window or a higher authoritative balance starts a fresh schedule.
    slot = max(now, saved[1]) if saved and saved[0] == row[1] and row[0] <= saved[2] else now
    if slot - ahead * interval > now:
        # The allowance shrinks as reset nears, so solve t = slot - ahead *
        # (reset - t) / effective_available instead of returning a deadline
        # that would itself be deferred again by the smaller interval at t.
        if effective_available <= ahead:
            return PRIMARY_PACING, slot
        return PRIMARY_PACING, (slot * effective_available - ahead * row[1]) / (effective_available - ahead)
    budget.db.execute("INSERT OR REPLACE INTO pacing VALUES(?,?,?,?,?)",
                      (budget.scope, resource, row[1], slot + interval, row[0]))
    # Remember exactly what this admission charged so a free response refunds
    # that amount only (delivery reads below the floor charge a slot too).
    budget.last_pacing_charge = (row[1], interval)
    return "", now


def refund_pacing(budget, resource, charge, response_reset, now):
    """Return the interval charged at admission after a free (304) response.

    charge is (reset, interval) recorded when the read was admitted, or None if
    it charged no slot (never creates a row). The refund applies only when the
    response and the stored schedule still describe the charged window; it moves
    pacing.retry_at back by that interval, clamped to now. Secondary-ceiling
    history and reservations are untouched.
    """
    if not charge:
        return
    charged_reset, interval = charge
    saved = budget.db.execute(
        "SELECT reset,retry_at FROM pacing WHERE scope=? AND resource=?",
        (budget.scope, resource),
    ).fetchone()
    if not saved or saved[0] != charged_reset or response_reset != charged_reset or charged_reset <= now:
        return
    refunded = max(now, saved[1] - interval)
    if refunded < saved[1]:
        budget.db.execute(
            "UPDATE pacing SET retry_at=? WHERE scope=? AND resource=?",
            (refunded, budget.scope, resource),
        )
