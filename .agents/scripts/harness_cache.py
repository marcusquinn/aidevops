# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Read-only OpenCode 2 OpenAI cache diagnostics for the efficiency report."""

import json
from collections import Counter, defaultdict

from harness_cache_turns import request_groups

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
    if evidence.get("monitor_changed") is True:
        yield "monitor", "changed"
    if segment == "history":
        yield "history", "first_user" if evidence.get("index") == 0 and evidence.get("role") == "user" else "other"
    for field in ("affinity", "host_affinity", "account"):
        value = evidence.get(field)
        yield field, value if value in HEADER_STATES else "unknown"
    yield "timing", cache_timing(evidence.get("compacted"), evidence.get("gap_ms"))


def cache_receipts(db, since, session_id=None):
    # Unary + keeps SQLite on the timestamp and subject indexes instead of
    # scanning every OpenAI request or all events in a long-lived session.
    # Look up evidence only on large inputs. Missing/expired events stay unknown.
    rows = db.execute("""
        SELECT r.session_id, r.message_id, r.model_id, coalesce(r.tokens_input, 0),
               coalesce(r.tokens_cache_read, 0), coalesce(r.tokens_cache_write, 0),
               r.timestamp, julianday(r.timestamp), r.finish_reason, r.adapter_version,
               r.parent_session_id, r.routing_population,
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
          AND (? IS NULL OR r.session_id = ?)
        ORDER BY r.timestamp, r.id
    """, (LARGE_INPUT, since, session_id, session_id))
    seen = set()
    for row in rows:
        session, message = row[:2]
        if session and message:
            if (session, message) in seen:
                continue
            seen.add((session, message))
        yield row


def hit_rate(counts):
    prompt = counts["cache_read"] + counts["uncached_input"] + counts["cache_write"]
    return round(100 * counts["cache_read"] / prompt, 2) if prompt else None


def model_report(total, groups, all_groups):
    by = defaultdict(dict)
    for (field, value), counts in all_groups.items():
        by[field][value] = {**counts, "hit_pct": hit_rate(counts)}
        if field == "checkpoint" and total["uncached_input"]:
            by[field][value]["uncached_share_pct"] = round(100 * counts["uncached_input"] / total["uncached_input"], 2)
    breakdown: defaultdict[str, dict[str, Counter[str]]] = defaultdict(dict)
    for (field, value), counts in sorted(groups.items(), key=lambda item: -item[1]["uncached_input"]):
        if field != "read_tokens" or len(breakdown[field]) < 5:
            breakdown[field][value] = counts
    return {
        **total, "hit_pct": hit_rate(total), "by": by,
        "large_requests": total["large_requests"], "large_uncached_input": total["large_uncached_input"],
        "large_by": breakdown,
    }


def openai_cache(db, since, session_id=None, clients=None):
    compactions = defaultdict(list)
    for session, stamp in db.execute("""
        SELECT session_id, occurred_at FROM runtime_events WHERE occurred_at >= ?
          AND event_type = 'session.compaction.ended' AND (? IS NULL OR session_id = ?)
        ORDER BY occurred_at
    """, (since, session_id, session_id)):
        compactions[session].append(stamp)
    previous = {}
    totals: defaultdict[str, Counter[str]] = defaultdict(Counter)
    groups: defaultdict[str, defaultdict[tuple[str, str], Counter[str]]] = defaultdict(lambda: defaultdict(Counter))
    all_groups = defaultdict(lambda: defaultdict(Counter))
    for row in cache_receipts(db, since, session_id):
        session, _, model, fresh, read, write, *_, raw = row
        model = model or "unknown"
        total = totals[model]
        counts = dict(requests=1, cache_read=read, uncached_input=fresh, cache_write=write, any_hit=int(read > 0))
        total.update(counts)
        boundaries = request_groups(row, previous, compactions.get(session, ()), total, clients)
        for boundary in boundaries.items():
            all_groups[model][boundary].update(counts)
        if fresh < LARGE_INPUT:
            continue
        total.update(large_requests=1, large_uncached_input=fresh)
        for field, value in (*boundaries.items(), *cache_groups(raw)):
            groups[model][(field, value)].update(requests=1, uncached_input=fresh)
        groups[model][("read_tokens", str(read))].update(requests=1, uncached_input=fresh)

    models = {model: model_report(total, groups[model], all_groups[model]) for model, total in totals.items()}
    return {"large_input_min": LARGE_INPUT, "session_filtered": session_id is not None, "models": models}


def openai_compactions(db, since_ms, session_id=None, clients=None):
    """Separate host counters, never added to primary receipts or treated as a bill."""
    rows = db.execute("""
        SELECT session_id, json_extract(data, '$.model.id'), json_extract(data, '$.tokens.input'),
               json_extract(data, '$.tokens.cache.read'), json_extract(data, '$.tokens.cache.write'),
               json_extract(data, '$.tokens.output'), json_extract(data, '$.tokens.reasoning')
        FROM session_message
        WHERE time_created >= ? AND type = 'compaction' AND (? IS NULL OR session_id = ?)
          AND CASE WHEN json_valid(data) THEN json_extract(data, '$.status') = 'completed'
                   AND json_extract(data, '$.model.providerID') = 'openai' END
    """, (since_ms, session_id, session_id))
    totals: defaultdict[str, Counter[str]] = defaultdict(Counter)
    labelled = defaultdict(lambda: defaultdict(Counter))
    for session, model, *usage in rows:
        model = model if isinstance(model, str) and model else "unknown"
        counts = {"completed": 1}
        if all(type(value) is int and value >= 0 for value in usage):
            fresh, read, write, output, reasoning = usage
            counts.update(requests=1, uncached_input=fresh, cache_read=read, cache_write=write,
                          output=output, reasoning=reasoning)
        else:
            counts["missing_usage"] = 1
        totals[model].update(counts)
        if clients:
            labelled[model][clients.get(session, "unlabelled")].update(counts)

    models = {}
    for model, counts in totals.items():
        models[model] = {**counts, "hit_pct": hit_rate(counts)}
        if clients:
            models[model]["by_client"] = {key: {**usage_counts, "hit_pct": hit_rate(usage_counts)}
                                          for key, usage_counts in labelled[model].items()}
    return {"session_filtered": session_id is not None, "models": models}
