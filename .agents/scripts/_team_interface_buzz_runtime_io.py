"""Filesystem primitives for content-addressed Buzz runtime anchors."""

# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

import hashlib
import json
import os
from pathlib import Path
import stat
import tempfile


IGNORED_RUNTIME_NAMES = {".DS_Store", "__pycache__"}
RUNTIME_MARKER_KEYS = {
    "agents_digest",
    "config_digest",
    "content_digest",
    "runtime_id",
    "schema_version",
}
OPTIONAL_RUNTIME_MARKER_KEYS = {"opencode_profile"}
VALID_OPENCODE_PROFILES = {"v1", "v2"}


class RuntimeError(ValueError):
    """Raised when the Buzz runtime cannot be prepared safely."""


def require_safe_directory_chain(path):
    """Reject non-directory or symlinked runtime path components."""
    candidate = Path(os.path.abspath(path))
    current = Path(candidate.anchor)
    for part in candidate.parts[1:]:
        current /= part
        try:
            metadata = current.lstat()
        except FileNotFoundError:
            continue
        if stat.S_ISLNK(metadata.st_mode) or not stat.S_ISDIR(metadata.st_mode):
            raise RuntimeError("Buzz runtime anchor directory chain is unsafe")
    return candidate


def command_dirname(opencode_profile="v1"):
    """Return the OpenCode command directory name for the given runtime profile."""
    return "commands" if opencode_profile == "v2" else "command"


def marker_opencode_profile(value):
    """Return the OpenCode runtime profile recorded in a validated anchor marker."""
    if isinstance(value, dict) and value.get("opencode_profile") in VALID_OPENCODE_PROFILES:
        return value["opencode_profile"]
    return "v1"


def _is_hex_digest(value):
    """Return whether one marker digest is a lowercase 64-char SHA-256 hex string."""
    return (
        isinstance(value, str)
        and len(value) == 64
        and all(character in "0123456789abcdef" for character in value)
    )


def valid_runtime_marker(value, runtime_id, schema_version):
    """Return whether runtime marker metadata matches the closed schema."""
    if not isinstance(value, dict):
        return False
    keys = set(value)
    valid_keys = RUNTIME_MARKER_KEYS.issubset(keys) and keys.issubset(
        RUNTIME_MARKER_KEYS | OPTIONAL_RUNTIME_MARKER_KEYS
    )
    profile_ok = (
        "opencode_profile" not in value or value["opencode_profile"] in VALID_OPENCODE_PROFILES
    )
    meta_ok = value.get("runtime_id") == runtime_id and value.get("schema_version") == schema_version
    digests_ok = all(
        _is_hex_digest(value.get(key)) for key in ("agents_digest", "config_digest", "content_digest")
    )
    return all((valid_keys, profile_ok, meta_ok, digests_ok))


def canonical_payload(value):
    """Return stable pretty-printed UTF-8 JSON bytes."""
    return (json.dumps(value, ensure_ascii=False, indent=2, sort_keys=True) + "\n").encode("utf-8")


def atomic_write(path, payload):
    """Atomically replace one current-user-only regular file."""
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    descriptor, temporary_name = tempfile.mkstemp(prefix=f".{path.name}.", dir=path.parent)
    temporary_path = Path(temporary_name)
    try:
        os.fchmod(descriptor, 0o600)
        owned_descriptor = descriptor
        descriptor = -1
        with os.fdopen(owned_descriptor, "wb") as handle:
            handle.write(payload)
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(temporary_path, path)
    finally:
        if descriptor >= 0:
            os.close(descriptor)
        temporary_path.unlink(missing_ok=True)


def hash_file_into(digest, path):
    """Add one regular file to a deterministic runtime digest."""
    with path.open("rb") as handle:
        while chunk := handle.read(1024 * 1024):
            digest.update(chunk)


def hash_runtime_tree(root):
    """Hash one trusted runtime tree without transient Python artifacts."""
    digest = hashlib.sha256()
    canonical_root = root.resolve(strict=True)
    for path in sorted(root.rglob("*"), key=lambda item: item.relative_to(root).as_posix()):
        relative = path.relative_to(root)
        if any(part in IGNORED_RUNTIME_NAMES for part in relative.parts) or path.suffix == ".pyc":
            continue
        metadata = path.lstat()
        digest.update(relative.as_posix().encode("utf-8"))
        digest.update(b"\0")
        if stat.S_ISLNK(metadata.st_mode):
            target = os.readlink(path)
            if os.path.isabs(target):
                raise RuntimeError("runtime source contains an absolute symbolic link")
            resolved = (path.parent / target).resolve(strict=True)
            if canonical_root not in (resolved, *resolved.parents):
                raise RuntimeError("runtime source symbolic link escapes its tree")
            digest.update(b"L\0")
            digest.update(target.encode("utf-8"))
        elif stat.S_ISREG(metadata.st_mode):
            digest.update(b"F\0")
            digest.update(str(stat.S_IMODE(metadata.st_mode) & 0o111).encode("ascii"))
            digest.update(b"\0")
            hash_file_into(digest, path)
        elif stat.S_ISDIR(metadata.st_mode):
            digest.update(b"D\0")
        else:
            raise RuntimeError("runtime source contains an unsupported filesystem entry")
        digest.update(b"\0")
    return digest.hexdigest()


def _source_command_link_is_snapshot(command_path):
    """Return whether one source command link resolves to a regular file.

    GH#40875: personal commands are absolute links into ~/.aidevops/agents/custom.
    The anchor stores their content as regular files, so only the source side
    follows links. Dangling links are skipped (OpenCode cannot load them either);
    links to anything other than a regular file stay refused.
    """
    try:
        target_metadata = command_path.stat()
    except FileNotFoundError:
        return False
    if not stat.S_ISREG(target_metadata.st_mode):
        raise RuntimeError("OpenCode command links must resolve to regular files")
    return True


def command_payloads(source, follow_file_links=False, opencode_profile="v1"):
    """Read one complete OpenCode command tree.

    Anchored trees must hold regular non-symlink files. Source trees pass
    follow_file_links=True to snapshot links to regular files by content.
    """
    command_source = source / command_dirname(opencode_profile)
    if not command_source.exists():
        return {}
    if command_source.is_symlink() or not command_source.is_dir():
        raise RuntimeError("pinned OpenCode command root must be a non-symlink directory")
    return {
        command_path.relative_to(command_source): _read_command_text(command_path)
        for command_path in sorted(command_source.rglob("*"))
        if _command_entry_included(command_path, follow_file_links)
    }


def _command_entry_included(command_path, follow_file_links):
    """Return whether one command tree entry is read; refuse unsupported entries."""
    mode = command_path.lstat().st_mode
    if stat.S_ISDIR(mode):
        return False
    if stat.S_ISREG(mode):
        return True
    if not (follow_file_links and stat.S_ISLNK(mode)):
        raise RuntimeError("pinned OpenCode command files must be regular non-symlink files")
    return _source_command_link_is_snapshot(command_path)


def _read_command_text(command_path):
    """Read one command file as UTF-8 text."""
    try:
        return command_path.read_text(encoding="utf-8")
    except UnicodeDecodeError as error:
        raise RuntimeError("pinned OpenCode command files must be UTF-8 text") from error
