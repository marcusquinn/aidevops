# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Read-only OpenCode 2 OpenAI cache diagnostics for the efficiency report."""

import json
from collections import Counter, defaultdict

LARGE_INPUT = 50_000
SEGMENTS = ("baseline", "system", "tools", "variant", "history", "shrink", "append", "unchanged")
HEADER_STATES = ("same", "changed", "absent", "added", "removed")


def cache_timing(compacted, gap):
    if compacted is True:
        return "post_compaction"
    # JSON booleans are not measurements, even though bool subclasses int.
    if compacted is not False or isinstance(gap, bool):
        return "unknown"
    if not isinstance(gap, int) or gap < 0:
        return "unknown"
    return "under_60s" if gap < 60_000 else "longer"


def cache_groups(raw):
    """Project only fixed diagnostic categories, never arbitrary event fields."""
    evidence = json.loads(raw) if raw else {}
    segment = evidence.get("segment")
    yield "context", segment if segment in SEGMENTS else "unknown"
    for field in ("affinity", "host_affinity", "account"):
        value = evidence.get(field)
        yield field, value if value in HEADER_STATES else "unknown"
    yield "timing", cache_timing(evidence.get("compacted"), evidence.get("gap_ms"))


def cache_receipts(db, since):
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
    for session, message, model, fresh, read, write, raw in rows:
        if session and message:
            if (session, message) in seen:
                continue
            seen.add((session, message))
        yield model or "unknown", fresh, read, write, raw


def model_report(total, groups):
    prompt = total["cache_read"] + total["uncached_input"] + total["cache_write"]
    breakdown: defaultdict[str, dict[str, Counter[str]]] = defaultdict(dict)
    for (field, value), counts in sorted(groups.items(), key=lambda item: -item[1]["uncached_input"]):
        if field != "read_tokens" or len(breakdown[field]) < 5:
            breakdown[field][value] = counts
    return {
        **total, "hit_pct": round(100 * total["cache_read"] / prompt, 2) if prompt else None,
        "large_requests": total["large_requests"], "large_uncached_input": total["large_uncached_input"],
        "large_by": breakdown,
    }


def openai_cache(db, since):
    totals: defaultdict[str, Counter[str]] = defaultdict(Counter)
    groups: defaultdict[str, defaultdict[tuple[str, str], Counter[str]]] = defaultdict(lambda: defaultdict(Counter))
    for model, fresh, read, write, raw in cache_receipts(db, since):
        total = totals[model]
        total.update(requests=1, cache_read=read, uncached_input=fresh, cache_write=write, any_hit=int(read > 0))
        if fresh < LARGE_INPUT:
            continue
        total.update(large_requests=1, large_uncached_input=fresh)
        for field, value in cache_groups(raw):
            groups[model][(field, value)].update(requests=1, uncached_input=fresh)
        groups[model][("read_tokens", str(read))].update(requests=1, uncached_input=fresh)

    models = {model: model_report(total, groups[model]) for model, total in totals.items()}
    return {"large_input_min": LARGE_INPUT, "models": models}
