# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Read-only OpenCode 2 OpenAI cache diagnostics for the efficiency report."""

import json
from bisect import bisect_right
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


def request_groups(row, prior, compactions):
    session, _, model, _, _, _, stamp, day, _, version, parent, population, _ = row
    yield "population", "child" if parent and parent != session else (
        "headless" if population == "headless" else "unclassified_root")
    if not session or not prior:
        yield "turn", "first_in_window" if session else "unknown"
        return
    old_model, old_stamp, old_day, finish, old_version, _ = prior
    yield "turn", {"stop": "after_stop", "tool-calls": "after_tool"}.get(finish, "other")
    yield "adapter", "same" if version == old_version else "changed"
    yield "model", "same" if model == old_model else "changed"
    if bisect_right(compactions, stamp) > bisect_right(compactions, old_stamp):
        yield "checkpoint", "observed_compaction"
    if day is not None and old_day is not None:
        seconds = round((day - old_day) * 86400, 3)
        yield "completion_gap", ("under_60s", "1_to_5m", "5_to_30m", "30m_plus")[bisect_right((60, 300, 1800), seconds)]


def hit_rate(counts):
    prompt = counts["cache_read"] + counts["uncached_input"] + counts["cache_write"]
    return round(100 * counts["cache_read"] / prompt, 2) if prompt else None


def model_report(total, groups, all_groups):
    by = defaultdict(dict)
    for (field, value), counts in all_groups.items():
        by[field][value] = {**counts, "hit_pct": hit_rate(counts)}
    breakdown: defaultdict[str, dict[str, Counter[str]]] = defaultdict(dict)
    for (field, value), counts in sorted(groups.items(), key=lambda item: -item[1]["uncached_input"]):
        if field != "read_tokens" or len(breakdown[field]) < 5:
            breakdown[field][value] = counts
    return {
        **total, "hit_pct": hit_rate(total), "by": by,
        "large_requests": total["large_requests"], "large_uncached_input": total["large_uncached_input"],
        "large_by": breakdown,
    }


def openai_cache(db, since, session_id=None):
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
        session, _, model, fresh, read, write, stamp, day, finish, version, _, _, raw = row
        model = model or "unknown"
        total = totals[model]
        counts = dict(requests=1, cache_read=read, uncached_input=fresh, cache_write=write, any_hit=int(read > 0))
        total.update(counts)
        boundaries = list(request_groups(row, previous.get(session), compactions.get(session, ())))
        prior = previous.get(session)
        if (prior and session and row[2] and prior[0] == row[2] and prior[3] == "stop"
                and ("checkpoint", "observed_compaction") not in boundaries):
            # Upper bound only: shared token count does not prove byte equality.
            overlap = min(prior[5], fresh + read + write)
            total["followup_overlap_not_read"] += max(0, overlap - read)
        previous[session] = (row[2], stamp, day, finish, version, fresh + read + write)
        for boundary in boundaries:
            all_groups[model][boundary].update(counts)
        if fresh < LARGE_INPUT:
            continue
        total.update(large_requests=1, large_uncached_input=fresh)
        for field, value in (*boundaries, *cache_groups(raw)):
            groups[model][(field, value)].update(requests=1, uncached_input=fresh)
        groups[model][("read_tokens", str(read))].update(requests=1, uncached_input=fresh)

    models = {model: model_report(total, groups[model], all_groups[model]) for model, total in totals.items()}
    return {"large_input_min": LARGE_INPUT, "session_filtered": session_id is not None, "models": models}
