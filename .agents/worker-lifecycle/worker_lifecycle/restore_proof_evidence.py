"""Optional attribution for a sealed archive verification copy, never authority."""

from __future__ import annotations

from datetime import datetime
import hashlib
import json
import os
from pathlib import Path
import re
import stat

from .permissions import FilePolicy, read_owned_file

_PRIVATE = FilePolicy("unsafe-proof-receipt", max_size=4 * 1024 * 1024, private=True)


def _sealed_copy(path: Path, generation: str, digest: str) -> bool:
    slot = path.parent
    info = slot.lstat()
    if (not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid()
            or stat.S_IMODE(info.st_mode) != 0o700):
        return False
    raw = read_owned_file(slot / ".creation.json", _PRIVATE)
    if hashlib.sha256(raw).hexdigest() != digest:
        return False
    created = json.loads(raw)
    if (created["schema"] != "canonical-creation/v1"
            or created["lifecycle_generation"] != generation
            or created["slot_inode"] != f"{info.st_dev}:{info.st_ino}"):
        return False
    return (isinstance(created["owner"], list)
            and "archive-verification:" + slot.name in created["owner"]
            and created["registration"]["identity"]["path"] == str(path))


def proof_removal(path: Path, generation: str, projection: str | None) -> dict | None:
    """Read the producer's post-Git receipt before the registry writer opens.

    The name only narrows the probe. The private journal, sealed creation,
    pinned slot and exact live generation must all agree. Older proofs,
    unsealed scratch and a crash before durable completion earn no credit.
    """
    if (not projection or len(projection) > 512 or path.name != "worktree"
            or not path.parent.name.startswith(".restore-")):
        return None
    try:
        receipt = json.loads(projection)
        if (not re.fullmatch("[0-9a-f]{32}", receipt["operation"])
                or not _sealed_copy(path, generation, receipt["creation_sha256"])):
            return None
        removed_at = datetime.fromisoformat(receipt["removed_at"])
        if removed_at.tzinfo is not None:
            return {"generation_id": generation, "operation": receipt["operation"],
                    "removed_at": removed_at.isoformat(timespec="milliseconds")}
    except (KeyError, TypeError, ValueError, OSError, RecursionError):
        pass  # Missing or malformed evidence cannot change absence reconciliation.
    return None
