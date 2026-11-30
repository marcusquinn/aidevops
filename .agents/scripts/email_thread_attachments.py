# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Attachment extraction for email-thread-export.py."""

import os
import re
from pathlib import Path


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


def iter_leaf_parts(msg):
    """Yield non-container parts at any depth; attached messages stay whole."""
    if not msg.is_multipart():
        if msg.get_filename() and msg.get_content_disposition() == "attachment":
            yield msg
        return
    for part in msg.iter_parts():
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


def _part_bytes(part):
    if part.get_content_type() == "message/rfc822":
        inner = part.get_payload(0) if part.is_multipart() else None
        return inner.as_bytes() if inner is not None else b""
    return part.get_payload(decode=True) or b""


def _prepare_dest(att_root: Path, rid):
    dest = att_root / str(rid)
    for p in (dest, *dest.parents):
        if (p / ".git").exists():
            raise OSError("attachment destination is inside a git work tree")
    dest.mkdir(parents=True, exist_ok=True)
    if att_root.is_symlink() or dest.is_symlink():
        raise OSError("attachment directory is a symlink")
    return dest


def save_attachments(att_root: Path, rid, atts, version_dir=None):
    """Write attachments; return a list of error strings for those not exported."""
    try:
        dest = _prepare_dest(att_root, rid)
    except OSError as exc:
        return [f"{len(atts)} attachment(s) of message {rid}: {exc}"]
    errors = []
    for idx, (fn, part) in enumerate(atts, 1):
        # idx_ prefix keeps names unique and makes "." / ".." harmless
        safe = re.sub(r"[^A-Za-z0-9._-]+", "_", fn) or "attachment"
        try:
            data = _part_bytes(part)
            if not data and part.get("X-Apple-Content-Length") is not None:
                data = cached_attachment(version_dir, rid, fn)
            if data is None:
                errors.append(f"{fn} (message {rid}): not cached locally, not exported")
                continue
            write_nofollow(dest / f"{idx}_{safe}", data)
        except OSError as exc:
            errors.append(f"{fn} (message {rid}): {exc}")
    return errors
