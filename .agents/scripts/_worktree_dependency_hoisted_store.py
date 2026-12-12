# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Bounded installed-metadata and controller-store queries for hoisted cloning."""

from contextlib import closing, suppress
import errno
import json
import os
from pathlib import Path
import re
import select
import signal
import subprocess  # nosec B404 -- fixed read-only pnpm store query, no shell.
import time

from _worktree_dependency_identity import Rejected, regular_bytes

QUERY_LIMIT = 8192


def _unique_fields(pairs):
    fields = dict(pairs)
    if len(fields) != len(pairs):
        raise ValueError("duplicate metadata key")
    return fields


def _yaml_fields(text):
    """Only accept pnpm's simple top-level keys and single-line store scalar."""
    key = None
    for line in text.splitlines():
        if re.fullmatch(r"\s*(?:#.*)?", line):
            continue
        if line[0].isspace():
            if key == "storeDir":
                raise ValueError("ambiguous store continuation")
            continue
        field = re.fullmatch(r"([a-zA-Z][a-zA-Z0-9_-]*):(.*)", line)
        if not field:
            raise ValueError("unsupported metadata key")
        key, raw = field.groups()
        yield key, raw.strip()


def _yaml_store(text):
    value = _unique_fields(list(_yaml_fields(text))).get("storeDir", "")
    if value.startswith('"'):
        return json.loads(value)
    if value.startswith("'") and value.endswith("'"):
        return value[1:-1].replace("''", "'")
    if any(char in value for char in "#{}[]&*!|>\"'"):
        raise ValueError("unsupported scalar")
    return value


def installed_store(modules):
    """Read a bounded trusted scalar, never use installed metadata as argv authority."""
    try:
        text = regular_bytes(modules / ".modules.yaml", limit=1024 * 1024).decode("utf-8")
        # pnpm 10 can serialize the entire .modules.yaml document as JSON.
        if text.lstrip().startswith("{"):
            value = json.loads(text, object_pairs_hook=_unique_fields).get("storeDir")
        else:
            value = _yaml_store(text)
        if (not isinstance(value, str) or not value.startswith("/")
                or any(ord(char) < 32 for char in value)):
            raise ValueError("invalid store")
        return Path(os.path.normpath(value))
    except (ValueError, OSError, Rejected, RecursionError):
        raise Rejected("hoisted-store-metadata-invalid") from None


def _wait_query_exit(pid, deadline):
    """Observe exit without reaping: the leader pins our group ID until cleanup."""
    if hasattr(select, "kqueue"):  # macOS system Python lacks os.waitid.
        event = select.kevent(pid, filter=select.KQ_FILTER_PROC, flags=select.KQ_EV_ADD | select.KQ_EV_ONESHOT,
                              fflags=select.KQ_NOTE_EXIT)
        with closing(select.kqueue()) as queue:
            events = queue.control([event], 1, max(0, deadline - time.monotonic()))
        if not events or not events[0].fflags & select.KQ_NOTE_EXIT:
            raise TimeoutError("store query exit not observed")
        # Registration after an already exited child reports ESRCH on Darwin.
        if events[0].flags & select.KQ_EV_ERROR and events[0].data != errno.ESRCH:
            raise OSError("store query exit registration failed")
        return
    while os.waitid(os.P_PID, pid, os.WEXITED | os.WNOHANG | os.WNOWAIT) is None:
        if time.monotonic() >= deadline:
            raise TimeoutError("store query exit timeout")
        time.sleep(0.01)


def _query_output(proc):
    """Share one timeout across pipe reads and exit, even for a noisy wrapper."""
    deadline = time.monotonic() + 10
    output = bytearray()
    while len(output) <= QUERY_LIMIT:
        if not select.select([proc.stdout], [], [], max(0, deadline - time.monotonic()))[0]:
            raise TimeoutError("store query timeout")
        chunk = os.read(proc.stdout.fileno(), QUERY_LIMIT + 1 - len(output))
        if not chunk:
            _wait_query_exit(proc.pid, deadline)
            return output.decode("utf-8").rstrip("\r\n")
        output.extend(chunk)
    raise ValueError("oversized store query")


def controller_store(pnpm, directory):
    """Resolve configuration independently of the installed tree; never log output."""
    try:
        with subprocess.Popen(  # nosec B603 -- resolved pnpm and fixed read-only argv.
                [pnpm, "store", "path", "--silent"], cwd=directory, start_new_session=True,
                stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL) as proc:
            try:
                value = _query_output(proc)
            finally:
                # A wrapper can exit with children still running and stdio closed.
                # Clean up only this private group, before Popen.__exit__ reaps it.
                # Darwin returns EPERM when only the zombie leader remains.
                with suppress(ProcessLookupError, PermissionError):
                    os.killpg(proc.pid, signal.SIGKILL)
        if proc.returncode != 0 or not value.startswith("/") or any(ord(char) < 32 for char in value):
            raise ValueError("invalid store query")
        return Path(os.path.normpath(value))
    except (ValueError, OSError, subprocess.SubprocessError):
        raise Rejected("hoisted-store-query-failed") from None
