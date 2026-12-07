"""TOCTOU-resistant dir_fd copy, OS temp lookup, and private audit-log helpers (GH#41975)."""

# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

import ctypes
import hashlib
import json
import os
from pathlib import Path
import secrets
import stat
import sys

from _team_interface_buzz_media_policy import (
    MediaStoreError,
    NOFOLLOW_FLAG,
    has_symlink_component,
    require_owned_safe_dir,
)


BUZZ_MEDIA_DIRNAME = "buzz-agent-media"
CS_DARWIN_USER_TEMP_DIR = 65537
DIR_OPEN_FLAGS = os.O_RDONLY | getattr(os, "O_DIRECTORY", 0) | NOFOLLOW_FLAG
KNOWN_OS_TEMP_SYMLINKS = (
    (Path(os.sep, "var"), Path(os.sep, "private", "var")),
    (Path(os.sep, "tmp"), Path(os.sep, "private", "tmp")),
)


def project_root_validation_error(stderr_text):
    """Preserve explicit buzz_media_roots validation errors while keeping default failure text."""
    lines = (stderr_text or "").strip().splitlines()
    last_line = lines[-1] if lines else ""
    if "buzz_media_roots" in last_line:
        return last_line.removeprefix("team-interface-opencode-overlay: ").strip()
    return "project root is not a registered canonical repository or linked worktree"


def normalize_known_os_temp_prefix(path_obj):
    """Rewrite only macOS OS root temp symlinks (/var -> /private/var, /tmp -> /private/tmp)."""
    for link_path, real_path in KNOWN_OS_TEMP_SYMLINKS:
        try:
            rel = path_obj.relative_to(link_path)
        except ValueError:
            continue
        try:
            if link_path.is_symlink() and link_path.resolve(strict=True) == real_path:
                return real_path / rel
        except OSError:
            return path_obj
    return path_obj


def _darwin_user_temp_dir():
    """Query macOS _CS_DARWIN_USER_TEMP_DIR via libSystem confstr without spawning a subprocess."""
    try:
        libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib")
        libc.confstr.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_size_t]
        libc.confstr.restype = ctypes.c_size_t
        buf = ctypes.create_string_buffer(4096)
        length = libc.confstr(CS_DARWIN_USER_TEMP_DIR, buf, len(buf))
        if 0 < length <= len(buf):
            return buf.value.decode("utf-8").strip()
    except (OSError, UnicodeDecodeError):
        pass
    return ""


def resolve_buzz_media_dir():
    """Resolve and verify the kernel-anchored OS-temp Buzz attachment staging directory."""
    temp_root = normalize_known_os_temp_prefix(Path(os.sep, "tmp"))
    if sys.platform == "darwin":
        darwin_tmp = _darwin_user_temp_dir()
        if darwin_tmp:
            temp_root = normalize_known_os_temp_prefix(Path(darwin_tmp))
    candidate = temp_root / BUZZ_MEDIA_DIRNAME
    return require_owned_safe_dir(candidate, "Buzz media directory") if candidate.exists() else None


def _open_dir_chain(root_dir, segments, mode):
    """Walk or create subdirectories strictly via dir_fd + O_NOFOLLOW; caller closes returned fd."""
    cur_fd = os.open(str(root_dir), DIR_OPEN_FLAGS)
    try:
        for segment in segments:
            try:
                os.mkdir(segment, mode=mode, dir_fd=cur_fd)
            except FileExistsError:
                pass
            next_fd = os.open(segment, DIR_OPEN_FLAGS, dir_fd=cur_fd)
            os.close(cur_fd)
            cur_fd = next_fd
    except BaseException:
        os.close(cur_fd)
        raise
    return cur_fd


def _stream_fd_with_sha256(source_file, out_handle, max_bytes):
    """Open source_file with O_NOFOLLOW, verify regular file + size cap, and stream with SHA-256."""
    in_fd = os.open(str(source_file), os.O_RDONLY | NOFOLLOW_FLAG)
    digest = hashlib.sha256()
    total_bytes = 0
    with os.fdopen(in_fd, "rb") as in_handle:
        meta = os.fstat(in_handle.fileno())
        if not stat.S_ISREG(meta.st_mode) or meta.st_size > max_bytes:
            raise MediaStoreError("source path must be a regular file within 256 MiB")
        for chunk in iter(lambda: in_handle.read(65536), b""):
            total_bytes += len(chunk)
            if total_bytes > max_bytes:
                raise MediaStoreError("source file grew beyond 256 MiB safety limit during copy")
            digest.update(chunk)
            out_handle.write(chunk)
    out_handle.flush()
    os.fsync(out_handle.fileno())
    return digest.hexdigest(), total_bytes


def _verify_dest_leaf_not_symlink_or_dir(parent_fd, leaf_name):
    """Reject an existing destination symlink or directory inside parent_fd."""
    try:
        meta = os.stat(leaf_name, dir_fd=parent_fd, follow_symlinks=False)
    except FileNotFoundError:
        return
    if stat.S_ISLNK(meta.st_mode) or stat.S_ISDIR(meta.st_mode):
        raise MediaStoreError("destination target is a symlink or directory")


def _atomic_rename_in_dir(parent_fd, parent_dir, tmp_leaf, dest_leaf):
    """Atomically replace dest_leaf with tmp_leaf pinned to parent_fd."""
    if os.rename in os.supports_dir_fd:
        os.rename(tmp_leaf, dest_leaf, src_dir_fd=parent_fd, dst_dir_fd=parent_fd)
        return
    fd_stat = os.fstat(parent_fd)
    path_stat = parent_dir.lstat()
    if has_symlink_component(parent_dir) or (fd_stat.st_dev, fd_stat.st_ino) != (path_stat.st_dev, path_stat.st_ino):
        raise MediaStoreError("destination directory changed during copy")
    os.replace(parent_dir / tmp_leaf, parent_dir / dest_leaf)


def copy_atomically_no_symlink(source_file, media_root, dest_parts, max_bytes):
    """Pin destination parent via dir_fd + O_NOFOLLOW and atomically copy source_file."""
    parent_fd = _open_dir_chain(media_root, dest_parts[:-1], mode=0o755)
    parent_dir = media_root.joinpath(*dest_parts[:-1])
    dest_leaf = dest_parts[-1]
    tmp_leaf = f".media-store-{secrets.token_hex(8)}.tmp"
    created_tmp = False
    try:
        _verify_dest_leaf_not_symlink_or_dir(parent_fd, dest_leaf)
        out_fd = os.open(tmp_leaf, os.O_WRONLY | os.O_CREAT | os.O_EXCL | NOFOLLOW_FLAG, 0o600, dir_fd=parent_fd)
        created_tmp = True
        with os.fdopen(out_fd, "wb") as out_handle:
            sha256_hex, total_bytes = _stream_fd_with_sha256(source_file, out_handle, max_bytes)
            os.fchmod(out_handle.fileno(), 0o644)
        _verify_dest_leaf_not_symlink_or_dir(parent_fd, dest_leaf)
        _atomic_rename_in_dir(parent_fd, parent_dir, tmp_leaf, dest_leaf)
        created_tmp = False
    except BaseException:
        if created_tmp:
            try:
                os.unlink(tmp_leaf, dir_fd=parent_fd)
            except OSError:
                pass
        raise
    finally:
        os.close(parent_fd)
    return parent_dir / dest_leaf, sha256_hex, total_bytes


def append_audit_record(home_dir, record):
    """Append one private mode-600 JSONL audit record under ~/.aidevops/logs/ via dir_fd + O_NOFOLLOW."""
    real_home = home_dir.resolve(strict=True)
    parent_fd = _open_dir_chain(real_home, (".aidevops", "logs"), mode=0o700)
    try:
        fd = os.open("buzz-media-store.jsonl", os.O_WRONLY | os.O_CREAT | os.O_APPEND | NOFOLLOW_FLAG, 0o600, dir_fd=parent_fd)
        with os.fdopen(fd, "a", encoding="utf-8") as handle:
            meta = os.fstat(handle.fileno())
            if not stat.S_ISREG(meta.st_mode) or meta.st_uid != os.getuid():
                raise MediaStoreError("audit log must be a user-owned regular file")
            os.fchmod(handle.fileno(), 0o600)
            handle.write(f"{json.dumps(record, sort_keys=True)}\n")
    finally:
        os.close(parent_fd)
