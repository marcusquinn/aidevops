#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Read-only GitHub gathering for repo-activity-digest.py.

Uses the authenticated `gh` CLI (GraphQL search, REST releases). Every call is a fixed
argv list without a shell; the repository slug is validated by the caller.
"""

import json
import shutil
import subprocess  # nosec B404 -- resolved gh executable, argv only, never a shell

PAGE = 100
MAX_PAGES = 3

ITEM_FIELDS = """
number title url createdAt closedAt
author { login __typename }
labels(first: 30) { nodes { name } }
"""
PR_FIELDS = "... on PullRequest { " + ITEM_FIELDS + " mergedAt isDraft }"
ISSUE_FIELDS = (
    "... on Issue { " + ITEM_FIELDS + " state stateReason"
    " assignees(first: 5) { nodes { login } }"
    " closedByPullRequestsReferences(first: 1, includeClosedPrs: false) { nodes { number url author { login } } }"
    " timelineItems(last: 1, itemTypes: [CLOSED_EVENT]) { nodes { ... on ClosedEvent { actor { login } } } } }"
)
SEARCH = """
query($q: String!, $first: Int!, $after: String) {
  search(query: $q, type: ISSUE, first: $first, after: $after) {
    issueCount
    pageInfo { hasNextPage endCursor }
    nodes { %s }
  }
}
"""


class GatherError(RuntimeError):
    """gh failed (auth, rate limit or network)."""


def _gh(args):
    gh = shutil.which("gh")
    if not gh:
        raise GatherError("gh CLI not found")
    result = subprocess.run([gh, *args], capture_output=True, text=True, timeout=120, check=False)  # nosec B603
    if result.returncode != 0:
        raise GatherError(f"gh {args[0]} failed: {result.stderr.strip()[-300:]}")
    return json.loads(result.stdout or "null")


def _flatten(node):
    """Plain dict: label names, logins and closing details instead of GraphQL connections."""
    item = {k: v for k, v in node.items() if not isinstance(v, dict)}
    author = node.get("author") or {}
    item["author"] = author.get("login") or "ghost"
    item["bot"] = author.get("__typename") == "Bot"
    item["labels"] = [x["name"] for x in (node.get("labels") or {}).get("nodes", [])]
    item["assignees"] = [x["login"] for x in (node.get("assignees") or {}).get("nodes", [])]
    closing = (node.get("closedByPullRequestsReferences") or {}).get("nodes") or []
    item["closedByPr"] = closing[0] if closing else None
    events = (node.get("timelineItems") or {}).get("nodes") or []
    item["closedBy"] = ((events[-1] if events else {}).get("actor") or {}).get("login")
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


def releases(repo, since_iso):
    """Published releases since the window start, newest first."""
    data = _gh(["api", f"repos/{repo}/releases?per_page=20"]) or []
    return [
        {"tag": r["tag_name"], "name": r.get("name") or r["tag_name"], "url": r["html_url"], "publishedAt": r["published_at"]}
        for r in data
        if r.get("published_at") and r["published_at"] >= since_iso and not r.get("draft")
    ]


def gather(repo, since_iso, marker=None):
    """Everything the digest needs for one repository and window; totals[k] is GitHub's match count."""
    base = f"repo:{repo}"
    queries = {
        "merged": (f"{base} is:pr is:merged merged:>={since_iso}", "pr"),
        "opened": (f"{base} is:issue created:>={since_iso}", "issue"),
        "closed": (f"{base} is:issue is:closed closed:>={since_iso}", "issue"),
        "interactive": (f"{base} is:issue label:origin:interactive updated:>={since_iso}", "issue"),
    }
    if marker:
        queries["marker"] = (f'{base} is:issue label:"{marker}" updated:>={since_iso}', "issue")
    data, totals = {"marker": []}, {}
    for key, (query, kind) in queries.items():
        data[key], totals[key] = search(query, kind)
    data["releases"] = releases(repo, since_iso)
    data["totals"] = totals
    return data
