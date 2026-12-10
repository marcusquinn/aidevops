#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Parse chronological GitHub issue/PR comments into an ownership verdict (GH#41326)."""

import calendar
import json
import re
import sys
import time
from typing import Any, Dict, List, Optional

CLAIM_V1_EXT_RE = re.compile(
    r"<!-- aidevops-interactive-claim/v1 -->.*?"
    r"\bon\s+([^\s.(]+)\s+\(transition=(acquire|adopt|handover|release|expire)"
    r"\s+session=([^\s)]+)\s+acquired_at=([^\s)]+)\s+lease_until=([^\s)]+)\)\.",
    re.DOTALL,
)
CLAIM_V1_LEGACY_RE = re.compile(
    r"<!-- aidevops-interactive-claim/v1 -->.*?"
    r"\bon\s+([^\n.]+)\.",
    re.DOTALL,
)
TRANSITION_RE = re.compile(
    r"OWNERSHIP_TRANSITION\s+transition=(acquire|adopt|handover|release|expire)"
    r"\s+owner_kind=([^\s]+)\s+session=([^\s]+)\s+host=([^\s]+)"
    r"\s+acquired_at=([^\s]+)\s+lease_until=([^\s]+)"
)
RELEASED_RE = re.compile(r"CLAIM_RELEASED\s+reason=([^\s]+)\s+host=([^\s]+)")
DEFAULT_LEGACY_LEASE_SECONDS = 14400


def _iso_to_epoch(val: str) -> Optional[int]:
    if not val or val == "none":
        return None
    try:
        return int(calendar.timegm(time.strptime(val, "%Y-%m-%dT%H:%M:%SZ")))
    except ValueError:
        return None


def _parse_comment(body: str, created_at: str) -> Optional[Dict[str, Any]]:
    m_tr = TRANSITION_RE.search(body)
    if m_tr:
        return {
            "transition": m_tr.group(1),
            "session": m_tr.group(3),
            "host": m_tr.group(4),
            "acquired_at": m_tr.group(5),
            "lease_until": m_tr.group(6),
            "legacy": False,
        }
    m_ext = CLAIM_V1_EXT_RE.search(body)
    if m_ext:
        return {
            "transition": m_ext.group(2),
            "session": m_ext.group(3),
            "host": m_ext.group(1),
            "acquired_at": m_ext.group(4),
            "lease_until": m_ext.group(5),
            "legacy": False,
        }
    m_rel = RELEASED_RE.search(body)
    if m_rel:
        return {
            "transition": "release",
            "session": "",
            "host": m_rel.group(2),
            "acquired_at": created_at,
            "lease_until": "none",
            "legacy": True,
        }
    m_leg = CLAIM_V1_LEGACY_RE.search(body)
    if m_leg:
        return {
            "transition": "acquire",
            "session": "",
            "host": m_leg.group(1).strip(),
            "acquired_at": created_at,
            "lease_until": "none",
            "legacy": True,
        }
    return None


def _resolve_active_lease(
    latest: Dict[str, Any],
    now_epoch: int,
    local_host: str,
) -> str:
    tr = str(latest["transition"] or "none")
    sess = str(latest["session"] or "none")
    host = str(latest["host"] or "none")
    lease_until = str(latest["lease_until"] or "none")
    acquired_at = str(latest["acquired_at"] or "")
    reason = "live_remote_owner" if host != local_host else "live_interactive_owner"

    lease_epoch = _iso_to_epoch(lease_until)
    if lease_epoch is not None:
        if lease_epoch <= now_epoch:
            return (
                f"expired\tlease_expired\t{tr}\t{sess}\t{host}\t{lease_until}\t"
                f"lease expired at {lease_until}; run interactive-session-helper.sh release-if-dead or record expire transition"
            )
        return (
            f"owned\t{reason}\t{tr}\t{sess}\t{host}\t{lease_until}\t"
            f"owner session={sess} on host={host} must release/handover or wait until lease_until={lease_until}"
        )

    acq_epoch = _iso_to_epoch(acquired_at)
    if acq_epoch is not None and (acq_epoch + DEFAULT_LEGACY_LEASE_SECONDS) <= now_epoch:
        return (
            f"expired\tlegacy_claim_stale\t{tr}\t{sess}\t{host}\tnone\t"
            f"legacy claim from {acquired_at} exceeded lease window; run release-if-dead"
        )
    return (
        f"owned\t{reason}\t{tr}\t{sess}\t{host}\tnone\t"
        f"legacy claim on host={host}; owner must release or wait for stale expiry"
    )


def _resolve_latest(
    latest: Optional[Dict[str, Any]],
    now_epoch: int,
    local_host: str,
    caller_session: str,
) -> str:
    if latest is None:
        return "free\tno_ownership_record\tnone\tnone\tnone\tnone\tno active ownership claim"

    tr = str(latest["transition"] or "none")
    sess = str(latest["session"] or "none")
    host = str(latest["host"] or "none")
    lease_until = str(latest["lease_until"] or "none")

    if tr in ("release", "handover", "expire"):
        return (
            f"free\t{tr}\t{tr}\t{sess}\t{host}\t{lease_until}\t"
            f"ownership cleared via {tr} transition"
        )

    # Keyed on session identity, never GitHub login (GH#41326 Decision 3).
    if caller_session and sess != "none" and caller_session == sess:
        return (
            f"free\tsame_session_owner\t{tr}\t{sess}\t{host}\t{lease_until}\t"
            f"caller matches owning session {sess}"
        )

    return _resolve_active_lease(latest, now_epoch, local_host)


def main(argv: List[str]) -> int:
    if len(argv) < 3:
        sys.stderr.write("usage: ownership-resolver-parse.py <now_epoch> <local_host> <caller_session>\n")
        return 2
    now_epoch = int(argv[0])
    local_host = argv[1]
    caller_session = argv[2]

    try:
        raw = sys.stdin.read().strip()
        comments = json.loads(raw) if raw else []
        if not isinstance(comments, list):
            raise ValueError("comments payload is not a list")
    except Exception:
        sys.stdout.write(
            "unavailable\tresolver_unavailable\t\t\t\t\t"
            "comments payload unreadable; falling back to existing guards\n"
        )
        return 1

    latest: Optional[Dict[str, Any]] = None
    for item in comments:
        if not isinstance(item, dict):
            continue
        parsed = _parse_comment(str(item.get("body") or ""), str(item.get("created_at") or ""))
        if parsed is not None:
            latest = parsed

    sys.stdout.write(_resolve_latest(latest, now_epoch, local_host, caller_session) + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
