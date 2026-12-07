#!/usr/bin/env python3
"""Bounded owner-configured media filing helper for Buzz remote sessions (GH#41975)."""

# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

import argparse
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import sys
import tempfile


MAX_MEDIA_ROOTS = 5
MAX_REPOS_BYTES = 1024 * 1024
MAX_SOURCE_BYTES = 256 * 1024 * 1024
BUZZ_MEDIA_DIRNAME = "buzz-agent-media"
EVENT_ID_PATTERN = re.compile(r"^[A-Za-z0-9._:/-]{1,128}$")
SENSITIVE_FILENAMES = re.compile(
    r"(?:^\.env(?:\.|$)|^auth\.json$|^\.netrc$|^\.npmrc$|^\.pypirc$|^\.git-credentials$|credentials?(?:\.|$))",
    re.IGNORECASE,
)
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


def has_symlink_component(path):
    """Return True if any existing component from filesystem root to path is a symlink."""
    resolved_parts = Path(path).parts
    if not resolved_parts:
        return True
    current = Path(resolved_parts[0])
    for part in resolved_parts[1:]:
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


def normalize_os_tmpdir_prefix(path_obj):
    """Rewrite only an OS temp-dir symlink prefix (e.g. macOS /var -> /private/var)."""
    raw_tmp = Path(tempfile.gettempdir())
    if not is_path_within(raw_tmp, path_obj):
        return path_obj
    try:
        real_tmp = raw_tmp.resolve(strict=True)
    except OSError:
        return path_obj
    return real_tmp / path_obj.relative_to(raw_tmp)


def require_owned_safe_dir(path_obj, label):
    """Verify an existing non-symlink directory owned by the current user and not world-writable."""
    if not path_obj.exists() or has_symlink_component(path_obj):
        raise MediaStoreError(f"{label} must be an existing non-symlink directory")
    canonical = path_obj.resolve(strict=True)
    meta = canonical.stat()
    if not stat.S_ISDIR(meta.st_mode):
        raise MediaStoreError(f"{label} must be a directory")
    if meta.st_uid != os.getuid():
        raise MediaStoreError(f"{label} must be owned by the current user")
    if meta.st_mode & 0o002:
        raise MediaStoreError(f"{label} must not be world-writable")
    return canonical


def resolve_linked_worktree_parent(real_project):
    """Return canonical parent repo root when real_project is a linked git worktree."""
    git_marker = real_project / ".git"
    if not git_marker.is_file() or git_marker.is_symlink():
        return None
    try:
        match = re.search(r"^gitdir:\s*(.+)$", git_marker.read_text(encoding="utf-8"), re.MULTILINE)
        if not match:
            return None
        git_dir = (real_project / match.group(1).strip()).resolve(strict=True)
        return git_dir.parent.parent.parent.resolve(strict=True) if git_dir.parent.name == "worktrees" else None
    except OSError:
        return None


def canonical_repo_root(project_path):
    """Resolve a canonical repository or linked worktree to its parent canonical repository root."""
    real_project = Path(project_path).resolve(strict=True)
    return resolve_linked_worktree_parent(real_project) or real_project


def load_repos_config(repos_path):
    """Read and validate owner-controlled repos.json (never .aidevops.json)."""
    resolved = Path(repos_path)
    try:
        meta = resolved.lstat()
        if not stat.S_ISREG(meta.st_mode) or resolved.is_symlink():
            raise MediaStoreError("repos.json must be a regular non-symlink file")
        if meta.st_size > MAX_REPOS_BYTES:
            raise MediaStoreError("repos.json exceeds maximum supported size")
        data = json.loads(resolved.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as error:
        raise MediaStoreError("repos.json is unavailable or invalid") from error
    entries = data.get("initialized_repos") if isinstance(data, dict) else None
    if not isinstance(entries, list):
        raise MediaStoreError("repos.json is missing initialized_repos")
    return entries


def validate_media_root(raw_root, home_dir, registered_roots):
    """Validate one repos.json buzz_media_roots entry (#aidevops:trust-boundary)."""
    expanded = expand_absolute(raw_root, home_dir)
    canonical = require_owned_safe_dir(expanded, "buzz_media_roots directory")
    real_home = home_dir.resolve()
    if canonical == Path(canonical.anchor) or canonical == real_home or is_path_within(canonical, real_home):
        raise MediaStoreError("buzz_media_roots directory must not be /, $HOME, or an ancestor of $HOME")
    if ".git" in canonical.parts or (canonical / ".git").exists():
        raise MediaStoreError("buzz_media_roots directory must not be a Git repository")
    sensitive_roots = [real_home.joinpath(*parts) for parts in SENSITIVE_HOME_DIRS]
    if any(is_path_within(root, canonical) or is_path_within(canonical, root) for root in sensitive_roots):
        raise MediaStoreError("buzz_media_roots directory overlaps a sensitive user directory")
    if any(is_path_within(root, canonical) or is_path_within(canonical, root) for root in registered_roots):
        raise MediaStoreError("buzz_media_roots directory overlaps a registered repository")
    return canonical


def scan_registered_repos(entries, active_repo, home_dir):
    """Collect resolved registered repository roots and locate the active project entry."""
    registered_roots = []
    matched_entry = None
    for entry in entries:
        raw_entry_path = entry.get("path") if isinstance(entry, dict) else None
        if not isinstance(raw_entry_path, str) or not raw_entry_path.strip():
            continue
        try:
            resolved_entry = expand_absolute(raw_entry_path, home_dir).resolve(strict=True)
        except (MediaStoreError, OSError):
            continue
        registered_roots.append(resolved_entry)
        if resolved_entry == active_repo:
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


def select_target_root(allowed_roots, requested_root, home_dir):
    """Select one validated media root matching --root or the sole declared root."""
    if not requested_root:
        if len(allowed_roots) == 1:
            return allowed_roots[0]
        raise MediaStoreError("multiple buzz_media_roots declared; pass --root to choose one")
    requested_canonical = expand_absolute(requested_root, home_dir).resolve(strict=True)
    if requested_canonical not in allowed_roots:
        raise MediaStoreError("requested --root is not in this project's declared buzz_media_roots")
    return requested_canonical


def resolve_buzz_media_dir(override_raw, home_dir):
    """Resolve and verify the Buzz attachment staging directory when present."""
    if override_raw:
        candidate = expand_absolute(override_raw, home_dir)
        return require_owned_safe_dir(candidate, "Buzz media directory") if candidate.exists() else None
    real_tmp = Path(tempfile.gettempdir()).resolve(strict=True)
    candidate = real_tmp / BUZZ_MEDIA_DIRNAME
    return require_owned_safe_dir(candidate, "Buzz media directory") if candidate.exists() else None


def validate_source_file(source_raw, project_root, buzz_media_dir, home_dir):
    """Validate source regular file inside verified Buzz media dir or active project (#aidevops:trust-boundary)."""
    source_path = normalize_os_tmpdir_prefix(expand_absolute(source_raw, home_dir))
    if not source_path.exists() or has_symlink_component(source_path):
        raise MediaStoreError("source file must be an existing non-symlink regular file")
    canonical_source = source_path.resolve(strict=True)
    meta = canonical_source.stat()
    if not stat.S_ISREG(meta.st_mode):
        raise MediaStoreError("source path must be a regular file")
    if meta.st_size > MAX_SOURCE_BYTES:
        raise MediaStoreError("source file exceeds 256 MiB safety limit")
    if ".git" in canonical_source.parts or SENSITIVE_FILENAMES.search(canonical_source.name):
        raise MediaStoreError("source file is a forbidden sensitive or Git file")
    allowed_sources = [project_root, *([buzz_media_dir] if buzz_media_dir is not None else [])]
    if not any(is_path_within(root, canonical_source) for root in allowed_sources):
        raise MediaStoreError("source file must live inside the active project worktree or verified Buzz media directory")
    return canonical_source


def validate_dest_relative(dest_rel):
    """Validate destination relative POSIX path without traversal, symlinks, or sensitive names."""
    if not isinstance(dest_rel, str) or not dest_rel.strip() or dest_rel != dest_rel.strip():
        raise MediaStoreError("destination path must be a non-empty relative path")
    if dest_rel.startswith("/") or "\\" in dest_rel or "\x00" in dest_rel:
        raise MediaStoreError("destination path must be a relative POSIX path")
    parts = [part for part in dest_rel.split("/") if part != ""]
    if not parts or any(part in {".", "..", ".git"} for part in parts):
        raise MediaStoreError("destination path contains forbidden segments")
    if any(ord(ch) < 32 or ord(ch) == 127 for part in parts for ch in part):
        raise MediaStoreError("destination path contains control characters")
    if SENSITIVE_FILENAMES.search(parts[-1]):
        raise MediaStoreError("destination filename is forbidden")
    return parts


def ensure_dest_parent_dir(media_root, parent_parts):
    """Create destination parent directories without following symlinks."""
    current = media_root
    for segment in parent_parts:
        current = current / segment
        if current.is_symlink():
            raise MediaStoreError(f"destination parent component is unsafe: {segment}")
        if current.exists():
            if not current.is_dir():
                raise MediaStoreError(f"destination parent component is unsafe: {segment}")
        else:
            current.mkdir(mode=0o755)
    return current


def stream_file_with_sha256(source_file, out_handle):
    """Copy bytes from source_file into out_handle and return (sha256_hex, total_bytes)."""
    digest = hashlib.sha256()
    total_bytes = 0
    with source_file.open("rb") as in_handle:
        for chunk in iter(lambda: in_handle.read(65536), b""):
            digest.update(chunk)
            total_bytes += len(chunk)
            out_handle.write(chunk)
    out_handle.flush()
    os.fsync(out_handle.fileno())
    return digest.hexdigest(), total_bytes


def copy_atomically_no_symlink(source_file, media_root, dest_parts):
    """Create destination directories safely without following symlinks and copy bytes atomically."""
    parent_dir = ensure_dest_parent_dir(media_root, dest_parts[:-1])
    target = parent_dir / dest_parts[-1]
    if target.is_symlink() or (target.exists() and target.is_dir()):
        raise MediaStoreError("destination target is a symlink or directory")
    fd, tmp_name = tempfile.mkstemp(prefix=".media-store-", dir=str(parent_dir))
    try:
        with os.fdopen(fd, "wb") as out_handle:
            sha256_hex, total_bytes = stream_file_with_sha256(source_file, out_handle)
        os.chmod(tmp_name, 0o644)
        os.replace(tmp_name, target)
    except BaseException:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise
    return target, sha256_hex, total_bytes


def overlay_audit_fields():
    """Extract non-secret correlation metadata from the active overlay when available."""
    overlay_path = os.environ.get("AIDEVOPS_TEAM_INTERFACE_OVERLAY", "").strip()
    if not overlay_path:
        return {}
    try:
        data = json.loads(Path(overlay_path).read_text(encoding="utf-8"))
        context = data.get("context") if isinstance(data, dict) else {}
        agent = data.get("agent") if isinstance(data, dict) else {}
        return {
            "agent_id": agent.get("agent_id", "") if isinstance(agent, dict) else "",
            "conversation_ref": context.get("conversation_ref", "") if isinstance(context, dict) else "",
            "correlation_ref": context.get("correlation_ref", "") if isinstance(context, dict) else "",
        }
    except (OSError, json.JSONDecodeError):
        return {}


def append_audit_record(audit_path, record):
    """Append one private JSONL audit record for every media-store write."""
    audit_path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    if audit_path.is_symlink():
        raise MediaStoreError("audit log path must not be a symlink")
    fd = os.open(str(audit_path), os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
    os.fchmod(fd, 0o600)
    with os.fdopen(fd, "a", encoding="utf-8") as handle:
        handle.write(f"{json.dumps(record, sort_keys=True)}\n")


def parse_args(argv=None):
    """Parse bounded CLI arguments for buzz media-store."""
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source", required=True, help="source regular file inside worktree or buzz-agent-media")
    parser.add_argument("--dest", required=True, help="relative destination path inside declared buzz_media_roots")
    parser.add_argument("--root", default="", help="declared media root (optional when project declares one)")
    parser.add_argument("--project", default="", help="active project or worktree root (default: AIDEVOPS_REMOTE_PROJECT_ROOT or cwd)")
    parser.add_argument("--event-id", default="", help="optional bounded Buzz event reference for audit correlation")
    parser.add_argument("--repos", default="", help="repos.json path (default: AIDEVOPS_REPOS_JSON or ~/.config/aidevops/repos.json)")
    parser.add_argument("--audit-log", default="", help="audit JSONL path (default: ~/.aidevops/logs/buzz-media-store.jsonl)")
    parser.add_argument("--buzz-media-dir", default="", help="override Buzz attachment directory (testing only)")
    return parser.parse_args(argv)


def main(argv=None):
    """Validate trust boundaries, file one media artifact, and record audit evidence."""
    args = parse_args(argv)
    home_dir = Path.home().resolve()
    project_raw = args.project or os.environ.get("AIDEVOPS_REMOTE_PROJECT_ROOT", "") or os.getcwd()
    project_root = require_owned_safe_dir(expand_absolute(project_raw, home_dir), "project root")
    repos_raw = args.repos or os.environ.get("AIDEVOPS_REPOS_JSON", "") or str(home_dir / ".config" / "aidevops" / "repos.json")
    repos_path = expand_absolute(repos_raw, home_dir)

    event_id = args.event_id.strip()
    if event_id and not EVENT_ID_PATTERN.fullmatch(event_id):
        raise MediaStoreError("event-id must match [A-Za-z0-9._:/-]{1,128}")

    buzz_media_dir = resolve_buzz_media_dir(args.buzz_media_dir, home_dir)
    allowed_roots = resolve_project_media_roots(project_root, repos_path, home_dir)
    target_root = select_target_root(allowed_roots, args.root, home_dir)
    source_file = validate_source_file(args.source, project_root, buzz_media_dir, home_dir)
    dest_parts = validate_dest_relative(args.dest)
    final_dest, sha256_hex, size_bytes = copy_atomically_no_symlink(source_file, target_root, dest_parts)

    audit_raw = args.audit_log or os.environ.get("AIDEVOPS_BUZZ_MEDIA_AUDIT_LOG", "") or str(home_dir / ".aidevops" / "logs" / "buzz-media-store.jsonl")
    append_audit_record(expand_absolute(audit_raw, home_dir), {
        "action": "copy",
        "bytes": size_bytes,
        "dest_rel": "/".join(dest_parts),
        "event_id": event_id,
        "media_root": str(target_root),
        "project_root": str(project_root),
        "sha256": sha256_hex,
        "timestamp": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        **overlay_audit_fields(),
    })
    print(json.dumps({
        "bytes": size_bytes,
        "dest": str(final_dest),
        "media_root": str(target_root),
        "relative_path": "/".join(dest_parts),
        "sha256": sha256_hex,
    }, sort_keys=True))
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (MediaStoreError, OSError, ValueError) as error:
        print(f"team-interface-buzz-media-store: {error}", file=sys.stderr)
        raise SystemExit(1) from error
