"""Merged pull-request evidence for retiring delivered worktree generations.

A squash merge leaves the branch commits ahead of the default branch, so only
an exact match between a worktree HEAD and a merged PR head proves delivery.
A failed or malformed lookup raises: callers must hold, never retire.
"""

from __future__ import annotations

import json
import subprocess  # nosec B404 # fixed gh argv, validated slug
from urllib.parse import quote

from .pull_requests import pull_request_repositories
from .pull_requests_graphql import valid_slug as _valid_slug


def _closed_branch_pull_requests(repository: str, owner: str, name: str) -> list:
    """Require all pages of closed PRs whose head is `owner:name`."""
    query = f"state=closed&head={owner}:{quote(name, safe='/')}&per_page=100"
    result = subprocess.run(  # nosec B603 B607 # fixed gh argv, validated slug
        ["gh", "api", "--paginate", "--slurp", f"repos/{repository}/pulls?{query}"],
        check=True, capture_output=True, text=True, timeout=60,
    )
    pages = json.loads(result.stdout)
    if (not isinstance(pages, list) or not pages
            or any(not isinstance(page, list) for page in pages)):
        raise ValueError("invalid-closed-pr-response")
    prs = [pr for page in pages for pr in page]
    for pr in prs:
        _require_valid(pr)
    return prs


def _require_valid(pr: object) -> None:
    """Reject any entry the exact-match test could misread."""
    if not isinstance(pr, dict):
        raise ValueError("invalid-closed-pr-response")
    head = pr.get("head")
    if not isinstance(head, dict):
        raise ValueError("invalid-closed-pr-response")
    for value in (head.get("ref"), head.get("sha")):
        if not isinstance(value, str) or not value:
            raise ValueError("invalid-closed-pr-response")
    if not isinstance(pr.get("merged_at"), (str, type(None))):
        raise ValueError("invalid-closed-pr-response")


def _is_merged_head(pr: dict, head: str, name: str, slug: str) -> bool:
    """Merged PR whose head is this SHA on this branch of this repository."""
    if not pr["merged_at"]:
        return False
    pr_head = pr["head"]
    if pr_head["sha"] != head or pr_head["ref"] != name:
        return False
    repo = pr_head.get("repo")
    full_name = repo.get("full_name") if isinstance(repo, dict) else None
    return isinstance(full_name, str) and full_name.lower() == slug.lower()


def merged_head_pull_request(slug: str, head: str, branch: str) -> bool:
    """True only when `head` is exactly the head of a merged PR from this branch.

    The branch must belong to `slug` (same head repository); the PR may be
    listed in the repository or in its fork parent/source.
    """
    name = branch.removeprefix("refs/heads/") if branch.startswith("refs/heads/") else ""
    if not name or not head or not _valid_slug(slug):
        raise ValueError("invalid-merged-head-query")
    owner = slug.split("/", 1)[0]
    return any(
        _is_merged_head(pr, head, name, slug)
        for repository in pull_request_repositories(slug)
        for pr in _closed_branch_pull_requests(repository, owner, name)
    )
