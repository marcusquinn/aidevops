"""Read-only discovery for the temporary cleanup; paths grant no authority."""

import os
from pathlib import Path
import subprocess  # nosec B404 # exception classification only
import time

from .enrollment import _git_directory
from .helper_budget import helper_timeout
from .legacy_options import advance, queue
from .preservation import _run
from .reclaim.trash import RESERVED_NAMES
from .retirement import _id
from .retirement_containers import CONTAINER_PREFIXES
from .wip_ref import native_git


def same_tree(path, plan):
    admin = Path(plan["admin"])
    if (_id(path) != plan["directory"] or _git_directory(path) != admin
            or _id(admin) != plan["admin_identity"]):
        raise ValueError("worktree-replaced")


def _registered(common: str, remaining: float) -> list[str]:
    output = _run([native_git(), "--git-dir", common, "worktree", "list", "--porcelain", "-z"],
                  timeout=min(remaining, helper_timeout(None)))
    paths = [field.removeprefix("worktree ") for field in output.split("\0")
             if field.startswith("worktree ")]
    if not paths:
        raise ValueError("empty-git-worktree-inventory")
    # Git lists the main (or bare) checkout first; it is not a linked worktree.
    return paths[1:]


def _directories(root: Path) -> list[str]:
    if not root.is_absolute() or root.resolve() != root:
        raise ValueError("noncanonical-worktree-root")
    try:
        # The reclaim trash holds already-retired trees for the reaper
        # (GH#41612); the orphan quarantine holds pulse leftovers (GH#41708).
        return [str(path) for path in root.iterdir()
                if (path.is_symlink() or path.is_dir()) and path.name not in RESERVED_NAMES]
    except FileNotFoundError:
        return []


_CONTAINERS = CONTAINER_PREFIXES


def managed_root() -> Path:
    """Return the canonical managed worktree base selected by the operator."""
    default_root = Path.home() / "Git" / "_worktrees"
    root = Path(os.environ.get("AIDEVOPS_WORKTREE_BASE_DIR", default_root)).expanduser()
    if not root.is_absolute() or root.resolve() != root:
        raise ValueError("noncanonical-worktree-root")
    return root


def containers(root: Path) -> list[str]:
    """Return private retirement containers under the base, from the filesystem.

    Enumeration is unconditional and independent of the generation rotation, so a
    staging tree whose generation left the rotation is still discovered (GH#40569).
    """
    if not root.is_absolute() or root.resolve() != root:
        raise ValueError("noncanonical-worktree-root")
    try:
        entries = list(root.iterdir())
    except FileNotFoundError:
        return []
    return sorted(str(path) for path in entries
                  if path.is_dir() and not path.is_symlink()
                  and path.name.startswith(_CONTAINERS))


def _retirement_container(path: str) -> bool:
    """True for a private retirement container or the tree inside it.

    Each belongs to an in-flight retirement that resumes through its own
    journal; as a discovered candidate it is only noise (GH#37326).
    """
    candidate = Path(path)
    return any(name.startswith(_CONTAINERS)
               for name in (candidate.name, candidate.parent.name))


_DISCOVERY_CURSOR = "legacy-discovery-position"


def _discovery_sources(root, repositories, store):
    sources = [{"path": str(root), "kind": "local"}]
    sources.extend({"path": common, "kind": "registered"} for common in sorted(repositories))
    if store is not None:
        return queue(store, sources, _DISCOVERY_CURSOR)
    return sources


def _probe_source(entry, root, remaining, index):
    source = entry["path"]
    try:
        found = _directories(root) if entry["kind"] == "local" else _registered(source, remaining)
    except subprocess.TimeoutExpired as error:
        # Rotate past probes that got a full slice; retry tail-slice timeouts next pass.
        should_advance = index == 0 or remaining >= helper_timeout(None)
        return None, should_advance, {"path": source, "reason": type(error).__name__}
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        # Rotate past non-budget failures too.
        return None, True, {"path": source, "reason": type(error).__name__}
    return found, True, None


def _record_discovered(paths, found):
    for path in found:
        if _retirement_container(path):
            continue
        paths.setdefault(path, {
            "path": path, "generations": set(), "runs": {}, "last_event": 0,
            "modern": False, "unbound": True,
        })


def discover(items, repositories, deadline, store):
    """Union Git registrations, central directories and historical registry paths.

    Missing process records remain missing. Never manufacture generations, owners
    or admission events; the existing inspector decides whether a path is eligible.
    """
    paths = {item["path"]: item for item in items}
    errors = []
    root = managed_root()
    sources = _discovery_sources(root, repositories, store)
    last = None
    for index, entry in enumerate(sources):
        source = entry["path"]
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            errors.append({"path": source, "reason": "discovery-budget-exhausted"})
            break
        found, should_advance, error = _probe_source(entry, root, remaining, index)
        if should_advance:
            last = source
        if error is not None:
            errors.append(error)
            continue
        _record_discovered(paths, found)
    if store is not None and last is not None:
        advance(store, last, _DISCOVERY_CURSOR)
    return sorted(paths.values(), key=lambda item: (item["last_event"], item["path"])), errors
