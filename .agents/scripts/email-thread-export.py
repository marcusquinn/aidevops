#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Export one Apple Mail conversation (by address/subject/conversation id) to
chronological, de-quoted markdown plus a manifest.

The Envelope Index is opened read-only. Bodies are never printed to stdout.
PDF rendering is done by the calling shell wrapper (pandoc).
"""

import argparse
import datetime as dt
import email
import email.policy
import email.utils
import hashlib
import os
import re
import sqlite3
import subprocess
import sys
from pathlib import Path

QUOTE_MARKERS = [
    re.compile(r"^\s*On .{5,200}wrote:\s*$", re.I),
    re.compile(r"^\s*On .{5,200}$", re.I),  # wrapped "On ... \n wrote:"
    re.compile(r"^\s*-{2,}\s*Original Message\s*-{2,}\s*$", re.I),
    re.compile(r"^\s*-{2,}\s*Forwarded message\s*-{2,}\s*$", re.I),
    re.compile(r"^\s*_{5,}\s*$"),
    re.compile(r"^\s*Sent from my (iPhone|iPad|Mac).*$", re.I),
]
HEADER_LINE = re.compile(r"^\s*(From|Sent|Date|To|Subject|Cc):\s*\S", re.I)


def inside_git_worktree(path: Path) -> bool:
    probe = path
    while not probe.exists() and probe != probe.parent:
        probe = probe.parent
    try:
        res = subprocess.run(
            ["git", "-C", str(probe), "rev-parse", "--is-inside-work-tree"],
            capture_output=True,
            text=True,
            check=False,
        )
    except FileNotFoundError:
        return False
    return res.returncode == 0 and res.stdout.strip() == "true"


def strip_quoted(text: str) -> str:
    """Remove quoted history: '>' lines, 'On ... wrote:', Original Message,
    and From:/Sent: header blocks, cutting at the first marker."""
    lines = text.replace("\r\n", "\n").replace("\r", "\n").split("\n")
    out = []
    i = 0
    while i < len(lines):
        line = lines[i]
        if QUOTE_MARKERS[0].match(line) or QUOTE_MARKERS[2].match(line) or QUOTE_MARKERS[3].match(line):
            break
        # Wrapped attribution: "On Mon ... <addr>" followed by "wrote:"
        if line.lstrip().lower().startswith("on ") and i + 1 < len(lines):
            joined = line.strip() + " " + lines[i + 1].strip()
            if re.search(r"wrote:\s*$", joined, re.I) and len(joined) < 300:
                break
        if HEADER_LINE.match(line) and re.match(r"^\s*From:", line, re.I):
            window = lines[i + 1 : i + 6]
            if any(re.match(r"^\s*(Sent|Date):", w, re.I) for w in window):
                break
        if line.startswith(">"):
            i += 1
            continue
        out.append(line)
        i += 1
    # Trim trailing signature-only noise and blank lines.
    while out and not out[-1].strip():
        out.pop()
    while out and QUOTE_MARKERS[5].match(out[-1]):
        out.pop()
        while out and not out[-1].strip():
            out.pop()
    return "\n".join(out).strip()


def html_to_text(html: str) -> str:
    html = re.sub(r"(?is)<(script|style).*?>.*?</\1>", "", html)
    html = re.sub(r"(?is)<blockquote.*?>.*?</blockquote>", "", html)
    html = re.sub(r"(?i)<br\s*/?>|</p>|</div>|</tr>|</li>", "\n", html)
    html = re.sub(r"(?s)<[^>]+>", "", html)
    import html as htmlmod

    return re.sub(r"\n{3,}", "\n\n", htmlmod.unescape(html))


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
    part = msg.get_body(preferencelist=("plain",))
    if part is not None:
        try:
            return part.get_content(), True
        except Exception:
            pass
    part = msg.get_body(preferencelist=("html",))
    if part is not None:
        try:
            return html_to_text(part.get_content()), True
        except Exception:
            pass
    return "", False


def find_envelope(mail_root: Path) -> Path:
    candidates = sorted(mail_root.glob("V*/MailData/Envelope Index"), reverse=True)
    if not candidates:
        raise SystemExit(f"ERROR: no Envelope Index under {mail_root}")
    return candidates[0]


def index_emlx(version_dir: Path):
    found = {}
    for root, _dirs, files in os.walk(version_dir):
        for name in files:
            if name.endswith(".emlx") or name.endswith(".partial.emlx"):
                rid = name.split(".", 1)[0]
                if rid.isdigit():
                    prev = found.get(int(rid))
                    # Prefer full over partial.
                    if prev is None or (prev.name.endswith(".partial.emlx") and not name.endswith(".partial.emlx")):
                        found[int(rid)] = Path(root) / name
    return found


def sha256(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def query_messages(db: Path, address, subject, conv_id, since):
    uri = f"file:{db}?mode=ro"
    con = sqlite3.connect(uri, uri=True)
    con.row_factory = sqlite3.Row
    try:
        base = (
            "SELECT m.ROWID AS rid, m.conversation_id AS conv, m.date_sent AS ds, "
            "m.date_received AS dr, s.subject AS subject, a.address AS sender, mb.url AS mailbox "
            "FROM messages m "
            "LEFT JOIN subjects s ON s.ROWID = m.subject "
            "LEFT JOIN addresses a ON a.ROWID = m.sender "
            "LEFT JOIN mailboxes mb ON mb.ROWID = m.mailbox "
            "WHERE m.deleted = 0 "
        )
        params = []
        clauses = []
        if conv_id is not None:
            clauses.append("m.conversation_id = ?")
            params.append(conv_id)
        if address:
            clauses.append(
                "(lower(a.address) = lower(?) OR EXISTS (SELECT 1 FROM recipients r "
                "JOIN addresses ra ON ra.ROWID = r.address "
                "WHERE r.message = m.ROWID AND lower(ra.address) = lower(?)))"
            )
            params += [address, address]
        if subject:
            clauses.append("lower(s.subject) LIKE ?")
            params.append(f"%{subject.lower()}%")
        sql = base + "".join(f" AND {c}" for c in clauses)
        if since:
            ts = dt.datetime.strptime(since, "%Y-%m-%d").replace(tzinfo=dt.timezone.utc).timestamp()
            sql += " AND COALESCE(m.date_sent, m.date_received) >= ?"
            params.append(ts)
        sql += " ORDER BY COALESCE(m.date_sent, m.date_received), m.ROWID"
        rows = [dict(r) for r in con.execute(sql, params)]
        for r in rows:
            recs = con.execute(
                "SELECT r.type AS t, a.address AS addr FROM recipients r "
                "JOIN addresses a ON a.ROWID = r.address WHERE r.message = ? ORDER BY r.type, r.position",
                (r["rid"],),
            ).fetchall()
            r["to"] = [x["addr"] for x in recs if x["t"] == 0]
            r["cc"] = [x["addr"] for x in recs if x["t"] == 1]
        return rows
    finally:
        con.close()


def fmt_date(ts):
    if ts is None:
        return "unknown date"
    return dt.datetime.fromtimestamp(ts, dt.timezone.utc).strftime("%Y-%m-%d %H:%M UTC")


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--address")
    ap.add_argument("--subject")
    ap.add_argument("--conversation-id", type=int)
    ap.add_argument("--since")
    ap.add_argument("--attachments", action="store_true")
    ap.add_argument("--out", required=True)
    ap.add_argument("--mail-root", default=str(Path.home() / "Library" / "Mail"))
    args = ap.parse_args()

    if not (args.address or args.conversation_id is not None):
        print("ERROR: --address or --conversation-id is required", file=sys.stderr)
        return 2
    out = Path(args.out).expanduser().resolve()
    if inside_git_worktree(out):
        print(f"ERROR: refusing to write inside a git work tree: {out}", file=sys.stderr)
        return 3

    mail_root = Path(args.mail_root).expanduser()
    db = find_envelope(mail_root)
    version_dir = db.parent.parent
    rows = query_messages(db, args.address, args.subject, args.conversation_id, args.since)
    if not rows:
        print("ERROR: no matching messages", file=sys.stderr)
        return 4

    emlx = index_emlx(version_dir)
    out.mkdir(parents=True, exist_ok=True)
    os.chmod(out, 0o700)

    seen = set()
    entries = []
    headers_only = []
    att_dir = out / "attachments"
    for r in rows:
        path = emlx.get(r["rid"])
        msg = read_emlx(path) if path else None
        mid = (msg["Message-ID"] if msg is not None else None) or f"rowid-{r['rid']}"
        mid = str(mid).strip()
        if mid in seen:
            continue
        seen.add(mid)
        text, has_body = ("", False)
        atts = []
        if msg is not None:
            text, has_body = message_text(msg)
            for part in msg.iter_attachments():
                fn = part.get_filename()
                if fn:
                    atts.append((fn, part))
        if not has_body:
            headers_only.append(r["rid"])
        if args.attachments and atts:
            for fn, part in atts:
                safe = re.sub(r"[^A-Za-z0-9._-]+", "_", fn) or "attachment"
                d = att_dir / str(r["rid"])
                d.mkdir(parents=True, exist_ok=True)
                try:
                    (d / safe).write_bytes(part.get_payload(decode=True) or b"")
                except Exception:
                    pass
        entries.append((r, msg, mid, path, strip_quoted(text) if has_body else None, atts))

    dates = [e[0]["ds"] or e[0]["dr"] for e in entries if (e[0]["ds"] or e[0]["dr"])]
    md = ["# Email thread export", ""]
    md.append(f"- Messages: {len(entries)}")
    if dates:
        md.append(f"- Range: {fmt_date(min(dates))} to {fmt_date(max(dates))}")
    if args.address:
        md.append(f"- Address: {args.address}")
    if headers_only:
        md.append(f"- Headers only (body not downloaded): {len(headers_only)}")
    md.append("")
    for n, (r, msg, mid, path, body, atts) in enumerate(entries, 1):
        md.append("---")
        md.append("")
        md.append(f"## {n}. {r['subject'] or '(no subject)'}")
        md.append("")
        md.append(f"- **Date:** {fmt_date(r['ds'] or r['dr'])}")
        md.append(f"- **From:** {r['sender'] or ''}")
        md.append(f"- **To:** {', '.join(r['to'])}")
        if r["cc"]:
            md.append(f"- **Cc:** {', '.join(r['cc'])}")
        md.append("")
        if body is None:
            md.append("*Body not downloaded locally (headers only).*")
        else:
            md.append(body or "*(no new text)*")
        if atts:
            md.append("")
            md.append("**Attachments:** " + ", ".join(fn for fn, _ in atts))
        md.append("")
    (out / "thread.md").write_text("\n".join(md), encoding="utf-8")

    man = ["# Manifest", "", "| Message-ID | Mailbox | Source file | SHA256 |", "|---|---|---|---|"]
    for r, _msg, mid, path, _b, _a in entries:
        man.append(
            f"| {mid.replace('|', '%7C')} | {(r['mailbox'] or '').replace('|', '%7C')} | "
            f"{path.name if path else 'missing'} | {sha256(path) if path else ''} |"
        )
    (out / "manifest.md").write_text("\n".join(man) + "\n", encoding="utf-8")
    print(f"Exported {len(entries)} messages ({len(headers_only)} headers only) to {out}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
