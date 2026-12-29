#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""On-demand diagnostics. No provider, writes, transcript crawl or issue creation."""

import argparse
import json
import os
import sqlite3
from collections import Counter, defaultdict
from contextlib import closing
from datetime import datetime, timedelta, timezone
from pathlib import Path

from harness_cache import openai_cache, openai_compactions
from harness_learning import learning
from opencode_db_discovery import v2_db_path


def read_database(path, report, *args):
    if path is None or not path.is_file():
        return {"available": False, "reason": "absent"}
    try:
        with closing(sqlite3.connect(path.resolve().as_uri() + "?mode=ro", uri=True, timeout=2)) as db:
            db.execute("PRAGMA query_only=ON")
            db.row_factory = sqlite3.Row
            return {"available": True, **report(db, *args)}
    except sqlite3.Error:
        return {"available": False, "reason": "busy or incompatible store"}


def events(db, since):
    # A plain DISTINCT session_id can scan years of data in session order.
    # Unary + removes that ordering hint; use the time range, then the
    # (session_id, occurred_at) index, not a full scan of either table.
    rows = db.execute("""
        WITH active AS (SELECT DISTINCT +session_id AS session_id FROM llm_requests WHERE timestamp >= ?)
        SELECT e.session_id, e.event_type, e.payload_json
        FROM active a CROSS JOIN runtime_events e ON e.session_id = a.session_id
        WHERE e.occurred_at >= ? AND (e.event_type = 'subagent.acceptance' OR
            (e.event_type IN ('message.completed','tool.completed') AND instr(e.payload_json, 'worker_recovery_') > 0))
          AND json_valid(e.payload_json) ORDER BY e.occurred_at, e.id
    """, (since, since))
    modes = defaultdict(set)
    reads = set()
    decisions = {}
    for session, event, raw in rows:
        payload = json.loads(raw)
        if not isinstance(payload, dict):
            continue
        if event == "subagent.acceptance":
            key = tuple(payload.get(k) for k in ("objective_id", "run_id", "contribution_id"))
            if all(isinstance(k, str) and k for k in key):
                decisions[key] = payload
        elif event == "message.completed" and payload.get("worker_recovery_mode") in ("inline", "staged", "fallback"):
            modes[session].add(payload["worker_recovery_mode"])
        elif event == "tool.completed" and payload.get("worker_recovery_read") is True and payload.get("success") is True:
            reads.add(session)
    result = Counter(next(iter(items)) if len(items) == 1 else "mixed" for items in modes.values())
    result["staged_with_read"] = sum(modes.get(s) == {"staged"} for s in reads)
    outcomes: Counter[str] = Counter()
    for decision in decisions.values():
        status = decision.get("contribution_outcome")
        outcomes[status if status in ("accepted_unchanged", "accepted_repaired", "rejected", "reused") else "unknown"] += 1
    return {"recovery_sessions": dict(result), "contribution_outcomes": dict(outcomes),
            "repair_links": sum(bool(d.get("repair_contribution_id")) for d in decisions.values())}


def ledger(db, since):
    # Bound work by the timestamp index. Preserve identity-less legacy rows.
    rows = db.execute("""
        SELECT session_id, message_id, adapter_version, parent_session_id,
               coalesce(tokens_input,0) + coalesce(tokens_cache_read,0) + coalesce(tokens_cache_write,0) AS prompt,
               coalesce(tokens_output,0) + coalesce(tokens_reasoning,0) AS generated, tokens_cache_read
        FROM llm_requests WHERE timestamp >= ? ORDER BY timestamp
    """, (since,))
    seen, children = set(), set()
    totals: defaultdict[str, Counter[str]] = defaultdict(Counter)
    for session, message, adapter, parent, prompt, generated, cached in rows:
        runtime = next((v for v in ("opencode-v2", "opencode-v1") if (adapter or "").startswith(v)), "other")
        total = totals[runtime]
        if session and message:
            if (session, message) in seen:
                total["duplicate_receipts"] += 1
                continue
            seen.add((session, message))
        else:
            total["unidentified"] += 1
        total["requests"] += 1
        total["input_including_cache"] += prompt or 0
        total["cache_read"] += cached or 0
        total["output_including_reasoning"] += generated or 0
        if session and parent and parent != session:
            children.add(session)
            total["linked_child_tokens"] += (prompt or 0) + (generated or 0)
    return {"runtime": dict(totals), "linked_children": len(children)}


def memory(db):
    return dict(db.execute("""
        SELECT count(*) AS indexed, count(CASE WHEN a.access_count > 0 THEN 1 END) AS accessed,
               count(CASE WHEN a.usefulness_score != 0 THEN 1 END) AS nonzero_feedback,
               count(CASE WHEN l.type = 'USER_PREFERENCE' THEN 1 END) AS preferences,
               count(CASE WHEN a.auto_captured = 1 THEN 1 END) AS automatic
        FROM learnings l LEFT JOIN learning_access a ON a.id = l.id
    """).fetchone())


def client_labels(parser, labels):
    # Explicit operator evidence only. The shared background service can serve
    # multiple clients in a single session, and even within a single turn.
    clients = {}
    for label in labels:
        client, _, session = label.partition(":")
        if client not in ("desktop", "tui") or not session.startswith("ses_") or not session[4:].isalnum():
            parser.error("expected --cache-client desktop:ses_ID or tui:ses_ID")
        if clients.setdefault(session, client) != client:
            parser.error("a session cannot be assigned to both clients")
    return clients


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--days", type=int, default=1)
    parser.add_argument("--learning", action="store_true", help="include retained local miner evidence")
    parser.add_argument("--cache", action="store_true", help="include OpenCode 2 OpenAI prefix and cache usage")
    parser.add_argument("--cache-session", help="limit only the cache report to one exact OpenCode session ID")
    parser.add_argument("--cache-client", action="append", default=[], metavar="CLIENT:SESSION",
                        help="label an exclusively desktop or tui session for this report only (repeatable)")
    parser.add_argument("--cache-compactions", action="store_true",
                        help="also read separate OpenAI compaction counters from active OpenCode 2 history")
    args = parser.parse_args()
    clients = client_labels(parser, args.cache_client)
    if not 1 <= args.days <= 30:
        parser.error("--days must be 1 to 30")
    root = Path.home() / ".aidevops/.agent-workspace"
    path = Path(os.environ.get("AIDEVOPS_OBS_DB_OVERRIDE") or os.environ.get("AIDEVOPS_RUNTIME_EVENTS_DB")
                or root / "observability/llm-requests.db")
    memory_root = Path(os.environ.get("AIDEVOPS_MEMORY_DIR") or root / "memory")
    start = datetime.now(timezone.utc) - timedelta(days=args.days)
    since = start.isoformat(timespec="milliseconds").replace("+00:00", "Z")
    result = {"since": since, "usage": read_database(path, ledger, since),
              "active_session_events": read_database(path, events, since),
              "local_memory_snapshot": read_database(memory_root / "memory.db", memory)}
    if args.cache or args.cache_session is not None or clients or args.cache_compactions:
        result["openai_cache"] = read_database(path, openai_cache, since, args.cache_session, clients)
    if args.cache_compactions:
        result["openai_compactions"] = read_database(v2_db_path(), openai_compactions,
                                                    int(start.timestamp() * 1000), args.cache_session, clients)
    if args.learning:
        miner = Path(os.environ.get("SESSION_MINER_MINER_DIR") or root / "session-miner")
        result["retained_signals"] = learning(miner, int(start.timestamp() * 1000))
    print(json.dumps(result, sort_keys=True))


if __name__ == "__main__":
    main()
