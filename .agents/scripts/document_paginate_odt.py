# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""ODT content.xml helpers for document-paginate.py (stdlib only)."""

import html
import re
import zipfile
import xml.etree.ElementTree as ET
from pathlib import Path

KEY_LEN = 28
BREAK_PREFIX = "AidevopsPB"
FO_NS = "urn:oasis:names:tc:opendocument:xmlns:xsl-fo-compatible:1.0"
BREAK_PROP = '<style:paragraph-properties fo:break-before="page"'
HEADING_RE = re.compile(r"<text:h\b([^>]*?)(?<!/)>(.*?)</text:h>", re.S)
TOC_RE = re.compile(r"<text:table-of-content\b.*?</text:table-of-content>", re.S)
CONTENT_RE = re.compile(r"<(text:p|text:list|table:table|draw:|text:section|text:table-of-content)\b")


def norm(text):
    return re.sub(r"\s+", " ", html.unescape(text)).strip().casefold()


def strip_tags(raw):
    return html.unescape(re.sub(r"<[^>]+>", "", raw.replace("<text:tab/>", " ")))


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


def _heading_entry(m):
    lvl = re.search(r'text:outline-level="(\d+)"', m.group(1))
    return {
        "level": int(lvl.group(1)) if lvl else 1,
        "text": norm(strip_tags(m.group(2))),
        "start": m.start(),
        "end": m.end(),
    }


def list_headings(content):
    """H1-H3 headings outside any table of content, in document order."""
    toc_spans = [m.span() for m in TOC_RE.finditer(content)]
    entries = [_heading_entry(m) for m in HEADING_RE.finditer(content)]
    return [e for e in entries if e["level"] <= 3 and not any(a <= e["start"] < b for a, b in toc_spans)]


def _number(value, fmt):
    if fmt == "1":
        return str(value)
    if fmt in ("a", "A"):
        result = ""
        while value > 0:
            value, digit = divmod(value - 1, 26)
            result = chr(ord("a") + digit) + result
        return result.upper() if fmt == "A" else result
    if fmt in ("i", "I"):
        result = ""
        for n, letters in ((1000, "M"), (900, "CM"), (500, "D"), (400, "CD"), (100, "C"), (90, "XC"), (50, "L"), (40, "XL"), (10, "X"), (9, "IX"), (5, "V"), (4, "IV"), (1, "I")):
            count, value = divmod(value, n)
            result += letters * count
        return result.lower() if fmt == "i" else result
    return ""


def _advance_outline(counts, level, attrs, rule):
    start = re.search(r'text:start-value="(\d+)"', attrs)
    if start:
        counts[level] = int(start.group(1))
    elif 'text:restart-numbering="true"' in attrs or not counts[level]:
        counts[level] = int(rule.get("start-value", "1"))
    else:
        counts[level] += 1
    counts[level + 1:] = [0] * (10 - level)


def numbered_headings(odt, content):
    """Attach each heading's own outline label, not a generic numeric prefix."""
    headings = list_headings(content)
    with zipfile.ZipFile(odt) as archive:
        if "styles.xml" not in archive.namelist():
            return headings
        root = ET.fromstring(archive.read("styles.xml"))
    ns = {
        "text": "urn:oasis:names:tc:opendocument:xmlns:text:1.0",
        "style": "urn:oasis:names:tc:opendocument:xmlns:style:1.0",
    }
    rules = {}
    for rule in root.findall(".//text:outline-style/text:outline-level-style", ns):
        attrs = {key.rsplit("}", 1)[-1]: value for key, value in rule.attrib.items()}
        rules[int(attrs["level"])] = attrs
    counts = [0] * 11
    for heading in headings:
        level = heading["level"]
        attrs = HEADING_RE.match(content, heading["start"]).group(1)
        if 'text:is-list-header="true"' in attrs:
            continue
        rule = rules.get(level, {})
        _advance_outline(counts, level, attrs, rule)
        if not rule.get("num-format"):
            continue
        first = max(1, level - int(rule.get("display-levels", "1")) + 1)
        parts = [_number(counts[n] or int(rules.get(n, {}).get("start-value", "1")), rules.get(n, {}).get("num-format", "")) for n in range(first, level + 1)]
        heading["label"] = rule.get("num-prefix", "") + ".".join(p for p in parts if p) + rule.get("num-suffix", "")
    return headings


def break_counter(content):
    suffixes = re.findall(r'style:name="%s(\d+)"' % re.escape(BREAK_PREFIX), content)
    return max((int(value) for value in suffixes), default=0)


def adjacent(content, prev, cur):
    """True when no body content separates two headings."""
    return not CONTENT_RE.search(content[prev["end"] : cur["start"]])


def style_name_of(attrs):
    m = re.search(r'text:style-name="([^"]*)"', attrs)
    return m.group(1) if m else None


def _style_block(content, name):
    pattern = r'<style:style\s+style:name="%s"[^>]*?(?:/>|>.*?</style:style>)' % re.escape(name)
    return re.search(pattern, content, re.S)


def has_break(content, heading):
    name = style_name_of(HEADING_RE.match(content, heading["start"]).group(1))
    if not name:
        return False
    if name.startswith(BREAK_PREFIX):
        return True
    block = _style_block(content, name)
    return bool(block and 'fo:break-before="page"' in block.group(0))


def _with_break(block):
    """Add break-before=page to a cloned style block."""
    block = re.sub(r'\s*fo:break-before="[^"]*"', "", block)
    if "<style:paragraph-properties" in block:
        return block.replace("<style:paragraph-properties", BREAK_PROP, 1)
    if block.endswith("/>"):
        return block[:-2] + "><style:paragraph-properties fo:break-before=\"page\"/></style:style>"
    return re.sub(r"(<style:style\b[^>]*>)", r"\1" + BREAK_PROP + "/>", block, 1)


def _derived_style(content, old, new):
    clone = _style_block(content, old) if old else None
    if clone:  # automatic style: clone it so the derived style keeps its properties
        return _with_break(clone.group(0).replace('style:name="%s"' % old, 'style:name="%s"' % new, 1))
    parent = ' style:parent-style-name="%s"' % old if old else ""
    return '<style:style style:name="%s" style:family="paragraph"%s>%s/></style:style>' % (new, parent, BREAK_PROP)


def _insert_style(content, style_xml):
    empty = "<office:automatic-styles/>"
    if empty in content:
        return content.replace(empty, "<office:automatic-styles>" + style_xml + "</office:automatic-styles>", 1)
    return content.replace("</office:automatic-styles>", style_xml + "</office:automatic-styles>", 1)


def _ensure_fo_namespace(content):
    root = re.search(r"<office:document-content\b[^>]*>", content)
    if root and "xmlns:fo=" not in root.group(0):
        content = content.replace("<office:document-content ", '<office:document-content xmlns:fo="%s" ' % FO_NS, 1)
    return content


def add_break(content, heading, counter):
    """Give the heading a derived paragraph style with break-before=page."""
    attrs = HEADING_RE.match(content, heading["start"]).group(1)
    old = style_name_of(attrs)
    new = "%s%d" % (BREAK_PREFIX, counter)
    style_xml = _derived_style(content, old, new)
    if old:
        new_attrs = attrs.replace('text:style-name="%s"' % old, 'text:style-name="%s"' % new, 1)
    else:
        new_attrs = attrs + ' text:style-name="%s"' % new
    start = heading["start"]
    # The heading sits after the styles block: edit it first so offsets stay valid.
    content = content[:start] + "<text:h" + new_attrs + ">" + content[start + len("<text:h" + attrs + ">") :]
    return _ensure_fo_namespace(_insert_style(content, style_xml))


def _toc_para_fixer(keys):
    state = {"ptr": 0}

    def fix(pm):
        inner = pm.group(2)
        m = re.match(r"^(.*?)\s*(\d+)$", strip_tags(inner), re.S)
        if not m:
            return pm.group(0)
        title = norm(m.group(1))
        for j in range(state["ptr"], len(keys)):
            key, page = keys[j]
            if page is not None and key and (title.startswith(key) or key.startswith(title[:KEY_LEN])):
                state["ptr"] = j + 1
                new_inner = re.sub(r"\d+((?:</[^>]+>)*)$", lambda mm: str(page) + mm.group(1), inner, count=1)
                return pm.group(1) + new_inner + "</text:p>"
        return pm.group(0)

    return fix


def fill_toc(content, pages):
    """Best effort: rewrite trailing page numbers of table-of-content entries."""
    keys = [(h["text"][:KEY_LEN], pages.get(i)) for i, h in enumerate(list_headings(content))]

    def fix_toc(block):
        return re.sub(r"(<text:p\b[^>]*>)(.*?)</text:p>", _toc_para_fixer(keys), block.group(0), flags=re.S)

    return TOC_RE.sub(fix_toc, content)
