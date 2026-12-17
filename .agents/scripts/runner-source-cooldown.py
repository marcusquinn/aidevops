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
from dataclasses import dataclass
from pathlib import Path

DEFAULT_SHARED_DIR = Path("/var/lib/aidevops/dispatch-source-cooldown")
MAX_RECORD_BYTES = 16384
MAX_COOLDOWN_SECONDS = 604800
HOST_LABEL_RE = re.compile(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?")
REPO_RE = re.compile(r"[\w.-]+/[\w.-]+", re.ASCII)
ISSUE_RE = re.compile(r"[1-9][0-9]*")
DURATION_RE = re.compile(r"[0-9]{1,6}")


@dataclass(frozen=True)
class CooldownTarget:
    """Normalized identity tuple for one runner/repo/issue cooldown slot."""

    repo: str
    issue: int
    runner: str
    key: str


@dataclass(frozen=True)
class CooldownWriteSpec:
    """Validated record metadata to persist under a cooldown slot."""

    host: str
    status: int
    until: int
    now: int


def is_exact_int(value: object) -> bool:
    """Return True for integers while rejecting booleans."""
    return isinstance(value, int) and not isinstance(value, bool)


def validate_shared_dir(candidate: Path) -> Path | None:
    """Return candidate only when it is a real, non-world-writable directory."""
    try:
        st = os.lstat(candidate)
    except OSError:
        return None
    is_real_dir = stat.S_ISDIR(st.st_mode) and not stat.S_ISLNK(st.st_mode)
    is_safe_mode = not (st.st_mode & stat.S_IWOTH)
    is_readable = os.access(candidate, os.R_OK | os.X_OK)
    return candidate if (is_real_dir and is_safe_mode and is_readable) else None


def resolve_shared_dir() -> Path | None:
    """Resolve an explicitly configured or pre-provisioned shared host store."""
    raw = os.environ.get("AIDEVOPS_SOURCE_COOLDOWN_SHARED_DIR")
    if raw is None:
        return validate_shared_dir(DEFAULT_SHARED_DIR)
    trimmed = raw.strip()
    return validate_shared_dir(Path(trimmed)) if trimmed else None


def load_json_nofollow(path: Path) -> dict[str, object] | None:
    """Load one bounded regular JSON object without following symlinks."""
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0)
    try:
        fd = os.open(path, flags)
    except OSError:
        return None
    data: object = None
    try:
        st = os.fstat(fd)
        if stat.S_ISREG(st.st_mode) and st.st_size <= MAX_RECORD_BYTES:
            with os.fdopen(fd, "r", encoding="utf-8") as handle:
                fd = -1
                data = json.load(handle)
    except (OSError, ValueError, TypeError):
        data = None
    finally:
        if fd >= 0:
            os.close(fd)
    return data if isinstance(data, dict) else None


def is_valid_record(
    data: dict[str, object], target: CooldownTarget, now: int
) -> bool:
    """Verify schema, identity tuple, and active timestamp window."""
    expected = (1, target.runner, target.repo, target.issue)
    actual = (
        data.get("schema"),
        data.get("runner"),
        data.get("repo"),
        data.get("issue"),
    )
    if actual != expected:
        return False
    until = data.get("until")
    observed = data.get("observed")
    if not (is_exact_int(until) and is_exact_int(observed)):
        return False
    return observed <= now < until <= observed + MAX_COOLDOWN_SECONDS


def read_record(
    directory: Path, target: CooldownTarget, now: int
) -> dict[str, object]:
    """Read and validate one cooldown JSON file from directory."""
    data = load_json_nofollow(directory / f"{target.key}.json")
    return data if (data is not None and is_valid_record(data, target, now)) else {}


def build_payload(
    target: CooldownTarget, spec: CooldownWriteSpec
) -> dict[str, object]:
    """Construct the schema v1 cooldown record payload."""
    return {
        "schema": 1,
        "repo": target.repo,
        "issue": target.issue,
        "runner": target.runner,
        "host": spec.host,
        "status": spec.status,
        "observed": spec.now,
        "until": spec.until,
        "clearing_condition": {
            "schema": "aidevops-hold-clearing/v1",
            "hold_kind": "source_cooldown",
            "automated": True,
            "trigger": "time_expiry",
            "value": spec.host,
            "recorded_at": spec.now,
            "expires_at": spec.until,
        },
    }


def write_json_atomic(
    directory: Path, key: str, payload: dict[str, object], file_mode: int
) -> None:
    """Atomically write payload into directory/key.json with file_mode."""
    path = directory / f"{key}.json"
    fd, temp_name = tempfile.mkstemp(prefix=f"{key}.", dir=directory)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as output:
            json.dump(payload, output)
        os.chmod(temp_name, file_mode)
        os.replace(temp_name, path)
    finally:
        if os.path.exists(temp_name):
            os.unlink(temp_name)


def ensure_lock_mode(lock_fd: int, file_mode: int) -> None:
    """Align lockfile permissions when owned by the current effective UID."""
    try:
        if os.fstat(lock_fd).st_uid == os.geteuid():
            os.fchmod(lock_fd, file_mode)
    except OSError:
        pass


def write_record(
    directory: Path, target: CooldownTarget, spec: CooldownWriteSpec, shared: bool
) -> int:
    """Atomically write or extend one cooldown record under flock."""
    file_mode = 0o660 if shared else 0o600
    if not shared:
        directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    lock_path = directory / f"{target.key}.lock"
    lock_flags = os.O_CREAT | os.O_RDWR | getattr(os, "O_NOFOLLOW", 0)
    lock_fd = os.open(lock_path, lock_flags, file_mode)
    with os.fdopen(lock_fd, "a+", encoding="utf-8") as lock:
        ensure_lock_mode(lock.fileno(), file_mode)
        fcntl.flock(lock, fcntl.LOCK_EX)
        existing = read_record(directory, target, spec.now)
        existing_until = existing.get("until")
        if is_exact_int(existing_until) and existing_until >= spec.until:
            return existing_until
        write_json_atomic(
            directory, target.key, build_payload(target, spec), file_mode
        )
        return spec.until


def is_valid_host(host: str) -> bool:
    """Validate an ASCII DNS hostname."""
    if not host or len(host) > 253:
        return False
    return all(HOST_LABEL_RE.fullmatch(part) for part in host.split("."))


def is_valid_duration(raw: str) -> bool:
    """Validate a cooldown duration string in seconds."""
    if not DURATION_RE.fullmatch(raw):
        return False
    return 1 <= int(raw) <= MAX_COOLDOWN_SECONDS


def is_valid_base_args(
    action: str, repo: str, issue_raw: str, runner: str
) -> bool:
    """Validate common action, repo, issue, and runner arguments."""
    if action not in ("record", "check") or not runner:
        return False
    return bool(REPO_RE.fullmatch(repo) and ISSUE_RE.fullmatch(issue_raw))


def is_valid_record_args(
    repo: str, issue_raw: str, host: str, status_raw: str
) -> bool:
    """Validate host, HTTP status, and worker scope environment for record."""
    env_ok = (
        os.environ.get("WORKER_ISSUE_NUMBER", issue_raw) == issue_raw
        and os.environ.get("WORKER_REPO_SLUG", repo) == repo
    )
    return env_ok and is_valid_host(host) and status_raw in ("429", "403")


def run_check(target: CooldownTarget, dirs: list[Path], now: int) -> int:
    """Check local and optional shared directories for an active cooldown."""
    best_until = 0
    for directory in dirs:
        record = read_record(directory, target, now)
        until = record.get("until")
        if is_exact_int(until) and until > best_until:
            best_until = until
    if not best_until:
        print("runner_source_cooldown state=absent")
        return 1
    print(f"runner_capability_unmet reason=source_cooldown until={best_until}")
    return 0


def run_record(
    target: CooldownTarget,
    spec: CooldownWriteSpec,
    local_dir: Path,
    shared_dir: Path | None,
) -> int:
    """Record a cooldown locally and mirror it to an eligible shared directory."""
    recorded_until = write_record(local_dir, target, spec, shared=False)
    if shared_dir is not None and os.access(shared_dir, os.W_OK):
        mirror_spec = CooldownWriteSpec(
            host=spec.host,
            status=spec.status,
            until=max(spec.until, recorded_until),
            now=spec.now,
        )
        try:
            shared_until = write_record(shared_dir, target, mirror_spec, shared=True)
            recorded_until = max(recorded_until, shared_until)
        except OSError:
            pass
    print(f"SOURCE_COOLDOWN_RECORDED until={recorded_until}")
    return 0


def dispatch_action(argv: list[str]) -> int:
    """Execute validated check or record action."""
    action, repo, issue_raw, runner, host_raw, status_raw, duration_raw = argv
    repo_lower = repo.lower()
    key = hashlib.sha256(f"{repo_lower}\n{issue_raw}\n{runner}".encode()).hexdigest()
    target = CooldownTarget(
        repo=repo_lower, issue=int(issue_raw), runner=runner, key=key
    )
    local_dir = Path.home() / ".aidevops" / "logs" / "dispatch-source-cooldown"
    shared_dir = resolve_shared_dir()
    now = int(time.time())

    if action == "check":
        dirs = [local_dir, shared_dir] if shared_dir is not None else [local_dir]
        return run_check(target, dirs, now)

    host = host_raw.lower().rstrip(".")
    valid_record = is_valid_record_args(
        repo, issue_raw, host, status_raw
    ) and is_valid_duration(duration_raw)
    if not valid_record:
        return 2
    spec = CooldownWriteSpec(
        host=host, status=int(status_raw), until=now + int(duration_raw), now=now
    )
    return run_record(target, spec, local_dir, shared_dir)


def main(argv: list[str]) -> int:
    """CLI entry point invoked by runner-source-cooldown-helper.sh."""
    if len(argv) != 7 or not is_valid_base_args(argv[0], argv[1], argv[2], argv[3]):
        return 2
    try:
        return dispatch_action(argv)
    except OSError:
        return 1 if argv[0] == "check" else 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
