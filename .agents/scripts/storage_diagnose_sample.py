# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Part of the read-only `aidevops cleanup diagnose` probe (GH#43103); see storage-diagnose.py."""

import time
from storage_diagnose_core import SPARSE_MIN_APPARENT, UNKNOWN, redact
from storage_diagnose_fs import fs_sample
from storage_diagnose_snap import snapshot_probe
from storage_diagnose_swap import deleted_open_probe, swap_probe
from storage_diagnose_walk import measure_store


def take_sample(ctx, stores, deadline):
    ctx["sample_deadline"] = deadline
    clock, seen = ctx["clock"], set()
    sample = {"fs_at": time.monotonic(), "fs": fs_sample(ctx["target"]), "stores": {}}
    for item in stores:
        if time.monotonic() >= deadline:
            sample["stores"][item["label"]] = {"state": UNKNOWN, "reason": "runtime-limit"}
            continue
        sample["stores"][item["label"]] = measure_store(item, ctx, seen)
    sample["fs_end"] = fs_sample(ctx["target"])
    sample["swap"] = swap_probe(ctx["family"], clock)
    sample["deleted_open"] = deleted_open_probe(ctx["family"], ctx["target_dev"], clock, ctx["max_entries"])
    sample["snapshots"] = snapshot_probe(ctx["family"], ctx["mount"], ctx["source"], ctx["fstype"], clock)
    return sample


def store_delta(first, second):
    """Signed allocation delta per second, or (None, reason) when incomparable."""
    if first is None or second is None:
        return None, "single-sample"
    for row in (first, second):
        if row.get("state") != "measured":
            return None, "incomparable-%s" % row.get("state", UNKNOWN)
    if first["devs"] != second["devs"]:
        return None, "incomparable-mount-changed"
    elapsed = second["measured_at"] - first["measured_at"]
    if elapsed <= 0:
        return None, "incomparable-elapsed"
    key = "allocated_bytes" if first["allocated_bytes"] is not None and second["allocated_bytes"] is not None \
        else "apparent_bytes"
    delta = second[key] - first[key]
    return {"basis": key, "delta_bytes": delta, "elapsed_seconds": round(elapsed, 3),
            "rate_bytes_per_second": round(delta / elapsed, 1)}, "measured"


def store_rows(stores, samples):
    rows = []
    first = samples[0]["stores"] if len(samples) > 1 else {}
    last = samples[-1]["stores"]
    for item in stores:
        cur = last.get(item["label"], {})
        row = size_fields(item, cur)
        row.update(worktree_fields(cur, first.get(item["label"], {})))
        delta, reason = store_delta(first.get(item["label"]), cur if first else None)
        row["growth"] = delta if delta else {"state": UNKNOWN, "reason": reason}
        rows.append(row)
    return rows


def size_fields(item, cur):
    row = {"label": item["label"], "category": item["category"], "protected": item["protected"] or False,
           "location": [redact(r) for r in item["roots"][:3]], "state": cur.get("state", UNKNOWN),
           "next": item["next"]}
    for key in ("reason", "apparent_bytes", "allocated_bytes", "entries_scanned", "partial_reasons",
                "notes", "same_filesystem", "database_bytes", "wal_journal_bytes"):
        if key in cur:
            row[key] = cur[key]
    alloc, apparent = cur.get("allocated_bytes"), cur.get("apparent_bytes") or 0
    if alloc is not None and apparent >= SPARSE_MIN_APPARENT and alloc < apparent / 2:
        row["allocation_below_apparent"] = "sparse-or-compressed"
    return row


def worktree_fields(cur, before):
    if "top_level" not in cur:
        return {}
    fields = {"worktree_births_24h": cur["top_level"]["recent_24h"],
              "birth_time_basis": cur["top_level"]["time_basis"]}
    prev = before.get("top_level")
    if prev:
        fields["worktrees_added_between_samples"] = len(set(cur["top_level"]["names"]) - set(prev["names"]))
    return fields


def fs_summary(ctx, samples):
    last = samples[-1]["fs_end"]
    result = {"mount": redact(ctx["mount"]), "fs_type": ctx["fstype"] or UNKNOWN}
    result.update({k: v for k, v in last.items()})
    total, free_inodes = last.get("inodes_total"), last.get("inodes_free")
    if total and free_inodes is not None:
        result["inodes_used_percent"] = round(100.0 * (total - free_inodes) / total, 1)
    if len(samples) < 2 or samples[0]["fs"].get("state") != "measured" or last.get("state") != "measured":
        result["rate"] = {"state": UNKNOWN, "reason": "single-sample" if len(samples) < 2 else "unmeasured"}
        return result
    # Both free-space readings are taken at the start of their sample.
    elapsed = samples[-1]["fs_at"] - samples[0]["fs_at"]
    if samples[-1]["fs"].get("state") != "measured":
        result["rate"] = {"state": UNKNOWN, "reason": "unmeasured"}
        return result
    lost = samples[0]["fs"]["free_bytes"] - samples[-1]["fs"]["free_bytes"]
    result["rate"] = {"state": "measured", "elapsed_seconds": round(elapsed, 3), "free_bytes_lost": lost,
                      "loss_bytes_per_second": round(lost / elapsed, 1) if elapsed > 0 else None}
    if total and samples[0]["fs"].get("inodes_free") is not None:
        result["rate"]["inodes_consumed"] = samples[0]["fs"]["inodes_free"] - samples[-1]["fs"]["inodes_free"]
    return result


def residual(fs_info, rows, samples):
    rate = fs_info.get("rate", {})
    if rate.get("state") != "measured":
        return {"state": UNKNOWN, "reason": rate.get("reason", UNKNOWN)}
    explained, excluded = 0, []
    for row in rows:
        growth = row.get("growth", {})
        if "delta_bytes" in growth and row.get("same_filesystem"):
            explained += growth["delta_bytes"]
        elif row["state"] not in ("absent", "overlaps-earlier-store") and row.get("same_filesystem", True):
            excluded.append(row["label"])
    first, last = samples[0]["deleted_open"], samples[-1]["deleted_open"]
    if first.get("state") == "measured" and last.get("state") == "measured":
        explained += last["allocated_bytes"] - first["allocated_bytes"]
    return {"state": "measured", "free_bytes_lost": rate["free_bytes_lost"], "explained_bytes": explained,
            "unexplained_bytes": rate["free_bytes_lost"] - explained, "incomparable_stores": excluded,
            "note": "not attributed: snapshots, other users, system stores, shared or compressed "
                    "blocks and unscanned paths may account for it"}
