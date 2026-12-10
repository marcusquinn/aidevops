"""Locate the per-user runtime directory that holds ephemeral sandboxes (GH#42538).

Sandboxes live at ``<runtime>/aidevops-sbx-*/`` and vanish with their session, so
a restored worktree admission below one is junk once every run ended. This module
only answers where a path sits; releasing still needs ended runs (`absence`).
"""

from __future__ import annotations

import os
from pathlib import Path

SANDBOX_PREFIX = "aidevops-sbx-"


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
