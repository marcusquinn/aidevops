"""Advisory backoff for cleanup candidates that keep failing the same way.

Admission cleanup keys it by generation (repeat archive failures); the reclaim
pass keys a separate file by worktree path (repeat unreadable refusals). The
state only delays attempts and never grants retirement authority. Unreadable
state degrades to "no quarantine", never to skipped safety checks.
"""

from pathlib import Path
import time

from .pass_state import KeyedState, finite_number

_BASE_SECONDS = 900
_MAX_SECONDS = 86400


def _valid(key: object, value: object) -> bool:
    """Return True when a quarantine entry has a string key and a well-formed value."""
    if not isinstance(key, str) or not isinstance(value, dict):
        return False
    return isinstance(value.get("count"), int) and finite_number(value.get("until"))


class CleanupQuarantine(KeyedState):
    """Durable per-generation backoff, loaded once and saved once per pass."""

    max_entries = 1000
    max_bytes = 262144
    order_field = "until"  # A full file keeps the entries that expire last.
    unavailable_key = "quarantine_unavailable"

    def __init__(self, directory: Path, name: str = "cleanup-quarantine"):
        """Load quarantine entries from the given store directory.

        ``name`` separates callers with different key spaces (generation IDs for
        admission cleanup, worktree paths for reclaim), so two passes never
        rewrite each other's entries.
        """
        super().__init__(directory, name)

    def deferred(self, key: str) -> bool:
        """Report whether ``key`` is still inside its backoff window."""
        return self.entries.get(key, {}).get("until", 0) > time.time()

    def _decode(self, data: dict) -> dict:
        """The file is one object of entries by key."""
        return {key: value for key, value in data.items() if _valid(key, value)}

    def _encode(self, entries: dict) -> dict:
        """The file is one object of entries by key."""
        return entries

    def partition(self, rows: list) -> tuple[list, int]:
        """Drop candidates in backoff before the pass limit applies.

        A few recurring archive/verify-local failures then cannot occupy the
        front of every run and starve the remaining eligible generations.
        """
        ready = [row for row in rows if not self.deferred(row["generation_id"])]
        return ready, len(rows) - len(ready)

    def record(self, generation: str, result: dict, retry_later: bool = False,
               *, threshold: int = 1) -> None:
        """Back off exponentially on archive failure or a caller-requested retry.

        Clear on any other outcome. Failures below ``threshold`` consecutive
        occurrences are counted but not deferred, so a single transient failure
        is retried on the next pass.
        """
        if not (result.get("archive_failure", False) or retry_later):
            self.changed |= self.entries.pop(generation, None) is not None
            return
        count = int(self.entries.get(generation, {}).get("count", 0)) + 1
        self.changed = True
        if count < threshold:
            self.entries[generation] = {"count": count, "until": 0}
            return
        steps = count - threshold
        delay = min(_BASE_SECONDS * 2 ** min(steps, 10), _MAX_SECONDS)
        self.entries[generation] = {"count": count, "until": time.time() + delay}
        result.update(quarantined=True, quarantine_failures=count)
