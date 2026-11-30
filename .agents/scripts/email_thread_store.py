# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Apple Mail store access for email-thread-export.py (read-only)."""

import datetime as dt
import hashlib
import os
import re
import sqlite3
from pathlib import Path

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
        sql += " AND lower(s.subject) LIKE ? ESCAPE '\\'"
        esc = subject.lower().replace("\\", "\\\\").replace("%", "\\%").replace("_", "\\_")
        params.append(f"%{esc}%")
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
        if att_root.is_symlink() or dest.is_symlink():
            raise OSError("attachment directory is a symlink")
    except OSError as exc:
        return [f"{len(atts)} attachment(s) of message {rid}: {exc}"]
    for idx, (fn, part) in enumerate(atts, 1):
        # idx_ prefix keeps names unique and makes "." / ".." harmless
        safe = re.sub(r"[^A-Za-z0-9._-]+", "_", fn) or "attachment"
        if part.get_content_type() == "message/rfc822":
            inner = part.get_payload(0) if part.is_multipart() else None
            data = inner.as_bytes() if inner is not None else b""
        else:
            data = part.get_payload(decode=True) or b""
        if not data and part.get("X-Apple-Content-Length") is not None:
            data = cached_attachment(version_dir, rid, fn)
            if data is None:
                errors.append(f"{fn} (message {rid}): not cached locally, not exported")
                continue
        try:
            write_nofollow(dest / f"{idx}_{safe}", data)
        except OSError as exc:
            errors.append(f"{fn} (message {rid}): {exc}")
    return errors


def iter_leaf_parts(msg):
    """Yield non-container parts at any depth; attached messages stay whole."""
    for part in msg.iter_parts() if msg.is_multipart() else ():
        if part.get_content_type() == "message/rfc822":
            yield part
        elif part.is_multipart():
            yield from iter_leaf_parts(part)
        else:
            yield part


def write_nofollow(path: Path, data: bytes):
    """Create/truncate a regular file without following a symlink at path."""
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC | os.O_NOFOLLOW, 0o600)
    with os.fdopen(fd, "wb") as fh:
        fh.write(data)
