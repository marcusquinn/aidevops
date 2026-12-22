#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Preserve a Codex archive identity as evidence, without rebinding a restore."""

import hashlib
import json
import os
from pathlib import Path
import stat
import subprocess
import sys

from worktree_archive_git import git

SOURCE_NAME = "codex-archive.config"
NAME = "codex-archive-config-v1"
SHA_FIELD = "codex_archive_config_sha256"
REFUSAL = "git_admin:requires_preservation:codex-archive.config"
MAX_BYTES = 1024 * 1024


def classify(root, admin):
    path = Path(admin) / SOURCE_NAME
    if not os.path.lexists(path):
        return None
    try:
        descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(descriptor, "rb") as stream:
            if not stat.S_ISREG(os.fstat(stream.fileno()).st_mode):
                raise ValueError(REFUSAL)
            data = stream.read(MAX_BYTES + 1)
        if not data or len(data) > MAX_BYTES:
            raise ValueError(REFUSAL)
        entries = git(root, "config", "--file", "-", "--no-includes", "--null", "--list", data=data)
        keys = [item.split(b"\n", 1)[0].lower() for item in entries.split(b"\0") if item]
        if keys != [b"codex.archiveid"]:
            raise ValueError(REFUSAL)
    except (OSError, subprocess.SubprocessError):
        raise ValueError(REFUSAL) from None
    return data


def fingerprint_fields(root, admin):
    data = classify(root, admin)
    return {SHA_FIELD: hashlib.sha256(data).hexdigest()} if data is not None else {}


def capture(root, archive, admin):
    data = classify(Path(root), Path(admin))
    if data is None:
        return
    descriptor = os.open(Path(archive) / NAME, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
    with os.fdopen(descriptor, "wb") as stream:
        stream.write(data)


def verify(archive, manifest):
    saved = manifest.get("source_fingerprint", {}).get(SHA_FIELD)
    path = Path(archive) / NAME
    if saved is None:
        if os.path.lexists(path):
            raise ValueError("git_admin:unexpected_codex_identity_artifact")
        return False
    try:
        descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(descriptor, "rb") as stream:
            if not stat.S_ISREG(os.fstat(stream.fileno()).st_mode):
                raise ValueError("git_admin:missing_codex_identity_artifact")
            data = stream.read(MAX_BYTES + 1)
    except OSError:
        raise ValueError("git_admin:missing_codex_identity_artifact") from None
    if len(data) > MAX_BYTES or hashlib.sha256(data).hexdigest() != saved:
        raise ValueError("git_admin:codex_identity_artifact_mismatch")
    try:
        entries = git(archive, "config", "--file", "-", "--no-includes", "--null", "--list", data=data)
        keys = [item.split(b"\n", 1)[0].lower() for item in entries.split(b"\0") if item]
    except subprocess.SubprocessError:
        raise ValueError("git_admin:codex_identity_artifact_mismatch") from None
    if keys != [b"codex.archiveid"]:
        raise ValueError("git_admin:codex_identity_artifact_mismatch")
    return True


def inventory(archive, manifest, capture_policy):
    if capture_policy != "git-only":
        return set()
    try:
        return {NAME} if verify(archive, manifest) else set()
    except (OSError, ValueError) as error:
        raise SystemExit(str(error) if isinstance(error, ValueError) else "missing Codex identity artifact") from None


def restorable_admin_files(files):
    """Restore administration without binding the original Codex identity."""
    return ((name, value) for name, value in files.items() if name != SOURCE_NAME)


def main(argv):
    if len(argv) == 4 and argv[0] == "capture":
        capture(*argv[1:])
        return 0
    if len(argv) == 3 and argv[0] == "bind":
        verify(Path(argv[1]), {"source_fingerprint": json.loads(argv[2])})
        return 0
    return 2


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        reason = str(error) if isinstance(error, ValueError) else "Codex identity evidence unavailable"
        print(f"archive-codex-identity: {reason}", file=sys.stderr)
        sys.exit(1)
