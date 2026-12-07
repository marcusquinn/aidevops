"""Trust-boundary policy helpers for owner-declared Buzz media roots (GH#41975)."""

# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys


MAX_MEDIA_ROOTS = 5
MAX_REPOS_BYTES = 1024 * 1024
BUZZ_MEDIA_DIRNAME = "buzz-agent-media"
NOFOLLOW_FLAG = getattr(os, "O_NOFOLLOW", 0)
SENSITIVE_HOME_DIRS = (
    (".aidevops",),
    (".aws",),
    (".azure",),
    (".config",),
    (".docker",),
    (".gnupg",),
    (".kube",),
    (".local", "share", "opencode"),
    (".ssh",),
)


class MediaStoreError(ValueError):
    """Raised when a media-store trust-boundary or argument check fails."""


def project_root_validation_error(stderr_text):
    """Preserve explicit buzz_media_roots validation errors while keeping default failure text."""
    lines = (stderr_text or "").strip().splitlines()
    last_line = lines[-1] if lines else ""
    if "buzz_media_roots" in last_line:
        return last_line.removeprefix("team-interface-opencode-overlay: ").strip()
    return "project root is not a registered canonical repository or linked worktree"


def has_symlink_component(path):
    """Return True if any existing component from filesystem root to path is a symlink."""
    path_obj = Path(path)
    if not path_obj.is_absolute() or ".." in path_obj.parts:
        return True
    current = Path(path_obj.parts[0])
    for part in path_obj.parts[1:]:
        current = current / part
        try:
            if stat.S_ISLNK(current.lstat().st_mode):
                return True
        except OSError:
            return True
    return False


def is_path_within(base, candidate):
    """Return True when candidate equals base or lies strictly inside base."""
    try:
        Path(candidate).relative_to(Path(base))
        return True
    except ValueError:
        return False


def expand_absolute(raw_path, home_dir):
    """Expand a leading ~/ against home_dir and require an absolute, traversal-free path."""
    if not isinstance(raw_path, str) or not raw_path.strip() or raw_path != raw_path.strip():
        raise MediaStoreError("path must be a non-empty string")
    if raw_path == "~" or "\x00" in raw_path:
        raise MediaStoreError("path must name a concrete location")
    expanded = str(home_dir / raw_path[2:]) if raw_path.startswith("~/") else raw_path
    path_obj = Path(expanded)
    if not path_obj.is_absolute() or ".." in path_obj.parts:
        raise MediaStoreError("path must be absolute and must not contain '..'")
    return path_obj


def normalize_known_os_temp_prefix(path_obj):
    """Rewrite only macOS OS root temp symlinks (/var -> /private/var, /tmp -> /private/tmp)."""
    raw_str = str(path_obj)
    for link_root, real_root in (("/var", "/private/var"), ("/tmp", "/private/tmp")):
        if raw_str != link_root and not raw_str.startswith(f"{link_root}/"):
            continue
        link_path = Path(link_root)
        try:
            if link_path.is_symlink() and str(link_path.resolve(strict=True)) == real_root:
                return Path(f"{real_root}{raw_str[len(link_root):]}")
        except OSError:
            return path_obj
    return path_obj


def require_owned_safe_dir(path_obj, label):
    """Verify an existing non-symlink directory owned by the current user and not world-writable."""
    if not path_obj.exists() or has_symlink_component(path_obj):
        raise MediaStoreError(f"{label} must be an existing non-symlink directory")
    canonical = path_obj.resolve(strict=True)
    meta = canonical.stat()
    if not stat.S_ISDIR(meta.st_mode) or meta.st_uid != os.getuid() or (meta.st_mode & 0o002):
        raise MediaStoreError(f"{label} must be a user-owned, non-world-writable directory")
    return canonical


def _worktree_backpointer_matches(git_dir, real_marker):
    """Return True when <git_dir>/gitdir is a regular file pointing back to real_marker."""
    back_ptr = git_dir / "gitdir"
    if not back_ptr.is_file() or back_ptr.is_symlink():
        return False
    target_text = back_ptr.read_text(encoding="utf-8").strip()
    return bool(target_text) and (git_dir / target_text).resolve(strict=True) == real_marker


def resolve_linked_worktree_parent(real_project):
    """Return canonical parent repo root only when bidirectional Git worktree links verify."""
    git_marker = real_project / ".git"
    if not git_marker.is_file() or git_marker.is_symlink():
        return None
    try:
        match = re.search(r"^gitdir:\s*(.+)$", git_marker.read_text(encoding="utf-8"), re.MULTILINE)
        if not match:
            return None
        git_dir = (real_project / match.group(1).strip()).resolve(strict=True)
        valid_layout = git_dir.parent.name == "worktrees" and git_dir.parent.parent.name == ".git"
        if not valid_layout or not _worktree_backpointer_matches(git_dir, git_marker.resolve(strict=True)):
            return None
        return git_dir.parent.parent.parent.resolve(strict=True)
    except OSError:
        return None


def canonical_repo_root(project_path):
    """Resolve a canonical repository or verified linked worktree to its parent repository root."""
    real_project = Path(project_path).resolve(strict=True)
    return resolve_linked_worktree_parent(real_project) or real_project


def load_repos_config(repos_path):
    """Read and verify owner-controlled repos.json via O_NOFOLLOW (never .aidevops.json)."""
    resolved = Path(repos_path)
    if has_symlink_component(resolved):
        raise MediaStoreError("repos.json must not contain symlink components")
    try:
        fd = os.open(str(resolved), os.O_RDONLY | NOFOLLOW_FLAG)
        with os.fdopen(fd, "r", encoding="utf-8") as handle:
            meta = os.fstat(handle.fileno())
            if not stat.S_ISREG(meta.st_mode) or meta.st_uid != os.getuid() or (meta.st_mode & 0o002):
                raise MediaStoreError("repos.json must be a user-owned, non-world-writable regular file")
            if meta.st_size > MAX_REPOS_BYTES:
                raise MediaStoreError("repos.json exceeds maximum supported size")
            data = json.loads(handle.read(MAX_REPOS_BYTES + 1))
    except (OSError, json.JSONDecodeError) as error:
        raise MediaStoreError("repos.json is unavailable or invalid") from error
    entries = data.get("initialized_repos") if isinstance(data, dict) else None
    if not isinstance(entries, list):
        raise MediaStoreError("repos.json is missing initialized_repos")
    return entries


def _has_git_ancestor(canonical):
    """Return True if canonical or any ancestor directory contains a .git marker."""
    return any((parent / ".git").exists() for parent in (canonical, *canonical.parents))


def validate_media_root(raw_root, home_dir, registered_roots):
    """Validate one repos.json buzz_media_roots entry (#aidevops:trust-boundary)."""
    real_home = home_dir.resolve()
    expanded = expand_absolute(raw_root, real_home)
    canonical = require_owned_safe_dir(expanded, "buzz_media_roots directory")
    if canonical == Path(canonical.anchor) or canonical == real_home or is_path_within(canonical, real_home):
        raise MediaStoreError("buzz_media_roots directory must not be /, $HOME, or an ancestor of $HOME")
    if ".git" in canonical.parts or _has_git_ancestor(canonical):
        raise MediaStoreError("buzz_media_roots directory must not live inside a Git repository")
    sensitive_roots = [real_home.joinpath(*parts) for parts in SENSITIVE_HOME_DIRS]
    sensitive_roots.append(real_home / "Git" / "_worktrees")
    blocked_roots = [*sensitive_roots, *registered_roots]
    if any(is_path_within(root, canonical) or is_path_within(canonical, root) for root in blocked_roots):
        raise MediaStoreError("buzz_media_roots directory overlaps a sensitive directory or repository")
    return canonical


def scan_registered_repos(entries, active_repo, home_dir):
    """Collect canonical registered repository roots and locate the first matching project entry."""
    real_home = home_dir.resolve()
    registered_roots = []
    matched_entry = None
    for entry in entries:
        raw_entry_path = entry.get("path") if isinstance(entry, dict) else None
        if not isinstance(raw_entry_path, str) or not raw_entry_path.strip():
            continue
        try:
            resolved_entry = canonical_repo_root(expand_absolute(raw_entry_path, real_home))
        except (MediaStoreError, OSError):
            continue
        registered_roots.append(resolved_entry)
        if matched_entry is None and resolved_entry == active_repo:
            matched_entry = entry
    return matched_entry, registered_roots


def resolve_project_media_roots(project_path, repos_path, home_dir):
    """Return validated buzz_media_roots declared for project_path in repos.json."""
    active_repo = canonical_repo_root(project_path)
    entries = load_repos_config(repos_path)
    matched_entry, registered_roots = scan_registered_repos(entries, active_repo, home_dir)
    if matched_entry is None:
        raise MediaStoreError("active project is not registered in repos.json")
    declared = matched_entry.get("buzz_media_roots")
    if not isinstance(declared, list) or not declared:
        raise MediaStoreError("no buzz_media_roots declared for this project in repos.json")
    if len(declared) > MAX_MEDIA_ROOTS:
        raise MediaStoreError(f"buzz_media_roots exceeds limit of {MAX_MEDIA_ROOTS} entries")
    return [validate_media_root(item, home_dir, registered_roots) for item in declared]


def system_buzz_temp_root():
    """Return the kernel-verified OS temp root immune to caller TMPDIR spoofing."""
    if sys.platform == "darwin":
        try:
            raw = subprocess.check_output(["/usr/bin/getconf", "DARWIN_USER_TEMP_DIR"], text=True, timeout=5).strip()
            if raw:
                return normalize_known_os_temp_prefix(Path(raw))
        except (OSError, subprocess.SubprocessError):
            pass
    return normalize_known_os_temp_prefix(Path("/tmp"))


def resolve_buzz_media_dir():
    """Resolve and verify the OS-temp Buzz attachment staging directory when present."""
    candidate = system_buzz_temp_root() / BUZZ_MEDIA_DIRNAME
    return require_owned_safe_dir(candidate, "Buzz media directory") if candidate.exists() else None
