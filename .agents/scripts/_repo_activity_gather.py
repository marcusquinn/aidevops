#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Read-only GitHub gathering for repo-activity-digest.py.

Uses the authenticated `gh` CLI (GraphQL search, REST releases). Every call is a fixed
argv list without a shell; the repository slug is validated by the caller.
"""

import json
import re
import shutil
import subprocess  # nosec B404 -- resolved gh executable, argv only, never a shell
import time

# The governed gh transport may refuse a read before sending it ("deferred" by local
# pacing, attempted=false) with a retry_at epoch. Wait for it instead of failing the run.
DEFER_BUDGET_SECONDS = 600
DEFER_MAX_WAIT_SECONDS = 120
RETRY_AT = re.compile(r"retry_at=([0-9]+(?:\.[0-9]+)?)")

PAGE = 100
MAX_PAGES = 3
RELEASE_PAGES = 10
HIDDEN_LABELS = ("security", "security-review")
# Excluded server-side so hidden items never reach the client, whatever their label count.
EXCLUDE = " ".join(f"-label:{x}" for x in HIDDEN_LABELS)

ITEM_FIELDS = """
number title url createdAt closedAt
repository { nameWithOwner }
author { login __typename }
labels(first: 100) { nodes { name } }
"""
PR_FIELDS = "... on PullRequest { " + ITEM_FIELDS + " mergedAt isDraft }"
# No closer/actor fields: who implemented or closed an issue is automation, never personal activity.
ISSUE_FIELDS = "... on Issue { " + ITEM_FIELDS + " state stateReason assignees(first: 5) { nodes { login } } }"
SEARCH = """
query($q: String!, $first: Int!, $after: String) {
  search(query: $q, type: ISSUE, first: $first, after: $after) {
    issueCount
    pageInfo { hasNextPage endCursor }
    nodes { %s }
  }
}
"""
COUNT = "query($q: String!) { search(query: $q, type: ISSUE, first: 1) { issueCount } }"


class GatherError(RuntimeError):
    """gh failed (auth, rate limit or network)."""


def _deferral_wait(stderr):
    """Seconds to wait for a never-attempted, locally deferred read; None for real failures."""
    if "error_kind=github-api-read-deferred" not in stderr or "attempted=false" not in stderr:
        return None
    m = RETRY_AT.search(stderr)
    wait = float(m.group(1)) - time.time() if m else 5.0
    return min(DEFER_MAX_WAIT_SECONDS, max(1.0, wait))


def _gh(args):
    gh = shutil.which("gh")
    if not gh:
        raise GatherError("gh CLI not found")
    deadline = time.monotonic() + DEFER_BUDGET_SECONDS
    while True:
        result = subprocess.run([gh, *args], capture_output=True, text=True, timeout=120, check=False)  # nosec B603
        if result.returncode == 0:
            return json.loads(result.stdout or "null")
        wait = _deferral_wait(result.stderr)
        if wait is None or time.monotonic() + wait > deadline:
            raise GatherError(f"gh {args[0]} failed: {result.stderr.strip()[-300:]}")
        time.sleep(wait)


def _flatten(node):
    """Plain dict: label names and logins instead of GraphQL connections."""
    item = {k: v for k, v in node.items() if not isinstance(v, dict)}
    author = node.get("author") or {}
    item["author"] = author.get("login") or "ghost"
    item["bot"] = author.get("__typename") == "Bot"
    item["repo"] = (node.get("repository") or {}).get("nameWithOwner", "")
    item["labels"] = [x["name"] for x in (node.get("labels") or {}).get("nodes", [])]
    item["assignees"] = [x["login"] for x in (node.get("assignees") or {}).get("nodes", [])]
    return item


def search(query, kind):
    """(items, total) for a GitHub search query; items stop after MAX_PAGES pages. kind: 'pr' or 'issue'."""
    fields = PR_FIELDS if kind == "pr" else ISSUE_FIELDS
    items, after, total = [], None, 0
    for _ in range(MAX_PAGES):
        args = ["api", "graphql", "-f", f"query={SEARCH % fields}", "-F", f"first={PAGE}", "-f", f"q={query}"]
        if after:
            args += ["-f", f"after={after}"]
        page = _gh(args)["data"]["search"]
        total = page["issueCount"]
        items += [_flatten(n) for n in page["nodes"] if n]
        if not page["pageInfo"]["hasNextPage"]:
            break
        after = page["pageInfo"]["endCursor"]
    return items, total


def count(query):
    """GitHub's match count for a search query, without fetching items."""
    return _gh(["api", "graphql", "-f", f"query={COUNT}", "-f", f"q={query}"])["data"]["search"]["issueCount"]


def releases(repo, since_iso):
    """Published releases since the window start, newest first (paginated until older than the window)."""
    found = []
    for page in range(1, RELEASE_PAGES + 1):
        data = _gh(["api", f"repos/{repo}/releases?per_page=100&page={page}"]) or []
        recent = [r for r in data if not r.get("draft") and (r.get("published_at") or "") >= since_iso]
        found += [
            {"repo": repo, "tag": r["tag_name"], "name": r.get("name") or r["tag_name"], "url": r["html_url"],
             "publishedAt": r["published_at"]}
            for r in recent
        ]
        if len(data) < 100 or not recent:
            break
    return found


def _repo_pages(path):
    found = []
    for page in range(1, MAX_PAGES + 1):
        data = _gh(["api", f"{path}?per_page=100&type=all&page={page}"]) or []
        found += data
        if len(data) < 100:
            break
    return found


def owner_repos(owner):
    """owner/name of every non-archived repository the token can see for an organization or user."""
    try:
        data = _repo_pages(f"orgs/{owner}/repos")
    except GatherError:
        data = _repo_pages(f"users/{owner}/repos")
    names = sorted(r["full_name"] for r in data if not r.get("archived") and not r.get("disabled"))
    if not names:
        raise GatherError(f"no repositories visible for {owner}")
    return names


def gather(repos, since_iso, marker=None):
    """Everything the digest needs for one or more repositories and one window.

    Each search ORs one repo: qualifier per repository, so totals cover all of them.
    totals[k] is GitHub's match count for list k, excluding security-labelled items;
    totals["hidden"] counts those excluded items updated in the window.
    "interactive" is the origin:interactive issues CREATED in the window: what people asked
    for. Later updates (worker PRs, closes, comments) are automation, not personal activity.
    """
    base = " ".join(f"repo:{r}" for r in repos)
    queries = {
        "merged": (f"{base} is:pr is:merged merged:>={since_iso}", "pr"),
        "opened": (f"{base} is:issue created:>={since_iso}", "issue"),
        "closed": (f"{base} is:issue is:closed closed:>={since_iso}", "issue"),
        "interactive": (f"{base} is:issue label:origin:interactive created:>={since_iso}", "issue"),
    }
    if marker:
        queries["marker"] = (f'{base} is:issue label:"{marker}" updated:>={since_iso}', "issue")
    data, totals = {"marker": []}, {}
    for key, (query, kind) in queries.items():
        data[key], totals[key] = search(f"{query} {EXCLUDE}", kind)
    totals["hidden"] = count(f"{base} label:{','.join(HIDDEN_LABELS)} updated:>={since_iso}")
    if len(repos) > 1:  # exact per-repository merge counts; the fetched sample stops at MAX_PAGES
        merged = {r: count(f"repo:{r} is:pr is:merged merged:>={since_iso} {EXCLUDE}") for r in repos}
        totals["merged_by_repo"] = {r: n for r, n in merged.items() if n}
    found = [r for repo in repos for r in releases(repo, since_iso)]
    data["releases"] = sorted(found, key=lambda r: r["publishedAt"], reverse=True)
    data["totals"] = totals
    return data
