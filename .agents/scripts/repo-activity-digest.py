#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""repo-activity-digest.py: read-only daily activity digest of GitHub repositories.

Prints Markdown sized for one chat message: what people asked for, releases, merged work
(grouped by conventional type and runner), issue flow, chat-filed issues (--marker-label)
and search links for the window. Items labelled security/security-review are left out.
Scope: one --repo, several (--repo repeated), or every non-archived repository of an
organization or user (--org); with more than one, items are shown as repo#N.

Attribution rule: a person's activity is the origin:interactive issues they CREATED in the
window, because they had to prompt for them. Chat-filed issues count for their requester
(--requester-prefix label), not the bot account that filed them. Everything after creation
(worker PRs, merges, closes, assignments, comments) is automation and is never credited to
a person, whoever the runner account is. The people list shows every such issue, grouped
per person with counts; --max-items caps the other lists.

  repo-activity-digest.py (--repo owner/repo ... | --org owner) [--hours 24] [--marker-label nextcloud-talk]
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

from _repo_activity_gather import EXCLUDE, GatherError, gather, owner_repos
from _repo_activity_text import bare_title, cap_message, capped, clean_title, counts_text, filtered, kind_of, link

REPO = re.compile(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$")
OWNER = re.compile(r"^[A-Za-z0-9-]+$")
TYPE_NAMES = {"feat": "features", "fix": "fixes", "perf": "performance", "refactor": "refactors", "docs": "docs",
              "test": "tests", "ci": "CI", "chore": "chores", "build": "build", "style": "style"}
HIGHLIGHT_TYPES = ("feat", "fix")
CLOSED_TEXT = {"COMPLETED": "done", "NOT_PLANNED": "not planned", "DUPLICATE": "duplicate"}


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
        self.repos = args.repos
        self.multi = len(self.repos) > 1

    def search_url(self, query):
        """GitHub search link for the same population the digest counted (security labels excluded)."""
        if not self.multi:
            return f"https://github.com/{self.repos[0]}/issues?q={quote_plus(f'{query} {EXCLUDE}')}"
        scope = " ".join(f"repo:{r}" for r in self.repos)
        kind = "pullrequests" if "is:pr" in query else "issues"
        return f"https://github.com/search?type={kind}&q={quote_plus(f'{scope} {query} {EXCLUDE}')}"

    def ref(self, item):
        """Link to an issue or PR: #N for one repository, name#N when several are covered."""
        if not self.multi:
            return link(item)
        return f"[{item['repo'].split('/')[-1]}#{item['number']}]({item['url']})"

    def group_of(self, item):
        """A --group name matching the title, else its conventional-commit type."""
        title = bare_title(item["title"])
        name = next((n for n, rx in self.args.group if rx.search(title)), None)
        return name or TYPE_NAMES.get(kind_of(title), "other")

    def merged_complete(self):
        """True when every merged PR in the window was fetched, so attribution is exact."""
        return len(self.data["merged"]) >= self.totals.get("merged", 0)

    def headline(self):
        people = self.totals.get("interactive", len(self.data["interactive"]))
        parts = [f"**{self.totals.get('opened', 0)}** issues opened ({people} asked for by people)",
                 f"**{self.totals.get('closed', 0)}** closed",
                 f"**{self.totals.get('merged', len(self.data['merged']))}** PRs merged"]
        if self.data["releases"]:
            parts.append(f"**{len(self.data['releases'])}** release(s)")
        return ", ".join(parts) + "."

    def releases(self):
        if not self.multi:
            rows = [f"- [{r['name']}]({r['url']})" for r in self.data["releases"]]
            return capped(rows, self.args.max_items, f"https://github.com/{self.repos[0]}/releases")
        rows = [f"- {r['repo'].split('/')[-1]}: [{r['name']}]({r['url']})" for r in self.data["releases"]]
        return capped(rows, self.args.max_items)

    def automated(self):
        """Every merged PR: implementation is automated, whoever's runner account authored it."""
        auto = self.data["merged"]
        if not auto:
            return []
        rows = [f"- {counts_text(Counter(self.group_of(p) for p in auto))}",
                f"- Runners: {counts_text(Counter('@' + p['author'] for p in auto))}"]
        by_repo = self.totals.get("merged_by_repo") or {}
        if self.multi and by_repo:
            rows.append(f"- Repos: {counts_text(Counter({r.split('/')[-1]: n for r, n in by_repo.items()}))}")
        named = {n for n, _ in self.args.group}
        picks = [p for p in auto if kind_of(p["title"]) in HIGHLIGHT_TYPES and self.group_of(p) not in named]
        rows += [f"- {self.ref(p)} {clean_title(p['title'])}" for p in picks[: self.args.max_items]]
        if not self.merged_complete():
            rows.append(f"- (counts cover the latest {len(auto)} of {self.totals.get('merged', 0)} merged PRs)")
        rows.append(f"- [All merged PRs]({self.search_url(f'is:pr is:merged merged:>={self.since_iso}')})")
        return rows

    def requesters(self, issue):
        """Chat requesters from --requester-prefix labels (e.g. talk:alice); [] for other issues."""
        prefix = self.args.requester_prefix
        return [x[len(prefix):] for x in issue["labels"] if prefix and x.startswith(prefix)]

    def asked_by(self, issue):
        """Who prompted for the issue: its chat requester(s), else the GitHub account that created it."""
        who = self.requesters(issue)
        return f"{', '.join(who)} (via chat)" if who else "@" + issue["author"]

    @staticmethod
    def state_of(issue):
        """Current state only; who implemented or closed it is automation and is not shown."""
        if issue["state"] == "CLOSED":
            return CLOSED_TEXT.get(issue.get("stateReason") or "", "closed")
        if "hold-for-review" in issue["labels"]:
            return "awaiting review"
        return next((x[7:] for x in issue["labels"] if x.startswith("status:")), "open")

    def interactive(self):
        """origin:interactive issues created in the window, grouped by who asked, busiest first; never capped."""
        groups = {}
        for issue in sorted(self.data["interactive"], key=lambda i: i["createdAt"]):
            row = f"- {self.ref(issue)} {clean_title(issue['title'])}: {self.state_of(issue)}"
            groups.setdefault(self.asked_by(issue), []).append(row)
        rows = []
        for person in sorted(groups, key=lambda p: (-len(groups[p]), p.lower())):
            # Blank line first: a bold line straight after a bullet would continue that list item.
            rows += ["", f"**{person}** ({len(groups[person])})", *groups[person]]
        unfetched = self.totals.get("interactive", 0) - len(self.data["interactive"])
        if unfetched > 0:  # only past the search fetch limit, never a display cap
            url = self.search_url(f"is:issue label:origin:interactive created:>={self.since_iso}")
            rows += ["", f"… and {unfetched} more ([see all]({url}))"]
        return rows

    def marker_line(self, issue):
        who = self.requesters(issue)
        asked = f" (asked by {', '.join(who)})" if who else ""
        return f"- {self.ref(issue)} {clean_title(issue['title'])}: {self.state_of(issue)}{asked}"

    def marker(self):
        """Earlier chat requests updated in the window; ones created in it are already in the people list."""
        listed = {i["url"] for i in self.data["interactive"]}
        rows = [self.marker_line(i) for i in self.data["marker"] if i["url"] not in listed]
        return capped(rows, self.args.max_items, self.search_url(f'is:issue label:"{self.args.marker_label}"'))

    def render(self):
        title = self.args.title or f"{self.args.org or ', '.join(self.repos)} daily update"
        out = [f"## {title}", f"Since {self.since.strftime('%a %d %b %H:%M UTC')}: {self.headline()}"]
        sections = [("People's issues: who asked for what", self.interactive()), ("Releases", self.releases()),
                    ("Automated work (merged PRs)", self.automated())]
        if self.args.marker_label:
            sections.append((f"Earlier chat requests updated ({self.args.marker_label})", self.marker()))
        for name, rows in sections:
            if rows:
                out += ["", f"**{name}**", *rows]
        if self.hidden:
            out += ["", f"_{self.hidden} security item(s) not shown._"]
        return cap_message("\n".join(out) + "\n")


def parse_args(argv):
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    scope = ap.add_mutually_exclusive_group(required=True)
    scope.add_argument("--repo", action="append", default=[], help="owner/repo (repeatable)")
    scope.add_argument("--org", default="", help="every non-archived repository of this organization or user")
    ap.add_argument("--hours", type=int, default=24, help="window length (default 24)")
    ap.add_argument("--marker-label", default="", help="label of chat-filed issues, e.g. nextcloud-talk")
    ap.add_argument("--requester-prefix", default="", help="requester label prefix on chat-filed issues, e.g. talk:")
    ap.add_argument("--title", default="", help="heading (default '<repo> daily update')")
    ap.add_argument("--group", action="append", default=[], type=parse_group, metavar="NAME=REGEX",
                    help="count automated PRs whose title matches REGEX as NAME (repeatable; first match wins)")
    ap.add_argument("--max-items", type=int, default=8, help="items per list before '… and N more'")
    ap.add_argument("--json", action="store_true", help="print the gathered data instead of Markdown")
    args = ap.parse_args(argv)
    if not all(REPO.match(r) for r in args.repo):
        ap.error("--repo must be owner/repo")
    if args.org and not OWNER.match(args.org):
        ap.error("--org must be a GitHub organization or user name")
    args.repos = list(dict.fromkeys(args.repo))  # --org fills this in main()
    if not 1 <= args.hours <= 24 * 31:
        ap.error("--hours must be between 1 and 744")
    return args


def main(argv=None):
    args = parse_args(argv)
    since = (datetime.now(timezone.utc) - timedelta(hours=args.hours)).replace(microsecond=0)
    try:
        if args.org:
            args.repos = owner_repos(args.org)
        data = gather(args.repos, since.strftime("%Y-%m-%dT%H:%M:%SZ"), args.marker_label or None)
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
