# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Load Tabby ``tabsRecovery`` from an export or a copied Chromium storage snapshot (GH#42718).

Storage is never opened in place: files are copied to a private temporary
directory before scanning, so a live Tabby is not disturbed.
"""

from __future__ import annotations

import json
import os
from pathlib import Path
import shutil
import tempfile
from typing import Any

_KEY = b"tabsRecovery"


def _decode_value(raw: bytes, start: int) -> Any | None:
    """Decode the JSON value following a localStorage key at *start*."""
    window = raw[start : start + 8_000_000]
    body = window[1:] if window[:1] in (b"\x00", b"\x01") else window
    for encoding in ("utf-8", "utf-16-le"):
        value = _json_prefix(body.decode(encoding, errors="ignore"))
        if value is not None:
            return value
    return None


def _json_prefix(text: str) -> Any | None:
    """Parse the first JSON array/object that starts within 64 characters."""
    for opener in ("[", "{"):
        idx = text.find(opener)
        if not 0 <= idx < 64:
            continue
        try:
            value, _ = json.JSONDecoder().raw_decode(text[idx:])
        except ValueError:
            continue
        if isinstance(value, (list, dict)):
            return value
    return None


def scan_storage_bytes(blobs: list[bytes]) -> Any | None:
    """Return the last parseable ``tabsRecovery`` value across *blobs* (oldest first)."""
    found: Any | None = None
    for blob in blobs:
        pos = blob.find(_KEY)
        while pos != -1:
            value = _decode_value(blob, pos + len(_KEY))
            if value is not None:
                found = value
            pos = blob.find(_KEY, pos + len(_KEY))
    return found


def load_recovery_from_storage(storage_dir: Path) -> Any | None:
    """Scan a copy of a Chromium localStorage LevelDB directory (never the original)."""
    if not storage_dir.is_dir() or storage_dir.is_symlink():
        return None
    files = sorted(
        (p for p in storage_dir.iterdir() if p.suffix in (".log", ".ldb") and p.is_file() and not p.is_symlink()),
        key=lambda p: (p.stat().st_mtime, p.name),
    )
    with tempfile.TemporaryDirectory(prefix="tabby-recovery-snap-") as tmp:
        os.chmod(tmp, 0o700)
        blobs: list[bytes] = []
        for src in files:
            copy = Path(tmp) / src.name
            shutil.copyfile(src, copy)
            blobs.append(copy.read_bytes())
        return scan_storage_bytes(blobs)


def load_recovery(recovery_json: str, storage_dir: str) -> Any:
    """Load tabsRecovery from an exported JSON file or a storage snapshot; fail closed."""
    if recovery_json:
        path = Path(recovery_json).expanduser()
        if path.is_symlink() or not path.is_file():
            raise ValueError("recovery JSON file not found")
        data = json.loads(path.read_text(encoding="utf-8"))
        if isinstance(data, dict) and "tabsRecovery" in data:
            data = data["tabsRecovery"]
        if isinstance(data, str):
            data = json.loads(data)
        return data
    if storage_dir:
        value = load_recovery_from_storage(Path(storage_dir).expanduser())
        if value is None:
            raise ValueError(
                "no readable tabsRecovery value in the storage snapshot; "
                "export it and pass --recovery-json"
            )
        return value
    raise ValueError("provide --recovery-json or --tabby-storage")
