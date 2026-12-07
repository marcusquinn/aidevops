"""Stable, path-safe lifecycle CLI failure diagnostics."""

import subprocess  # nosec B404 # exception type only; no process is started here

from .cleanup_failure import command_failure
from .filesystem import FilesystemValidationError, filesystem_error_details
from .process import ObservationUnavailable
from .refusal import failure_category, refusal_code
from .storage import StoreCapacity, StoreConflict

# Allowlisted, path-free fields copied from a failed helper; never its stderr text.
_HELPER_FIELDS = (
    ("command", "helper"), ("reason", "helper_reason"),
    ("stderr_class", "helper_stderr_class"), ("entry", "helper_entry"),
    ("returncode", "helper_returncode"),
    ("timeout_seconds", "helper_timeout_seconds"),
)


def _helper_failure(error: Exception, mode: str) -> dict:
    """GH#38056: name the failing helper and its stable code, not bare CalledProcessError.

    Covers every retirement operation, including `retire-worktree`, which
    `refusal.RETIREMENT_OPERATIONS` does not list. A helper timeout is host load,
    not a defect: it is reported as retryable `git-timeout` (GH#41452).
    """
    if mode != "retirement" or not isinstance(
            error, (subprocess.CalledProcessError, subprocess.TimeoutExpired)):
        return {}
    failure = command_failure(error)
    details = {name: failure[key] for key, name in _HELPER_FIELDS if key in failure}
    if isinstance(error, subprocess.TimeoutExpired):
        details.update(detail="git-timeout", retryable=True)
    return details


def error_details(error: Exception, operation: str) -> dict:
    """Translate CLI failures without exposing arbitrary system error text."""
    reason = str(error) if isinstance(error, (ObservationUnavailable, StoreCapacity)) else type(error).__name__
    if operation in {
        "retire-worktree", "cleanup", "cleanup-worktree", "upgrade", "retire-enrolled-only",
        "reclaim-unowned", "relinquish-session", "retire-foreign-worktree",
        "rebind-moved-worktree",
    } and isinstance(error, StoreConflict):
        reason = str(error)
    retirement = ("retire-worktree", "cleanup", "cleanup-worktree", "retire-enrolled-only",
                  "reclaim-unowned", "retire-foreign-worktree")
    mode = "retirement" if operation in retirement else "observe-only"
    detail = {"mode": mode, "status": "unavailable", "reason": reason,
              "cleanup_authorized": False}
    if isinstance(error, FilesystemValidationError):
        detail.update(filesystem_error_details(error))
    # GH#36142: name the enrollment refusal; OSError text may carry paths.
    if operation in {"enroll", "compact", "raise-capacity"} and isinstance(error, ValueError):
        detail["detail"] = str(error)[:200]
    # GH#36370/GH#36494: creation and targeted-retirement refusals carry a
    # stable code; `reason` stays unchanged.
    category = failure_category(error)
    if category:
        detail["category"] = category
    detail.update(_helper_failure(error, mode))
    code = refusal_code(error, operation)
    if code:
        detail.setdefault("detail", code)
    if isinstance(error, StoreConflict) and str(error) == "generation-directory-mismatch":
        detail["recovery"] = (
            "After a same-installation canonical move, use worker-registry.py --state-dir STATE_DIR "
            "rebind-moved-worktree --path PATH; copied or restored trees remain refused."
        )
    return detail
