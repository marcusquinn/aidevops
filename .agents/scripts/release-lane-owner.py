#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Observe release executor identity without equating a fence with liveness."""

import functools
import hashlib
import importlib.util
import json
import os
import re
import socket
import subprocess
import sys
import uuid
from datetime import datetime, timezone
from pathlib import Path


@functools.lru_cache(maxsize=1)
def _trusted_resolver():
    """Load the sibling resolver explicitly: `python3 -I` omits the script dir."""
    spec = importlib.util.spec_from_file_location(
        "_aidevops_trusted_executable", Path(__file__).resolve().with_name("trusted_executable.py"))
    if spec is None or spec.loader is None:
        raise OSError("trusted executable resolver unavailable")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


@functools.lru_cache(maxsize=1)
def _trusted_ps():
    """Resolved once per process, so later PATH changes cannot redirect it."""
    return _trusted_resolver().require_trusted_executable("ps")


def _platform_uuid():
    """macOS IOPlatformUUID: stable across hostname and network-adapter changes."""
    ioreg = _trusted_resolver().trusted_executable("ioreg", "/usr/sbin:/usr/bin")
    if not ioreg:
        raise ValueError("platform identity unavailable")
    result = subprocess.run(  # nosec B603 -- root-controlled ioreg, fixed argv, no shell
        [ioreg, "-rd1", "-c", "IOPlatformExpertDevice"],
        capture_output=True, text=True, timeout=5, check=False, env={"LC_ALL": "C"},
    )
    match = re.search(r'"IOPlatformUUID"\s*=\s*"([0-9A-Fa-f-]{36})"', result.stdout)
    if result.returncode or not match:
        raise ValueError("platform identity unavailable")
    return match.group(1).lower()


def host_id():
    """Publish only a digest, never a host name or hardware address."""
    if sys.platform == "darwin":
        return hashlib.sha256(f"ioplatformuuid:{_platform_uuid()}:darwin".encode()).hexdigest()
    return legacy_host_id()


def known_host_ids():
    """Current digest plus, on macOS, the legacy digest for older reservations."""
    ids = {host_id()}
    if sys.platform == "darwin":
        try:
            ids.add(legacy_host_id())
        except (OSError, ValueError):
            pass
    return ids


def legacy_host_id():
    """Hostname + MAC digest (pre-GH#41775 on macOS, which drifts: accept-only there)."""
    node = uuid.getnode()
    # uuid's random fallback cannot establish stable cross-process identity.
    if (node >> 40) & 1:
        raise ValueError("stable host identity unavailable")
    namespace = "darwin"
    if sys.platform == "linux":
        # Host-network containers can share MAC/hostname but not PID visibility.
        boot = Path("/proc/sys/kernel/random/boot_id").read_text().strip()
        namespace = f"{boot}:{os.readlink('/proc/self/ns/pid')}"
    elif sys.platform != "darwin":
        raise ValueError("unsupported process identity platform")
    return hashlib.sha256(f"{socket.gethostname()}:{node}:{namespace}".encode()).hexdigest()


def process_start(pid):
    # Identity evidence must not be selected by a caller-controlled PATH:
    # only a root-controlled ps on PATH is accepted.
    result = subprocess.run(
        [_trusted_ps(), "-p", str(pid), "-o", "lstart="],
        capture_output=True, text=True, timeout=5, check=False,
        env={**os.environ, "LC_ALL": "C"},
    )
    if result.returncode or not result.stdout.strip():
        raise ValueError("process identity unavailable")
    return " ".join(result.stdout.split())


def capture(pid):
    if pid <= 1:
        raise ValueError("invalid executor pid")
    return {"host_id": host_id(), "pid": pid, "started_at": process_start(pid)}


def _valid_identity(identity, hosts):
    if not isinstance(identity, dict) or identity.get("host_id") not in hosts:
        return False
    pid = identity.get("pid")
    started = identity.get("started_at")
    return type(pid) is int and pid > 1 and isinstance(started, str) and bool(started)


def observe(executor):
    unknown = {"state": "unknown", "reason": "missing-or-foreign-identity"}
    hosts = known_host_ids()
    if not _valid_identity(executor, hosts):
        return unknown
    result = observe_local_process(executor["pid"], executor["started_at"])
    # GH#42820: the optional detached publisher outlives its launcher. Older
    # lanes have no publisher, and older readers ignore the field; either way
    # a launcher that is not dead is reported exactly as before.
    publisher = executor.get("publisher")
    if result["state"] != "dead" or publisher is None:
        return result
    if not _valid_identity(publisher, hosts):
        return unknown
    published = observe_local_process(publisher["pid"], publisher["started_at"])
    if published["state"] == "live":
        return {"state": "live", "reason": "detached-publisher-alive"}
    return result if published["state"] == "dead" else published


def observe_local_process(pid, started):
    """Only called after validating the host/PID-namespace identity."""
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return {"state": "dead", "reason": "process-absent"}
    except PermissionError:
        return {"state": "unknown", "reason": "process-permission"}
    if process_start(pid) != started:
        return {"state": "dead", "reason": "pid-reused"}
    return {"state": "live", "reason": "process-identity-matches"}


def lease_report(lane, caller, min_age):
    stamp = lane.get("lease_at", lane.get("updated_at"))
    renewed = datetime.strptime(stamp, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc)
    age = int((datetime.now(timezone.utc) - renewed).total_seconds())
    if age < min_age:
        return None
    return {"caller_host_id": caller, "lease_at": stamp, "lease_age_seconds": age}


def foreign_lease(lane):
    caller = host_id()
    owner = lane.get("executor", {}).get("host_id")
    valid = isinstance(owner, str) and len(owner) == 64 and set(owner) <= set("0123456789abcdef")
    # GH#41775: on macOS a lane may carry the legacy digest of this same host.
    if not valid or owner in known_host_ids():
        return None
    return lease_report(lane, caller, 7200)


def own_lease(lane):
    # GH#41597: the executor host proves staleness, never the caller's claim
    # alone. This reports identity and age only; the caller must still observe
    # the executor dead (the process check stays mockable).
    caller = host_id()
    owner = lane.get("executor", {}).get("host_id")
    if not isinstance(owner, str) or owner not in known_host_ids():
        return None
    return lease_report(lane, caller, 300)


def dispatch(args):
    stdin_handlers = {
        "foreign-lease": foreign_lease,
        "own-lease": own_lease,
        "observe": observe,
    }
    result = None
    if args[:1] == ["capture"]:
        result = capture(int(args[1]))
    elif len(args) == 1 and args[0] in stdin_handlers:
        result = stdin_handlers[args[0]](json.load(sys.stdin))
    elif args[:1] == ["same-host"] and len(args) == 2:
        result = {"same_host": args[1] in known_host_ids()}
    return result


def main():
    args = sys.argv[1:]
    try:
        result = dispatch(args)
    except (OSError, ValueError, TypeError, AttributeError, IndexError, subprocess.SubprocessError):
        result = {"state": "unknown", "reason": "observation-unavailable"} if args == ["observe"] else None
    if result is None:
        return 1
    print(json.dumps(result))
    return 0


if __name__ == "__main__":
    sys.exit(main())
