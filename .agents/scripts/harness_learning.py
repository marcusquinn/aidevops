# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Read retained session-miner windows for local review, never actuation."""

import hashlib
import heapq
import json
import os
import re
import stat
from collections import Counter, defaultdict
from typing import TypedDict


class ReviewSignal(TypedDict):
    signal: str
    id: str
    sessions: int
    harnesses: int
    conflict: bool
    evidence: list[str]


def digest_field(record, key):
    value = record.get(key)
    if isinstance(value, str) and re.fullmatch("[0-9a-f]{64}", value):
        return value
    return None


def signal(record):
    """Group only newly filtered, scoped windows. A fingerprint is not authority."""
    scope = digest_field(record, "scope_digest")
    if not scope:
        return None
    kind: str | None
    if record.get("type") == "instruction_candidate":
        kind = "instruction"
        text = record.get("fingerprint")
    else:
        labels = record.get("classifications")
        if not isinstance(labels, list):
            return None
        kind = next((item["category"] for item in labels
                     if isinstance(item, dict) and item.get("category") in ("correction", "preference")), None)
        text = record.get("user_text")
    if not kind or not isinstance(text, str) or not text.strip():
        return None
    normalized = " ".join(text.casefold().split())
    key = json.dumps([scope, kind, record.get("target_file"), normalized])
    return kind, hashlib.sha256(key.encode()).hexdigest()


def read_chunk(path, remaining):
    # Check the opened descriptor, not just a possibly stale directory entry.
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


def directories(parent, pattern):
    return (p for p in parent.glob(pattern) if not p.is_symlink() and p.is_dir())


def chunk_paths(root):
    # Filter links before descending into a store or chunk directory.
    for run in heapq.nlargest(30, directories(root, "pulse_*")):
        for store in (run, *directories(run, "store.*")):
            for folder in directories(store, "chunks_*"):
                yield from (p for p in folder.glob("*.json") if not p.is_symlink())


def recent_records(raw, since_ms):
    chunk = json.loads(raw)
    if not isinstance(chunk, dict) or not isinstance(chunk.get("records"), list):
        raise ValueError
    records = (item for item in chunk["records"] if isinstance(item, dict))
    return (r for r in records if isinstance(r.get("timestamp"), (int, float)) and r["timestamp"] >= since_ms)


def retained_records(root, since_ms, counts):
    remaining = 64_000_000
    for path in chunk_paths(root):
        if not path.name.startswith(("steerage_", "instruction_candidate_")):
            continue
        try:
            raw = read_chunk(path, remaining)
            if raw is None:
                counts["partial_byte_limit"] = 1
                return
            remaining -= len(raw)
            yield from recent_records(raw, since_ms)
        except OverflowError:
            counts["oversize_chunks"] += 1
        except (ValueError, OSError, RecursionError):
            counts["unreadable_chunks"] += 1


def add_evidence(group, record):
    group["sessions"].add(record["session_id"])
    if isinstance(record.get("harness"), str) and record["harness"]:
        group["sources"].add(record["harness"])
    if record.get("polarity") in ("positive", "negative"):
        group["polarity"].add(record["polarity"])
    locator = digest_field(record, "source_hash")
    if locator:
        group["locators"].add(locator[:12])


def learning(root, since_ms):
    counts: Counter[str] = Counter()
    groups: defaultdict[tuple[str, str], defaultdict[str, set[str]]] = defaultdict(lambda: defaultdict(set))
    for record in retained_records(root, since_ms, counts):
        key = signal(record)
        session = record.get("session_id")
        if not key or not isinstance(session, str) or not session:
            counts["unqualified_or_legacy"] += 1
            continue
        add_evidence(groups[key], record)
    review: list[ReviewSignal] = []
    for (kind, digest), group in groups.items():
        if len(group["sessions"]) < 2:
            continue
        review.append({"signal": kind, "id": digest[:12], "sessions": len(group["sessions"]),
                       "harnesses": len(group["sources"]), "conflict": len(group["polarity"]) > 1,
                       "evidence": sorted(group["locators"])[:2]})
    review.sort(key=lambda r: (-r["conflict"], -r["sessions"], r["id"]))
    return {"available": root.is_dir(), **counts, "recurring": len(review), "review_only": review[:5]}
