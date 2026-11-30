# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Markdown rendering for email-thread-export.py."""

import datetime as dt

from email_thread_applemail import sha256


def fmt_date(ts):
    if ts is None:
        return "unknown date"
    return dt.datetime.fromtimestamp(ts, dt.timezone.utc).strftime("%Y-%m-%d %H:%M UTC")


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
