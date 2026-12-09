#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""repo-activity-digest.py: read-only daily activity digest of one GitHub repository.

Prints Markdown sized for one chat message: releases, work merged by people
(origin:interactive) and by automation (grouped by conventional type), issue flow, who did
what on origin:interactive issues (all of them, grouped per person with counts; --max-items
caps the other lists), chat-filed
issues (--marker-label) and search links for the window. Items labelled
security/security-review are left out.

  repo-activity-digest.py --repo owner/repo [--hours 24] [--marker-label nextcloud-talk]
                          [--requester-prefix talk:] [--title "Daily update"] [--max-items 8]
                          [--group "data updates=enrichment data"] [--json]

Post it into a chat-agent channel:
  repo-activity-digest.py --repo owner/repo | chat-agent-helper.sh post <profile> "Updates" -
"""

import argparse
import json
import re
import sys
from collections import Counter
from datetime import datetime, timedelta, timezone
from urllib.parse import quote_plus

from _repo_activity_gather import EXCLUDE, GatherError, gather
from _repo_activity_text import (bare_title, cap_message, capped, clean_title, counts_text, filtered, is_human,
                                 is_unlabelled_human, kind_of, link)

REPO = re.compile(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$")
TYPE_NAMES = {"feat": "features", "fix": "fixes", "perf": "performance", "refactor": "refactors", "docs": "docs",
              "test": "tests", "ci": "CI", "chore": "chores", "build": "build", "style": "style"}
HIGHLIGHT_TYPES = ("feat", "fix")


def parse_group(spec):
    name, sep, pattern = spec.partition("=")
    if not sep or not name.strip():
        raise argparse.ArgumentTypeError("--group must be NAME=REGEX")
    try:
        return name.strip(), re.compile(pattern, re.IGNORECASE)
    except re.error as err:
        raise argparse.ArgumentTypeError(f"--group {name}: {err}") from err


class Digest:
    def __init__(self, args, data, since):
        self.args = args
        self.data = filtered(data)
        self.totals = self.data["totals"]
        self.hidden = self.totals["hidden"]
        self.since = since
        self.since_iso = since.strftime("%Y-%m-%dT%H:%M:%SZ")  # GitHub's timestamp format, so strings compare

    def search_url(self, query):
        """GitHub search link for the same population the digest counted (security labels excluded)."""
        return f"https://github.com/{self.args.repo}/issues?q={quote_plus(f'{query} {EXCLUDE}')}"

    def group_of(self, item):
        """A --group name matching the title, else its conventional-commit type."""
        title = bare_title(item["title"])
        name = next((n for n, rx in self.args.group if rx.search(title)), None)
        return name or TYPE_NAMES.get(kind_of(title), "other")

    def merged_complete(self):
        """True when every merged PR in the window was fetched, so attribution is exact."""
        return len(self.data["merged"]) >= self.totals.get("merged", 0)

    def people_prs(self):
        """origin:interactive merges (own exact search) plus unlabelled human merges in the fetched sample."""
        seen, rows = set(), []
        for p in self.data["people"] + [p for p in self.data["merged"] if is_unlabelled_human(p)]:
            if p["number"] not in seen:
                seen.add(p["number"])
                rows.append(p)
        return sorted(rows, key=lambda p: p.get("mergedAt") or "", reverse=True)

    def people_count(self):
        extra = sum(1 for p in self.data["merged"] if is_unlabelled_human(p))
        return self.totals.get("people", len(self.data["people"])) + extra

    def headline(self):
        merged = self.totals.get("merged", len(self.data["merged"]))
        people = self.people_count()
        # Unfetched PRs can't be classified, so only a complete fetch calls the rest automated.
        rest = "automated" if self.merged_complete() else "others"
        parts = [f"**{merged}** PRs merged ({people} by people, {merged - people} {rest})",
                 f"**{self.totals.get('opened', 0)}** issues opened", f"**{self.totals.get('closed', 0)}** closed"]
        if self.data["releases"]:
            parts.append(f"**{len(self.data['releases'])}** release(s)")
        return ", ".join(parts) + "."

    def releases(self):
        rows = [f"- [{r['name']}]({r['url']})" for r in self.data["releases"]]
        return capped(rows, self.args.max_items, f"https://github.com/{self.args.repo}/releases")

    def people_merged(self):
        rows = [f"- {link(p)} {clean_title(p['title'])} (@{p['author']})" for p in self.people_prs()]
        return capped(rows, self.args.max_items, self.search_url(f"is:pr is:merged merged:>={self.since_iso} label:origin:interactive"))

    def automated(self):
        auto = [p for p in self.data["merged"] if not is_human(p)]
        if not auto:
            return []
        rows = [f"- {counts_text(Counter(self.group_of(p) for p in auto))}",
                f"- Runners: {counts_text(Counter('@' + p['author'] for p in auto))}"]
        named = {n for n, _ in self.args.group}
        picks = [p for p in auto if kind_of(p["title"]) in HIGHLIGHT_TYPES and self.group_of(p) not in named]
        rows += [f"- {link(p)} {clean_title(p['title'])}" for p in picks[: self.args.max_items]]
        if not self.merged_complete():
            rows.append(f"- (counts cover the latest {len(self.data['merged'])} merged PRs, {len(auto)} of them automated)")
        rows.append(f"- [All merged PRs]({self.search_url(f'is:pr is:merged merged:>={self.since_iso}')})")
        return rows

    @staticmethod
    def closed_how(issue):
        """(actor, text) for an issue closed in the window: the PR author, else whoever closed it."""
        pr = issue["closedByPr"]
        if pr:
            return (pr.get("author") or {}).get("login", "ghost"), f"closed by PR [#{pr['number']}]({pr['url']})"
        reason = " as not planned" if issue.get("stateReason") == "NOT_PLANNED" else ""
        return issue["closedBy"] or "unknown", f"closed{reason}"

    @staticmethod
    def open_how(issue):
        """(actor, text) for an issue still in progress: its first assignee, else unassigned."""
        status = next((x[7:] for x in issue["labels"] if x.startswith("status:")), "open")
        assignees = issue["assignees"]
        if not assignees:
            return None, status
        others = f", with @{', @'.join(assignees[1:])}" if len(assignees) > 1 else ""
        return assignees[0], status + others

    def interactive_entry(self, issue):
        """(actor, bullet): who acted on the issue in the window, and what happened."""
        if issue["state"] == "CLOSED" and (issue.get("closedAt") or "") >= self.since_iso:
            actor, how = self.closed_how(issue)
        elif issue["createdAt"] >= self.since_iso:
            actor, how = issue["author"], "opened"
        else:
            actor, how = self.open_how(issue)
        return actor, f"- {link(issue)} {clean_title(issue['title'])}: {how}"

    def interactive(self):
        """Every fetched origin:interactive issue grouped by actor, busiest first; not capped by --max-items."""
        groups = {}
        for issue in self.data["interactive"]:
            actor, row = self.interactive_entry(issue)
            groups.setdefault(actor, []).append(row)
        order = sorted(groups, key=lambda a: (a is None, -len(groups[a]), (a or "").lower()))
        rows = []
        for actor in order:
            # Blank line first: a bold line straight after a bullet would continue that list item.
            rows += ["", f"**{'@' + actor if actor else 'Unassigned'}** ({len(groups[actor])})", *groups[actor]]
        unfetched = self.totals.get("interactive", 0) - len(self.data["interactive"])
        if unfetched > 0:
            url = self.search_url(f"is:issue label:origin:interactive updated:>={self.since_iso}")
            rows += ["", f"… and {unfetched} more ([see all]({url}))"]
        return rows

    def marker_line(self, issue):
        who = [x[len(self.args.requester_prefix):] for x in issue["labels"] if self.args.requester_prefix and x.startswith(self.args.requester_prefix)]
        state = "closed" if issue["state"] == "CLOSED" else ("awaiting review" if "hold-for-review" in issue["labels"] else "accepted")
        asked = f" (asked by {', '.join(who)})" if who else ""
        return f"- {link(issue)} {clean_title(issue['title'])}: {state}{asked}"

    def marker(self):
        rows = [self.marker_line(i) for i in self.data["marker"]]
        return capped(rows, self.args.max_items, self.search_url(f'is:issue label:"{self.args.marker_label}"'))

    def render(self):
        title = self.args.title or f"{self.args.repo} daily update"
        out = [f"## {title}", f"Since {self.since.strftime('%a %d %b %H:%M UTC')}: {self.headline()}"]
        sections = [("Releases", self.releases()), ("Merged by people", self.people_merged()),
                    ("Automated work", self.automated()), ("People's issues: who did what", self.interactive())]
        if self.args.marker_label:
            sections.append((f"Requests from chat ({self.args.marker_label})", self.marker()))
        for name, rows in sections:
            if rows:
                out += ["", f"**{name}**", *rows]
        if self.hidden:
            out += ["", f"_{self.hidden} security item(s) not shown._"]
        return cap_message("\n".join(out) + "\n")


def parse_args(argv):
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--repo", required=True, help="owner/repo")
    ap.add_argument("--hours", type=int, default=24, help="window length (default 24)")
    ap.add_argument("--marker-label", default="", help="label of chat-filed issues, e.g. nextcloud-talk")
    ap.add_argument("--requester-prefix", default="", help="requester label prefix on chat-filed issues, e.g. talk:")
    ap.add_argument("--title", default="", help="heading (default '<repo> daily update')")
    ap.add_argument("--group", action="append", default=[], type=parse_group, metavar="NAME=REGEX",
                    help="count automated PRs whose title matches REGEX as NAME (repeatable; first match wins)")
    ap.add_argument("--max-items", type=int, default=8, help="items per list before '… and N more'")
    ap.add_argument("--json", action="store_true", help="print the gathered data instead of Markdown")
    args = ap.parse_args(argv)
    if not REPO.match(args.repo):
        ap.error("--repo must be owner/repo")
    if not 1 <= args.hours <= 24 * 31:
        ap.error("--hours must be between 1 and 744")
    return args


def main(argv=None):
    args = parse_args(argv)
    since = (datetime.now(timezone.utc) - timedelta(hours=args.hours)).replace(microsecond=0)
    try:
        data = gather(args.repo, since.strftime("%Y-%m-%dT%H:%M:%SZ"), args.marker_label or None)
    except GatherError as err:
        print(f"repo-activity-digest: {err}", file=sys.stderr)
        return 1
    if args.json:
        json.dump(filtered(data), sys.stdout, indent=1)
        sys.stdout.write("\n")
        return 0
    sys.stdout.write(Digest(args, data, since).render())
    return 0


if __name__ == "__main__":
    sys.exit(main())
