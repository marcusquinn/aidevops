#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Merge legacy isolated V2 OAuth pool into unified ~/.aidevops/oauth-pool.json (GH#42570)."""

from __future__ import annotations

import json
import os
import re
import subprocess
import sys
import tempfile
import time
from typing import Any

_LOCK_WAIT_SECONDS = 10.0
_LOCK_STALE_SECONDS = 60.0


def _load_regular_dict(path: str) -> dict[str, Any] | None:
    if not path or os.path.islink(path) or not os.path.isfile(path):
        return None
    try:
        with open(path, "r", encoding="utf-8") as handle:
            data = json.load(handle)
    except (OSError, ValueError):
        return None
    return data if isinstance(data, dict) else None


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


def _write_json_atomic(path: str, payload: dict[str, Any]) -> None:
    parent = os.path.dirname(path) or "."
    os.makedirs(parent, mode=0o700, exist_ok=True)
    fd, tmp_path = tempfile.mkstemp(prefix=".oauth-pool-migrate.", dir=parent)
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as out:
            json.dump(payload, out, indent=2)
            out.write("\n")
        os.replace(tmp_path, path)
    except OSError:
        if os.path.exists(tmp_path):
            os.unlink(tmp_path)
        raise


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


def _pid_is_live(pid: int) -> bool:
    if pid <= 1:
        return False
    try:
        os.kill(pid, 0)
        return True
    except PermissionError:
        return True
    except OSError:
        return False


def _read_process_pool_env(pid: int) -> str | None:
    """Return AIDEVOPS_OAUTH_POOL_FILE for pid if readable, empty if unset, None if unreadable."""
    proc_env = f"/proc/{pid}/environ"
    if os.path.isfile(proc_env):
        try:
            with open(proc_env, "rb") as handle:
                for entry in handle.read().split(b"\0"):
                    if entry.startswith(b"AIDEVOPS_OAUTH_POOL_FILE="):
                        return entry.split(b"=", 1)[1].decode("utf-8", errors="replace")
            return ""
        except OSError:
            return None
    try:
        result = subprocess.run(
            ["ps", "eww", "-p", str(pid), "-o", "command="],
            capture_output=True,
            text=True,
            timeout=5,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    if result.returncode != 0 or not result.stdout.strip():
        return None
    if not re.search(r"(?:^|\s)(?:HOME|PATH|USER)=", result.stdout):
        # macOS SIP or process restrictions hid the environment; treat as unreadable.
        return None
    match = re.search(r"(?:^|\s)AIDEVOPS_OAUTH_POOL_FILE=(\S+)", result.stdout)
    return match.group(1) if match else ""


def _live_service_using_legacy_pool(service_json: str, legacy_path: str) -> int | None:
    """Return live V2 service PID if it may still read legacy_path, else None."""
    if not service_json:
        return None
    info = _load_regular_dict(service_json)
    if not info:
        return None
    raw_pid = info.get("pid")
    if isinstance(raw_pid, bool) or not isinstance(raw_pid, int):
        return None
    if not _pid_is_live(raw_pid):
        return None
    pool_env = _read_process_pool_env(raw_pid)
    if pool_env is None:
        # Fail safe: service is live and env is unreadable, keep legacy until restart.
        return raw_pid
    if not pool_env:
        return None
    if os.path.realpath(pool_env) == os.path.realpath(legacy_path):
        return raw_pid
    return None


def _merge_and_archive(
    legacy_path: str,
    unified_path: str,
    legacy_data: dict[str, Any],
    keep_legacy: bool = False,
) -> int:
    unified_raw = _load_regular_dict(unified_path) or {}
    unified_provs = _extract_provider_lists(unified_raw)
    total_changes = 0
    for prov, accts in _extract_provider_lists(legacy_data).items():
        merged, count = _merge_provider_accounts(unified_provs.get(prov, []), accts)
        unified_provs[prov] = merged
        total_changes += count
    if total_changes > 0 or not os.path.exists(unified_path):
        _write_json_atomic(unified_path, _apply_merged(unified_raw, unified_provs))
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
    legacy_data = _load_regular_dict(legacy_path)
    if legacy_data is None:
        return 0
    live_pid = _live_service_using_legacy_pool(service_json, legacy_path) if not keep_legacy else None
    retain = keep_legacy or (live_pid is not None)
    os.makedirs(os.path.dirname(unified_path) or ".", mode=0o700, exist_ok=True)
    lock_dir = f"{unified_path}.lock.d"
    if not _acquire_lock(lock_dir):
        return 1
    try:
        changes = _merge_and_archive(legacy_path, unified_path, legacy_data, keep_legacy=retain)
        if retain:
            pid_note = f" service_pid={live_pid}" if live_pid is not None else ""
            print(f"migrated={changes} deferred_archive=1{pid_note}")
        else:
            print(f"migrated={changes}")
        return 0
    finally:
        try:
            os.rmdir(lock_dir)
        except OSError:
            pass


def main(argv: list[str]) -> int:
    home = os.path.expanduser("~")
    positionals: list[str] = []
    keep_legacy = False
    service_json = ""
    idx = 1
    while idx < len(argv):
        arg = argv[idx]
        if arg == "--keep-legacy":
            keep_legacy = True
        elif arg == "--service-json" and idx + 1 < len(argv):
            service_json = argv[idx + 1]
            idx += 1
        elif arg.startswith("--service-json="):
            service_json = arg.split("=", 1)[1]
        else:
            positionals.append(arg)
        idx += 1
    legacy = positionals[0] if len(positionals) > 0 else os.path.join(home, ".aidevops", "runtimes", "opencode-v2", "auth", "oauth-pool.json")
    unified = positionals[1] if len(positionals) > 1 else os.path.join(home, ".aidevops", "oauth-pool.json")
    return migrate_legacy_pool(legacy, unified, keep_legacy=keep_legacy, service_json=service_json)


if __name__ == "__main__":
    sys.exit(main(sys.argv))
