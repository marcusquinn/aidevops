# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Text helpers for email-thread-export.py: .emlx parsing and de-quoting."""

import email
import email.policy
import html as htmlmod
import re
from html.parser import HTMLParser
from pathlib import Path

WROTE_END = re.compile(r"wrote:\s*$", re.I)
ORIGINAL_MARKER = re.compile(r"^\s*-{2,}\s*(Original Message|Forwarded message)\s*-{2,}\s*$", re.I)
FROM_LINE = re.compile(r"^\s*From:\s*\S", re.I)
SENT_LINE = re.compile(r"^\s*(Sent|Date):", re.I)
SIGNOFF = re.compile(r"^\s*Sent from my (iPhone|iPad|Mac).*$", re.I)


def _is_attribution(lines, i):
    """True when line i starts a quoted-history attribution block."""
    line = lines[i]
    if ORIGINAL_MARKER.match(line):
        return True
    if line.lstrip().lower().startswith("on "):
        nxt = lines[i + 1].strip() if i + 1 < len(lines) else ""
        if WROTE_END.search(line):
            return True
        joined = (line.strip() + " " + nxt).strip()
        return len(joined) < 300 and bool(WROTE_END.search(joined))
    if FROM_LINE.match(line):
        return any(SENT_LINE.match(w) for w in lines[i + 1 : i + 6])
    return False


def _prefixed_attribution_span(lines, i):
    """Line count of an 'On ... wrote:' attribution followed by '>' quotes, else None."""
    if not lines[i].lstrip().lower().startswith("on "):
        return None
    span = 1 if WROTE_END.search(lines[i]) else 2
    if i + span < len(lines) and lines[i + span].startswith(">"):
        return span
    return None


def strip_quoted(text):
    """Keep new text only: cut at the first attribution/header block, drop '>' lines."""
    lines = text.replace("\r\n", "\n").replace("\r", "\n").split("\n")
    out = []
    skip = 0
    for i, line in enumerate(lines):
        if skip:
            skip -= 1
            continue
        if _is_attribution(lines, i):
            span = _prefixed_attribution_span(lines, i)
            if span is None:
                break
            skip = span - 1
            continue
        if not line.startswith(">"):
            out.append(line)
    while out and (not out[-1].strip() or SIGNOFF.match(out[-1])):
        out.pop()
    return "\n".join(out).strip()


class _BlockquoteDropper(HTMLParser):
    """Re-emit markup minus complete (nested) blockquote subtrees."""

    def __init__(self):
        super().__init__(convert_charrefs=False)
        self.depth = 0
        self.parts = []

    def handle_starttag(self, tag, attrs):
        if tag == "blockquote":
            self.depth += 1
        elif not self.depth:
            self.parts.append(self.get_starttag_text())

    def handle_startendtag(self, tag, attrs):
        if not self.depth:
            self.parts.append(self.get_starttag_text())

    def handle_endtag(self, tag):
        if tag == "blockquote":
            self.depth = max(0, self.depth - 1)
        elif not self.depth:
            self.parts.append(f"</{tag}>")

    def handle_data(self, data):
        if not self.depth:
            self.parts.append(data)

    def handle_entityref(self, name):
        if not self.depth:
            self.parts.append(f"&{name};")

    def handle_charref(self, name):
        if not self.depth:
            self.parts.append(f"&#{name};")


def _drop_blockquotes(raw):
    parser = _BlockquoteDropper()
    parser.feed(raw)
    parser.close()
    return "".join(parser.parts)


def html_to_text(raw):
    raw = re.sub(r"(?is)<(script|style).*?>.*?</\1>", "", raw)
    raw = _drop_blockquotes(raw)
    raw = re.sub(r"(?i)<br\s*/?>|</p>|</div>|</tr>|</li>", "\n", raw)
    raw = re.sub(r"(?s)<[^>]+>", "", raw)
    return re.sub(r"\n{3,}", "\n\n", htmlmod.unescape(raw))


def read_emlx(path: Path):
    raw = path.read_bytes()
    nl = raw.find(b"\n")
    try:
        length = int(raw[:nl].strip())
        body = raw[nl + 1 : nl + 1 + length]
    except ValueError:
        body = raw
    return email.message_from_bytes(body, policy=email.policy.default)


def message_text(msg):
    """Return (text, has_body)."""
    found_empty = False
    for pref, conv in (("plain", str), ("html", html_to_text)):
        part = msg.get_body(preferencelist=(pref,))
        if part is None:
            continue
        try:
            text = conv(part.get_content())
        except (LookupError, ValueError, KeyError):
            continue
        if text.strip():
            return text, True
        found_empty = True
    return "", found_empty
