#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Automatic stranded-heading page breaks for Markdown, ODT and DOCX -> PDF.

Implements the automatic half of "Paged Layout" (tools/document/document-creation.md):
render a draft PDF, find H2/H3 headings left at the foot of a page with three
lines of text or fewer below them (while the section continues overleaf), insert
a page break before the heading (or before its parent when the two are adjacent),
and repeat until none is stranded.

Dependencies: python3 stdlib, soffice (LibreOffice), pdftotext (poppler);
pandoc only for Markdown input.

Usage: document-paginate.py INPUT --output OUT.pdf [options]
"""

import argparse
import html
import re
import shutil
import statistics
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path

DEFAULT_FOOTER = r"^Page \d+ of \d+$"
DOT_LEADER = re.compile(r"(?:\.\s?){3,}\s*\d+\s*$")
KEY_LEN = 28
BREAK_PREFIX = "AidevopsPB"
HEADING_RE = re.compile(r"<text:h\b([^>]*?)(?<!/)>(.*?)</text:h>", re.S)
TOC_RE = re.compile(r"<text:table-of-content\b.*?</text:table-of-content>", re.S)


def eprint(msg):
    print(msg, file=sys.stderr)


def norm(text):
    return re.sub(r"\s+", " ", html.unescape(text)).strip().casefold()


# --------------------------------------------------------------------------
# External tools
# --------------------------------------------------------------------------


def soffice_cmd():
    for name in ("soffice", "libreoffice"):
        if shutil.which(name):
            return name
    raise SystemExit("ERROR: LibreOffice (soffice) not found")


def lo_convert(src, fmt, outdir, profile):
    cmd = [
        soffice_cmd(),
        "--headless",
        "-env:UserInstallation=" + Path(profile).resolve().as_uri(),
        "--convert-to",
        fmt,
        "--outdir",
        str(outdir),
        str(src),
    ]
    res = subprocess.run(cmd, capture_output=True, text=True)
    out = Path(outdir) / (Path(src).stem + "." + fmt)
    if res.returncode != 0 or not out.is_file():
        raise SystemExit("ERROR: LibreOffice conversion to %s failed: %s" % (fmt, res.stderr.strip()))
    return out


def to_odt(src, work, profile):
    """Return a working ODT copy of the input (md, odt or docx)."""
    ext = src.suffix.lower().lstrip(".")
    dest = work / "doc.odt"
    if ext in ("md", "markdown"):
        if not shutil.which("pandoc"):
            raise SystemExit("ERROR: pandoc required for Markdown input")
        res = subprocess.run(["pandoc", str(src), "-o", str(dest)], capture_output=True, text=True)
        if res.returncode != 0:
            raise SystemExit("ERROR: pandoc failed: " + res.stderr.strip())
    elif ext == "odt":
        shutil.copyfile(src, dest)
    elif ext in ("docx", "doc"):
        tmp = work / "in"
        tmp.mkdir()
        local = tmp / ("doc." + ext)
        shutil.copyfile(src, local)
        shutil.move(str(lo_convert(local, "odt", tmp, profile)), dest)
    else:
        raise SystemExit("ERROR: unsupported input type: ." + ext + " (use md, odt or docx)")
    return dest


# --------------------------------------------------------------------------
# ODT content.xml
# --------------------------------------------------------------------------


def read_content(odt):
    with zipfile.ZipFile(odt) as z:
        return z.read("content.xml").decode("utf-8")


def write_content(odt, content):
    tmp = Path(str(odt) + ".tmp")
    with zipfile.ZipFile(odt) as zin, zipfile.ZipFile(tmp, "w") as zout:
        for item in zin.infolist():
            data = content.encode("utf-8") if item.filename == "content.xml" else zin.read(item.filename)
            comp = zipfile.ZIP_STORED if item.filename == "mimetype" else zipfile.ZIP_DEFLATED
            zout.writestr(zipfile.ZipInfo(item.filename, item.date_time), data, compress_type=comp)
    tmp.replace(odt)


def strip_tags(raw):
    return html.unescape(re.sub(r"<[^>]+>", "", raw.replace("<text:tab/>", " ")))


def list_headings(content):
    """H1-H3 headings outside any table of content, in document order."""
    toc_spans = [m.span() for m in TOC_RE.finditer(content)]
    out = []
    for m in HEADING_RE.finditer(content):
        if any(a <= m.start() < b for a, b in toc_spans):
            continue
        lvl = re.search(r'text:outline-level="(\d+)"', m.group(1))
        level = int(lvl.group(1)) if lvl else 1
        if level > 3:
            continue
        out.append({"level": level, "text": norm(strip_tags(m.group(2))), "start": m.start(), "end": m.end()})
    return out


def adjacent(content, prev, cur):
    """True when nothing but whitespace-level markup separates two headings."""
    between = content[prev["end"] : cur["start"]]
    return not re.search(r"<(text:p|text:list|table:table|draw:|text:section|text:table-of-content)\b", between)


def style_name_of(open_tag_attrs):
    m = re.search(r'text:style-name="([^"]*)"', open_tag_attrs)
    return m.group(1) if m else None


def has_break(content, heading):
    attrs = HEADING_RE.match(content, heading["start"]).group(1)
    name = style_name_of(attrs)
    if not name:
        return False
    if name.startswith(BREAK_PREFIX):
        return True
    m = re.search(r'<style:style\s+style:name="%s"[^>]*?>(.*?)</style:style>' % re.escape(name), content, re.S)
    return bool(m and re.search(r'fo:break-before="page"', m.group(1)))


def add_break(content, heading, counter):
    """Give the heading a derived paragraph style with break-before=page."""
    m = HEADING_RE.match(content, heading["start"])
    attrs = m.group(1)
    old = style_name_of(attrs)
    new = "%s%d" % (BREAK_PREFIX, counter)
    clone = re.search(
        r'<style:style\s+style:name="%s"[^>]*?(?:/>|>.*?</style:style>)' % re.escape(old or "\0"),
        content.split("</office:automatic-styles>")[0],
        re.S,
    )
    if clone:  # automatic style: clone it so the derived style keeps its properties
        block = clone.group(0).replace('style:name="%s"' % old, 'style:name="%s"' % new, 1)
        block = re.sub(r'\s*fo:break-before="[^"]*"', "", block)
        if "<style:paragraph-properties" in block:
            block = re.sub(r"<style:paragraph-properties", '<style:paragraph-properties fo:break-before="page"', block, 1)
        elif block.endswith("/>"):
            block = block[:-2] + '><style:paragraph-properties fo:break-before="page"/></style:style>'
        else:
            block = re.sub(r"(<style:style\b[^>]*>)", r'\1<style:paragraph-properties fo:break-before="page"/>', block, 1)
        style_xml = block
    else:
        parent = ' style:parent-style-name="%s"' % old if old else ""
        style_xml = (
            '<style:style style:name="%s" style:family="paragraph"%s>'
            '<style:paragraph-properties fo:break-before="page"/></style:style>' % (new, parent)
        )
    # Edit the heading first (it sits after the styles block), then insert the style.
    tag_old = "<text:h" + attrs + ">"
    if old:
        new_attrs = attrs.replace('text:style-name="%s"' % old, 'text:style-name="%s"' % new, 1)
    else:
        new_attrs = attrs + ' text:style-name="%s"' % new
    start = heading["start"]
    content = content[:start] + "<text:h" + new_attrs + ">" + content[start + len(tag_old) :]
    if "<office:automatic-styles/>" in content:
        content = content.replace("<office:automatic-styles/>", "<office:automatic-styles>" + style_xml + "</office:automatic-styles>", 1)
    else:
        content = content.replace("</office:automatic-styles>", style_xml + "</office:automatic-styles>", 1)
    root = re.search(r"<office:document-content\b[^>]*>", content)
    if root and "xmlns:fo=" not in root.group(0):
        content = content.replace("<office:document-content ", '<office:document-content xmlns:fo="urn:oasis:names:tc:opendocument:xmlns:xsl-fo-compatible:1.0" ', 1)
    return content


def fill_toc(content, pages):
    """Best effort: rewrite trailing page numbers of table-of-content entries."""
    keys = [(h["text"][:KEY_LEN], pages.get(i)) for i, h in enumerate(list_headings(content))]

    def fix_toc(block):
        ptr = 0

        def fix_para(pm):
            nonlocal ptr
            inner = pm.group(2)
            m = re.match(r"^(.*?)\s*(\d+)$", strip_tags(inner), re.S)
            if not m:
                return pm.group(0)
            title = norm(m.group(1))
            for j in range(ptr, len(keys)):
                key, page = keys[j]
                if page is not None and key and (title.startswith(key) or key.startswith(title[:KEY_LEN])):
                    ptr = j + 1
                    new_inner = re.sub(r"\d+((?:</[^>]+>)*)$", lambda mm: str(page) + mm.group(1), inner, count=1)
                    return pm.group(1) + new_inner + "</text:p>"
            return pm.group(0)

        return re.sub(r"(<text:p\b[^>]*>)(.*?)</text:p>", fix_para, block, flags=re.S)

    return TOC_RE.sub(lambda m: fix_toc(m.group(0)), content)


# --------------------------------------------------------------------------
# PDF analysis
# --------------------------------------------------------------------------


def pdf_pages(pdf, footer_pattern):
    """Return pages as lists of (yMin, yMax, text), footer removed, top to bottom.
    Pages recognised as contents pages are returned as None."""
    res = subprocess.run(["pdftotext", "-bbox-layout", str(pdf), "-"], capture_output=True, text=True)
    if res.returncode != 0:
        raise SystemExit("ERROR: pdftotext failed: " + res.stderr.strip())
    footer = re.compile(footer_pattern)
    pages = []
    for chunk in res.stdout.split("<page ")[1:]:
        lines = []
        for lm in re.finditer(r'<line xMin="([\d.]+)" yMin="([\d.]+)" xMax="[\d.]+" yMax="([\d.]+)">(.*?)</line>', chunk, re.S):
            words = [html.unescape(w) for w in re.findall(r"<word\b[^>]*>(.*?)</word>", lm.group(4), re.S)]
            lines.append((float(lm.group(2)), float(lm.group(3)), float(lm.group(1)), " ".join(words)))
        lines.sort(key=lambda t: (round(t[0], 1), t[2]))
        cut = next((i for i, t in enumerate(lines) if footer.match(t[3].strip())), None)
        if cut is not None:
            lines = lines[:cut]
        if sum(1 for t in lines if DOT_LEADER.search(t[3])) >= 3:
            pages.append(None)
        else:
            pages.append([(t[0], t[1], t[3]) for t in lines])
    return pages


def line_pitch(pages):
    diffs = []
    for lines in pages:
        if not lines:
            continue
        ys = [t[0] for t in lines]
        diffs.extend(b - a for a, b in zip(ys, ys[1:]) if 2 < b - a < 40)
    return statistics.median(diffs) if diffs else 15.5


def match_headings(headings, pages):
    """Match headings in order to the next line starting with their text.
    Returns a list of (page, first_idx, last_idx) or None per heading."""
    flat = [(p, i) for p, lines in enumerate(pages) if lines for i in range(len(lines))]
    ptr = 0
    out = []
    for h in headings:
        key = h["text"][:KEY_LEN]
        found = None
        for k in range(ptr, len(flat)):
            p, i = flat[k]
            ln = norm(pages[p][i][2])
            if key and (ln.startswith(key) or (len(ln) >= 4 and key.startswith(ln))):
                found = (p, i, k)
                break
        if not found:
            out.append(None)
            continue
        p, i, k = found
        last = i
        acc = norm(pages[p][i][2])
        while len(acc) < len(h["text"]) and last + 1 < len(pages[p]) and last - i < 3 and h["text"].startswith(acc):
            last += 1
            acc = norm(acc + " " + pages[p][last][2])
        out.append((p, i, last))
        ptr = k + 1
    return out


def find_stranded(headings, matches, pages, pitch):
    """Indices of stranded headings (H2/H3 only), in document order."""
    threshold = (4 - 0.5) * pitch
    last_page = max((p for p, lines in enumerate(pages) if lines), default=0)
    stranded = []
    for k, h in enumerate(headings):
        m = matches[k]
        if m is None or h["level"] not in (2, 3):
            continue
        page, first, last = m
        lines = pages[page]
        if first == 0:
            continue
        if lines[-1][1] - lines[last][1] >= threshold:
            continue
        nxt = next((j for j in range(k + 1, len(headings)) if matches[j] is not None), None)
        if nxt is None:
            if page == last_page:
                continue
        else:
            np_, ni, _ = matches[nxt]
            if np_ == page:
                continue
            if np_ == page + 1 and ni == 0 and headings[nxt]["level"] <= h["level"]:
                continue
        stranded.append(k)
    return stranded


# --------------------------------------------------------------------------
# Main loop
# --------------------------------------------------------------------------


def paginate(args):
    src = Path(args.input)
    if not src.is_file():
        raise SystemExit("ERROR: input not found: %s" % src)
    out_pdf = Path(args.output)
    work = Path(tempfile.mkdtemp(prefix="doc-paginate-"))
    try:
        profile = work / "profile"
        odt = to_odt(src, work, profile)
        content = read_content(odt)
        headings = list_headings(content)
        draft = lo_convert(odt, "pdf", work, profile)
        if not any(h["level"] in (2, 3) for h in headings):
            shutil.copyfile(draft, out_pdf)
            eprint("paginate: no H2/H3 headings; document left unchanged")
            finish(odt, out_pdf, args)
            return 0

        counter = 0
        moved = 0
        for npass in range(args.max_passes + 1):
            content = read_content(odt)
            headings = list_headings(content)
            pages = pdf_pages(draft, args.footer_pattern)
            matches = match_headings(headings, pages)
            pitch = args.line_height or line_pitch(pages)
            stranded = find_stranded(headings, matches, pages, pitch)
            target = None
            for k in stranded:
                t = k
                while t > 0 and headings[t - 1]["level"] < headings[t]["level"] and adjacent(content, headings[t - 1], headings[t]):
                    t -= 1
                if not has_break(content, headings[t]):
                    target = (k, t)
                    break
            if target is None or npass == args.max_passes:
                if target is not None:
                    eprint("paginate: reached %d passes; stopping" % args.max_passes)
                break
            counter += 1
            moved += 1
            k, t = target
            eprint("paginate: pass %d: page break before '%s'%s" % (npass + 1, headings[t]["text"], "" if t == k else " (parent of stranded '%s')" % headings[k]["text"]))
            write_content(odt, add_break(content, headings[t], counter))
            draft = lo_convert(odt, "pdf", work, profile)

        page_of = {i: m[0] + 1 for i, m in enumerate(matches) if m}
        filled = fill_toc(content, page_of)
        if filled != content:
            write_content(odt, filled)
            draft = lo_convert(odt, "pdf", work, profile)
            eprint("paginate: contents page numbers updated")
        shutil.copyfile(draft, out_pdf)
        eprint("paginate: %d break(s) inserted" % moved)
        finish(odt, out_pdf, args)
        return 0
    finally:
        shutil.rmtree(work, ignore_errors=True)


def finish(odt, out_pdf, args):
    if args.odt_output:
        shutil.copyfile(odt, args.odt_output)


def main():
    ap = argparse.ArgumentParser(description="Insert page breaks before stranded H2/H3 headings")
    ap.add_argument("input", help="Markdown, ODT or DOCX file")
    ap.add_argument("--output", "-o", required=True, help="output PDF path")
    ap.add_argument("--odt-output", help="also keep the paginated ODT at this path")
    ap.add_argument("--footer-pattern", default=DEFAULT_FOOTER, help="regex for the running footer line (default: %(default)s)")
    ap.add_argument("--line-height", type=float, default=0.0, help="body line pitch in pt (default: median of the draft)")
    ap.add_argument("--max-passes", type=int, default=12, help="maximum breaks inserted (default: 12)")
    return paginate(ap.parse_args())


if __name__ == "__main__":
    sys.exit(main())
