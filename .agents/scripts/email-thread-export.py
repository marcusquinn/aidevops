#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Export one Apple Mail conversation (by address/subject/conversation id) to
chronological, de-quoted markdown plus a manifest.

The Envelope Index is opened read-only. Bodies are never printed to stdout.
PDF rendering is done by the calling shell wrapper (pandoc).
Helpers: email_thread_applemail.py (SQLite/.emlx), email_thread_attachments.py,
email_thread_text.py (parsing/de-quoting), email_thread_render.py (markdown).
"""

import argparse
import os
import sys
from pathlib import Path

from email_thread_render import render_manifest, render_thread
from email_thread_applemail import find_envelope, index_emlx, query_messages
from email_thread_attachments import iter_leaf_parts, save_attachments, write_nofollow
from email_thread_text import message_text, read_emlx, strip_quoted


def inside_git_worktree(path: Path) -> bool:
    """True when path or any ancestor holds a .git entry (dir or worktree file)."""
    return any((p / ".git").exists() for p in (path, *path.parents))


def load_entry(row, path):
    msg = read_emlx(path) if path else None
    mid = str((msg["Message-ID"] if msg is not None else None) or f"rowid-{row['rid']}").strip()
    text, has_body = message_text(msg) if msg is not None else ("", False)
    atts = []
    if msg is not None:
        atts = [(p.get_filename(), p) for p in iter_leaf_parts(msg) if p.get_filename()]
    body = strip_quoted(text) if has_body else None
    return {
        "row": row,
        "mid": mid,
        "path": path,
        "body": body,
        "atts": [a[0] for a in atts],
        "att_parts": atts,
        "att_errors": [],
    }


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
    chosen, order = {}, []
    for r in rows:
        entry = load_entry(r, emlx.get(r["rid"]))
        mid = entry["mid"]
        if mid not in chosen:
            chosen[mid] = entry
            order.append(mid)
        elif chosen[mid]["body"] is None and entry["body"] is not None:
            chosen[mid] = entry
    entries = [chosen[m] for m in order]
    if keep_attachments:
        for entry in entries:
            if entry["att_parts"]:
                entry["att_errors"] = save_attachments(
                    out / "attachments", entry["row"]["rid"], entry["att_parts"], version_dir
                )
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
    try:
        write_nofollow(out / "thread.md", render_thread(entries, args.address).encode("utf-8"))
        write_nofollow(out / "manifest.md", render_manifest(entries).encode("utf-8"))
    except OSError as exc:
        print(f"ERROR: cannot write output (symlink or permissions): {exc}", file=sys.stderr)
        return 6
    headers_only = sum(1 for e in entries if e["body"] is None)
    print(f"Exported {len(entries)} messages ({headers_only} headers only) to {out}")
    failures = [err for e in entries for err in e["att_errors"]]
    for err in failures:
        print(f"WARNING: attachment not exported: {err}", file=sys.stderr)
    return 5 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
