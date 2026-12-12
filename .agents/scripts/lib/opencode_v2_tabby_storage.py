# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Private, durable storage and locking for Tabby migration receipts and markers."""

from __future__ import annotations

from collections.abc import Iterator
from contextlib import contextmanager
import fcntl
import hashlib
import json
import os
from pathlib import Path
from typing import Any


def work_dir() -> Path:
    env = os.environ.get("AIDEVOPS_WORK_DIR", "").strip()
    return Path(env).expanduser() if env else Path.home() / ".aidevops" / ".agent-workspace" / "work"


def recovery_root() -> Path:
    return work_dir() / "opencode-tabby-recovery"


def _sync_dir(path: Path) -> None:
    fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def _private_dir(path: Path) -> Path:
    if path.is_symlink():
        raise OSError("Refusing symlink recovery directory")
    if not path.exists():
        if not path.parent.exists():
            _private_dir(path.parent)
        path.mkdir(mode=0o700, exist_ok=True)
        _sync_dir(path.parent)
    os.chmod(path, 0o700)
    return path


@contextmanager
def migration_lock() -> Iterator[None]:
    """Serialize apply and rollback from selection through the final receipt."""
    fd = os.open(_private_dir(recovery_root()), os.O_RDONLY | os.O_DIRECTORY)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)
        yield
    finally:
        os.close(fd)


def _atomic_write(path: Path, text: str) -> None:
    tmp = path.with_name(f".{path.name}.{os.getpid()}.tmp")
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(text)
            handle.flush()
            os.fchmod(fd, 0o600)
            os.fsync(fd)
            if hasattr(fcntl, "F_FULLFSYNC"):
                fcntl.fcntl(fd, fcntl.F_FULLFSYNC)
        os.replace(tmp, path)
        _sync_dir(path.parent)
    finally:
        if tmp.exists():
            tmp.unlink()


def _sha(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def _migration_dir() -> Path:
    return recovery_root() / "v2-migration"


def load_receipts() -> list[dict[str, Any]]:
    folder = _migration_dir() / "receipts"
    out: list[dict[str, Any]] = []
    if folder.is_dir() and not folder.is_symlink():
        for path in sorted(folder.glob("*.json")):
            try:
                data = json.loads(path.read_text(encoding="utf-8"))
            except (OSError, ValueError):
                continue
            if isinstance(data, dict):
                data["_path"] = str(path)
                out.append(data)
    return out


def _save_receipt(receipt: dict[str, Any]) -> Path:
    folder = _private_dir(_migration_dir() / "receipts")
    path = folder / f"{receipt['run_id']}.json"
    _atomic_write(path, json.dumps({k: v for k, v in receipt.items() if k != "_path"}, indent=2) + "\n")
    return path
