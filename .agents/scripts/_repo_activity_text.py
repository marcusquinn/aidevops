#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Pure filtering and text helpers for repo-activity-digest.py (no I/O)."""

import re

from _repo_activity_gather import HIDDEN_LABELS

HIDDEN = set(HIDDEN_LABELS)
TASK_PREFIX = re.compile(r"^((t\d+|GH#\d+)[:\s]\s*)+", re.IGNORECASE)
TYPE = re.compile(r"^(\w+)(\([^)]*\))?!?:\s*")
LISTS = ("merged", "people", "opened", "closed", "interactive", "marker")
MAX_UNITS = 30000  # chat-agent-post.mjs caps messages in UTF-16 code units
TRUNCATED = "\n…(truncated)\n"


def visible(items):
    return [i for i in items if not HIDDEN & set(i["labels"])]


def filtered(data):
    """Gathered data without security-labelled items (defence in depth: searches already exclude them)."""
    out = {k: visible(data.get(k, [])) for k in LISTS}
    dropped = sum(len(data.get(k, [])) - len(out[k]) for k in LISTS)
    out["releases"] = data["releases"]
    out["totals"] = dict(data["totals"], hidden=max(data["totals"].get("hidden", 0), dropped))
    return out


def utf16_units(text):
    return len(text.encode("utf-16-le")) // 2


def cap_message(text, limit=MAX_UNITS):
    """Text within limit UTF-16 units, cut on a character boundary with a truncation notice."""
    if utf16_units(text) <= limit:
        return text
    budget, used, cut = limit - utf16_units(TRUNCATED), 0, 0
    for cut, char in enumerate(text):
        used += 2 if ord(char) > 0xFFFF else 1
        if used > budget:
            break
    return text[:cut] + TRUNCATED


def is_unlabelled_human(item):
    return not item["bot"] and not any(x.startswith("origin:") for x in item["labels"])


def is_human(item):
    return "origin:interactive" in item["labels"] or is_unlabelled_human(item)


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


def counts_text(counter):
    return ", ".join(f"{n} {k}" for k, n in counter.most_common())


def capped(lines, limit, more_url=None):
    shown = lines[:limit]
    extra = len(lines) - len(shown)
    if extra > 0:
        shown.append(f"- … and {extra} more" + (f" ([see all]({more_url}))" if more_url else ""))
    return shown
