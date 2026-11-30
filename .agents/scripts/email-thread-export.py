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
import hashlib
import os
import re
import sqlite3
import sys
from pathlib import Path

from email_thread_text import message_text, read_emlx, strip_quoted

BASE_SQL = (
    "SELECT m.ROWID AS rid, m.date_sent AS ds, m.date_received AS dr, "
    "s.subject AS subject, a.address AS sender, mb.url AS mailbox "
    "FROM messages m "
    "LEFT JOIN subjects s ON s.ROWID = m.subject "
    "LEFT JOIN addresses a ON a.ROWID = m.sender "
    "LEFT JOIN mailboxes mb ON mb.ROWID = m.mailbox "
    "WHERE m.deleted = 0"
)
ADDRESS_SQL = (
    "(lower(a.address) = lower(?) OR EXISTS (SELECT 1 FROM recipients r "
    "JOIN addresses ra ON ra.ROWID = r.address "
    "WHERE r.message = m.ROWID AND lower(ra.address) = lower(?)))"
)


def inside_git_worktree(path: Path) -> bool:
    """True when path or any ancestor holds a .git entry (dir or worktree file)."""
    return any((p / ".git").exists() for p in (path, *path.parents))


def find_envelope(mail_root: Path) -> Path:
    candidates = []
    for path in mail_root.glob("V*/MailData/Envelope Index"):
        match = re.fullmatch(r"V(\d+)", path.parent.parent.name)
        if match:
            candidates.append((int(match.group(1)), path))
    if not candidates:
        raise SystemExit(f"ERROR: no Envelope Index under {mail_root}")
    return max(candidates)[1]


def _emlx_rank(path: Path) -> int:
    return 0 if path.name.endswith(".partial.emlx") else 1


def index_emlx(version_dir: Path):
    """Map message ROWID to its .emlx path, preferring full over partial."""
    found = {}
    for path in version_dir.rglob("*.emlx"):
        stem = path.name.split(".", 1)[0]
        if not stem.isdigit():
            continue
        prev = found.get(int(stem))
        if prev is None or _emlx_rank(path) > _emlx_rank(prev):
            found[int(stem)] = path
    return found


def sha256(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def build_query(address, subject, conv_id, since):
    sql, params = BASE_SQL, []
    if conv_id is not None:
        sql += " AND m.conversation_id = ?"
        params.append(conv_id)
    if address:
        sql += " AND " + ADDRESS_SQL
        params += [address, address]
    if subject:
        sql += " AND lower(s.subject) LIKE ?"
        params.append(f"%{subject.lower()}%")
    if since:
        start = dt.datetime.strptime(since, "%Y-%m-%d").replace(tzinfo=dt.timezone.utc)
        sql += " AND COALESCE(m.date_sent, m.date_received) >= ?"
        params.append(start.timestamp())
    return sql + " ORDER BY COALESCE(m.date_sent, m.date_received), m.ROWID", params


def query_messages(db: Path, address, subject, conv_id, since):
    con = sqlite3.connect(f"{db.resolve().as_uri()}?mode=ro", uri=True)
    con.row_factory = sqlite3.Row
    try:
        sql, params = build_query(address, subject, conv_id, since)
        rows = [dict(r) for r in con.execute(sql, params)]
        for r in rows:
            recs = con.execute(
                "SELECT r.type AS t, a.address AS addr FROM recipients r "
                "JOIN addresses a ON a.ROWID = r.address WHERE r.message = ? "
                "ORDER BY r.type, r.position",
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


def glob_escape(name):
    return re.sub(r"([*?\[\]])", r"[\1]", name)


def cached_attachment(version_dir, rid, fn):
    """Find an attachment Apple Mail stored outside the .emlx (Attachments tree)."""
    if version_dir is None or Path(fn).name != fn:
        return None
    for hit in version_dir.rglob(f"Attachments/{rid}/*/{glob_escape(fn)}"):
        if hit.is_file():
            return hit.read_bytes()
    return None


def save_attachments(att_root: Path, rid, atts, version_dir=None):
    """Write attachments; return a list of error strings for those not exported."""
    errors = []
    try:
        dest = att_root / str(rid)
        dest.mkdir(parents=True, exist_ok=True)
    except OSError as exc:
        return [f"{len(atts)} attachment(s) of message {rid}: {exc}"]
    for idx, (fn, part) in enumerate(atts, 1):
        safe = re.sub(r"[^A-Za-z0-9._-]+", "_", fn) or "attachment"
        data = part.get_payload(decode=True) or b""
        if not data and part.get("X-Apple-Content-Length") is not None:
            data = cached_attachment(version_dir, rid, fn)
            if data is None:
                errors.append(f"{fn} (message {rid}): not cached locally, not exported")
                continue
        try:
            (dest / f"{idx}_{safe}").write_bytes(data)
        except OSError as exc:
            errors.append(f"{fn} (message {rid}): {exc}")
    return errors


def load_entry(row, path, att_root, keep_attachments, version_dir=None):
    msg = read_emlx(path) if path else None
    mid = str((msg["Message-ID"] if msg is not None else None) or f"rowid-{row['rid']}").strip()
    text, has_body = message_text(msg) if msg is not None else ("", False)
    atts = []
    if msg is not None:
        atts = [(p.get_filename(), p) for p in msg.iter_attachments() if p.get_filename()]
    att_errors = []
    if keep_attachments and atts:
        att_errors = save_attachments(att_root, row["rid"], atts, version_dir)
    body = strip_quoted(text) if has_body else None
    return {
        "row": row,
        "mid": mid,
        "path": path,
        "body": body,
        "atts": [a[0] for a in atts],
        "att_errors": att_errors,
    }


def render_entry(n, e):
    r = e["row"]
    lines = [
        "---",
        "",
        f"## {n}. {r['subject'] or '(no subject)'}",
        "",
        f"- **Date:** {fmt_date(r['ds'] or r['dr'])}",
        f"- **From:** {r['sender'] or ''}",
        f"- **To:** {', '.join(r['to'])}",
    ]
    if r["cc"]:
        lines.append(f"- **Cc:** {', '.join(r['cc'])}")
    lines.append("")
    if e["body"] is None:
        lines.append("*Body not downloaded locally (headers only).*")
    else:
        lines.append(e["body"] or "*(no new text)*")
    if e["atts"]:
        lines += ["", "**Attachments:** " + ", ".join(e["atts"])]
    lines.append("")
    return lines


def render_thread(entries, address):
    dates = [e["row"]["ds"] or e["row"]["dr"] for e in entries]
    dates = [d for d in dates if d]
    headers_only = sum(1 for e in entries if e["body"] is None)
    md = ["# Email thread export", "", f"- Messages: {len(entries)}"]
    if dates:
        md.append(f"- Range: {fmt_date(min(dates))} to {fmt_date(max(dates))}")
    if address:
        md.append(f"- Address: {address}")
    if headers_only:
        md.append(f"- Headers only (body not downloaded): {headers_only}")
    md.append("")
    for n, e in enumerate(entries, 1):
        md += render_entry(n, e)
    return "\n".join(md)


def render_manifest(entries):
    man = ["# Manifest", "", "| Message-ID | Mailbox | Source file | SHA256 |", "|---|---|---|---|"]
    for e in entries:
        path = e["path"]
        mailbox = (e["row"]["mailbox"] or "").replace("|", "%7C")
        man.append(
            f"| {e['mid'].replace('|', '%7C')} | {mailbox} | "
            f"{path.name if path else 'missing'} | {sha256(path) if path else ''} |"
        )
    return "\n".join(man) + "\n"


def parse_args():
    ap = argparse.ArgumentParser()
    ap.add_argument("--address")
    ap.add_argument("--subject")
    ap.add_argument("--conversation-id", type=int)
    ap.add_argument("--since")
    ap.add_argument("--attachments", action="store_true")
    ap.add_argument("--out", required=True)
    ap.add_argument("--mail-root", default=str(Path.home() / "Library" / "Mail"))
    return ap.parse_args()


def collect_entries(rows, emlx, out, keep_attachments, version_dir=None):
    seen, entries = set(), []
    for r in rows:
        entry = load_entry(
            r, emlx.get(r["rid"]), out / "attachments", keep_attachments, version_dir
        )
        if entry["mid"] not in seen:
            seen.add(entry["mid"])
            entries.append(entry)
    return entries


def main() -> int:
    args = parse_args()
    if not (args.address or args.conversation_id is not None):
        print("ERROR: --address or --conversation-id is required", file=sys.stderr)
        return 2
    out = Path(args.out).expanduser().resolve()
    if inside_git_worktree(out):
        print(f"ERROR: refusing to write inside a git work tree: {out}", file=sys.stderr)
        return 3

    db = find_envelope(Path(args.mail_root).expanduser())
    rows = query_messages(db, args.address, args.subject, args.conversation_id, args.since)
    if not rows:
        print("ERROR: no matching messages", file=sys.stderr)
        return 4

    out.mkdir(parents=True, exist_ok=True)
    os.chmod(out, 0o700)
    version_dir = db.parent.parent
    entries = collect_entries(rows, index_emlx(version_dir), out, args.attachments, version_dir)
    (out / "thread.md").write_text(render_thread(entries, args.address), encoding="utf-8")
    (out / "manifest.md").write_text(render_manifest(entries), encoding="utf-8")
    headers_only = sum(1 for e in entries if e["body"] is None)
    print(f"Exported {len(entries)} messages ({headers_only} headers only) to {out}")
    failures = [err for e in entries for err in e["att_errors"]]
    for err in failures:
        print(f"WARNING: attachment not exported: {err}", file=sys.stderr)
    return 5 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
