"""Recorded-identity check for observation-era worktree retirement.

No process census: only the recorded process identities are consulted.
"""

from __future__ import annotations

from .process import ProcessIdentity


def require_ended(item, adapter, *, operator_confirmed=False):
    for value in item["runs"].values():
        observed = adapter.observe(ProcessIdentity.from_dict(value))
        if observed.status != "ended":
            raise ValueError("process-" + observed.status)
    if not operator_confirmed and (not item["runs"] or item["unbound"]):
        raise ValueError("no-recorded-processes")
