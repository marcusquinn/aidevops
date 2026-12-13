#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Read-only objective evidence joins for the token-efficiency scorecard."""

from __future__ import annotations

import json
import hashlib
import sqlite3
from collections import Counter
from typing import Any


def unavailable(reason: str) -> dict[str, Any]:
    return {"available": False, "reason": reason, "objective_count": 0, "verified_objective_count": 0, "outcome_counts": {}, "contribution_outcome_counts": {}, "repair_link_count": 0, "attributable_request_count": 0, "attributable_cost_usd": None, "attributable_tokens": 0, "cost_per_verified_objective_usd": None, "coverage": {"objective_mapping": 0, "verification": 0, "acceptance": 0, "unallocated_attachments": 0, "conflicting_attachments": 0, "missing_attachments": 0}}


def event_payload(raw: str) -> dict[str, Any]:
    try:
        value = json.loads(raw)
    except (TypeError, json.JSONDecodeError):
        return {}
    return value if isinstance(value, dict) else {}


def objective_events(conn: sqlite3.Connection, since: str) -> tuple[dict[str, str], dict[str, set[str]], int]:
    outcomes: dict[str, str] = {}
    attachments: dict[str, set[str]] = {}
    shared = 0
    for event_type, payload_json in conn.execute("SELECT event_type, payload_json FROM runtime_events WHERE occurred_at >= ? AND event_type IN ('objective.outcome', 'objective.session.attached') ORDER BY id", (since,)):
        payload = event_payload(payload_json)
        objective = payload.get("objective_id")
        if not isinstance(objective, str) or not objective:
            continue
        if event_type == "objective.outcome" and payload.get("outcome") in {"verified", "failed", "cancelled", "incomplete", "unknown", "accepted_unverified"}:
            outcomes[objective] = payload["outcome"]
        elif event_type == "objective.session.attached":
            if payload.get("allocation") == "unallocated":
                shared += 1
            elif payload.get("allocation") == "unique" and isinstance(payload.get("request_ids"), list):
                attachments.setdefault(objective, set()).update(str(value) for value in payload["request_ids"])
    return outcomes, attachments, shared


def closed_request_owners(outcomes: dict[str, str], attachments: dict[str, set[str]]) -> tuple[dict[str, str], int]:
    closed = {objective for objective, outcome in outcomes.items() if outcome in {"verified", "failed"}}
    owner: dict[str, str] = {}
    conflicted: set[str] = set()
    for objective in closed:
        for request_id in attachments.get(objective, set()):
            if owner.setdefault(request_id, objective) != objective:
                conflicted.add(request_id)
    for request_id in conflicted:
        owner.pop(request_id, None)
    return owner, len(conflicted)


def request_aliases(request_id: Any, message_id: Any) -> set[str]:
    aliases = {str(request_id), f"request:{request_id}"}
    if message_id:
        aliases.add(str(message_id))
        aliases.add(f"opencode-message:{hashlib.sha256(str(message_id).encode()).hexdigest()[:24]}")
    return aliases


def request_rows(conn: sqlite3.Connection):
    """Project only the needed columns on current ledgers; pad legacy rows."""
    columns = {row[1] for row in conn.execute("PRAGMA table_info(llm_requests)")}
    fields = ("id", "cost", "tokens_input", "tokens_output", "tokens_reasoning",
              "tokens_cache_read", "tokens_cache_write", "message_id", "session_id")
    if columns.issuperset(fields):
        return conn.execute("""SELECT id, cost, tokens_input, tokens_output, tokens_reasoning,
                               tokens_cache_read, tokens_cache_write, message_id, session_id FROM llm_requests""")
    cursor = conn.execute("SELECT * FROM llm_requests")
    cursor.row_factory = sqlite3.Row
    return (tuple(row[k] if k in columns else None for k in fields) for row in cursor)


def attached_request_rows(conn: sqlite3.Connection, owner: dict[str, str]) -> tuple[list[tuple[Any, ...]], int]:
    if not owner:
        return [], 0
    seen = set()
    matched: list[tuple[Any, ...]] = []
    matched_refs: set[str] = set()
    for row in request_rows(conn):
        message_id, session_id = row[7:]
        refs = request_aliases(row[0], message_id).intersection(owner)
        if not refs:
            continue
        # Count every matching alias, but charge an identified request once.
        matched_refs.update(refs)
        key = (session_id, message_id)
        if all(key):
            if key in seen:
                continue
            seen.add(key)
        matched.append(row[:7])
    return matched, len(set(owner).difference(matched_refs))


def contribution_evidence(conn: sqlite3.Connection, since: str) -> tuple[Counter, int]:
    latest: dict[tuple[str, str, str], dict[str, Any]] = {}
    for payload_json, in conn.execute("SELECT payload_json FROM runtime_events WHERE occurred_at >= ? AND event_type = 'subagent.acceptance' ORDER BY occurred_at, id", (since,)):
        payload = event_payload(payload_json)
        identity = (str(payload.get("objective_id") or ""), str(payload.get("run_id") or ""), str(payload.get("contribution_id") or ""))
        if all(identity):
            latest[identity] = payload
    counts = Counter(payload.get("contribution_outcome", "unknown") for payload in latest.values())
    repairs = sum(bool(payload.get("repair_contribution_id")) for payload in latest.values())
    return counts, repairs


def collect_objective_evidence(conn: sqlite3.Connection, since: str) -> dict[str, Any]:
    """Join explicit objective attachments only; never infer ownership from sessions."""
    tables = {row[0] for row in conn.execute("SELECT name FROM sqlite_master WHERE type = 'table'")}
    if not {"runtime_events", "llm_requests"}.issubset(tables):
        return unavailable("objective/runtime-event tables are unavailable")
    columns = {row[1] for row in conn.execute("PRAGMA table_info(llm_requests)")}
    required = {"id", "tokens_input", "tokens_output", "tokens_reasoning", "tokens_cache_read", "tokens_cache_write"}
    if not required.issubset(columns):
        return unavailable("request identifiers or token fields are unavailable")
    outcomes, attachments, shared = objective_events(conn, since)
    owner, conflicts = closed_request_owners(outcomes, attachments)
    rows, missing = attached_request_rows(conn, owner)
    contribution_counts, repairs = contribution_evidence(conn, since)
    cost = sum(float(row[1] or 0) for row in rows) if all(row[1] is not None for row in rows) else None
    verified = sum(outcome == "verified" for outcome in outcomes.values())
    return {"available": True, "objective_count": len(outcomes), "verified_objective_count": verified, "outcome_counts": dict(sorted(Counter(outcomes.values()).items())), "contribution_outcome_counts": dict(sorted(contribution_counts.items())), "repair_link_count": repairs, "attributable_request_count": len(rows), "attributable_cost_usd": round(cost, 6) if cost is not None else None, "attributable_tokens": sum(sum(int(value or 0) for value in row[2:]) for row in rows), "cost_per_verified_objective_usd": round(cost / verified, 6) if cost is not None and verified else None, "coverage": {"objective_mapping": len(owner), "verification": verified, "acceptance": sum(contribution_counts.values()), "unallocated_attachments": shared, "conflicting_attachments": conflicts, "missing_attachments": missing}}
