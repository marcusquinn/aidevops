"""Sanitize archive-helper failures without exposing command arguments or paths."""

from __future__ import annotations

from pathlib import Path
import re
import subprocess  # nosec B404 # classify exceptions, never execute error argv

from .filesystem import FilesystemValidationError, filesystem_error_details
from .interrupted_removal import UnresumableHalfState
from .refusal import failure_category


def failure_details(error: Exception) -> dict:
    """Report stable diagnostics, never raw argv, stdout or stderr."""
    if isinstance(error, UnresumableHalfState):
        # A structural half-removal is terminal, never a retryable guard refusal.
        details: dict = {"reason": error.code, "classification": "terminal"}
    elif isinstance(error, FilesystemValidationError):
        details = filesystem_error_details(error)
    else:
        details = {"reason": type(error).__name__}
    if isinstance(error, ValueError) and re.fullmatch(r"[a-z][a-z0-9:_-]{0,159}", str(error)):
        details["reason"] = str(error)
    if isinstance(error, OSError) and error.errno is not None:
        details["errno"] = error.errno
    category = failure_category(error)
    if category:
        details["category"] = category
    if isinstance(error, (subprocess.CalledProcessError, subprocess.TimeoutExpired)):
        details.update(command_failure(error))
    return details


_ARCHIVE_CODE = re.compile(
    r"(?m)^ValueError: ((?:merge|git_admin):[a-z_]{1,64}|archive-local:[a-z_-]{1,64})"
    r"(?:[:;][^\n]*)?$",
)


def archive_failure_code(stderr_text: str) -> str | None:
    """Namespaced validation code from helper stderr; never free text (GH#38056)."""
    match = _ARCHIVE_CODE.search(stderr_text)
    return match[1] if match else None


_SNAPSHOT_HELPER = "worktree_archive_snapshot.py"
# The snapshot helper prints "archive-snapshot: git_admin:<class>[:<entry>]".
# Only the class is reported: the entry and every other stderr byte may name
# private paths, so this pattern cannot match free text (GH#41931).
_SNAPSHOT_CODE = re.compile(
    r"(?m)^archive-snapshot: (git_admin:[a-z_]{1,64})(?::[^\n]*)?$",
)
# A tree refused by name for Git state a dead worker left behind is a hold with a
# reported cause, not an unclassified failure retried forever (GH#41931). The
# archive producer's `git_admin:<class>` codes and the lifecycle recovery's own
# lock refusal are named; anything else keeps the existing failure outcome.
_ABANDONED_STATE_PREFIX = "git_admin:"
_ABANDONED_STATE_CODES = frozenset({
    "git-worktree-locked",
    "git_admin_unknown_entry",
})


def abandoned_state(details: dict) -> bool:
    """True for a named abandoned-tree refusal that must be reported as a hold."""
    reason = details.get("reason")
    if not isinstance(reason, str) or details.get("archive_failure", False):
        return False
    return (reason.startswith(_ABANDONED_STATE_PREFIX)
            or reason in _ABANDONED_STATE_CODES)


_PAYLOAD_LIMIT_LINES = {
    "archive-snapshot: untracked payload exceeds configured limit": "untracked-payload-limit",
    "archive-snapshot: untracked payload exceeds configured limit:missing-gitignore":
        "untracked-payload-limit:missing-gitignore",
}


def failure_result(generation: str, details: dict) -> dict:
    """Candidate result row for a failure; `_counter` names the pass tally.

    Named abandoned-tree refusals and deterministic preservation limits wait
    on the hold schedule. Generic dirty-state errors remain failures.
    """
    snapshot_limit = (details.get("operation") == "archive-snapshot"
                      and details.get("reason") in _PAYLOAD_LIMIT_LINES.values())
    if abandoned_state(details) or snapshot_limit:
        return {"generation_id": generation, "status": "held",
                "_counter": "held", **details}
    return {"generation_id": generation, "status": "unavailable",
            "_counter": "failed", **details}


def snapshot_failure_code(stderr_text: str) -> str | None:
    """Namespaced Git-administration class from snapshot stderr; never a path."""
    match = _SNAPSHOT_CODE.search(stderr_text)
    return match[1] if match else None


_GIT_SUBCOMMANDS = frozenset({
    "worktree", "branch", "update-ref", "symbolic-ref", "rev-parse", "status", "fetch",
    "for-each-ref", "merge-base", "rev-list", "config", "checkout", "reset", "clean",
    "gc", "prune", "remote", "show-ref", "cat-file", "ls-files", "diff", "log",
})


def _git_subcommand(command: "list | tuple") -> str | None:
    """Allowlisted `git <sub> [worktree-sub]` name from argv, skipping -C/-c options."""
    if not command or not isinstance(command[0], str) or Path(command[0]).name != "git":
        return None
    args = [str(a) for a in command[1:]]
    index = 0
    while index < len(args) and args[index].startswith("-"):
        index += 2 if args[index] in {"-C", "-c", "--git-dir", "--work-tree"} else 1
    if index >= len(args) or args[index] not in _GIT_SUBCOMMANDS:
        return None
    name = args[index]
    if name == "worktree" and index + 1 < len(args) and re.fullmatch(
            r"add|move|remove|prune|repair|list|lock|unlock", args[index + 1]):
        name += " " + args[index + 1]
    return name


def _is_snapshot_command(command: "list | tuple") -> bool:
    return any(isinstance(part, str) and Path(part).name == _SNAPSHOT_HELPER
               for part in command[:6])


# The snapshot helper prints `archive-snapshot: git_admin:unknown_entry:<name>`;
# only a short, path-free entry name is reported (GH#41924).
_UNKNOWN_ENTRY = re.compile(
    r"(?m)^archive-snapshot: git_admin:unknown_entry:([A-Za-z0-9._-]{1,80})\s*$")


def _snapshot_unknown_entry(stderr_text: str) -> str | None:
    match = _UNKNOWN_ENTRY.search(stderr_text)
    return match[1] if match else None


_ARCHIVE_HELPER_SUBCOMMANDS = frozenset({
    "archive", "verify-local", "verify-local-recorded", "source-matches",
})


def _command_shape(command: "list | tuple") -> "tuple[str, str, str] | None":
    """(operation, display command, code kind) for a recognised helper, else None."""
    git_sub = _git_subcommand(command)
    if git_sub:
        # GH#38997: name the failing Git subcommand; never its arguments or paths.
        return git_sub, "git " + git_sub, "git"
    if _is_snapshot_command(command):
        # GH#41931: an abandoned tree's named refusal, not a bare
        # CalledProcessError. Lock states are reported by class only.
        return "archive-snapshot", "worktree_archive_snapshot.py", "snapshot"
    if (len(command) >= 3 and isinstance(command[1], str)
            and Path(command[1]).name == "worktree-archive-helper.sh"
            and command[2] in _ARCHIVE_HELPER_SUBCOMMANDS):
        return command[2], "worktree-archive-helper.sh " + command[2], "archive"
    return None


def _failure_code(text: str, kind: str) -> str | None:
    """Namespaced code from stderr for the snapshot or archive helper kind."""
    if kind == "snapshot":
        return archive_failure_code(text) or snapshot_failure_code(text)
    if kind == "archive":
        return archive_failure_code(text)
    return None


def command_failure(
    error: "subprocess.CalledProcessError | subprocess.TimeoutExpired",
) -> dict:
    """Convert a subprocess failure into bounded, non-sensitive details."""
    details: dict = {"operation": "subprocess"}
    if isinstance(error, subprocess.CalledProcessError):
        details["returncode"] = error.returncode
    else:
        details["timeout_seconds"] = error.timeout
    command = error.cmd
    if not isinstance(command, (list, tuple)) or not command:
        return details
    shape = _command_shape(command)
    if shape is None:
        return details
    operation, display, kind = shape
    details.update(operation=operation, command=display)
    if kind == "archive":
        details["archive_failure"] = True
    # Only the helper's namespaced validation code and a fixed stderr class are
    # useful here. Drop paths, descriptions and all other stderr (which may
    # contain sensitive Git URLs); free text is never copied.
    stderr = error.stderr or b""
    text = stderr[-8192:]
    if isinstance(text, bytes):
        text = text.decode("utf-8", errors="replace")
    if (kind == "snapshot" and details.get("returncode") == 1
            and text.rstrip("\r\n") in _PAYLOAD_LIMIT_LINES):
        return dict(details, reason=_PAYLOAD_LIMIT_LINES[text.rstrip("\r\n")])
    code = _failure_code(text, kind)
    if code:
        details["reason"] = code
    entry = _snapshot_unknown_entry(text) if kind == "snapshot" else None
    if entry:
        details["reason"] = "git_admin_unknown_entry"
        details["entry"] = entry
    for label, pattern in _STDERR_CLASSES:
        if re.search(pattern, text, flags=re.IGNORECASE):
            details["stderr_class"] = label
            break
    return details


# Fixed vocabulary: the emitted label is allowlisted, never the matched text.
_STDERR_CLASSES = (
    ("no-space", r"no space left on device"),
    ("permission-denied", r"permission denied|operation not permitted"),
    ("not-a-git-repository", r"not a git repository|not a valid git"),
    ("remote-unreachable", r"could not resolve host|connection (?:refused|timed out)|network is unreachable"),
    ("remote-access-failed", r"unable to access|requested url returned error"),
    ("index-lock", r"index\.lock|unable to create '.*\.lock'"),
    ("unmerged-or-dirty", r"unmerged|uncommitted|dirty|untracked"),
    ("missing-object", r"bad object|missing (?:blob|tree|commit)|unable to read tree"),
    ("not-found", r"no such file or directory"),
)
