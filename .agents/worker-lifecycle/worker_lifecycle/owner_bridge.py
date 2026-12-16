"""GH#43068: optional lifecycle admission for shared-registry owners.

`shared-worktree-registry.sh` admits processes that register, claim, transfer or
adopt a worktree with `admit-session --if-enrolled`. The lifecycle registry stays
the only cleanup authority; this module only keeps unenrolled legacy trees and
plain directories untouched (no store is opened for them) and selects the
non-enrolling admission path for marked trees.
"""

import argparse
from collections.abc import Callable
import os
from pathlib import Path
import subprocess  # nosec B404 # exception types only; Git runs in enrollment

from .enrollment import MARKER, _git_directory
from .storage import LifecycleRegistry

NOT_ENROLLED: dict[str, object] = {"status": "not-enrolled", "cleanup_authorized": False}
SessionOperation = Callable[[LifecycleRegistry, Path, int, str], dict[str, object]]


def marker_present(path: Path, timeout: float = 10) -> bool:
    """Whether a linked worktree carries an enrollment marker; never enrolls.

    GH#43068: optional owner admission (``admit-session --if-enrolled``) must
    leave unenrolled legacy trees and non-Git paths untouched. Anything that
    enrollment itself would refuse (no linked ``.git`` file, no resolvable or
    trustworthy admin directory) cannot carry a valid marker, so it reports
    absent. A missing Git executable or a slow Git probe propagates: the
    caller must not guess.
    """
    try:
        directory = _git_directory(path, timeout)
    except ValueError as error:
        if str(error) == "git-executable-unavailable":
            raise
        return False
    except (OSError, subprocess.CalledProcessError):
        return False
    return os.path.lexists(directory / MARKER)


def unenrolled_optional_owner(args: argparse.Namespace) -> bool:
    """Whether an `--if-enrolled` owner call targets an unenrolled tree.

    Checked before the store is opened so legacy trees, plain directories and
    hosts without lifecycle state stay untouched. A marked tree always reaches
    the store, where a missing or foreign registry refuses (fail closed).
    """
    if not getattr(args, "if_enrolled", False):
        return False
    if getattr(args, "initialize", False):
        raise ValueError("if-enrolled-cannot-initialize")
    return not marker_present(args.path)


def session_operation(args: argparse.Namespace) -> SessionOperation:
    """Select the session admission or relinquish callable for ARGS."""
    from .session import admit_enrolled_session, admit_session, relinquish_session

    if args.operation == "relinquish-session":
        return relinquish_session
    return admit_enrolled_session if args.if_enrolled else admit_session
