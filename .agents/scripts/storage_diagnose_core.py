# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Part of the read-only `aidevops cleanup diagnose` probe (GH#43103); see storage-diagnose.py."""

import os
import platform
import re
import subprocess  # nosec B404 -- fixed read-only argv only, never a shell.
import time


SCHEMA = "aidevops-storage-diagnose/v1"
GIB = 1024 ** 3
SPARSE_MIN_APPARENT = GIB
MAX_PATHS = 8
LIMITS = {
    "interval": (0, 60),
    "probe_timeout": (1, 60),
    "max_runtime": (5, 600),
    "max_entries": (100, 2_000_000),
}
READ_ONLY_REFUSED = ("--apply", "--force", "--yes", "--delete", "--prune", "--thin")
UNKNOWN = "unknown"
HOME = os.path.expanduser("~")
USER = os.environ.get("USER") or os.environ.get("USERNAME") or ""


def redact(text):
    """Replace the home directory and user name in any reported string."""
    text = str(text)
    if HOME and HOME != "/":
        text = text.replace(HOME, "~")
    if len(USER) >= 3:
        text = re.sub(r"\b%s\b" % re.escape(USER), "<user>", text)
    return text[:240]


def platform_info():
    system = platform.system()
    release = platform.release().lower()
    wsl = system == "Linux" and ("microsoft" in release or "wsl" in release)
    family = "wsl" if wsl else {"Darwin": "macos", "Linux": "linux", "Windows": "windows"}.get(system, "")
    if not family:
        family = "bsd" if "bsd" in system.lower() else "other"
    return {"system": system, "family": family, "wsl": wsl}


def run_probe(argv, timeout):
    """Bounded read-only command. Returns (stdout or None, reason)."""
    if timeout <= 0:
        return None, "deadline"
    proc, reason = spawn_probe(argv, timeout)
    if proc is None:
        return None, reason
    if proc.returncode != 0:
        return None, failure_reason(proc)
    return proc.stdout, "ok"


def spawn_probe(argv, timeout):
    """(CompletedProcess or None, reason) for one bounded, shell-free command."""
    try:
        proc = subprocess.run(  # nosec B603 -- fixed argv list, no shell.
            argv, capture_output=True, text=True, timeout=timeout, check=False,
            stdin=subprocess.DEVNULL)
    except subprocess.TimeoutExpired:
        return None, "timeout"
    except OSError as exc:
        names = {FileNotFoundError: "not-installed", PermissionError: "permission-denied"}
        return None, names.get(type(exc), "error-%s" % (exc.errno or "os"))
    return proc, "ok"


def failure_reason(proc):
    err = (proc.stderr or "").lower()
    if any(word in err for word in ("permission", "not permitted", "root")):
        return "permission-denied"
    return "failed-rc-%d" % proc.returncode


class Clock:
    """Global runtime deadline shared by every probe."""

    def __init__(self, max_runtime, probe_timeout):
        self.start = time.monotonic()
        self.deadline = self.start + max_runtime
        self.probe_timeout = probe_timeout

    def remaining(self):
        return max(0.0, self.deadline - time.monotonic())

    def probe_budget(self, cap=None):
        limit = self.probe_timeout if cap is None else min(cap, self.probe_timeout)
        return min(limit, self.remaining())

def env_int(name):
    value = os.environ.get(name, "")
    return int(value) if value.isdigit() else None
