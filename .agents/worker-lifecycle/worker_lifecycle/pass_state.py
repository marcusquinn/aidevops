"""Private advisory state files that cleanup passes read once and replace once.

These files only schedule work and never grant authority. Unreadable state
degrades to an empty one, so a pass examines more rows, never fewer checks.
"""

from __future__ import annotations

import json
import math
import os
from pathlib import Path
import tempfile

from .filesystem import validate_private_path as _private


def finite_number(value: object) -> bool:
    """Return True for a finite non-boolean int or float."""
    return (not isinstance(value, bool) and isinstance(value, (int, float))
            and math.isfinite(value))


def replace_text(path: Path, text: str, *, encoding: str = "utf-8") -> None:
    """Replace a private file atomically and durably, leaving no temporary behind."""
    temporary = None
    try:
        with tempfile.NamedTemporaryFile(
            mode="w", encoding=encoding, dir=path.parent,
            prefix=f".{path.name}-", delete=False,
        ) as stream:
            temporary = Path(stream.name)
            stream.write(text)
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(temporary, path)
    finally:
        if temporary is not None:
            temporary.unlink(missing_ok=True)


class KeyedState:
    """Bounded entries by key, loaded once and saved at most once per pass.

    Subclasses set the bounds and the file format. ``order_field`` names the
    entry value whose highest entries are kept when the file is full.
    """

    max_entries: int
    max_bytes: int
    order_field: str
    unavailable_key: str

    def __init__(self, directory: Path, name: str):
        """Load the entries of the named file in the given store directory."""
        self.directory = Path(directory)
        self.name = name
        self.path = self.directory / name
        self.entries = self._load()
        self.changed = False

    def _decode(self, data: dict) -> dict:
        """Return the valid entries of a parsed file."""
        raise NotImplementedError

    def _encode(self, entries: dict) -> dict:
        """Return the JSON document that stores ``entries``."""
        raise NotImplementedError

    def _load(self) -> dict:
        """Load valid entries from the private file, or an empty dict."""
        try:
            _private(self.path)
            if self.path.stat().st_size > self.max_bytes:
                return {}
            data = json.loads(self.path.read_text(encoding="utf-8"))
        except (ValueError, OSError):
            return {}
        return self._decode(data) if isinstance(data, dict) else {}

    def retain(self, keys: set[str]) -> None:
        """Drop entries whose key is no longer a candidate."""
        stale = [key for key in self.entries if key not in keys]
        for key in stale:
            del self.entries[key]
        self.changed |= bool(stale)

    def save(self, report: dict) -> None:
        """Persist changes; a write failure must not hide the pass report."""
        if not self.changed:
            return
        kept = dict(sorted(self.entries.items(), key=lambda pair: pair[1][self.order_field])
                    [-self.max_entries:])
        try:
            replace_text(self.path, json.dumps(self._encode(kept)))
        except OSError:
            report[self.unavailable_key] = True
