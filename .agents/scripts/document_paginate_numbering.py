# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Outline-label numbering for document-paginate.py (stdlib only)."""

import re
import zipfile
from xml.parsers import expat

import document_paginate_odt as odt_xml

ROMAN = (
    (1000, "M"), (900, "CM"), (500, "D"), (400, "CD"), (100, "C"), (90, "XC"),
    (50, "L"), (40, "XL"), (10, "X"), (9, "IX"), (5, "V"), (4, "IV"), (1, "I"),
)
NS = {
    "text": "urn:oasis:names:tc:opendocument:xmlns:text:1.0",
    "style": "urn:oasis:names:tc:opendocument:xmlns:style:1.0",
}


def _alpha(value):
    result = ""
    while value > 0:
        value, digit = divmod(value - 1, 26)
        result = chr(ord("a") + digit) + result
    return result


def _roman(value):
    result = ""
    for n, letters in ROMAN:
        count, value = divmod(value, n)
        result += letters * count
    return result


def _number(value, fmt):
    if fmt == "1":
        return str(value)
    if fmt in ("a", "A"):
        return _alpha(value).upper() if fmt == "A" else _alpha(value)
    if fmt in ("i", "I"):
        return _roman(value).lower() if fmt == "i" else _roman(value)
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


def _reject_xml_declaration(*_args):
    raise ValueError("DTD and entity declarations are not allowed in ODT styles")


def _parse_outline_rules(data):
    """Read only outline rules; reject DTDs/entities before any expansion."""
    rules = {}
    stack = []
    outline = NS["text"] + "}outline-style"
    level_style = NS["text"] + "}outline-level-style"

    def start(name, attrs):
        if name == level_style and stack and stack[-1] == outline:
            attrs = {key.rsplit("}", 1)[-1]: value for key, value in attrs.items()}
            rules[int(attrs["level"])] = attrs
        stack.append(name)

    parser = expat.ParserCreate(namespace_separator="}")
    parser.StartDoctypeDeclHandler = _reject_xml_declaration
    parser.EntityDeclHandler = _reject_xml_declaration
    parser.ExternalEntityRefHandler = _reject_xml_declaration
    parser.StartElementHandler = start
    parser.EndElementHandler = lambda _name: stack.pop()
    try:
        parser.Parse(data, True)
    except (ValueError, expat.ExpatError) as exc:
        raise SystemExit("ERROR: unsafe or invalid ODT styles.xml: %s" % exc) from exc
    return rules


def _outline_rules(odt):
    """Outline level rules from styles.xml, or None when the file has none."""
    with zipfile.ZipFile(odt) as archive:
        if "styles.xml" not in archive.namelist():
            return None
        return _parse_outline_rules(archive.read("styles.xml"))


def _label(rules, counts, level):
    rule = rules.get(level, {})
    first = max(1, level - int(rule.get("display-levels", "1")) + 1)
    parts = []
    for n in range(first, level + 1):
        rule = rules.get(n, {})
        parts.append(_number(counts[n] or int(rule.get("start-value", "1")), rule.get("num-format", "")))
    return rule.get("num-prefix", "") + ".".join(p for p in parts if p) + rule.get("num-suffix", "")


def numbered_headings(odt, content):
    """Attach each heading's own outline label, not a generic numeric prefix."""
    headings = odt_xml.list_headings(content)
    rules = _outline_rules(odt)
    if rules is None:
        return headings
    counts = [0] * 11
    for heading in headings:
        level = heading["level"]
        attrs = odt_xml.HEADING_RE.match(content, heading["start"]).group(1)
        if 'text:is-list-header="true"' in attrs:
            continue
        rule = rules.get(level, {})
        _advance_outline(counts, level, attrs, rule)
        if rule.get("num-format"):
            heading["label"] = _label(rules, counts, level)
    return headings
