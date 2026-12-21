"""Locate ephemeral sandboxes and prove the disappearance of private scratch.

Sandboxes live at ``<runtime>/aidevops-sbx-*/`` and vanish with their session, so
a restored worktree admission below one is junk once every run ended. This module
only answers where a path sits; releasing still needs ended runs (`absence`).
"""

from __future__ import annotations

from collections.abc import Iterator
from contextlib import contextmanager
from dataclasses import dataclass
import os
from pathlib import Path
import re
import stat
import sys

from .directory_handle import DirectoryHandle
from .filesystem import validate_private_path
from .permissions import is_private_mode

SANDBOX_PREFIX = "aidevops-sbx-"
_CS_DARWIN_USER_TEMP_DIR = 65537  # Darwin unistd.h; absent from os.confstr_names.


def runtime_directory() -> Path | None:
    """The per-user runtime directory (``$XDG_RUNTIME_DIR``, else ``/run/user/<uid>``)."""
    configured = os.environ.get("XDG_RUNTIME_DIR", "")
    fallback = f"/run/user/{os.getuid()}" if hasattr(os, "getuid") else ""
    chosen = configured if os.path.isabs(configured) else fallback
    return Path(os.path.realpath(chosen)) if chosen else None


def in_sandbox(runtime: Path | None, path: Path) -> bool:
    """True for a path inside ``<runtime>/aidevops-sbx-*/``, never the root itself.

    The runtime directory must exist: an unmounted one proves nothing.
    """
    parts = path.relative_to(runtime).parts if runtime and path.is_relative_to(runtime) else ()
    return bool(runtime and runtime.is_dir() and len(parts) > 1
                and parts[0].startswith(SANDBOX_PREFIX))


def _darwin_temp() -> Path | None:
    """Use the OS user directory, never TMPDIR or a shared temp fallback."""
    if sys.platform != "darwin":
        return None
    try:
        value = os.confstr(_CS_DARWIN_USER_TEMP_DIR)
        if value and os.path.isabs(value):
            # macOS returns /var/...; resolve its parent, not a symlink at the leaf.
            path = Path(value)
            return path.parent.resolve(strict=True) / path.name
    except (OSError, ValueError, RuntimeError):
        pass
    return None


def _private_directory(root: Path) -> bool:
    info = root.lstat()
    return (stat.S_ISDIR(info.st_mode) and info.st_uid == os.getuid()
            and stat.S_IMODE(info.st_mode) == 0o700)


def _producer_slot(path: Path, anchors: tuple[Path, ...]) -> bool:
    """A producer can keep its transaction while removing just one proof slot."""
    transaction = path.parent.parent
    if transaction.parent not in anchors or transaction.parent.name != ".producer-transactions":
        return False
    return (path.name == "worktree" and re.fullmatch("[a-f0-9]{64}", transaction.name) is not None
            and re.fullmatch(r"\.restore-[a-z0-9_]{8}", path.parent.name) is not None)


def _private_journal(root: Path) -> bool:
    info = (root / "journal.json").lstat()
    return (stat.S_ISREG(info.st_mode) and info.st_uid == os.getuid()
            and info.st_nlink == 1 and is_private_mode(info))


@dataclass(frozen=True)
class ScratchParent:
    """Keep the same private root pinned across the owner refresh and commit."""

    root: DirectoryHandle
    producer: bool

    def covers(self, path: Path) -> bool:
        # The *first* component below the root must be gone. A surviving job,
        # replaced directory or dangling symlink is not a vanished subtree.
        first = path.relative_to(self.root.path).parts[0]
        try:
            (self.root.path / first).lstat()
        except FileNotFoundError:
            return self._still_private()
        except OSError:
            return False  # Lost access is not evidence of disappearance.
        return False

    def _still_private(self) -> bool:
        try:
            return (self.root.matches_path() and _private_directory(self.root.path)
                    and (not self.producer or _private_journal(self.root.path)))
        except OSError:
            return False


def _scratch_root(path: Path) -> Path | None:
    workspace = Path.home() / ".aidevops" / ".agent-workspace" / "tmp"
    sensitive = Path.home() / ".aidevops-private" / "tmp"
    for root in (workspace, sensitive, _darwin_temp()):
        if root and path.is_relative_to(root) and len(path.relative_to(root).parts) > 1:
            return root
    return None


@contextmanager
def scratch_parent(path: Path, anchors: tuple[Path, ...]) -> Iterator[ScratchParent | None]:
    """Offer a witness only for an absent subtree of a known private root."""
    producer = _producer_slot(path, anchors)
    root = path.parent.parent if producer else _scratch_root(path)
    if root is None or ".." in path.parts:
        yield None
        return
    try:
        # Check ancestor integrity before the writer; only recheck the pinned
        # identity and private leaf metadata inside the transaction.
        validate_private_path(root, directory=True)
        handle = DirectoryHandle(root)
    except (ValueError, OSError, RuntimeError):
        yield None
        return
    with handle:
        witness = ScratchParent(handle, producer)
        yield witness if witness.covers(path) else None
