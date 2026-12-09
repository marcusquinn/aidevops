#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Observe one supported native REST request without GH_DEBUG or payload logs.

Return 125 with attempted=false for unsupported shapes; an executed native125
is distinguished by attempted=true. Never decide fallback from exit code alone.
Explicit pagination invokes this once per page.
Eligible GETs revalidate their last stdout with If-None-Match, and GitHub
confirms every replay with a 304 (gh_conditional_cache, GH#38566). No automatic
transport retry is performed.
"""

from __future__ import annotations

import hashlib
import json
import math
import os
import signal
import sqlite3
import subprocess
import sys
import tempfile
import time
from pathlib import Path

from gh_conditional_cache import open_entry as open_conditional_entry
from gh_native_response import (
    BOOL_FLAGS as BOOL_FLAGS,
    VALUE_FLAGS as VALUE_FLAGS,
    _request_options as _request_options,
    _request_resource as _request_resource,
    _response_metadata,
    _value_option as _value_option,
    included_headers,
    request_labels,
    request_shape,
)
from gh_transport_identity import resolve_owner_proof
from gh_transport_budget import Budget, Deferred, credential_identity, private_directory, quota_owner, scope_key


INTERRUPTED_SIGNAL = 0


def interrupted(signum, _frame):
    # Never unwind Popen.wait while it owns its non-reentrant waitpid lock.
    global INTERRUPTED_SIGNAL
    INTERRUPTED_SIGNAL = signum


def check_interrupted():
    if INTERRUPTED_SIGNAL:
        raise SystemExit(128 + INTERRUPTED_SIGNAL)


NATIVE_TIMEOUT_SECONDS = 90
ADMISSION_WAIT_CEILING_SECONDS = 10
# Admission must leave this much of a wall-clock call deadline for native
# transport and response handling (GH#42355).
TRANSPORT_RESERVE_SECONDS = 5
# The native child must stop early enough for execute()'s 2s TERM wait, reap,
# response metadata and budget finish before the wrapper's group TERM/KILL.
NATIVE_CLEANUP_RESERVE_SECONDS = 3


def _env_seconds(name: str, default: float = math.inf, floor: float = 0.0) -> float:
    """Seconds (or epoch seconds) above an exclusive floor from the environment, else default."""
    try:
        value = float(os.environ.get(name, ""))
    except ValueError:
        return default
    # NaN and values at or below the floor compare false, so they fall back to the default.
    return value if value > floor else default


def call_deadline() -> float:
    """Tightest explicit wall-clock deadline (epoch seconds), math.inf if none.

    The wrapper exports AIDEVOPS_GH_CALL_DEADLINE_EPOCH for the exact call it
    bounds; AIDEVOPS_GH_DEADLINE_EPOCH caps an aggregate operation.
    """
    return min(_env_seconds("AIDEVOPS_GH_CALL_DEADLINE_EPOCH"), _env_seconds("AIDEVOPS_GH_DEADLINE_EPOCH"))


def _native_timeout(deadline: float) -> float:
    return min(NATIVE_TIMEOUT_SECONDS, max(1.0, deadline - time.time() - NATIVE_CLEANUP_RESERVE_SECONDS))


def execute(executable: str, args: list[str], output, environment: dict[str, str],
            errors=None) -> int:
    check_interrupted()
    # An explicit call deadline ends the child here, where finally reaps it and
    # the caller still releases its reservation, instead of an outer rc=124 kill.
    limit = _native_timeout(call_deadline())
    child = subprocess.Popen([executable, *args], stdout=output, stderr=errors, env=environment)
    expires = time.monotonic() + limit
    try:
        while True:
            check_interrupted()
            remaining = expires - time.monotonic()
            if remaining <= 0:
                raise subprocess.TimeoutExpired(child.args, limit)
            try:
                return child.wait(timeout=min(0.2, remaining))
            except subprocess.TimeoutExpired:
                pass
    except subprocess.TimeoutExpired:
        print("[gh-transport] native REST request timed out", file=sys.stderr)
        return 124
    finally:
        if child.poll() is None:
            child.terminate()
            try:
                child.wait(timeout=2)
            except subprocess.TimeoutExpired:
                child.kill()
                try:
                    child.wait(timeout=2)
                except subprocess.TimeoutExpired:
                    # An uninterruptible child must not hold admission forever.
                    pass


class _AdmissionTimer:
    """Count only SQLite admission time; leave the budget decision untouched."""

    def __init__(self, budget: Budget):
        self.budget = budget
        self.sqlite_ms = 0.0

    def acquire(self, resource: str) -> str:
        started = time.monotonic()
        try:
            return self.budget.acquire(resource)
        finally:
            self.sqlite_ms += (time.monotonic() - started) * 1000


class _PhaseTimer:
    def __init__(self):
        self.enabled = os.environ.get("AIDEVOPS_GH_SHIM_TIMING") == "1"
        self.tick = time.monotonic() if self.enabled else 0.0

    def phase(self, name: str) -> None:
        if self.enabled:
            now = time.monotonic()
            print(f"[gh-shim-timing] phase={name} elapsed_ms={(now - self.tick) * 1000:.1f}",
                  file=sys.stderr)
            self.tick = now

    def admit(self, budget: Budget, resource: str, call_started: float = math.inf) -> str:
        if not self.enabled:
            return _acquire(budget, resource, call_started)
        timed = _AdmissionTimer(budget)
        started = time.monotonic()
        try:
            return _acquire(timed, resource, call_started)
        finally:
            total_ms = (time.monotonic() - started) * 1000
            print(f"[gh-shim-timing] phase=sqlite_admission elapsed_ms={timed.sqlite_ms:.1f} "
                  f"pacing_ms={max(0.0, total_ms - timed.sqlite_ms):.1f}", file=sys.stderr)


def _admission_ceiling(call_started: float = math.inf) -> float:
    """Wall-clock epoch after which admission defers instead of sleeping.

    Pacing fits inside the normal read timeout, measured from the shim's call
    start (AIDEVOPS_GH_CALL_STARTED_EPOCH, shared by a local-admission retry)
    so interpreter startup, credential identity, SQLite open and an earlier
    invocation all count. An explicit call deadline keeps the transport reserve.
    """
    # Zero is a real read timeout (no pacing allowance); only deadline epochs must be positive.
    timeout = _env_seconds("AIDEVOPS_GH_READ_TIMEOUT", 15, floor=-1.0)
    # The earliest known start wins; an unset or future anchor cannot extend the wait.
    anchor = min(_env_seconds("AIDEVOPS_GH_CALL_STARTED_EPOCH"), call_started, time.time())
    ceiling = anchor + min(ADMISSION_WAIT_CEILING_SECONDS, max(0, timeout - TRANSPORT_RESERVE_SECONDS))
    return min(ceiling, call_deadline() - TRANSPORT_RESERVE_SECONDS)


def _acquire(budget: Budget, resource: str, call_started: float = math.inf) -> str:
    # Admission waits are not failed HTTP attempts. Never sleep past the shared
    # call ceiling: defer cleanly (rc=75, attempted=false) before the wrapper's
    # wall-clock timeout would kill this process with rc=124 (GH#42355).
    if time.time() > call_deadline() - TRANSPORT_RESERVE_SECONDS:
        # Startup consumed the explicit deadline: never admit native work that
        # cannot finish, and take no reservation that would need releasing.
        raise Deferred("explicit call deadline leaves no transport time")
    deadline = time.monotonic() + (_admission_ceiling(call_started) - time.time())
    while True:
        try:
            return budget.acquire(resource)
        except Deferred as pause:
            # No retry_at (None) falls back to the 0.1s floor.
            wait = max(0.1, (pause.retry_at or 0) - time.time())
            if not pause.retryable or wait > deadline - time.monotonic():
                raise
            time.sleep(wait)


def _attribution_fingerprint(host: str, credential_value: str) -> str:
    # Same non-secret digest as gh-quota-attribution-lib.sh _ghqa_auth_fingerprint
    # (host, unit separator, credential), so log readers can key independent
    # quota series without seeing a secret. Admission keys keep their own digest.
    # Only called after run() rejected anonymous/empty identities.
    return hashlib.sha256(f"{host}\x1f{credential_value}".encode()).hexdigest()


def _exit_status(rc: int) -> int:
    return rc if rc >= 0 else 128 - rc


def _finish_budget(budget, claim: tuple[str, str], headers: dict[str, str], started: float,
                   free: bool = False) -> None:
    reservation, resource = claim
    if budget is None:
        return
    if reservation:
        try:
            budget.finish(reservation, resource, headers, started=started, free=free)
        except (OSError, ValueError, sqlite3.Error):
            print("[gh-transport] quota observation remains uncertain", file=sys.stderr)
    budget.close()


def _report_deferred(metadata: Path, exc: Deferred) -> int:
    metadata.write_text(json.dumps({"attempted": False, "deferred_by": "local_admission",
                                   "reason": str(exc), "retry_at": exc.retry_at}), encoding="utf-8")
    retry = f" retry_at={exc.retry_at:.3f}" if exc.retry_at else ""
    print(f"[gh-transport] deferred: {exc}{retry}", file=sys.stderr)
    return 75


def _report_state_failure(metadata: Path, exc: Exception, rc: int | None) -> int:
    # Metadata failure after execution is not permission to retry a
    # successful mutation. Keep the observed native status when available.
    sqlite_name = getattr(exc, "sqlite_errorname", "") or None
    failure = {"attempted": False, "deferred_by": "local_state", "reason": type(exc).__name__,
               "sqlite_error": sqlite_name}
    if rc is None:
        try:
            metadata.write_text(json.dumps(failure), encoding="utf-8")
        except OSError:
            pass
    detail = f"/{sqlite_name}" if sqlite_name else ""
    print(f"[gh-transport] safe REST transport state unavailable: {type(exc).__name__}{detail}",
          file=sys.stderr)
    return _exit_status(rc) if rc is not None else 75


def _state_directories() -> tuple[Path, Path]:
    directory = Path(os.environ.get(
        "AIDEVOPS_GH_TRANSPORT_STATE_DIR",
        str(Path.home() / ".aidevops/state/gh-transport"),
    ))
    temp_dir = Path(os.environ.get(
        "AIDEVOPS_TEMP_DIR", str(Path.home() / ".aidevops/.agent-workspace/tmp")
    ))
    return directory, temp_dir


def run(metadata: Path, executable: str, args: list[str]) -> int:
    phase_timer = _PhaseTimer()
    phase = phase_timer.phase
    shape = request_shape(args)
    if shape is None or sys.stdout.isatty():
        return 125
    host, resource, include, silent = shape
    directory, temp_dir = _state_directories()
    budget = None
    reservation = ""
    started = time.time()
    headers: dict[str, str] = {}
    rc = None
    status = 0
    try:
        metadata.write_text('{"attempted":false}', encoding="utf-8")
        private_directory(temp_dir)
        credential, authenticated, environment = credential_identity(executable, host)
        check_interrupted()
        phase("credential_identity")
        if not authenticated:
            # Do not mix anonymous-IP and authenticated-user allowances or
            # trust an identity which could change before native execution.
            return 125
        owner, attributed = quota_owner()
        if not attributed:
            # Digest-only login proof lets one user's PATs share recovery
            # without merging scopes across users or installations.
            private_directory(directory)
            resolve_owner_proof((executable, host), credential, environment, directory)
        budget = Budget(directory, scope_key(host, owner), credential, attributed=attributed)
        phase("sqlite_open")
        reservation = phase_timer.admit(budget, resource, started)
        phase("sqlite_admission_and_pacing")
        conditional = open_conditional_entry(directory, credential, args, shape)
        with tempfile.TemporaryFile(dir=temp_dir) as output, conditional.stderr_buffer(temp_dir) as errors:
            native_args = args if include else [*args, "--include"]
            native_args = [*native_args, *conditional.validator_args()]
            metadata.write_text('{"attempted":true}', encoding="utf-8")
            rc = execute(executable, native_args, output, environment, errors)
            # Sample time belongs to the response, not to the later log append.
            sampled_at = int(time.time())
            phase("native_gh")
            status, headers, body_offset = included_headers(output)
            rc = conditional.deliver(output, errors, (include, silent, status, body_offset), rc)
            observed = _response_metadata(status, headers, authenticated)
            observed["auth_fingerprint"] = _attribution_fingerprint(host, environment.get("GH_TOKEN", ""))
            observed["sampled_at"] = sampled_at
            observed.update(request_labels(args))
            metadata.write_text(json.dumps(observed), encoding="utf-8")
            phase("response_framing")
            return _exit_status(rc)
    except Deferred as exc:
        return _report_deferred(metadata, exc)
    except (OSError, ValueError, sqlite3.Error) as exc:
        return _report_state_failure(metadata, exc, rc)
    finally:
        _finish_budget(budget, (reservation, resource), headers, started, free=status == 304)
        phase("sqlite_finish")


if __name__ == "__main__":
    if len(sys.argv) < 4:
        raise SystemExit(2)
    for handled_signal in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(handled_signal, interrupted)
    exit_code = run(Path(sys.argv[1]), sys.argv[2], sys.argv[3:])
    check_interrupted()
    raise SystemExit(exit_code)
