"""macOS native process census (lsof) for observation-era worktree retirement.

Every fail-closed branch raises ``ProcessCensusUnavailable`` with a fixed,
path-free stage/cause (GH#39953). The message stays
``proc-observation-unavailable``; ``cli_errors`` surfaces the observation as
``process_observation`` so an operator can tell which condition fired.
"""

from __future__ import annotations

import os
from pathlib import Path
import re
import subprocess  # nosec B404 # fixed native observation command, no shell

from .protected_proc import ProcessCensusUnavailable


LSOF_TIMEOUT_SECONDS = 30
# Fixed vocabulary: only the label leaves this module, never lsof's text, which
# can name mount points or other paths.
_STDERR_CLASSES = (
    ("warning-stat", (b"can't stat", b"cannot stat")),
    ("permission-denied", (b"permission denied", b"operation not permitted")),
    ("warning-other", (b"warning",)),
)


def _unavailable(stage: str, cause: str, pid: int = 0, **extra: int) -> ProcessCensusUnavailable:
    error = ProcessCensusUnavailable(pid, pid, stage, cause)
    error.observation.update(extra)
    return error


def _stderr_class(stderr: bytes) -> str:
    text = stderr.lower()
    return next((label for label, terms in _STDERR_CLASSES
                 if any(term in text for term in terms)), "other")


_STAT_WARNING = re.compile(rb"lsof: WARNING: can't stat\(\) \S+ file system (/.*)")
_STAT_NOTE = b"Output information may be incomplete."
_STAT_DEV = re.compile(rb'assuming "dev=([0-9a-fA-F]+)" from mount table')


def _only_unrelated_stat_warnings(path: Path, stderr: bytes) -> bool:
    """True when every stderr line is a stat warning for a mount unrelated to ``path``.

    A mount is unrelated when it is not an ancestor of the candidate and its
    ``dev=`` differs from the candidate's device. Anything else (other
    warnings, missing dev, unreadable candidate) stays fail-closed (GH#40813).
    """
    try:
        candidate_dev = os.stat(path).st_dev
    except OSError:
        return False
    mount = None
    warnings = 0
    for raw in stderr.splitlines():
        line = raw.strip()
        if not line:
            continue
        named = _STAT_WARNING.fullmatch(line)
        device = _STAT_DEV.fullmatch(line)
        if named:
            if mount is not None:
                return False  # previous warning lacked a dev= line
            mount = Path(os.fsdecode(named.group(1)))
            if mount == path or mount in path.parents:
                return False
        elif line == _STAT_NOTE and mount is not None:
            continue
        elif device and mount is not None:
            if int(device.group(1), 16) == candidate_dev:
                return False
            mount = None
            warnings += 1
        else:
            return False
    return mount is None and warnings > 0


def require_idle_macos(path: Path) -> None:
    """Inspect owned processes' cwd/open files using macOS's native lsof."""
    try:
        observed = subprocess.run(  # nosec B603 # fixed system binary and argv
            ["/usr/sbin/lsof", "-nP", "-a", "-u", str(os.geteuid()), "-F0pfn"],
            capture_output=True, check=False, timeout=LSOF_TIMEOUT_SECONDS,
        )
    except subprocess.TimeoutExpired as error:
        raise _unavailable("lsof-exec", "timeout") from error
    except (OSError, subprocess.SubprocessError) as error:
        raise _unavailable("lsof-exec", "oserror") from error
    if observed.returncode != 0:
        raise _unavailable("lsof-exit", "nonzero-exit", returncode=observed.returncode)
    if observed.stderr and not _only_unrelated_stat_warnings(path, observed.stderr):
        # Any other diagnostic may mean an incomplete census; keep failing closed.
        raise _unavailable("lsof-stderr", _stderr_class(observed.stderr))
    # NUL-delimited names preserve spaces and newlines. lsof adds a newline
    # between process/file records, not inside their fields.
    seen, cwd_seen = _scan_lsof(path, observed.stdout)
    # A successful but empty/partial census is not evidence of idleness.
    if os.getpid() not in seen:
        raise _unavailable("census", "self-missing", observed=len(seen))
    missing = seen - cwd_seen
    if missing:
        # pid names the first process to inspect (`ps -p PID`); no command text.
        raise _unavailable("cwd", "missing", min(missing), missing=len(missing))


def _scan_lsof(path: Path, output: bytes) -> tuple[set[int], set[int]]:
    """Return observed pids and pids with an absolute cwd; reject live references."""
    current_pid = None
    descriptor = b""
    seen: set[int] = set()
    cwd_seen: set[int] = set()
    for raw in output.split(b"\0"):
        field = raw.removeprefix(b"\n")
        kind, value = field[:1], field[1:]
        if kind == b"p":
            current_pid = _lsof_pid(value)
            seen.add(current_pid)
            descriptor = b""
        elif kind == b"f":
            descriptor = value
        elif kind == b"n":
            if current_pid is None:
                raise _unavailable("parse", "orphan-name")
            name = Path(os.fsdecode(value))
            if descriptor == b"cwd" and name.is_absolute():
                cwd_seen.add(current_pid)
            if name == path or path in name.parents:
                raise ValueError("live-process-reference")
    return seen, cwd_seen


def _lsof_pid(value: bytes) -> int:
    if not value.isdigit():
        raise _unavailable("parse", "bad-pid")
    return int(value)
