#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Merge legacy isolated V2 OAuth pool into unified ~/.aidevops/oauth-pool.json (GH#42570)."""

from __future__ import annotations

import argparse
import os
import sys
import time
from typing import Any

_SETUP_DIR = os.path.dirname(os.path.abspath(__file__))
if _SETUP_DIR not in sys.path:
    sys.path.insert(0, _SETUP_DIR)

from _opencode_v2_service_env import (  # noqa: E402
    live_service_using_legacy_pool,
    load_regular_dict,
    write_json_atomic,
)

_LOCK_WAIT_SECONDS = 10.0
_LOCK_STALE_SECONDS = 60.0


def _account_key(acct: dict[str, Any]) -> str:
    email = str(acct.get("email") or "").strip().lower()
    org_id = str(acct.get("orgId") or "").strip()
    return f"{email}#{org_id}" if org_id else email


def _extract_provider_lists(data: dict[str, Any]) -> dict[str, list[dict[str, Any]]]:
    raw = data.get("providers") if isinstance(data.get("providers"), dict) else data
    out: dict[str, list[dict[str, Any]]] = {}
    for prov, entry in raw.items():
        accts = entry.get("accounts") if isinstance(entry, dict) else entry
        if isinstance(accts, list):
            out[prov] = [dict(a) for a in accts if isinstance(a, dict)]
    return out


def _int_expires(acct: dict[str, Any]) -> int:
    try:
        return int(acct.get("expires") or 0)
    except (TypeError, ValueError):
        return 0


def _should_replace(existing: dict[str, Any], candidate: dict[str, Any]) -> bool:
    if candidate.get("status") == "auth-error" or candidate.get("enabled") is False:
        return False
    return existing.get("status") == "auth-error" or _int_expires(candidate) > _int_expires(existing)


def _merge_provider_accounts(
    target: list[dict[str, Any]], incoming: list[dict[str, Any]]
) -> tuple[list[dict[str, Any]], int]:
    merged = [dict(a) for a in target]
    by_key = {k: idx for idx, a in enumerate(merged) if (k := _account_key(a))}
    changes = 0
    for acct in incoming:
        key = _account_key(acct)
        if not key:
            continue
        idx = by_key.get(key)
        if idx is None:
            by_key[key] = len(merged)
            merged.append(dict(acct))
            changes += 1
        elif _should_replace(merged[idx], acct):
            merged[idx] = dict(acct)
            changes += 1
    return merged, changes


def _clear_stale_lock(lock_dir: str) -> bool:
    try:
        if (time.time() - os.stat(lock_dir).st_mtime) > _LOCK_STALE_SECONDS:
            os.rmdir(lock_dir)
            return True
    except OSError:
        return False
    return False


def _acquire_lock(lock_dir: str) -> bool:
    deadline = time.monotonic() + _LOCK_WAIT_SECONDS
    while time.monotonic() < deadline:
        try:
            os.mkdir(lock_dir, 0o700)
            return True
        except FileExistsError:
            if not _clear_stale_lock(lock_dir):
                time.sleep(0.05)
        except OSError:
            return False
    return False


def _apply_merged(target_raw: dict[str, Any], merged_provs: dict[str, list[dict[str, Any]]]) -> dict[str, Any]:
    result = dict(target_raw)
    if not isinstance(target_raw.get("providers"), dict):
        result.update(merged_provs)
        return result
    provs = dict(target_raw["providers"])
    for prov, accts in merged_provs.items():
        entry = dict(provs[prov]) if isinstance(provs.get(prov), dict) else {}
        entry["accounts"] = accts
        provs[prov] = entry
    result["providers"] = provs
    return result


def _merge_and_archive(
    legacy_path: str,
    unified_path: str,
    legacy_data: dict[str, Any],
    keep_legacy: bool = False,
) -> int:
    unified_raw = load_regular_dict(unified_path) or {}
    unified_provs = _extract_provider_lists(unified_raw)
    total_changes = 0
    for prov, accts in _extract_provider_lists(legacy_data).items():
        merged, count = _merge_provider_accounts(unified_provs.get(prov, []), accts)
        unified_provs[prov] = merged
        total_changes += count
    if total_changes > 0 or not os.path.exists(unified_path):
        write_json_atomic(unified_path, _apply_merged(unified_raw, unified_provs))
    if not keep_legacy:
        archived = f"{legacy_path}.migrated"
        os.replace(legacy_path, archived)
        os.chmod(archived, 0o600)
    return total_changes


def migrate_legacy_pool(
    legacy_path: str,
    unified_path: str,
    *,
    keep_legacy: bool = False,
    service_json: str = "",
) -> int:
    """Merge legacy V2 pool into unified pool under .lock.d and archive when safe."""
    if not legacy_path or not unified_path or os.path.islink(unified_path):
        return 0
    if os.path.realpath(legacy_path) == os.path.realpath(unified_path):
        return 0
    legacy_data = load_regular_dict(legacy_path)
    if legacy_data is None:
        return 0
    live_pid = None if keep_legacy else live_service_using_legacy_pool(service_json, legacy_path)
    retain = keep_legacy or (live_pid is not None)
    os.makedirs(os.path.dirname(unified_path) or ".", mode=0o700, exist_ok=True)
    lock_dir = f"{unified_path}.lock.d"
    if not _acquire_lock(lock_dir):
        return 1
    try:
        changes = _merge_and_archive(legacy_path, unified_path, legacy_data, keep_legacy=retain)
        suffix = f" deferred_archive=1{f' service_pid={live_pid}' if live_pid is not None else ''}" if retain else ""
        print(f"migrated={changes}{suffix}")
        return 0
    finally:
        try:
            os.rmdir(lock_dir)
        except OSError:
            pass


def main(argv: list[str]) -> int:
    home = os.path.expanduser("~")
    parser = argparse.ArgumentParser(add_help=False)
    parser.add_argument("--keep-legacy", action="store_true")
    parser.add_argument("--service-json", default="")
    parser.add_argument("paths", nargs="*")
    args = parser.parse_args(argv[1:])
    legacy = args.paths[0] if len(args.paths) > 0 else os.path.join(home, ".aidevops", "runtimes", "opencode-v2", "auth", "oauth-pool.json")
    unified = args.paths[1] if len(args.paths) > 1 else os.path.join(home, ".aidevops", "oauth-pool.json")
    return migrate_legacy_pool(legacy, unified, keep_legacy=args.keep_legacy, service_json=args.service_json)


if __name__ == "__main__":
    sys.exit(main(sys.argv))
