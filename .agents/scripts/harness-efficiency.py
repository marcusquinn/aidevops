#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""On-demand diagnostics. No provider, writes, transcript crawl or issue creation."""

import argparse
import hashlib
import json
import os
import re
import sqlite3
import stat
from collections import Counter, defaultdict
from contextlib import closing
from datetime import datetime, timedelta, timezone
from pathlib import Path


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
    outcomes = Counter()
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
    totals = defaultdict(Counter)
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


def signal(record):
    """Group only newly filtered, scoped windows. A fingerprint is not authority."""
    scope = record.get("scope_digest")
    if not isinstance(scope, str) or not re.fullmatch("[0-9a-f]{64}", scope):
        return None
    if record.get("type") == "instruction_candidate":
        kind = "instruction"
        text = record.get("fingerprint")
    else:
        labels = record.get("classifications")
        if not isinstance(labels, list):
            return None
        kind = next((item.get("category") for item in labels
                     if isinstance(item, dict) and item.get("category") in ("correction", "preference")), None)
        text = record.get("user_text")
    if not kind or not isinstance(text, str) or not text.strip():
        return None
    normalized = " ".join(text.casefold().split())
    key = json.dumps([scope, kind, record.get("target_file"), normalized])
    return kind, hashlib.sha256(key.encode()).hexdigest()


def read_chunk(path, remaining):
    # Reject special files even if a directory entry changes between
    # enumeration and open. The descriptor's size bounds the actual read.
    flags = os.O_RDONLY | os.O_NONBLOCK | getattr(os, "O_NOFOLLOW", 0)
    with os.fdopen(os.open(path, flags), "rb") as stream:
        info = os.fstat(stream.fileno())
        if not stat.S_ISREG(info.st_mode):
            raise ValueError
        if info.st_size > 8_000_000:
            raise OverflowError
        if info.st_size > remaining:
            return None
        return stream.read(info.st_size)


def retained_records(root, since_ms, counts):
    remaining = 64_000_000
    for run in sorted(root.glob("pulse_*"), reverse=True)[:30]:
        if run.is_symlink() or not run.is_dir():
            continue
        for store in [run, *run.glob("store.*")]:
            if store.is_symlink():
                continue
            for path in store.glob("chunks_*/*.json"):
                if not path.name.startswith(("steerage_", "instruction_candidate_")):
                    continue
                if path.is_symlink() or path.parent.is_symlink():
                    continue
                try:
                    raw = read_chunk(path, remaining)
                    if raw is None:
                        counts["partial_byte_limit"] = 1
                        return
                    remaining -= len(raw)
                    chunk = json.loads(raw)
                    if not isinstance(chunk, dict) or not isinstance(chunk.get("records"), list):
                        raise ValueError
                except OverflowError:
                    counts["oversize_chunks"] += 1
                    continue
                except (ValueError, OSError, RecursionError):
                    counts["unreadable_chunks"] += 1
                    continue
                for record in chunk["records"]:
                    if not isinstance(record, dict) or not isinstance(record.get("timestamp"), (int, float)):
                        continue
                    if record["timestamp"] >= since_ms:
                        yield record


def learning(root, since_ms):
    counts = Counter()
    groups = defaultdict(lambda: defaultdict(set))
    for record in retained_records(root, since_ms, counts):
        key = signal(record)
        session = record.get("session_id")
        if not key or not isinstance(session, str) or not session:
            counts["unqualified_or_legacy"] += 1
            continue
        group = groups[key]
        group["sessions"].add(session)
        if isinstance(record.get("harness"), str) and record["harness"]:
            group["sources"].add(record["harness"])
        if record.get("polarity") in ("positive", "negative"):
            group["polarity"].add(record["polarity"])
        if isinstance(record.get("source_hash"), str) and re.fullmatch("[a-f0-9]{64}", record["source_hash"]):
            group["locators"].add(record["source_hash"][:12])
    review = []
    for (kind, digest), group in groups.items():
        if len(group["sessions"]) < 2:
            continue
        review.append({"signal": kind, "id": digest[:12], "sessions": len(group["sessions"]),
                       "harnesses": len(group["sources"]), "conflict": len(group["polarity"]) > 1,
                       "evidence": sorted(group["locators"])[:2]})
    review.sort(key=lambda r: (-r["conflict"], -r["sessions"], r["id"]))
    return {"available": root.is_dir(), **counts, "recurring": len(review), "review_only": review[:5]}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--days", type=int, default=1)
    parser.add_argument("--learning", action="store_true", help="include retained local miner evidence")
    args = parser.parse_args()
    if not 1 <= args.days <= 30:
        parser.error("--days must be 1 to 30")
    root = Path.home() / ".aidevops/.agent-workspace"
    path = Path(os.environ.get("AIDEVOPS_OBS_DB_OVERRIDE") or root / "observability/llm-requests.db")
    start = datetime.now(timezone.utc) - timedelta(days=args.days)
    since = start.isoformat(timespec="milliseconds").replace("+00:00", "Z")
    result = {"since": since, "usage": read_database(path, ledger, since),
              "active_session_events": read_database(path, events, since),
              "local_memory_snapshot": read_database(root / "memory/memory.db", memory)}
    if args.learning:
        result["retained_signals"] = learning(root / "session-miner", int(start.timestamp() * 1000))
    print(json.dumps(result, sort_keys=True))


if __name__ == "__main__":
    main()
