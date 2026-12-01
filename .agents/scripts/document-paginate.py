#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Automatic stranded-heading page breaks for Markdown, ODT and DOCX -> PDF.

Implements the automatic half of "Paged Layout" (tools/document/document-creation.md):
render a draft PDF, find H2/H3 headings left at the foot of a page with three
lines of text or fewer below them (while the section continues overleaf), insert
a page break before the heading (or before its parent when the two are adjacent),
and repeat until none is stranded. ODT XML handling: document_paginate_odt.py.

Dependencies: python3 stdlib, soffice (LibreOffice), pdftotext (poppler);
pandoc only for Markdown input.

Usage: document-paginate.py INPUT --output OUT.pdf [options]
"""

import argparse
import html
import math
import re
import shutil
import statistics
import sys
import tempfile
from collections import namedtuple
from pathlib import Path

import document_paginate_numbering as numbering
import document_paginate_odt as odt_xml
from document_paginate_tools import eprint, lo_convert, run_tool, to_odt

DEFAULT_FOOTER = r"^Page \d+ of \d+$"
DOT_LEADER = re.compile(r"(?:\.\s?){3,}\s*\d+\s*$")
LINE_RE = re.compile(r'<line xMin="([\d.]+)" yMin="([\d.]+)" xMax="[\d.]+" yMax="([\d.]+)">(.*?)</line>', re.S)
KEY_LEN = odt_xml.KEY_LEN

# Per-run paths: working ODT, scratch dir, LibreOffice profile, output PDF.
Workspace = namedtuple("Workspace", "odt work profile output")


# --------------------------------------------------------------------------
# PDF analysis
# --------------------------------------------------------------------------


def parse_page(chunk, footer):
    """One page of pdftotext -bbox-layout output -> [(yMin, yMax, text)], or None for a contents page."""
    lines = []
    for lm in LINE_RE.finditer(chunk):
        words = [html.unescape(w) for w in re.findall(r"<word\b[^>]*>(.*?)</word>", lm.group(4), re.S)]
        lines.append((float(lm.group(2)), float(lm.group(3)), float(lm.group(1)), " ".join(words)))
    lines.sort(key=lambda t: (round(t[0], 1), t[2]))
    cut = next((i for i, t in enumerate(lines) if footer.match(t[3].strip())), len(lines))
    lines = lines[:cut]
    if sum(1 for t in lines if DOT_LEADER.search(t[3])) >= 3:
        return None
    return [(t[0], t[1], t[3]) for t in lines]


def pdf_pages(pdf, footer_pattern):
    res = run_tool(["pdftotext", "-bbox-layout", str(pdf), "-"])
    if res.returncode != 0:
        raise SystemExit("ERROR: pdftotext failed: " + res.stderr.strip())
    footer = re.compile(footer_pattern)
    return [parse_page(chunk, footer) for chunk in res.stdout.split("<page ")[1:]]


def line_pitch(pages):
    diffs = []
    for lines in pages:
        ys = [t[0] for t in lines or []]
        diffs.extend(b - a for a, b in zip(ys, ys[1:]) if 2 < b - a < 40)
    return statistics.median(diffs) if diffs else 15.5


def heading_extent(heading_text, lines, first, label=""):
    """Index of the last line of a (possibly wrapped) heading starting at `first`."""
    last = first
    acc = heading_line(lines[first][2], label)
    while len(acc) < len(heading_text) and last + 1 < len(lines) and last - first < 3 and heading_text.startswith(acc):
        last += 1
        acc = odt_xml.norm(acc + " " + lines[last][2])
    return last


def heading_line(text, label):
    line = odt_xml.norm(text)
    prefix = odt_xml.norm(label) + " " if label else ""
    return line[len(prefix):] if prefix and line.startswith(prefix) else line


def find_line(key, texts, ptr, label=""):
    for k in range(ptr, len(texts)):
        ln = heading_line(texts[k], label)
        if key and (ln.startswith(key) or (len(ln) >= 4 and key.startswith(ln))):
            return k
    return None


def match_headings(headings, pages):
    """Match headings in order to the next line starting with their text.
    Returns (page, first_idx, last_idx) or None per heading."""
    flat = [(p, i) for p, lines in enumerate(pages) if lines for i in range(len(lines))]
    texts = [pages[p][i][2] for p, i in flat]
    ptr = 0
    out = []
    for h in headings:
        label = h.get("label", "")
        k = find_line(h["text"][:KEY_LEN], texts, ptr, label)
        if k is None:
            out.append(None)
            continue
        p, i = flat[k]
        out.append((p, i, heading_extent(h["text"], pages[p], i, label)))
        ptr = k + 1
    return out


def section_continues(k, headings, matches, last_page):
    """True when the section under heading k runs onto a following page."""
    page = matches[k][0]
    nxt = next((j for j in range(k + 1, len(headings)) if matches[j] is not None), None)
    if nxt is None:
        return page != last_page
    np_, ni, _ = matches[nxt]
    if np_ == page:
        return False
    return not (np_ == page + 1 and ni == 0 and headings[nxt]["level"] <= headings[k]["level"])


def find_stranded(headings, matches, pages, pitch):
    """Indices of stranded headings (H2/H3 only), in document order."""
    threshold = (4 - 0.5) * pitch
    last_page = max((p for p, lines in enumerate(pages) if lines), default=0)
    stranded = []
    for k, h in enumerate(headings):
        m = matches[k]
        if m is None or h["level"] not in (2, 3) or m[1] == 0:
            continue
        lines = pages[m[0]]
        if lines[-1][1] - lines[m[2]][1] < threshold and section_continues(k, headings, matches, last_page):
            stranded.append(k)
    return stranded


# --------------------------------------------------------------------------
# Main loop
# --------------------------------------------------------------------------


def break_target(content, headings, stranded):
    """(stranded_idx, heading_idx_to_break) for the first stranded heading still unbroken."""
    for k in stranded:
        t = k
        while t > 0 and headings[t - 1]["level"] < headings[t]["level"] and odt_xml.adjacent(content, headings[t - 1], headings[t]):
            t -= 1
        if not odt_xml.has_break(content, headings[t]):
            return k, t
    return None


def analyse(odt, draft, args):
    content = odt_xml.read_content(odt)
    headings = numbering.numbered_headings(odt, content)
    pages = pdf_pages(draft, args.footer_pattern)
    matches = match_headings(headings, pages)
    stranded = find_stranded(headings, matches, pages, args.line_height or line_pitch(pages))
    if stranded and break_target(content, headings, stranded) is None:
        for k in stranded:
            eprint("paginate: warning: heading '%s' is still stranded; no further break can be added" % headings[k]["text"])
    return content, headings, matches, break_target(content, headings, stranded)


def describe_move(npass, headings, target):
    k, t = target
    suffix = "" if t == k else " (parent of stranded '%s')" % headings[k]["text"]
    return "paginate: pass %d: page break before '%s'%s" % (npass, headings[t]["text"], suffix)


def refine(ws, draft, args):
    """Insert breaks until no heading is stranded. Returns (draft, content, matches, moved)."""
    odt = ws.odt
    moved = 0
    counter = odt_xml.break_counter(odt_xml.read_content(odt))
    while True:
        content, headings, matches, target = analyse(odt, draft, args)
        if target is None:
            return draft, content, matches, moved
        if moved >= args.max_passes:
            eprint("paginate: reached %d passes; stopping" % args.max_passes)
            return draft, content, matches, moved
        moved += 1
        counter += 1
        eprint(describe_move(moved, headings, target))
        odt_xml.write_content(odt, odt_xml.add_break(content, headings[target[1]], counter))
        draft = lo_convert(odt, "pdf", ws.work, ws.profile)


def finalise(ws, draft, content, matches):
    page_of = {i: m[0] + 1 for i, m in enumerate(matches) if m}
    filled = odt_xml.fill_toc(content, page_of)
    if filled != content:
        odt_xml.write_content(ws.odt, filled)
        draft = lo_convert(ws.odt, "pdf", ws.work, ws.profile)
        eprint("paginate: contents page numbers updated")
    shutil.copyfile(draft, ws.output)


def paginate(args):
    src = Path(args.input)
    if not src.is_file():
        raise SystemExit("ERROR: input not found: %s" % src)
    work = Path(tempfile.mkdtemp(prefix="doc-paginate-"))
    try:
        profile = work / "profile"
        ws = Workspace(to_odt(src, work, profile), work, profile, args.output)
        draft = lo_convert(ws.odt, "pdf", work, profile)
        headings = odt_xml.list_headings(odt_xml.read_content(ws.odt))
        if not any(h["level"] in (2, 3) for h in headings):
            shutil.copyfile(draft, args.output)
            eprint("paginate: no H2/H3 headings; document left unchanged")
        else:
            draft, content, matches, moved = refine(ws, draft, args)
            finalise(ws, draft, content, matches)
            eprint("paginate: %d break(s) inserted" % moved)
        if args.odt_output:
            shutil.copyfile(ws.odt, args.odt_output)
        return 0
    finally:
        shutil.rmtree(work, ignore_errors=True)


def non_negative_int(value):
    number = int(value)
    if number < 0:
        raise argparse.ArgumentTypeError("must be >= 0")
    return number


def non_negative_float(value):
    number = float(value)
    if not math.isfinite(number) or number < 0:
        raise argparse.ArgumentTypeError("must be finite and >= 0")
    return number


def main():
    ap = argparse.ArgumentParser(description="Insert page breaks before stranded H2/H3 headings")
    ap.add_argument("input", help="Markdown, ODT or DOCX file")
    ap.add_argument("--output", "-o", required=True, help="output PDF path")
    ap.add_argument("--odt-output", help="also keep the paginated ODT at this path")
    ap.add_argument("--footer-pattern", default=DEFAULT_FOOTER, help="regex for the running footer line (default: %(default)s)")
    ap.add_argument("--line-height", type=non_negative_float, default=0.0, help="body line pitch in pt (default: median of the draft)")
    ap.add_argument("--max-passes", type=non_negative_int, default=12, help="maximum breaks inserted (default: 12)")
    return paginate(ap.parse_args())


if __name__ == "__main__":
    sys.exit(main())
