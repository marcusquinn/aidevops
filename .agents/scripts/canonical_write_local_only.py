# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Guidance for canonical write denials in ``local_only`` registered repos.

A repository registered with ``"local_only": true`` has no remote, so the
linked-worktree-then-PR route cannot complete. Classification only changes the
guidance text: the deny decision itself is never relaxed here.
"""

from __future__ import annotations

import json
from typing import Any

from canonical_branch_policy import _entry_matches_repo, _registered_config_path

LOCAL_ONLY_ACTION = "use_approval_gated_write_then_audited_local_recovery"
LOCAL_ONLY_REASON_SUFFIX = (
    "; this repository is registered local_only (no remote, so no PR route): "
    "make the edit through the approval-prompted write path, then preserve a "
    "durable recovery point with the audited helper "
    "`dirty-worktree-backup-helper.sh backup --repo <canonical-checkout>`. "
    "Never run git commit in the canonical checkout or update the canonical "
    "branch ref directly from an interactive session"
)
_DEFAULT_ACTION = "create_or_use_linked_worktree"


def is_local_only_repository(repo_root: str) -> bool:
    """Return whether the registry marks this repository ``local_only``.

    Fails closed: an unreadable or malformed registry is not local-only, so
    the standard linked-worktree guidance applies.
    """
    if not repo_root:
        return False
    try:
        with open(_registered_config_path(), encoding="utf-8") as handle:
            payload = json.load(handle)
    except (OSError, ValueError):
        return False
    entries = payload.get("initialized_repos", []) if isinstance(payload, dict) else []
    if not isinstance(entries, list):
        return False
    return any(
        isinstance(entry, dict)
        and entry.get("local_only") is True
        and _entry_matches_repo(entry, "", repo_root)
        for entry in entries
    )


def apply_local_only_guidance(result: dict[str, Any], repo_root: str) -> dict[str, Any]:
    """Swap the unreachable worktree remedy for a completable one.

    Only a canonical deny whose action is the default worktree remedy is
    rewritten; the decision is left untouched.
    """
    if (
        result.get("decision") == "deny"
        and result.get("action") == _DEFAULT_ACTION
        and is_local_only_repository(repo_root)
    ):
        result["action"] = LOCAL_ONLY_ACTION
        result["reason"] = f"{result['reason']}{LOCAL_ONLY_REASON_SUFFIX}"
    return result
