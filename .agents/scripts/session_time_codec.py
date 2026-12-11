# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Row codec for the session-time SQLite state store (GH#42593)."""

from __future__ import annotations

import hashlib
import json
import os
import time
from pathlib import Path

STALE_TEMP_AGE_S = 3600


def dumps(value):
    return json.dumps(value, separators=(",", ":"), sort_keys=True)


def digest(text):
    return hashlib.blake2b(text.encode("utf-8"), digest_size=8).digest()


DICT_FIELDS = ("sessions", "rows")


def split_entry(entry, prefix=""):
    """Split a source entry into scalar metadata and per-item rows keyed (path, key)."""
    meta, items = {}, {}
    for name, value in entry.items():
        if name in DICT_FIELDS and isinstance(value, dict):
            meta.setdefault("_dicts", []).append(name)
            items.update({(prefix + name, str(key)): dumps(row) for key, row in value.items()})
        elif name == "generations" and isinstance(value, dict):
            meta["generations"] = sorted(value)
            for generation, nested in value.items():
                items.update(split_generation(generation, nested, prefix))
        else:
            meta[name] = value
    return meta, items


def split_generation(generation, nested, prefix):
    base = f"{prefix}generations/{generation}/"
    meta, items = split_entry(nested, base)
    items[(base + "@meta", "")] = dumps(meta)
    return items


def join_entry(meta, items_by_field, prefix=""):
    entry = {key: value for key, value in meta.items() if key not in ("_dicts", "generations")}
    for name in meta.get("_dicts", []):
        entry[name] = items_by_field.get(prefix + name, {})
    generations = {}
    for generation in meta.get("generations", []):
        base = f"{prefix}generations/{generation}/"
        nested_meta = json.loads(items_by_field.get(base + "@meta", {}).get("", "{}"))
        generations[generation] = join_entry(nested_meta, items_by_field, base)
    if "generations" in meta:
        entry["generations"] = generations
    return entry


def cleanup_stale_temps(target):
    """Remove orphaned temp files left behind by interrupted legacy state writes."""
    prefix = f".{target.name}."
    cutoff = time.time() - STALE_TEMP_AGE_S
    try:
        entries = list(target.parent.iterdir())
    except OSError:
        return
    for candidate in entries:
        if not candidate.name.startswith(prefix) or candidate.is_symlink():
            continue
        try:
            if candidate.lstat().st_mtime < cutoff:
                candidate.unlink()
        except OSError:
            continue


def state_mtime(path):
    """Newest mtime of the SQLite store and its WAL, or None when absent."""
    db_path = state_db_path(path)
    times = []
    for candidate in (db_path, Path(f"{db_path}-wal")):
        try:
            times.append(candidate.stat().st_mtime)
        except OSError:
            continue
    return max(times) if times else None


def state_db_path(path):
    """SQLite store for a state path: `.db`/`.sqlite` as-is, else a sibling `.db`."""
    target = Path(path)
    if target.suffix in (".db", ".sqlite"):
        return target
    return target.with_suffix(".db")
