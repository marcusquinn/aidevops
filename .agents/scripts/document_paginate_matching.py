# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Exact heading matching and conservative running-header removal for PDFs."""

from collections import Counter

import document_paginate_odt as odt_xml
from document_paginate_tools import eprint


def heading_line(text, label):
    line = odt_xml.norm(text)
    prefix = odt_xml.norm(label) + " " if label else ""
    return line[len(prefix):] if prefix and line.startswith(prefix) else line


def heading_extent(heading_text, lines, first, label=""):
    """Index of the last line of a possibly wrapped heading."""
    last = first
    acc = heading_line(lines[first][2], label)
    while len(acc) < len(heading_text) and last + 1 < len(lines) and heading_text.startswith(acc):
        last += 1
        acc = odt_xml.norm(acc + " " + lines[last][2])
    return last


def find_line(heading, candidates, pages, ptr):
    label = heading.get("label", "")
    text = heading["text"]
    for k in range(ptr, len(candidates)):
        p, i = candidates[k]
        lines = pages[p]
        last = heading_extent(text, lines, i, label)
        joined = heading_line(lines[i][2], label) + " " + " ".join(t[2] for t in lines[i + 1:last + 1])
        if text and odt_xml.norm(joined) == text:
            return k, last
    return None


def match_headings(headings, pages):
    """Return (page, first_idx, last_idx) or None for each full heading text."""
    flat = [(p, i) for p, lines in enumerate(pages) if lines for i in range(len(lines))]
    ptr = 0
    out = []
    for h in headings:
        match = find_line(h, flat, pages, ptr)
        if match is None:
            out.append(None)
            if h["level"] in (2, 3):
                eprint("paginate: warning: heading '%s' was not matched in the PDF; skipped" % h["text"])
            continue
        k, last = match
        p, i = flat[k]
        out.append((p, i, last))
        ptr = k + last - i + 1
    return out


def strip_running_headers(pages, headings):
    """Remove repeated, separated first lines, never a document heading."""
    titles = {odt_xml.norm(h.get("label", "") + " " + h["text"]) for h in headings}
    candidates = {}
    for p, lines in enumerate(pages):
        if lines and len(lines) > 1 and lines[1][0] - lines[0][1] >= 20:
            key = (round(lines[0][0], 1), odt_xml.norm(lines[0][2]))
            if key[1] not in titles:
                candidates[p] = key
    counts = Counter(candidates.values())
    return [lines[1:] if p in candidates and counts[candidates[p]] >= 2 else lines for p, lines in enumerate(pages)]
