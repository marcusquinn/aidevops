#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Runner-local and optional shared-host source refusal cooldown store.

No network requests or GitHub writes. Multi-account runner hosts sharing one
egress IP can point ``AIDEVOPS_SOURCE_COOLDOWN_SHARED_DIR`` (or provision a
group-owned, non-world-writable ``/var/lib/aidevops/dispatch-source-cooldown``
directory with mode ``2770``) so accounts sharing the same ``runner_identity_key``
observe each other's active HTTP 429/403 source holds without weakening
per-runner, per-repo, or per-issue isolation.
"""
from __future__ import annotations

import fcntl
import hashlib
import json
import os
import re
import stat
import sys
import tempfile
import time
from pathlib import Path

DEFAULT_SHARED_DIR = Path("/var/lib/aidevops/dispatch-source-cooldown")
MAX_RECORD_BYTES = 16384
MAX_COOLDOWN_SECONDS = 604800


def validate_shared_dir(candidate: Path) -> Path | None:
    """Return candidate only when it is a real, non-world-writable directory."""
    try:
        st = os.lstat(candidate)
    except OSError:
        return None
    if stat.S_ISLNK(st.st_mode) or not stat.S_ISDIR(st.st_mode):
        return None
    if st.st_mode & stat.S_IWOTH:
        return None
    if not os.access(candidate, os.R_OK | os.X_OK):
        return None
    return candidate


def resolve_shared_dir() -> Path | None:
    """Resolve an explicitly configured or pre-provisioned shared host store."""
    raw = os.environ.get("AIDEVOPS_SOURCE_COOLDOWN_SHARED_DIR")
    if raw is not None:
        raw = raw.strip()
        if not raw:
            return None
        return validate_shared_dir(Path(raw))
    return validate_shared_dir(DEFAULT_SHARED_DIR)


def read_record(
    directory: Path, key: str, repo: str, issue: int, runner: str, now: int
) -> dict[str, object]:
    """Read and validate one cooldown JSON file without following symlinks."""
    path = directory / f"{key}.json"
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0)
    try:
        fd = os.open(path, flags)
    except OSError:
        return {}
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode) or st.st_size > MAX_RECORD_BYTES:
            return {}
        with os.fdopen(fd, "r", encoding="utf-8") as handle:
            fd = -1
            data = json.load(handle)
    except (OSError, ValueError, TypeError):
        return {}
    finally:
        if fd >= 0:
            os.close(fd)

    if not isinstance(data, dict):
        return {}
    until = data.get("until")
    observed = data.get("observed")
    if (
        data.get("schema") != 1
        or data.get("runner") != runner
        or data.get("repo") != repo
        or data.get("issue") != issue
        or type(until) is not int
        or type(observed) is not int
        or not observed <= now < until <= observed + MAX_COOLDOWN_SECONDS
    ):
        return {}
    return data


def write_record(
    directory: Path,
    key: str,
    repo: str,
    issue: int,
    runner: str,
    host: str,
    status: int,
    until: int,
    now: int,
    *,
    shared: bool,
) -> int:
    """Atomically write or extend one cooldown record under flock."""
    file_mode = 0o660 if shared else 0o600
    if not shared:
        directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    lock_path = directory / f"{key}.lock"
    path = directory / f"{key}.json"

    lock_flags = os.O_CREAT | os.O_RDWR | getattr(os, "O_NOFOLLOW", 0)
    lock_fd = os.open(lock_path, lock_flags, file_mode)
    with os.fdopen(lock_fd, "a+", encoding="utf-8") as lock:
        try:
            if os.fstat(lock.fileno()).st_uid == os.geteuid():
                os.fchmod(lock.fileno(), file_mode)
        except OSError:
            pass
        fcntl.flock(lock, fcntl.LOCK_EX)
        existing = read_record(directory, key, repo, issue, runner, now)
        existing_until = existing.get("until")
        if type(existing_until) is int and existing_until >= until:
            return existing_until

        clearing = {
            "schema": "aidevops-hold-clearing/v1",
            "hold_kind": "source_cooldown",
            "automated": True,
            "trigger": "time_expiry",
            "value": host,
            "recorded_at": now,
            "expires_at": until,
        }
        payload = {
            "schema": 1,
            "repo": repo,
            "issue": issue,
            "runner": runner,
            "host": host,
            "status": status,
            "observed": now,
            "until": until,
            "clearing_condition": clearing,
        }
        fd, temp_name = tempfile.mkstemp(prefix=f"{key}.", dir=directory)
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as output:
                json.dump(payload, output)
            os.chmod(temp_name, file_mode)
            os.replace(temp_name, path)
        finally:
            if os.path.exists(temp_name):
                os.unlink(temp_name)
        return until


def main(argv: list[str]) -> int:
    if len(argv) != 7:
        return 2
    action, repo, issue_raw, runner, host, status_raw, duration_raw = argv
    if (
        action not in ("record", "check")
        or not re.fullmatch(r"[\w.-]+/[\w.-]+", repo, re.ASCII)
        or not re.fullmatch(r"[1-9][0-9]*", issue_raw)
        or not runner
    ):
        return 2

    repo_lower = repo.lower()
    issue = int(issue_raw)
    if action == "record":
        host = host.lower().rstrip(".")
        if (
            len(host) > 253
            or not all(
                re.fullmatch(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?", part)
                for part in host.split(".")
            )
            or status_raw not in ("429", "403")
            or not re.fullmatch(r"[0-9]{1,6}", duration_raw)
            or not 1 <= int(duration_raw) <= MAX_COOLDOWN_SECONDS
        ):
            return 2
        if (
            os.environ.get("WORKER_ISSUE_NUMBER", issue_raw) != issue_raw
            or os.environ.get("WORKER_REPO_SLUG", repo) != repo
        ):
            return 2

    key = hashlib.sha256(f"{repo_lower}\n{issue_raw}\n{runner}".encode()).hexdigest()
    local_dir = Path.home() / ".aidevops" / "logs" / "dispatch-source-cooldown"
    shared_dir = resolve_shared_dir()
    now = int(time.time())

    try:
        if action == "check":
            best_until = 0
            for candidate_dir in (local_dir, shared_dir):
                if candidate_dir is None:
                    continue
                record = read_record(
                    candidate_dir, key, repo_lower, issue, runner, now
                )
                until = record.get("until")
                if type(until) is int and until > best_until:
                    best_until = until
            if not best_until:
                print("runner_source_cooldown state=absent")
                return 1
            print(f"runner_capability_unmet reason=source_cooldown until={best_until}")
            return 0

        target_until = now + int(duration_raw)
        recorded_until = write_record(
            local_dir,
            key,
            repo_lower,
            issue,
            runner,
            host,
            int(status_raw),
            target_until,
            now,
            shared=False,
        )
        if shared_dir is not None and os.access(shared_dir, os.W_OK):
            try:
                shared_until = write_record(
                    shared_dir,
                    key,
                    repo_lower,
                    issue,
                    runner,
                    host,
                    int(status_raw),
                    max(target_until, recorded_until),
                    now,
                    shared=True,
                )
                recorded_until = max(recorded_until, shared_until)
            except OSError:
                pass
        print(f"SOURCE_COOLDOWN_RECORDED until={recorded_until}")
        return 0
    except OSError:
        return 1 if action == "check" else 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
