"""Per-reason hold policy and scheduling for the registry cleanup rotation.

GH#42174 (child 4b of GH#41982): a held generation leaves the rotation until
its reason's re-check time, so held rows stop consuming the pass ``limit``. Its
hold time accrues per reason; once it reaches the reason's TTL the row is
reported as ``needs-attention`` with its ``ttl_action``. ``reconcile`` happens
at examination time (``absence.py`` parent-retired rule). ``retire`` is
enabled (GH#42504) now that every retirement first pins a verified
``refs/aidevops/wip/<generation>`` ref (4c) and lands in the trash, where its
files stay recoverable for the reaper's grace period (4d); the pruned Git
registration is re-created from that ref with ``git worktree add``. The action names the
remedy; the expiry itself still removes nothing, and any retirement passes every
retirement guard.

The schedule file only delays examination and never grants authority. An
unreadable file degrades to "no holds": every row is examined again, never
skipped by guesswork.
"""

from __future__ import annotations

from collections import Counter
from dataclasses import dataclass
import json
import math
import os
from pathlib import Path
import tempfile
import time
from typing import Callable, Literal

from .filesystem import validate_private_path as _private

HOUR = 3600
DAY = 24 * HOUR

TtlAction = Literal["reconcile", "report", "retire"]
# `retire` is safe once WIP-ref preservation (4c, GH#42502) and the trash grace
# period (4d, GH#42504) both make a retired tree recoverable.
ENABLED_TTL_ACTIONS: frozenset[str] = frozenset({"reconcile", "report", "retire"})


@dataclass(frozen=True)
class HoldPolicy:
    """How long a hold leaves the rotation and when it needs attention.

    ``recheck_seconds`` 0 means the next pass. ``ttl_seconds`` None means the
    hold never expires. ``counts_toward_ttl`` False (deferred network lookups,
    transient races) keeps the earlier reason and its accrued time unchanged.
    """

    recheck_seconds: int
    ttl_seconds: int | None
    ttl_action: TtlAction
    counts_toward_ttl: bool = True


# A PR lookup that is unavailable is a property of the network, not of the tree.
DEFERRED_NETWORK = HoldPolicy(0, None, "report", counts_toward_ttl=False)
# Preservation failed, a Git lock, or anything not named below (#41982 item 5).
DEFAULT_POLICY = HoldPolicy(DAY, 3 * DAY, "report")
_OPEN_PULL_REQUEST = HoldPolicy(6 * HOUR, 14 * DAY, "report")
_LIVE_RUN = HoldPolicy(HOUR, 7 * DAY, "report")
_OPERATOR_SCOPE = HoldPolicy(DAY, None, "report")

# One table, keyed by the hold reason a pass result reports (`hold_key`).
POLICIES: dict[str, HoldPolicy] = {
    # Junk admissions are reconciled when examined; listed for completeness.
    "source-absent-reconciled/parent-retired": HoldPolicy(0, 0, "reconcile"),
    "pull-request-state-unavailable": DEFERRED_NETWORK,
    "pull-request-state-unknown": DEFERRED_NETWORK,
    "open-pull-request": _OPEN_PULL_REQUEST,
    "pull-request-open": _OPEN_PULL_REQUEST,
    # No PR and runs ended: `retire`, the WIP ref and trash grace keep the work.
    "pull-request-not-found": HoldPolicy(DAY, 7 * DAY, "retire"),
    # A never-bound tree inside its liveness grace closes soon after (GH#42370).
    "never-bound-grace": HoldPolicy(HOUR, None, "report"),
    "preservation-unknown": DEFAULT_POLICY,
    "git-worktree-locked": DEFAULT_POLICY,
    "git_admin_unknown_entry": DEFAULT_POLICY,
    "source-absence-unconfirmed/parent-missing": DEFAULT_POLICY,
    "coverage-gap": DEFAULT_POLICY,
    "waiting-for-runs": _LIVE_RUN,
    "runs-not-confirmed-ended": _LIVE_RUN,
    "retry-required": HoldPolicy(0, None, "report", counts_toward_ttl=False),
    "persistent-agent-worktree": _OPERATOR_SCOPE,
    "outside-maintenance-scope": _OPERATOR_SCOPE,
}
_PREFIX_POLICIES: tuple[tuple[str, HoldPolicy], ...] = (
    ("git_admin:", DEFAULT_POLICY),
)

_KEY_LIMIT = 160
_MAX_ENTRIES = 5000
_MAX_BYTES = 2097152
# A next-check time further ahead than any policy allows means the wall clock
# moved backwards; the row is examined instead of skipped.
_MAX_RECHECK = max(policy.recheck_seconds for policy in POLICIES.values()) or DAY


def hold_key(result: dict) -> str:
    """Name the hold of a pass result: its reason, qualified by a non-`held` status."""
    status = str(result.get("status") or "unknown")
    reason = result.get("reason")
    if isinstance(reason, str) and reason:
        key = reason if status == "held" else f"{status}/{reason}"
    else:
        key = status
    return key[:_KEY_LIMIT]


def policy_for(key: str) -> HoldPolicy:
    """Return the configured policy for a hold key, or the conservative default."""
    policy = POLICIES.get(key)
    if policy is not None:
        return policy
    for prefix, candidate in _PREFIX_POLICIES:
        if key.startswith(prefix):
            return candidate
    return DEFAULT_POLICY


def effective_ttl_action(policy: HoldPolicy) -> str:
    """The action a TTL expiry takes now; a disabled action is only reported."""
    return policy.ttl_action if policy.ttl_action in ENABLED_TTL_ACTIONS else "report"


def _number(value: object) -> bool:
    """Return True for a finite non-boolean int or float."""
    return (not isinstance(value, bool) and isinstance(value, (int, float))
            and math.isfinite(value))


def _valid(key: object, value: object) -> bool:
    """Return True for a well-formed schedule entry."""
    if not isinstance(key, str) or not isinstance(value, dict):
        return False
    reason = value.get("reason")
    return (isinstance(reason, str) and 0 < len(reason) <= _KEY_LIMIT
            and all(_number(value.get(field))
                    for field in ("since", "checked", "accrued", "until"))
            and isinstance(value.get("attention"), bool))


class HoldSchedule:
    """Durable per-generation hold state, loaded once and saved once per pass.

    Follows `CleanupQuarantine`: a private file in the store directory, atomic
    replacement, bounded size. Entries store the hold reason, its start, the
    last check, accrued hold seconds, the next check and the attention flag.
    """

    def __init__(self, directory: Path, name: str = "cleanup-holds"):
        """Load the schedule from the given store directory."""
        self.directory = Path(directory)
        self.name = name
        self.path = self.directory / name
        self.reported_at = 0.0
        self.entries = self._load()
        self.changed = False

    def _load(self) -> dict:
        """Load valid entries from the private schedule file, or an empty dict."""
        try:
            _private(self.path)
            if self.path.stat().st_size > _MAX_BYTES:
                return {}
            data = json.loads(self.path.read_text(encoding="utf-8"))
        except (FileNotFoundError, ValueError, OSError):
            return {}
        if not isinstance(data, dict) or not isinstance(data.get("entries"), dict):
            return {}
        reported = data.get("reported_at", 0.0)
        self.reported_at = float(reported) if _number(reported) else 0.0
        return {key: value for key, value in data["entries"].items() if _valid(key, value)}

    def deferred(self, generation: str, now: float | None = None) -> bool:
        """Report whether a generation's next check is still in the future."""
        now = time.time() if now is None else now
        until = self.entries.get(generation, {}).get("until", 0)
        return now < until <= now + _MAX_RECHECK

    def partition(self, rows: list, keep: Callable[[dict], bool] = lambda row: False,
                  now: float | None = None) -> tuple[list, int]:
        """Drop rows waiting for their re-check before the pass limit applies.

        ``keep`` exempts rows that must never wait, such as interrupted removals.
        """
        now = time.time() if now is None else now
        ready = [row for row in rows
                 if keep(row) or not self.deferred(row["generation_id"], now)]
        return ready, len(rows) - len(ready)

    def record(self, generation: str, result: dict, now: float | None = None) -> None:
        """Schedule the next check of a held result and accrue its hold time.

        A reason change restarts the hold. A policy that does not count toward
        the TTL keeps the previous reason and accrued time, so a deferred
        network lookup never advances the TTL.
        """
        now = time.time() if now is None else now
        key = hold_key(result)
        policy = policy_for(key)
        entry = self.entries.get(generation)
        if entry is None or (policy.counts_toward_ttl and entry["reason"] != key):
            entry = {"reason": key, "since": now, "checked": now, "accrued": 0.0,
                     "attention": False}
        elif policy.counts_toward_ttl:
            entry = dict(entry, checked=now,
                         accrued=entry["accrued"] + max(now - entry["checked"], 0.0))
        else:
            entry = dict(entry, checked=now)
        counted = policy_for(entry["reason"])
        entry["attention"] = (counted.ttl_seconds is not None
                              and entry["accrued"] >= counted.ttl_seconds)
        entry["until"] = now + policy.recheck_seconds
        self.entries[generation] = entry
        self.changed = True
        result["recheck_seconds"] = policy.recheck_seconds
        if entry["attention"]:
            result.update(needs_attention=True, ttl_action=effective_ttl_action(counted))

    def clear(self, generation: str) -> None:
        """Forget a generation that retired, reconciled or stopped holding."""
        self.changed |= self.entries.pop(generation, None) is not None

    def schedule(self, row: dict, result: dict, kind: str) -> None:
        """Schedule a held row's re-check; forget it once it retires or reconciles.

        A failure keeps the entry untouched (the quarantine owns failure backoff),
        and an interrupted removal is never scheduled out of the rotation.
        """
        generation = row["generation_id"]
        if kind == "held" and not row.get("resume"):
            self.record(generation, result)
        elif kind != "failed":
            self.clear(generation)

    def finish(self, report: dict, keys: set[str]) -> None:
        """Add needs-attention counts (daily line when due) and persist the schedule."""
        attention = self.needs_attention(keys)
        report["needs_attention"] = sum(attention.values())
        report["needs_attention_reasons"] = attention
        daily = self.daily_report(attention)
        if daily is not None:
            report["needs_attention_daily"] = daily
        self.save(report)

    def retain(self, keys: set[str]) -> None:
        """Drop entries for generations that no longer hold an admission."""
        stale = [key for key in self.entries if key not in keys]
        for key in stale:
            del self.entries[key]
        self.changed |= bool(stale)

    def needs_attention(self, keys: set[str]) -> dict[str, int]:
        """Count needs-attention generations among ``keys`` by hold reason."""
        counts = Counter(entry["reason"] for key, entry in self.entries.items()
                         if key in keys and entry["attention"])
        return dict(sorted(counts.items()))

    def daily_report(self, counts: dict[str, int], now: float | None = None) -> dict | None:
        """Return ``counts`` at most once per day; None when nothing is due."""
        now = time.time() if now is None else now
        if not counts or 0 <= now - self.reported_at < DAY:
            return None
        self.reported_at = now
        self.changed = True
        return counts

    def save(self, report: dict) -> None:
        """Persist changes; a write failure must not hide the pass report."""
        if not self.changed:
            return
        try:
            self._write()
        except OSError:
            report["hold_schedule_unavailable"] = True

    def _write(self) -> None:
        """Persist the retained entries atomically."""
        temporary = None
        # Keep the file bounded: retain the entries checked most recently.
        kept = dict(sorted(self.entries.items(), key=lambda pair: pair[1]["checked"])
                    [-_MAX_ENTRIES:])
        try:
            with tempfile.NamedTemporaryFile(
                mode="w", encoding="utf-8", dir=self.directory,
                prefix=f".{self.name}-", delete=False,
            ) as stream:
                temporary = Path(stream.name)
                json.dump({"version": 1, "reported_at": self.reported_at,
                           "entries": kept}, stream)
                stream.flush()
                os.fsync(stream.fileno())
            os.replace(temporary, self.path)
        finally:
            if temporary is not None:
                temporary.unlink(missing_ok=True)
