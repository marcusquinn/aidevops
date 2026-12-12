# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Load exported Tabby recovery data without opening Chromium storage (GH#42718)."""

from __future__ import annotations

import json
from pathlib import Path
from typing import Any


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
        # Raw record scans cannot resolve deletions, sequence numbers or fragmented
        # values. Do not select from a stale/partial workspace, even in a copy.
        raise ValueError("logical Chromium storage reader unavailable; export tabsRecovery and pass --recovery-json")
    raise ValueError("provide --recovery-json or --tabby-storage")
