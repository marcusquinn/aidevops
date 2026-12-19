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

from harness_learning import learning


def read_database(path, report, *args):
    if not path.is_file():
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


LARGE_INPUT = 50_000
SEGMENTS = ("baseline", "system", "tools", "variant", "history", "shrink", "append", "unchanged")
HEADER_STATES = ("same", "changed", "absent", "added", "removed")


def cache_groups(raw):
    """Project only fixed diagnostic categories, never arbitrary event fields."""
    evidence = json.loads(raw) if raw else {}
    segment = evidence.get("segment")
    yield "context", segment if segment in SEGMENTS else "unknown"
    for field in ("affinity", "host_affinity", "account"):
        value = evidence.get(field)
        yield field, value if value in HEADER_STATES else "unknown"
    gap = evidence.get("gap_ms")
    if evidence.get("compacted") is True:
        yield "timing", "post_compaction"
    elif evidence.get("compacted") is False and type(gap) is int and gap >= 0:
        yield "timing", "under_60s" if gap < 60_000 else "longer"
    else:
        yield "timing", "unknown"


def openai_cache(db, since):
    # Unary + keeps SQLite on the timestamp and subject indexes instead of
    # scanning every OpenAI request or all events in a long-lived session.
    # Look up evidence only on large inputs. Missing/expired events stay unknown.
    rows = db.execute("""
        SELECT r.session_id, r.message_id, r.model_id, coalesce(r.tokens_input, 0),
               coalesce(r.tokens_cache_read, 0), coalesce(r.tokens_cache_write, 0),
               CASE WHEN r.tokens_input >= ? AND r.session_id <> '' AND r.message_id <> '' THEN (
                   SELECT CASE WHEN json_valid(e.payload_json) THEN
                       CASE WHEN json_type(e.payload_json, '$.observation.cache_prefix') = 'object'
                            THEN json_extract(e.payload_json, '$.observation.cache_prefix') END END
                   FROM runtime_events e
                   WHERE e.subject_id = r.message_id AND +e.session_id = r.session_id
                     AND e.event_type = 'message.completed'
                   ORDER BY e.occurred_at, e.id LIMIT 1
               ) END
        FROM llm_requests r
        WHERE r.timestamp >= ? AND +r.provider_id = 'openai' AND r.adapter_version LIKE 'opencode-v2%'
        ORDER BY r.timestamp, r.id
    """, (LARGE_INPUT, since))
    seen = set()
    totals: defaultdict[str, Counter[str]] = defaultdict(Counter)
    groups: defaultdict[str, defaultdict[tuple[str, str], Counter[str]]] = defaultdict(lambda: defaultdict(Counter))
    for session, message, model, fresh, read, write, raw in rows:
        if session and message:
            if (session, message) in seen:
                continue
            seen.add((session, message))
        model = model or "unknown"
        total = totals[model]
        total.update(requests=1, cache_read=read, uncached_input=fresh, cache_write=write, any_hit=int(read > 0))
        if fresh < LARGE_INPUT:
            continue
        total.update(large_requests=1, large_uncached_input=fresh)
        for field, value in cache_groups(raw):
            groups[model][(field, value)].update(requests=1, uncached_input=fresh)
        groups[model][("read_tokens", str(read))].update(requests=1, uncached_input=fresh)

    models = {}
    for model, total in totals.items():
        prompt = total["cache_read"] + total["uncached_input"] + total["cache_write"]
        breakdown: defaultdict[str, dict[str, Counter[str]]] = defaultdict(dict)
        for (field, value), counts in sorted(groups[model].items(), key=lambda item: -item[1]["uncached_input"]):
            if field != "read_tokens" or len(breakdown[field]) < 5:
                breakdown[field][value] = counts
        models[model] = {
            **total, "hit_pct": round(100 * total["cache_read"] / prompt, 2) if prompt else None,
            "large_requests": total["large_requests"], "large_uncached_input": total["large_uncached_input"],
            "large_by": breakdown,
        }
    return {"large_input_min": LARGE_INPUT, "models": models}


def memory(db):
    return dict(db.execute("""
        SELECT count(*) AS indexed, count(CASE WHEN a.access_count > 0 THEN 1 END) AS accessed,
               count(CASE WHEN a.usefulness_score != 0 THEN 1 END) AS nonzero_feedback,
               count(CASE WHEN l.type = 'USER_PREFERENCE' THEN 1 END) AS preferences,
               count(CASE WHEN a.auto_captured = 1 THEN 1 END) AS automatic
        FROM learnings l LEFT JOIN learning_access a ON a.id = l.id
    """).fetchone())


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--days", type=int, default=1)
    parser.add_argument("--learning", action="store_true", help="include retained local miner evidence")
    parser.add_argument("--cache", action="store_true", help="include OpenCode 2 OpenAI prefix and cache usage")
    args = parser.parse_args()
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
    if args.cache:
        result["openai_cache"] = read_database(path, openai_cache, since)
    if args.learning:
        miner = Path(os.environ.get("SESSION_MINER_MINER_DIR") or root / "session-miner")
        result["retained_signals"] = learning(miner, int(start.timestamp() * 1000))
    print(json.dumps(result, sort_keys=True))


if __name__ == "__main__":
    main()
