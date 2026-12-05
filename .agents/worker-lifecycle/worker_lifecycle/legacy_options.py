"""Selection and limits for the temporary legacy cleanup operation."""

from __future__ import annotations

from dataclasses import dataclass, field
import json
import math
import os
from pathlib import Path
import tempfile

from .cleanup_failure import failure_details
from .filesystem import validate_private_path as _private
from .interrupted_removal import UnresumableHalfState
from .process import ObservationUnavailable
from .pull_requests import PassPullRequests

# Terminal status for a half-removed tree that no journal can resume (GH#40569).
HALF_STATE_STATUS = "needs-resume"


def queue(store, items, name="legacy-cleanup-position"):
    """A private cursor gives bounded passes fair progress; it grants no authority."""
    cursor = store.directory / name
    position = ""
    if os.path.lexists(cursor):
        _private(cursor)
        if cursor.stat().st_size > 8192:
            raise ValueError("invalid-legacy-cleanup-position")
        position = json.loads(cursor.read_text(encoding="utf-8"))
        if not isinstance(position, str):
            raise ValueError("invalid-legacy-cleanup-position")
    ordered = sorted(items, key=lambda item: item["path"])
    return ([item for item in ordered if item["path"] > position]
            + [item for item in ordered if item["path"] <= position])


def advance(store, path, name="legacy-cleanup-position"):
    """Atomically advance the persisted cleanup position."""
    temporary = None
    try:
        with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8",
                                         dir=store.directory, delete=False) as stream:
            temporary = Path(stream.name)
            json.dump(path, stream)
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(temporary, store.directory / name)
    finally:
        if temporary is not None:
            temporary.unlink(missing_ok=True)


def preservation_name(path: str | Path) -> bool:
    """True when the operator marked the name as preserved; it is never a candidate."""
    patterns = ["preserved", "readonly", "recovery", "review"]
    patterns.extend(filter(None, os.environ.get(
        "AIDEVOPS_WORKTREE_PRESERVE_PATTERNS", "").lower().split(",")))
    return any(pattern in Path(path).name.lower() for pattern in patterns)


def reconstructible_path(item, managed=False):
    """Bound the remote-recoverable class to owned, unpreserved managed paths.

    `managed` admits a modern-generation path only for the takeover of a worktree
    admission cleanup left stranded; every other guard here and in the caller applies.
    """
    path = Path(item["path"])
    base = Path(os.environ.get("AIDEVOPS_WORKTREE_BASE_DIR",
                               Path.home() / "Git" / "_worktrees")).expanduser()
    if not base.is_absolute() or base.resolve() != base:
        raise ValueError("outside-managed-worktree-base")
    if (path.resolve(strict=True) != path or not path.is_relative_to(base)
            or path == base):
        raise ValueError("outside-managed-worktree-base")
    if preservation_name(path):
        raise ValueError("preservation-name")
    if (item["modern"] and not managed) or path.stat().st_uid != os.geteuid():
        raise ValueError("managed-or-foreign-worktree")
    return path


def require_managed_takeover(check, *arguments, **keywords):
    """Run the takeover precheck without hiding its concrete retention reason."""
    return check(*arguments, **keywords)


def _has_remnant(item):
    """True when a recorded git directory or its tree still exists."""
    if "git_directory" not in item:
        return False
    return (os.path.lexists(Path(item["path"]) / "tree")
            or os.path.lexists(item["git_directory"]))


def _structural_half_removal(item, error):
    """A missing-file failure on an unpreserved path with no checkout or remnant."""
    if not isinstance(error, FileNotFoundError):
        return False
    path = item["path"]
    if not os.path.lexists(path) or preservation_name(path):
        return False
    if os.path.lexists(Path(path) / ".git"):
        return False
    return not _has_remnant(item)


def retained_outcome(item, error):
    """Report fields for a retained item: the concrete guard reason plus ownership.

    A structural half-removal is a terminal classification, never a retryable guard
    refusal, so it is reported under its own status for escalation (GH#40569).
    """
    if isinstance(error, UnresumableHalfState):
        return half_state_outcome(item, error.code)
    fields = dict(status="retained", **failure_details(error))
    if _structural_half_removal(item, error):
        fields.update(status=HALF_STATE_STATUS, classification="terminal")
    if item["modern"]:
        fields["ownership"] = "managed-by-current-cleanup"
    if isinstance(error, ObservationUnavailable):
        fields["reason"] = str(error)
    return fields


def half_state_outcome(item, code, status=HALF_STATE_STATUS):
    """Report a structural half-removal as terminal work, never as a retry (GH#40569)."""
    fields = {"status": status, "reason": code, "classification": "terminal"}
    if item["modern"]:
        fields["ownership"] = "managed-by-current-cleanup"
    return fields


def unrecorded(path):
    """An inventory observation, not a fabricated registry row or owner."""
    return {"path": path, "generations": set(), "runs": {}, "last_event": 0,
            "modern": False, "unbound": True}


def require_manual_confirmation(receipts, confirmed):
    """Interrupted manual work cannot acquire automatic execution authority."""
    if confirmed:
        return
    for previous in receipts:
        if previous and previous.get("operator_confirmed") is True:
            raise ValueError("operator-confirmation-required")


@dataclass(frozen=True)
class CleanupOptions:
    """Validated options for one legacy cleanup pass."""
    root: Path
    apply: bool = False
    min_age: float = 3600
    limit: int = 25
    budget: float = 120
    confirmed_paths: tuple[str, ...] = ()
    # Per-pass lookup memo (GH#37181); grants no authority and is never compared.
    pull_requests: PassPullRequests = field(
        default_factory=PassPullRequests, compare=False, repr=False)

    def __post_init__(self):
        """Validate limits and confirmed paths."""
        if (not math.isfinite(self.min_age) or self.min_age < 0
                or not 1 <= self.limit <= 1000 or not 0 < self.budget <= 900):
            raise ValueError("invalid-cleanup-limits")
        if (len(self.confirmed_paths) > 1000
                or any(not isinstance(path, str) or not Path(path).is_absolute()
                       or str(Path(path).resolve()) != path
                       for path in self.confirmed_paths)):
            raise ValueError("canonical-confirmed-paths-required")

    def select(self, items):
        """Return the items selected by confirmed paths, or all items when none are confirmed."""
        if not self.confirmed_paths:
            return items
        by_path = {item["path"]: item for item in items}
        # Retain selected absent paths to resume interrupted private moves.
        # No other discovered path inherits the operator's confirmation.
        return [by_path.get(path, unrecorded(path))
                for path in sorted(set(self.confirmed_paths))]
