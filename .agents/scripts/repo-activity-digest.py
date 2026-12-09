#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""repo-activity-digest.py: read-only daily activity digest of one GitHub repository.

Prints Markdown sized for one chat message: releases, work merged by people
(origin:interactive) and by automation (grouped by conventional type), issue flow, who did
what on origin:interactive issues, chat-filed issues (--marker-label) and search links for
the window. Items labelled security/security-review are left out.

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

from _repo_activity_gather import GatherError, gather

REPO = re.compile(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$")
HIDDEN = {"security", "security-review"}
TASK_PREFIX = re.compile(r"^((t\d+|GH#\d+)[:\s]\s*)+", re.IGNORECASE)
TYPE = re.compile(r"^(\w+)(\([^)]*\))?!?:\s*")
TYPE_NAMES = {"feat": "features", "fix": "fixes", "perf": "performance", "refactor": "refactors", "docs": "docs",
              "test": "tests", "ci": "CI", "chore": "chores", "build": "build", "style": "style"}
HIGHLIGHT_TYPES = ("feat", "fix")
LISTS = ("merged", "opened", "closed", "interactive", "marker")
MAX_CHARS = 30000


def visible(items):
    return [i for i in items if not HIDDEN & set(i["labels"])]


def is_human(item):
    labels = set(item["labels"])
    if "origin:interactive" in labels:
        return True
    return not item["bot"] and not any(x.startswith("origin:") for x in labels)


def bare_title(title):
    """Title without task-ID prefixes (t123:, GH#123:)."""
    return TASK_PREFIX.sub("", title).strip()


def kind_of(title):
    m = TYPE.match(bare_title(title))
    return m.group(1).lower() if m else "other"


def link(item):
    return f"[#{item['number']}]({item['url']})"


def clean_title(title, limit=90):
    title = TYPE.sub("", bare_title(title)).strip()
    return title if len(title) <= limit else title[: limit - 1] + "…"


def parse_group(spec):
    name, sep, pattern = spec.partition("=")
    if not sep or not name.strip():
        raise argparse.ArgumentTypeError("--group must be NAME=REGEX")
    try:
        return name.strip(), re.compile(pattern, re.IGNORECASE)
    except re.error as err:
        raise argparse.ArgumentTypeError(f"--group {name}: {err}") from err


def counts_text(counter):
    return ", ".join(f"{n} {k}" for k, n in counter.most_common())


def capped(lines, limit, more_url=None):
    shown = lines[:limit]
    extra = len(lines) - len(shown)
    if extra > 0:
        shown.append(f"- … and {extra} more" + (f" ([see all]({more_url}))" if more_url else ""))
    return shown


class Digest:
    def __init__(self, args, data, since):
        self.args = args
        self.data = {k: visible(data[k]) for k in LISTS}
        self.hidden = sum(len(data[k]) - len(self.data[k]) for k in LISTS)
        self.totals = data["totals"]
        self.data["releases"] = data["releases"]
        self.since = since
        self.since_iso = since.strftime("%Y-%m-%dT%H:%M:%SZ")  # GitHub's timestamp format, so strings compare

    def search_url(self, query):
        return f"https://github.com/{self.args.repo}/issues?q={quote_plus(query)}"

    def group_of(self, item):
        """A --group name matching the title, else its conventional-commit type."""
        title = bare_title(item["title"])
        name = next((n for n, rx in self.args.group if rx.search(title)), None)
        return name or TYPE_NAMES.get(kind_of(title), "other")

    def headline(self):
        people = sum(1 for p in self.data["merged"] if is_human(p))
        merged = self.totals.get("merged", len(self.data["merged"]))
        parts = [f"**{merged}** PRs merged ({people} by people, {merged - people} automated)",
                 f"**{self.totals.get('opened', 0)}** issues opened", f"**{self.totals.get('closed', 0)}** closed"]
        if self.data["releases"]:
            parts.append(f"**{len(self.data['releases'])}** release(s)")
        return ", ".join(parts) + "."

    def releases(self):
        return [f"- [{r['name']}]({r['url']})" for r in self.data["releases"]]

    def people_merged(self):
        rows = [f"- {link(p)} {clean_title(p['title'])} (@{p['author']})" for p in self.data["merged"] if is_human(p)]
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
        people = len(self.data["merged"]) - len(auto)
        if len(auto) < self.totals.get("merged", 0) - people:
            rows.append(f"- (counts cover the latest {len(auto)} automated PRs)")
        rows.append(f"- [All merged PRs]({self.search_url(f'is:pr is:merged merged:>={self.since_iso}')})")
        return rows

    @staticmethod
    def closed_how(issue):
        pr = issue["closedByPr"]
        if pr:
            return f"closed by PR [#{pr['number']}]({pr['url']}) (@{(pr.get('author') or {}).get('login', 'ghost')})"
        reason = " as not planned" if issue.get("stateReason") == "NOT_PLANNED" else ""
        return f"closed by @{issue['closedBy'] or 'unknown'}{reason}"

    @staticmethod
    def open_how(issue):
        status = next((x[7:] for x in issue["labels"] if x.startswith("status:")), "open")
        return status + (f", assigned @{', @'.join(issue['assignees'])}" if issue["assignees"] else "")

    def interactive_line(self, issue):
        if issue["state"] == "CLOSED" and (issue.get("closedAt") or "") >= self.since_iso:
            how = self.closed_how(issue)
        elif issue["createdAt"] >= self.since_iso:
            how = f"opened by @{issue['author']}"
        else:
            how = self.open_how(issue)
        return f"- {link(issue)} {clean_title(issue['title'])}: {how}"

    def interactive(self):
        rows = [self.interactive_line(i) for i in self.data["interactive"]]
        return capped(rows, self.args.max_items * 2, self.search_url(f"is:issue label:origin:interactive updated:>={self.since_iso}"))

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
        text = "\n".join(out) + "\n"
        return text if len(text) <= MAX_CHARS else text[: MAX_CHARS - 20] + "\n…(truncated)\n"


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
        json.dump(data, sys.stdout, indent=1)
        sys.stdout.write("\n")
        return 0
    sys.stdout.write(Digest(args, data, since).render())
    return 0


if __name__ == "__main__":
    sys.exit(main())
