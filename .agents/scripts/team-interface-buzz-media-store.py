#!/usr/bin/env python3
"""Bounded owner-configured media filing helper for Buzz remote sessions (GH#41975)."""

# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

import argparse
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import re
import stat
import sys

from _team_interface_buzz_media_io import (
    append_audit_record,
    copy_atomically_no_symlink,
    normalize_known_os_temp_prefix,
    resolve_buzz_media_dir,
)
from _team_interface_buzz_media_policy import (
    MediaStoreError,
    canonical_repo_root,
    expand_absolute,
    has_symlink_component,
    is_path_within,
    require_owned_safe_dir,
    resolve_project_media_roots,
)


MAX_SOURCE_BYTES = 256 * 1024 * 1024
EVENT_ID_PATTERN = re.compile(r"^[A-Za-z0-9._:/-]{1,128}$")
FORBIDDEN_SEGMENTS = {
    ".aidevops", ".aws", ".azure", ".config", ".docker", ".git", ".gnupg", ".kube", ".ssh",
}
SENSITIVE_FILENAMES = re.compile(
    r"(?:^\.env(?:\.|$)|^auth\.json$|^\.netrc$|^\.npmrc$|^\.pypirc$|^\.git-credentials$|credentials?(?:\.|$))",
    re.IGNORECASE,
)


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


def _has_forbidden_relative_segment(rel_parts):
    """Return True if any path segment inside the allowed source root is sensitive."""
    return any(
        part in FORBIDDEN_SEGMENTS or bool(SENSITIVE_FILENAMES.search(part))
        for part in rel_parts
    )


def validate_source_file(source_raw, project_root, buzz_media_dir, home_dir):
    """Validate source regular file inside verified Buzz media dir or active project (#aidevops:trust-boundary)."""
    source_path = normalize_known_os_temp_prefix(expand_absolute(source_raw, home_dir))
    if not source_path.exists() or has_symlink_component(source_path):
        raise MediaStoreError("source file must be an existing non-symlink regular file")
    canonical_source = source_path.resolve(strict=True)
    meta = canonical_source.stat()
    if not stat.S_ISREG(meta.st_mode) or meta.st_size > MAX_SOURCE_BYTES:
        raise MediaStoreError("source path must be a regular file within the 256 MiB safety limit")
    allowed_sources = [project_root, *([buzz_media_dir] if buzz_media_dir is not None else [])]
    matched_root = next((root for root in allowed_sources if is_path_within(root, canonical_source)), None)
    if matched_root is None:
        raise MediaStoreError("source file must live inside the active project worktree or verified Buzz media directory")
    if _has_forbidden_relative_segment(canonical_source.relative_to(matched_root).parts):
        raise MediaStoreError("source file is inside a forbidden sensitive or Git path")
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
    if _has_forbidden_relative_segment(parts):
        raise MediaStoreError("destination path contains a forbidden sensitive segment")
    return parts


def resolve_bound_project_root(requested_project, home_dir):
    """Resolve project root and enforce session pinning when AIDEVOPS_REMOTE_PROJECT_ROOT is set."""
    env_project = os.environ.get("AIDEVOPS_REMOTE_PROJECT_ROOT", "").strip()
    if env_project:
        pinned_root = require_owned_safe_dir(expand_absolute(env_project, home_dir), "session project root")
        if requested_project:
            requested_root = require_owned_safe_dir(expand_absolute(requested_project, home_dir), "project root")
            if canonical_repo_root(requested_root) != canonical_repo_root(pinned_root):
                raise MediaStoreError("--project must match the active remote session repository")
            return requested_root
        return pinned_root
    return require_owned_safe_dir(expand_absolute(requested_project or os.getcwd(), home_dir), "project root")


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


def parse_args(argv=None):
    """Parse bounded CLI arguments for buzz media-store (no trust-boundary override flags)."""
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source", required=True, help="source regular file inside worktree or buzz-agent-media")
    parser.add_argument("--dest", required=True, help="relative destination path inside declared buzz_media_roots")
    parser.add_argument("--root", default="", help="declared media root (optional when project declares one)")
    parser.add_argument("--project", default="", help="active project or worktree root (pinned to AIDEVOPS_REMOTE_PROJECT_ROOT when set)")
    parser.add_argument("--event-id", default="", help="optional bounded Buzz event reference for audit correlation")
    return parser.parse_args(argv)


def main(argv=None):
    """Validate trust boundaries, file one media artifact, and record audit evidence."""
    args = parse_args(argv)
    home_dir = Path.home().resolve()
    project_root = resolve_bound_project_root(args.project, home_dir)
    repos_path = home_dir / ".config" / "aidevops" / "repos.json"

    event_id = args.event_id.strip()
    if event_id and not EVENT_ID_PATTERN.fullmatch(event_id):
        raise MediaStoreError("event-id must match [A-Za-z0-9._:/-]{1,128}")

    buzz_media_dir = resolve_buzz_media_dir()
    allowed_roots = resolve_project_media_roots(project_root, repos_path, home_dir)
    target_root = select_target_root(allowed_roots, args.root, home_dir)
    source_file = validate_source_file(args.source, project_root, buzz_media_dir, home_dir)
    dest_parts = validate_dest_relative(args.dest)
    final_dest, sha256_hex, size_bytes = copy_atomically_no_symlink(
        source_file, target_root, dest_parts, MAX_SOURCE_BYTES
    )

    append_audit_record(home_dir, {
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
