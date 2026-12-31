#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Plan and execute interruption-safe canonical repository layout migrations."""

from __future__ import annotations

import argparse
import importlib.util
import json
import os
import re
import shlex
import shutil
import sqlite3
import stat
import subprocess
import sys
import tempfile
import time
import uuid
from pathlib import Path
from typing import Any, Iterable, NamedTuple

from opencode_db_compat import v2_db_path
from repo_layout_common import (
    MigrationError as MigrationError,
    atomic_write as atomic_write,
    canonical_bytes as canonical_bytes,
    expand_path as expand_path,
    file_sha256 as file_sha256,
    git as git,
    load_json as load_json,
    private_directory as private_directory,
    run as run,
    sha256_bytes as sha256_bytes,
)
from repo_layout_references import (
    assert_external_references_acknowledged,
    discover_external_references,
    external_reference_summary,
)
from repo_layout_repository import (
    REMOTE_RE as REMOTE_RE,
    discover_repositories as discover_repositories,
    linked_pointer_records as linked_pointer_records,
    parse_remote as parse_remote,
    prunable_worktree_paths as prunable_worktree_paths,
    recommended_path as recommended_path,
    repository_fingerprint as repository_fingerprint,
    status_records as status_records,
    working_tree_digest as working_tree_digest,
    worktree_records as worktree_records,
)
from repo_layout_selection import (
    nested_first_order as nested_first_order,
    nested_relative_paths as nested_relative_paths,
    validate_disjoint_destinations as validate_disjoint_destinations,
    validate_registered_source as validate_registered_source,
)


PLAN_SCHEMA = "aidevops-repo-layout-plan/v1"
RECEIPT_SCHEMA = "aidevops-repo-layout-receipt/v1"
PRUNED_KEY = "backups:database-pruned"
DEFAULT_RETENTION_DAYS = 7
RETENTION_ENV = "AIDEVOPS_REPO_LAYOUT_BACKUP_RETENTION_DAYS"

# The scoped sibling has a hyphenated filename; load it relative to this script.
_sqlite_spec = importlib.util.spec_from_file_location(
    "repo_layout_migrate_sqlite", Path(__file__).with_name("repo_layout_migrate-sqlite.py")
)
if _sqlite_spec is None or _sqlite_spec.loader is None:
    raise ImportError("Cannot load repo layout SQLite inspection module")
_sqlite_module = importlib.util.module_from_spec(_sqlite_spec)
_sqlite_spec.loader.exec_module(_sqlite_module)
sqlite_schema = _sqlite_module.sqlite_schema
validated_sql_target = _sqlite_module.validated_sql_target
sqlite_consumer = _sqlite_module.sqlite_consumer
scoped_integrity_ok = _sqlite_module.scoped_integrity_ok
sqlite_consumer_rows = _sqlite_module.sqlite_consumer_rows


def nearest_existing_parent(path: Path) -> Path:
    """Find the nearest existing parent without creating anything."""
    candidate = path
    while not candidate.exists() and candidate != candidate.parent:
        candidate = candidate.parent
    if not candidate.is_dir():
        raise MigrationError(f"No safe destination parent exists for {path}")
    return candidate


def safe_destination_parent(workspace: Path, destination: Path) -> Path:
    """Reject symlink escapes and return the nearest destination parent."""
    candidate = destination.parent
    while candidate != workspace:
        if candidate.exists() and candidate.is_symlink():
            raise MigrationError(f"Destination traverses a symlink: {candidate}")
        if candidate == candidate.parent or not path_is_inside(workspace, candidate):
            raise MigrationError("Destination escaped the workspace")
        candidate = candidate.parent
    parent = nearest_existing_parent(destination.parent)
    if parent.is_symlink() or not path_is_inside(workspace, parent.resolve()):
        raise MigrationError("Destination parent escaped the workspace")
    return parent


def same_existing_path(first: Path, second: Path) -> bool:
    """Return whether two existing names resolve to the same filesystem object."""
    try:
        return os.path.samefile(first, second)
    except (FileNotFoundError, OSError):
        return False


def path_is_inside(parent: Path, candidate: Path) -> bool:
    """Return whether candidate is at or below parent lexically."""
    try:
        candidate.relative_to(parent)
        return True
    except ValueError:
        return False


def existing_optional_path(value: str | None, default: Path) -> Path | None:
    """Resolve an optional path, returning None when it does not exist."""
    path = expand_path(value) if value else default
    return path if path.exists() else None


def migration_mappings(repositories: Iterable[dict[str, Any]]) -> dict[str, str]:
    """Build the exact old-to-new path map."""
    return {item["source"]: item["destination"] for item in repositories}


def plan_consumers(args: argparse.Namespace, mappings: dict[str, str]) -> dict[str, Any]:
    """Inventory local config, terminal, runtime database, and marker consumers."""
    home = Path.home()
    repos_json = expand_path(args.repos_json) if args.repos_json else home / ".config/aidevops/repos.json"
    tabby = existing_optional_path(
        args.tabby_config,
        home / "Library/Application Support/tabby/config.yaml",
    )
    opencode = existing_optional_path(
        args.opencode_db,
        home / ".local/share/opencode/opencode.db",
    )
    isolated_root = existing_optional_path(
        args.isolated_root,
        home / ".aidevops/.agent-workspace/work/opencode-interactive",
    )
    recovery_root = existing_optional_path(
        args.recovery_root,
        home / ".aidevops/.agent-workspace/work/opencode-tabby-recovery",
    )
    consumers: dict[str, Any] = {
        "repos_json": None,
        "tabby": None,
        "databases": [],
        "markers": [],
    }
    consumers["repos_json"] = repos_json_consumer(repos_json, mappings)
    consumers["tabby"] = tabby_consumer(tabby, mappings)
    for database in consumer_database_paths(opencode, isolated_root, include_v2=not args.opencode_db, home=home):
        consumers["databases"].append(sqlite_consumer(database, mappings))
    consumers["markers"] = recovery_marker_consumers(recovery_root, mappings)
    return consumers


def registration_destination(item: Any, mappings: dict[str, str]) -> str | None:
    """Return a registration's planned destination, if any.

    Registration paths are expanded the same way planning matches them, so a
    ``~``-relative spelling that admitted a move is also retargeted.
    """
    if not isinstance(item, dict) or not isinstance(item.get("path"), str):
        return None
    return mappings.get(str(expand_path(item["path"])))


def repos_json_consumer(path: Path, mappings: dict[str, str]) -> dict[str, Any] | None:
    """Describe exact repository registration matches when config exists."""
    if not path.exists():
        return None
    config = load_json(path)
    matches = [
        {"index": index, "path": item["path"]}
        for index, item in enumerate(config.get("initialized_repos", []))
        if registration_destination(item, mappings) is not None
    ]
    return {"path": str(path), "sha256": file_sha256(path), "matches": matches}


def tabby_consumer(path: Path | None, mappings: dict[str, str]) -> dict[str, Any] | None:
    """Validate and describe a Tabby configuration consumer when present."""
    if path is None:
        return None
    text = path.read_text(encoding="utf-8")
    module = load_tabby_module(Path(__file__).with_name("tabby-profile-sync.py"))
    try:
        module.retarget_profile_cwds(text, {})
    except Exception as exc:  # Validation adapter normalizes parser failures.
        raise MigrationError(f"Malformed Tabby config: {path}") from exc
    return {
        "path": str(path),
        "sha256": file_sha256(path),
        "matched_paths": sorted(old for old in mappings if old in text),
    }


def consumer_database_paths(
    opencode: Path | None,
    isolated_root: Path | None,
    *,
    include_v2: bool = False,
    home: Path | None = None,
) -> list[Path]:
    """Return de-duplicated local runtime database consumers."""
    paths = [opencode] if opencode and opencode.is_file() else []
    if isolated_root and isolated_root.is_dir():
        paths.extend(sorted(isolated_root.glob("*/opencode/opencode.db")))
    if include_v2:
        v2_db = v2_db_path(home)
        if v2_db is not None:
            paths.append(v2_db)
    return list(dict.fromkeys(paths))


def recovery_marker_consumers(
    recovery_root: Path | None, mappings: dict[str, str]
) -> list[dict[str, Any]]:
    """Validate and describe matching private recovery markers."""
    if recovery_root is None or not recovery_root.is_dir():
        return []
    consumers = []
    for marker in sorted(recovery_root.glob("*/recovery.json")):
        if marker.is_symlink() or not marker.is_file():
            raise MigrationError(f"Unsafe recovery marker: {marker}")
        marker_details = marker.stat()
        directory_details = marker.parent.stat()
        if any(
            (
                marker_details.st_uid != os.getuid(),
                directory_details.st_uid != os.getuid(),
                bool(marker_details.st_mode & 0o077),
                bool(directory_details.st_mode & 0o077),
            )
        ):
            raise MigrationError(f"Recovery marker is not owner-private: {marker}")
        payload = load_json(marker)
        if payload.get("schema_version") == 1 and payload.get("directory") in mappings:
            consumers.append(
                {
                    "path": str(marker),
                    "sha256": file_sha256(marker),
                    "directory": payload["directory"],
                }
            )
    return consumers


def select_plan_sources(
    discovered: list[Path],
    workspace: Path,
    requested: list[str] | None,
    registrations: list[dict[str, Any]] | None = None,
) -> list[Path]:
    """Validate exact fleet selection without bypassing native discovery.

    ``registrations`` is supplied only when registered paths are approved; it
    admits exact registered canonical roots that discovery does not report.
    """
    if requested is None:
        return discovered
    if not requested or any(not value for value in requested):
        raise MigrationError("Explicit source selection must not be empty")
    selected: list[Path] = []
    for value in requested:
        source = expand_path(value)
        if source.is_symlink() or not source.is_dir():
            raise MigrationError("Selected source must be an existing non-symlink directory")
        source = source.resolve()
        if not path_is_inside(workspace, source) or source not in discovered:
            if registrations is None:
                raise MigrationError("Selected source is not a discovered workspace repository")
            validate_registered_source(source, workspace, registrations)
        if source in selected:
            raise MigrationError("Duplicate selected source")
        selected.append(source)
    return nested_first_order(sorted(selected))


def validate_nested_moves(repositories: list[dict[str, Any]]) -> None:
    """Require each nested selection to move out of its parent before it."""
    planned = {item["source"]: index for index, item in enumerate(repositories)}
    for index, item in enumerate(repositories):
        parent = Path(item["source"])
        for relative in item.get("nested_sources", []):
            child_index = planned.get(str(parent / relative))
            if child_index is None:
                raise MigrationError(
                    f"Nested selected repository has no planned move: {parent / relative}"
                )
            child = repositories[child_index]
            if child_index > index or path_is_inside(parent, Path(child["destination"])):
                raise MigrationError(
                    f"Nested repository cannot move out before its parent: {child['source']}"
                )


def nested_exclusions(item: dict[str, Any]) -> tuple[str, ...]:
    """Return the nested selections omitted from one repository's fingerprint."""
    return tuple(item.get("nested_sources", ()))


def plan_command(args: argparse.Namespace) -> int:
    """Create a deterministic, non-mutating migration plan."""
    workspace = expand_path(args.workspace)
    output = expand_path(args.output)
    discovery_lib = expand_path(args.discovery_lib)
    if workspace.is_symlink() or not workspace.is_dir():
        raise MigrationError("Workspace must be an existing non-symlink directory")
    workspace = workspace.resolve()
    repos_json = expand_path(args.repos_json) if args.repos_json else Path.home() / ".config/aidevops/repos.json"
    registrations = load_registrations(repos_json)
    repositories: list[dict[str, Any]] = []
    exclusions: list[dict[str, str]] = []
    discovered = list(discover_repositories(workspace, discovery_lib))
    requested_sources = getattr(args, "source", None)
    discovered = select_plan_sources(
        discovered,
        workspace,
        requested_sources,
        registrations if args.include_registered_paths else None,
    )
    inputs = PlanInputs(workspace, repos_json, registrations, args)
    for source in discovered:
        repository, exclusion = plan_repository(
            source, inputs, nested_relative_paths(source, discovered)
        )
        if repository:
            repositories.append(repository)
        if exclusion:
            exclusions.append(exclusion)
    validate_nested_moves(repositories)
    validate_disjoint_destinations([Path(item["destination"]) for item in repositories])

    mappings = migration_mappings(repositories)
    consumers = plan_consumers(args, mappings)
    external_references = discover_external_references(args, mappings)
    state_dir = (
        expand_path(args.state_dir)
        if args.state_dir
        else Path.home() / ".aidevops/.agent-workspace/work/repo-layout-migrations"
    )
    validate_protected_paths(repositories, consumers, output, state_dir)
    plan: dict[str, Any] = {
        "schema": PLAN_SCHEMA,
        "plan_id": uuid.uuid4().hex,
        "created_at": int(time.time()),
        "workspace": str(workspace),
        "workspace_device": workspace.stat().st_dev,
        "registered_paths_approved": bool(args.include_registered_paths),
        "external_references": external_references,
        "external_references_acknowledged": bool(args.allow_external_references),
        "repositories": repositories,
        "exclusions": exclusions,
        "consumers": consumers,
        "state_dir": str(state_dir),
    }
    if requested_sources is not None:
        plan["selected_sources"] = [str(source) for source in discovered]
    plan["plan_sha256"] = sha256_bytes(canonical_bytes(plan))
    if any(item["destination_collision"] for item in repositories):
        raise MigrationError("Destination collision detected; no plan was written")
    if any(item["source_device"] != item["destination_device"] for item in repositories):
        raise MigrationError("Cross-device move detected; no plan was written")
    atomic_write(output, canonical_bytes(plan))
    active_path_consumers = len(active_path_matches(plan))
    resume_command = shlex.join(
        [
            "aidevops",
            "repos",
            "migrate-layout",
            "apply",
            "--plan",
            str(output),
            "--confirm",
            plan["plan_sha256"],
        ]
    )
    print(
        json.dumps(
            {
                "active_path_consumers": active_path_consumers,
                "active_path_handoff_required": active_path_consumers > 0,
                **external_reference_summary(plan),
                "plan": str(output),
                "plan_sha256": plan["plan_sha256"],
                "moves": len(repositories),
                "exclusions": len(exclusions),
                "resume_command": resume_command,
            },
            sort_keys=True,
        )
    )
    return 0


def load_registrations(repos_json: Path) -> list[dict[str, Any]]:
    """Load valid repository registration objects from optional config."""
    if not repos_json.exists():
        return []
    entries = load_json(repos_json).get("initialized_repos", [])
    if not isinstance(entries, list):
        raise MigrationError("repos.json initialized_repos must be an array")
    return [item for item in entries if isinstance(item, dict)]


FRAMEWORK_CHECKOUT_REASON = "framework-install-checkout"


def framework_checkouts() -> set[Path]:
    """Return the resolved framework install checkouts that must never move.

    GH#40061: the CLI, setup and update paths hardcode ``$HOME/Git/aidevops``,
    so moving that checkout breaks ``aidevops status`` and ``aidevops update``.
    ``AIDEVOPS_INSTALL_DIR`` adds the checkout the CLI actually runs from.
    """
    candidates = [Path.home() / "Git" / "aidevops"]
    override = os.environ.get("AIDEVOPS_INSTALL_DIR", "")
    if override:
        candidates.append(expand_path(override))
    protected: set[Path] = set()
    for candidate in candidates:
        try:
            protected.add(candidate.resolve(strict=True))
        except OSError:
            continue
    return protected


class PlanInputs(NamedTuple):
    """Plan-wide inputs shared by every per-repository planning call."""

    workspace: Path
    repos_json: Path
    registrations: list[dict[str, Any]]
    args: argparse.Namespace


def plan_repository(
    source: Path,
    inputs: PlanInputs,
    nested: tuple[str, ...] = (),
) -> tuple[dict[str, Any] | None, dict[str, str] | None]:
    """Plan one selected repository or return its exclusion reason."""
    workspace, repos_json, registrations, args = inputs
    try:
        remote = git(source, "remote", "get-url", "origin").strip()
    except MigrationError:
        remote = ""
        reason = "missing-origin"
    else:
        reason = ""
    identity = parse_remote(remote) if remote else None
    if not reason and identity is None:
        reason = "unsupported-remote"
    if reason:
        return None, {"path": str(source), "reason": reason}
    assert identity is not None
    host, owner, repository = identity
    if host != "github.com":
        return None, {"path": str(source), "reason": "non-github-remote"}
    destination = recommended_path(workspace, identity, repos_json, expand_path(args.discovery_lib))
    if destination == source:
        return None, None
    if not path_is_inside(workspace, destination):
        raise MigrationError("Recommended destination escaped the workspace")
    matches = [
        item for item in registrations if expand_path(str(item.get("path", ""))) == source
    ]
    exclusion_reason = ""
    if source.resolve() in framework_checkouts():
        exclusion_reason = FRAMEWORK_CHECKOUT_REASON
    elif any(item.get("local_only") is True for item in matches):
        exclusion_reason = "local-only-registration"
    elif matches and not args.include_registered_paths:
        exclusion_reason = "explicit-registration-not-approved"
    if exclusion_reason:
        return None, {"path": str(source), "reason": exclusion_reason}
    destination_parent = safe_destination_parent(workspace, destination)
    worktrees = worktree_records(source, nested)
    item: dict[str, Any] = {
        "source": str(source),
        "destination": str(destination),
        "stage": str(workspace / f".aidevops-layout-stage-{uuid.uuid4().hex[:12]}"),
        "remote": {"host": host, "owner": owner, "repository": repository},
        "fingerprint": repository_fingerprint(source, nested),
        "linked_pointers": linked_pointer_records(source, worktrees),
        # GH#40058: dead registrations stay recorded, not repaired; apply
        # refuses if any path reappears. Prune them with
        # canonical-recovery-helper.sh prune-missing-worktrees.
        "prunable_worktrees": prunable_worktree_paths(worktrees),
        "registered": bool(matches),
        "registration_update_approved": bool(matches),
        "source_device": source.stat().st_dev,
        "destination_device": destination_parent.stat().st_dev,
        "destination_collision": destination.exists()
        and not same_existing_path(source, destination),
    }
    if nested:
        item["nested_sources"] = list(nested)
    return item, None


def validate_protected_paths(
    repositories: list[dict[str, Any]],
    consumers: dict[str, Any],
    output: Path,
    state_dir: Path,
) -> None:
    """Keep plans, receipts, and consumers outside repositories being moved."""
    consumer_paths = [
        Path(consumer["path"])
        for name in ("repos_json", "tabby")
        if (consumer := consumers.get(name))
    ]
    consumer_paths.extend(Path(item["path"]) for item in consumers["databases"])
    consumer_paths.extend(Path(item["path"]) for item in consumers["markers"])
    protected_paths = [output, state_dir, *consumer_paths]
    if any(
        path_is_inside(Path(item["source"]), path)
        for item in repositories
        for path in protected_paths
    ):
        raise MigrationError(
            "Plan, receipt, and consumer paths must remain outside moved repositories"
        )


def validate_plan(plan: dict[str, Any], confirmation: str) -> None:
    """Validate schema, embedded digest, and operator confirmation."""
    if plan.get("schema") != PLAN_SCHEMA:
        raise MigrationError("Unsupported migration plan schema")
    embedded = plan.get("plan_sha256")
    unsigned = dict(plan)
    unsigned.pop("plan_sha256", None)
    observed = sha256_bytes(canonical_bytes(unsigned))
    if embedded != observed or confirmation != observed:
        raise MigrationError("Plan SHA-256 confirmation does not match")


def receipt_paths(plan: dict[str, Any]) -> tuple[str, Path, Path]:
    """Resolve deterministic private receipt paths for a plan."""
    receipt_id = f"layout-{plan['plan_id']}"
    root = expand_path(plan["state_dir"])
    directory = root / receipt_id
    return receipt_id, directory, directory / "receipt.jsonl"


def append_event(journal: Path, event: dict[str, Any]) -> None:
    """Append and fsync one receipt event."""
    private_directory(journal.parent)
    payload = dict(event)
    payload.setdefault("timestamp", int(time.time()))
    with journal.open("ab") as handle:
        os.chmod(journal, 0o600)
        handle.write(canonical_bytes(payload))
        handle.flush()
        os.fsync(handle.fileno())


def read_events(
    journal: Path, *, repair_incomplete_tail: bool = False
) -> list[dict[str, Any]]:
    """Read complete JSONL records and optionally discard a torn final record."""
    if journal.is_symlink() or not journal.is_file():
        raise MigrationError(f"Receipt does not exist: {journal}")
    events: list[dict[str, Any]] = []
    try:
        raw = journal.read_bytes()
        valid_length = 0
        lines = raw.splitlines(keepends=True)
        for index, line in enumerate(lines):
            if not line.endswith(b"\n"):
                if index != len(lines) - 1:
                    raise MigrationError("Receipt journal has an invalid record boundary")
                if repair_incomplete_tail:
                    with journal.open("r+b") as handle:
                        handle.truncate(valid_length)
                        handle.flush()
                        os.fsync(handle.fileno())
                break
            events.append(json.loads(line))
            valid_length += len(line)
    except (OSError, UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise MigrationError("Receipt journal is malformed") from exc
    if events and events[0].get("schema") != RECEIPT_SCHEMA:
        raise MigrationError("Unsupported receipt schema")
    return events


def done_keys(events: list[dict[str, Any]]) -> set[str]:
    """Return completed idempotency keys."""
    return {str(event["key"]) for event in events if event.get("event") == "completed"}


def event_for_key(events: list[dict[str, Any]], key: str) -> dict[str, Any] | None:
    """Return the latest durable started or completed event for a key."""
    for event in reversed(events):
        if event.get("event") in {"started", "completed"} and event.get("key") == key:
            return event
    return None


def start_step(
    journal: Path,
    events: list[dict[str, Any]],
    key: str,
    details: dict[str, Any],
) -> dict[str, Any]:
    """Persist recovery details before a step can mutate external state."""
    existing = event_for_key(events, key)
    if existing:
        if existing.get("details") != details:
            raise MigrationError(f"Receipt step details changed: {key}")
        return details
    event = {"event": "started", "key": key, "details": details}
    append_event(journal, event)
    events.append(event)
    return details


def complete_step(
    journal: Path,
    events: list[dict[str, Any]],
    completed: set[str],
    key: str,
    details: dict[str, Any],
) -> None:
    """Record one verified mutation boundary as completed."""
    event = {"event": "completed", "key": key, "details": details}
    append_event(journal, event)
    events.append(event)
    completed.add(key)


def process_identity(pid: int) -> str:
    """Return a stable-enough process start identity when ps is available."""
    ps = shutil.which("ps")
    if not ps:
        return ""
    try:
        observed = subprocess.run(  # nosec B603
            [ps, "-o", "lstart=", "-p", str(pid)],
            check=False,
            capture_output=True,
            text=True,
            timeout=5,
        )
    except (OSError, subprocess.TimeoutExpired):
        return ""
    return observed.stdout.strip() if observed.returncode == 0 else ""


def lock_owner_is_live(owner: dict[str, Any]) -> bool:
    """Return whether a lock still belongs to the same live process."""
    try:
        pid = int(owner["pid"])
        os.kill(pid, 0)
    except (KeyError, TypeError, ValueError, ProcessLookupError):
        return False
    except PermissionError:
        return True
    expected_start = str(owner.get("process_start", ""))
    observed_start = process_identity(pid)
    return not expected_start or not observed_start or expected_start == observed_start


def acquire_lock(plan: dict[str, Any], receipt_id: str) -> Path:
    """Acquire a workspace-scoped mkdir lock."""
    state_root = expand_path(plan["state_dir"])
    private_directory(state_root)
    workspace_key = sha256_bytes(plan["workspace"].encode())[:20]
    lock = state_root / f"workspace-{workspace_key}.lock"
    try:
        lock.mkdir(mode=0o700)
    except FileExistsError as exc:
        owner_path = lock / "owner.json"
        try:
            owner = load_json(owner_path)
        except MigrationError:
            raise MigrationError(f"Unverifiable workspace migration lock: {lock}") from exc
        if lock_owner_is_live(owner):
            raise MigrationError(
                f"Another layout migration owns the workspace lock: {lock}"
            ) from exc
        owner_path.unlink()
        try:
            lock.rmdir()
            lock.mkdir(mode=0o700)
        except OSError as recovery_error:
            raise MigrationError(f"Could not recover stale workspace lock: {lock}") from recovery_error
    atomic_write(
        lock / "owner.json",
        canonical_bytes(
            {
                "receipt_id": receipt_id,
                "pid": os.getpid(),
                "process_start": process_identity(os.getpid()),
            }
        ),
    )
    return lock


def release_lock(lock: Path) -> None:
    """Release a lock created by acquire_lock."""
    (lock / "owner.json").unlink(missing_ok=True)
    try:
        lock.rmdir()
    except OSError:
        pass


def active_path_matches(plan: dict[str, Any]) -> set[Path]:
    """Return observed process working directories below a planned path."""
    current = Path.cwd().resolve()
    active_directories = [current]
    lsof = shutil.which("lsof")
    if lsof:
        try:
            observed = subprocess.run(  # nosec B603
                [lsof, "-a", "-d", "cwd", "-Fpn"],
                check=False,
                capture_output=True,
                text=True,
                timeout=10,
            )
            if observed.returncode in (0, 1):
                active_directories.extend(
                    Path(line[1:]).resolve()
                    for line in observed.stdout.splitlines()
                    if line.startswith("n/")
                )
        except (OSError, subprocess.TimeoutExpired):
            pass
    matches: set[Path] = set()
    for item in plan["repositories"]:
        source = Path(item["source"])
        destination = Path(item["destination"])
        for active in active_directories:
            if path_is_inside(source, active) or path_is_inside(destination, active):
                matches.add(active)
    return matches


def assert_no_active_path(plan: dict[str, Any], resume_command: str) -> None:
    """Reject active paths with a safe checkpoint-and-restart handoff."""
    if not active_path_matches(plan):
        return
    raise MigrationError(
        "Active-path ambiguity: a process cwd is inside a planned repository. "
        "Run /checkpoint, exit every process using the source or destination, "
        "restart from a directory outside both paths, then resume with: "
        f"{resume_command}"
    )


def validate_repository_plan(
    item: dict[str, Any], completed: bool, workspace: Path, started: bool = False
) -> None:
    """Verify one source or already-moved destination against the plan."""
    source = Path(item["source"])
    destination = Path(item["destination"])
    stage = Path(item["stage"])
    location = destination if completed or (not source.exists() and destination.exists()) else source
    if not location.is_dir():
        if stage.is_dir():
            location = stage
        else:
            raise MigrationError(f"Planned repository is missing: {source}")
    for prunable in item.get("prunable_worktrees", []):
        if os.path.lexists(prunable):
            raise MigrationError(f"Repository drift detected: prunable worktree reappeared: {prunable}")
    if not (started and location == stage) and repository_fingerprint(
        location, nested_exclusions(item)
    ) != item["fingerprint"]:
        raise MigrationError(f"Repository drift detected: {source}")
    if source.exists() and destination.exists() and not same_existing_path(source, destination):
        raise MigrationError(f"Source and destination both exist: {source}")
    parent = safe_destination_parent(workspace, destination)
    if location.stat().st_dev != parent.stat().st_dev:
        raise MigrationError(f"Cross-device move refused: {source}")


def validate_consumers(
    plan: dict[str, Any], completed: set[str], events: list[dict[str, Any]]
) -> None:
    """Reject pre-apply config, marker, and database drift."""
    consumers = plan["consumers"]
    for name in ("repos_json", "tabby"):
        validate_file_consumer(name, consumers.get(name), completed, events)
    for index, database in enumerate(consumers.get("databases", [])):
        validate_database_consumer(plan, database, index, completed, events)
    for index, marker in enumerate(consumers.get("markers", [])):
        validate_marker_consumer(marker, index, completed, events)


def validate_file_consumer(
    name: str,
    consumer: dict[str, Any] | None,
    completed: set[str],
    events: list[dict[str, Any]],
) -> None:
    """Reject drift in a planned regular-file consumer."""
    key = f"consumer:{name}"
    if consumer is None or key in completed:
        return
    allowed = {consumer["sha256"]}
    started = event_for_key(events, key)
    if started:
        allowed.add(started["details"]["after_sha256"])
    if file_sha256(Path(consumer["path"])) not in allowed:
        raise MigrationError(f"Consumer drift detected: {name}")


def validate_database_consumer(
    plan: dict[str, Any],
    database: dict[str, Any],
    index: int,
    completed: set[str],
    events: list[dict[str, Any]],
) -> None:
    """Reject schema or row drift in one planned database consumer."""
    key = f"consumer:database:{index}"
    if key in completed:
        return
    path = Path(database["path"])
    started = event_for_key(events, key)
    if started:
        with sqlite3.connect(f"file:{path}?mode=ro", uri=True, timeout=2) as connection:
            schema = sqlite_schema(connection)
        state = database_change_state(path, started["details"]["changes"])
        matches = schema == database["schema"] and state in {"before", "after"}
    else:
        observed = sqlite_consumer(path, migration_mappings(plan["repositories"]))
        matches = (
            observed["schema"] == database["schema"]
            and observed["rows"] == database["rows"]
        )
    if not matches:
        raise MigrationError(f"Database schema or row drift detected: {database['path']}")


def validate_marker_consumer(
    marker: dict[str, Any],
    index: int,
    completed: set[str],
    events: list[dict[str, Any]],
) -> None:
    """Reject drift in one planned recovery-marker consumer."""
    key = f"consumer:marker:{index}"
    if key in completed:
        return
    allowed = {marker["sha256"]}
    started = event_for_key(events, key)
    if started:
        allowed.add(started["details"]["after_sha256"])
    if file_sha256(Path(marker["path"])) not in allowed:
        raise MigrationError(f"Recovery marker drift detected: {marker['path']}")


def create_parent_directories(path: Path, workspace: Path) -> list[str]:
    """Create missing destination parents beneath the workspace."""
    missing: list[Path] = []
    candidate = path
    while not candidate.exists():
        if candidate == workspace or not path_is_inside(workspace, candidate):
            raise MigrationError("Destination parent escaped workspace")
        missing.append(candidate)
        candidate = candidate.parent
    for directory in reversed(missing):
        directory.mkdir(mode=0o700)
    return [str(item) for item in missing]


def planned_parent_directories(path: Path, workspace: Path) -> list[str]:
    """Describe destination parents that the migration owns before mutation."""
    missing: list[Path] = []
    candidate = path
    while not candidate.exists():
        if candidate == workspace or not path_is_inside(workspace, candidate):
            raise MigrationError("Destination parent escaped workspace")
        missing.append(candidate)
        candidate = candidate.parent
    return [str(item) for item in missing]


def repository_step_details(
    item: dict[str, Any], workspace: Path
) -> dict[str, Any]:
    """Build deterministic rollback details before moving a repository."""
    source = Path(item["source"])
    destination = Path(item["destination"])
    self_nested = path_is_inside(source, destination) and source != destination
    if self_nested:
        created_directories = []
        candidate = destination.parent
        while path_is_inside(source, candidate):
            created_directories.append(str(candidate))
            if candidate == source:
                break
            candidate = candidate.parent
    else:
        created_directories = planned_parent_directories(
            destination.parent, workspace
        )
    old_prefix = f"gitdir: {source}/.git/"
    new_prefix = f"gitdir: {destination}/.git/"
    pointer_changes = []
    for pointer in item["linked_pointers"]:
        before = pointer["content"]
        if not before.startswith(old_prefix):
            raise MigrationError(f"Unexpected planned linked pointer: {pointer['path']}")
        pointer_changes.append(
            {
                "path": pointer["path"],
                "before": before,
                "after": new_prefix + before[len(old_prefix) :],
            }
        )
    return {
        "source": str(source),
        "destination": str(destination),
        "created_directories": created_directories,
        "self_nested": self_nested,
        "pointer_changes": pointer_changes,
        "post_fingerprint": item["fingerprint"],
    }


def repair_linked_pointers(item: dict[str, Any], new_root: Path) -> list[dict[str, str]]:
    """Rewrite only exact expected linked-worktree gitdir prefixes."""
    old_root = Path(item["source"])
    changes: list[dict[str, str]] = []
    for pointer in item["linked_pointers"]:
        path = Path(pointer["path"])
        content = path.read_text(encoding="utf-8")
        old_prefix = f"gitdir: {old_root}/.git/"
        new_prefix = f"gitdir: {new_root}/.git/"
        if content.startswith(new_prefix):
            continue
        if sha256_bytes(content.encode()) != pointer["sha256"] or not content.startswith(old_prefix):
            raise MigrationError(f"Unexpected linked worktree pointer content: {path}")
        updated = new_prefix + content[len(old_prefix) :]
        atomic_write(path, updated.encode(), mode=path.stat().st_mode & 0o777)
        changes.append({"path": str(path), "before": content, "after": updated})
    return changes


def move_repository(
    item: dict[str, Any], workspace: Path, details: dict[str, Any]
) -> dict[str, Any]:
    """Move one repository, recover staging, repair pointers, and verify state."""
    source = Path(item["source"])
    destination = Path(item["destination"])
    stage = Path(item["stage"])
    create_parent_directories(destination.parent, workspace)
    case_only = str(source).lower() == str(destination).lower() and source != destination
    self_nested = path_is_inside(source, destination) and source != destination
    if destination.exists() and not source.exists():
        pass
    elif stage.exists() and not source.exists():
        create_parent_directories(destination.parent, workspace)
        os.rename(stage, destination)
    elif source.exists() and (
        not destination.exists()
        or (case_only and same_existing_path(source, destination))
    ):
        if case_only or self_nested:
            if stage.exists():
                raise MigrationError(f"Migration stage collision: {stage}")
            os.rename(source, stage)
            create_parent_directories(destination.parent, workspace)
            os.rename(stage, destination)
        else:
            os.rename(source, destination)
    else:
        raise MigrationError(f"Ambiguous move state: {source}")
    repair_linked_pointers(item, destination)
    observed = repository_fingerprint(destination, nested_exclusions(item))
    if observed != item["fingerprint"]:
        changed_fields = sorted(
            key
            for key in set(observed) | set(item["fingerprint"])
            if observed.get(key) != item["fingerprint"].get(key)
        )
        raise MigrationError(
            f"Post-move repository verification failed ({','.join(changed_fields)}): "
            f"{destination}"
        )
    if observed != details["post_fingerprint"]:
        raise MigrationError(f"Receipt repository details changed: {source}")
    return details


def backup_regular_file(source: Path, destination: Path) -> None:
    """Atomically copy one regular file to a private receipt backup."""
    if source.is_symlink() or not source.is_file():
        raise MigrationError(f"Unsafe backup source: {source}")
    private_directory(destination.parent)
    atomic_write(destination, source.read_bytes(), mode=0o600)


def ensure_file_backup(source: Path, backup: Path, before_sha256: str) -> bytes:
    """Create once and authenticate a pre-mutation regular-file backup."""
    if backup.exists():
        details = backup.lstat()
        unsafe = (
            backup.is_symlink(),
            not backup.is_file(),
            details.st_uid != os.getuid(),
            bool(details.st_mode & 0o077),
            file_sha256(backup) != before_sha256,
        )
        if any(unsafe):
            raise MigrationError(f"Unsafe or mismatched receipt backup: {backup}")
    else:
        if file_sha256(source) != before_sha256:
            raise MigrationError(f"Consumer drift detected before backup: {source}")
        backup_regular_file(source, backup)
    return backup.read_bytes()


def apply_prepared_file(details: dict[str, Any], payload: bytes, mode: int) -> None:
    """Idempotently apply a file mutation authenticated by before/after hashes."""
    path = Path(details["path"])
    observed = file_sha256(path)
    if observed == details["after_sha256"]:
        return
    if observed != details["before_sha256"]:
        raise MigrationError(f"Consumer drift blocks apply: {path}")
    atomic_write(path, payload, mode=mode)
    if file_sha256(path) != details["after_sha256"]:
        raise MigrationError(f"Consumer verification failed after apply: {path}")


def prepare_repos_json(
    consumer: dict[str, Any], mappings: dict[str, str], backup: Path
) -> tuple[dict[str, Any], bytes]:
    """Prepare authenticated repository-registration bytes and rollback details."""
    path = Path(consumer["path"])
    original = ensure_file_backup(path, backup, consumer["sha256"])
    try:
        payload = json.loads(original)
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise MigrationError(f"Malformed JSON backup: {backup}") from exc
    changed = 0
    for item in payload.get("initialized_repos", []):
        target = registration_destination(item, mappings)
        if target is not None:
            item["path"] = target
            changed += 1
    encoded = json.dumps(payload, indent=2, ensure_ascii=False).encode() + b"\n"
    return (
        {
            "path": str(path),
            "backup": str(backup),
            "before_sha256": consumer["sha256"],
            "after_sha256": sha256_bytes(encoded),
            "changed": changed,
        },
        encoded,
    )


def load_tabby_module(script_path: Path) -> Any:
    """Load the existing Tabby implementation for exact path retargeting."""
    sys.path.insert(0, str(script_path.parent))
    specification = importlib.util.spec_from_file_location("aidevops_tabby_profile_sync", script_path)
    if specification is None or specification.loader is None:
        raise MigrationError("Could not load Tabby profile sync module")
    module = importlib.util.module_from_spec(specification)
    try:
        specification.loader.exec_module(module)
    except ImportError as exc:
        raise MigrationError(
            "Tabby validation requires PyYAML (run `aidevops tabby sync` to bootstrap)"
        ) from exc
    return module


def prepare_tabby(
    consumer: dict[str, Any], mappings: dict[str, str], backup: Path, script_path: Path
) -> tuple[dict[str, Any], bytes]:
    """Prepare authenticated Tabby bytes while preserving unrelated content."""
    path = Path(consumer["path"])
    module = load_tabby_module(script_path)
    original_bytes = ensure_file_backup(path, backup, consumer["sha256"])
    original = original_bytes.decode("utf-8")
    updated, changed = module.retarget_profile_cwds(original, mappings)
    encoded = updated.encode()
    return (
        {
            "path": str(path),
            "backup": str(backup),
            "before_sha256": consumer["sha256"],
            "after_sha256": sha256_bytes(encoded),
            "changed": changed,
        },
        encoded,
    )


def database_change_state(path: Path, changes: list[dict[str, str]]) -> str:
    """Classify exact guarded rows as wholly before, wholly after, or drifted."""
    states: set[str] = set()
    try:
        with sqlite3.connect(f"file:{path}?mode=ro", uri=True, timeout=2) as connection:
            for change in changes:
                table, column = validated_sql_target(change["table"], change["column"])
                row = connection.execute(
                    f"SELECT {column} FROM {table} WHERE id = ?", (change["id"],)
                ).fetchone()
                if not row:
                    return "drift"
                if row[0] == change["value"]:
                    states.add("before")
                elif row[0] == change["after"]:
                    states.add("after")
                else:
                    return "drift"
    except sqlite3.Error as exc:
        raise MigrationError(f"Could not inspect OpenCode database: {path}") from exc
    if len(states) > 1:
        return "drift"
    return next(iter(states), "before")


def prepare_database(
    consumer: dict[str, Any], mappings: dict[str, str], backup: Path
) -> dict[str, Any]:
    """Prepare a database backup and deterministic guarded row changes."""
    path = Path(consumer["path"])
    private_directory(backup.parent)
    changes = [
        {**row, "after": mappings[row["value"]]}
        for row in consumer["rows"]
    ]
    if backup.exists():
        details = backup.lstat()
        if (
            backup.is_symlink()
            or not backup.is_file()
            or details.st_uid != os.getuid()
            or details.st_mode & 0o077
        ):
            raise MigrationError(f"Unsafe database backup: {backup}")
    else:
        if database_change_state(path, changes) != "before":
            raise MigrationError(f"OpenCode row drift detected: {path}")
        descriptor, temporary_name = tempfile.mkstemp(
            prefix=f".{backup.name}.", dir=backup.parent
        )
        os.close(descriptor)
        temporary = Path(temporary_name)
        temporary.unlink()
        try:
            with sqlite3.connect(path, timeout=2) as connection:
                with sqlite3.connect(temporary) as backup_connection:
                    connection.backup(backup_connection)
            temporary.chmod(0o600)
            with temporary.open("rb") as handle:
                os.fsync(handle.fileno())
            os.replace(temporary, backup)
        except (sqlite3.Error, OSError) as exc:
            raise MigrationError(f"OpenCode database backup failed: {path}") from exc
        finally:
            temporary.unlink(missing_ok=True)
    return {
        "path": str(path),
        "backup": str(backup),
        "backup_sha256": file_sha256(backup),
        "changes": changes,
    }


def update_database(details: dict[str, Any]) -> None:
    """Idempotently apply prepared exact OpenCode row changes."""
    path = Path(details["path"])
    if not details["changes"]:
        # Drift-guard-only consumer: no matching rows, so nothing to write or verify.
        return
    state = database_change_state(path, details["changes"])
    if state == "after":
        return
    if state != "before":
        raise MigrationError(f"OpenCode row drift detected: {path}")
    try:
        connection = sqlite3.connect(path, timeout=2)
        connection.execute("BEGIN IMMEDIATE")
        for change in details["changes"]:
            table, column = validated_sql_target(change["table"], change["column"])
            query = f"UPDATE {table} SET {column} = ? WHERE id = ? AND {column} = ?"
            cursor = connection.execute(
                query, (change["after"], change["id"], change["value"])
            )
            if cursor.rowcount != 1:
                raise MigrationError(f"OpenCode row drift detected: {path}")
        if not scoped_integrity_ok(connection, sorted({c["table"] for c in details["changes"]})):
            raise MigrationError(f"SQLite integrity check failed: {path}")
        connection.commit()
    except (sqlite3.Error, OSError) as exc:
        if "connection" in locals() and connection.in_transaction:
            connection.rollback()
        raise MigrationError(f"OpenCode database update failed: {path}") from exc
    finally:
        if "connection" in locals():
            connection.close()
    if database_change_state(path, details["changes"]) != "after":
        raise MigrationError(f"OpenCode database verification failed: {path}")


def prepare_marker(
    consumer: dict[str, Any], mappings: dict[str, str], backup: Path
) -> tuple[dict[str, Any], bytes]:
    """Prepare authenticated schema-v1 recovery-marker bytes."""
    path = Path(consumer["path"])
    original = ensure_file_backup(path, backup, consumer["sha256"])
    try:
        payload = json.loads(original)
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise MigrationError(f"Malformed JSON backup: {backup}") from exc
    old = payload["directory"]
    payload["directory"] = mappings[old]
    encoded = canonical_bytes(payload)
    return (
        {
            "path": str(path),
            "backup": str(backup),
            "before_sha256": consumer["sha256"],
            "after_sha256": sha256_bytes(encoded),
            "before": old,
            "after": payload["directory"],
        },
        encoded,
    )


def maybe_inject_failure(key: str) -> None:
    """Provide deterministic fixture-only interruption boundaries."""
    requested = os.environ.get("AIDEVOPS_MIGRATE_FAIL_AFTER")
    if requested and requested == key:
        raise MigrationError(f"Injected failure after {key}")


def maybe_inject_post_mutation_failure(key: str) -> None:
    """Provide fixture-only termination after mutation but before completion."""
    requested = os.environ.get("AIDEVOPS_MIGRATE_FAIL_AFTER_MUTATION")
    if requested and requested == key:
        raise MigrationError(f"Injected failure after mutation {key}")


def apply_command(args: argparse.Namespace) -> int:
    """Apply or resume a confirmed plan."""
    plan_path = expand_path(args.plan)
    plan = load_json(plan_path)
    validate_plan(plan, args.confirm)
    assert_external_references_acknowledged(plan)
    receipt_id, receipt_dir, journal = receipt_paths(plan)
    private_directory(receipt_dir)
    lock = acquire_lock(plan, receipt_id)
    try:
        events = load_apply_events(plan, receipt_id, receipt_dir, journal)
        completed = done_keys(events)
        if not events:
            create_receipt(plan, plan_path, (receipt_id, receipt_dir, journal), events)
        if "migration:complete" in completed:
            print(json.dumps(receipt_status(receipt_id, receipt_dir, journal), sort_keys=True))
            return 0
        resume_command = shlex.join(
            [
                "aidevops",
                "repos",
                "migrate-layout",
                "apply",
                "--plan",
                str(plan_path),
                "--confirm",
                args.confirm,
            ]
        )
        assert_no_active_path(plan, resume_command)
        validate_apply_repositories(plan, completed, events)
        validate_consumers(plan, completed, events)
        context = (journal, events, completed)
        apply_repository_steps(plan, context)
        mappings = migration_mappings(plan["repositories"])
        backups = receipt_dir / "backups"
        apply_regular_consumers(plan, mappings, backups, context)
        apply_database_consumers(plan, mappings, backups, context)
        apply_marker_consumers(plan, mappings, backups, context)
        append_event(journal, {"event": "completed", "key": "migration:complete"})
        print(json.dumps(receipt_status(receipt_id, receipt_dir, journal), sort_keys=True))
        return 0
    finally:
        release_lock(lock)


def load_apply_events(
    plan: dict[str, Any], receipt_id: str, receipt_dir: Path, journal: Path
) -> list[dict[str, Any]]:
    """Load and authenticate an existing apply journal, including an empty one."""
    if not journal.exists():
        return []
    events = read_events(journal, repair_incomplete_tail=True)
    if events:
        _stored_plan, events = validate_receipt_bundle(
            receipt_id, receipt_dir, journal, expected_plan=plan
        )
        return events
    stored_plan_path = receipt_dir / "plan.json"
    assert_private_owned_path(stored_plan_path, directory=False)
    stored_plan = load_json(stored_plan_path)
    validate_plan(stored_plan, stored_plan.get("plan_sha256", ""))
    if canonical_bytes(stored_plan) != canonical_bytes(plan):
        raise MigrationError("Empty receipt does not match its stored plan")
    return events


def create_receipt(
    plan: dict[str, Any],
    plan_path: Path,
    destination: tuple[str, Path, Path],
    events: list[dict[str, Any]],
) -> None:
    """Persist a plan and append its first receipt event."""
    receipt_id, receipt_dir, journal = destination
    atomic_write(receipt_dir / "plan.json", canonical_bytes(plan))
    created = {
        "schema": RECEIPT_SCHEMA,
        "event": "created",
        "receipt_id": receipt_id,
        "plan_sha256": plan["plan_sha256"],
        "plan_path": str(plan_path),
    }
    append_event(journal, created)
    events.append(created)


def validate_apply_repositories(
    plan: dict[str, Any], completed: set[str], events: list[dict[str, Any]]
) -> None:
    """Repair interrupted pointers and validate every planned repository."""
    workspace = Path(plan["workspace"])
    protected = framework_checkouts()
    for index, item in enumerate(plan["repositories"]):
        key = f"repository:{index}"
        started = event_for_key(events, key)
        source = Path(item["source"])
        destination = Path(item["destination"])
        # GH#40061: plans written before the planner exclusion fail closed.
        if not started and source.resolve() in protected:
            raise MigrationError(
                f"Refusing to move the framework install checkout: {source}"
            )
        interrupted = started and key not in completed and not source.exists()
        if interrupted and destination.exists():
            repair_linked_pointers(item, destination)
        validate_repository_plan(item, key in completed, workspace, bool(started))


def finish_apply_step(
    context: tuple[Path, list[dict[str, Any]], set[str]],
    key: str,
    details: dict[str, Any],
) -> None:
    """Complete an applied step and run its deterministic failure boundary."""
    journal, events, completed = context
    maybe_inject_post_mutation_failure(key)
    complete_step(journal, events, completed, key, details)
    maybe_inject_failure(key)


def apply_repository_steps(
    plan: dict[str, Any], context: tuple[Path, list[dict[str, Any]], set[str]]
) -> None:
    """Apply every incomplete repository move."""
    journal, events, completed = context
    workspace = Path(plan["workspace"])
    for index, item in enumerate(plan["repositories"]):
        key = f"repository:{index}"
        if key in completed:
            continue
        existing = event_for_key(events, key)
        details = existing["details"] if existing else repository_step_details(item, workspace)
        start_step(journal, events, key, details)
        move_repository(item, workspace, details)
        finish_apply_step(context, key, details)


def apply_regular_consumers(
    plan: dict[str, Any],
    mappings: dict[str, str],
    backups: Path,
    context: tuple[Path, list[dict[str, Any]], set[str]],
) -> None:
    """Apply incomplete repos.json and Tabby file mutations."""
    journal, events, completed = context
    consumers = plan["consumers"]
    repos_consumer = consumers.get("repos_json")
    if repos_consumer and "consumer:repos_json" not in completed:
        key = "consumer:repos_json"
        details, payload = prepare_repos_json(repos_consumer, mappings, backups / "repos.json")
        start_step(journal, events, key, details)
        apply_prepared_file(details, payload, mode=Path(details["path"]).stat().st_mode & 0o777)
        finish_apply_step(context, key, details)
    tabby_consumer = consumers.get("tabby")
    if tabby_consumer and "consumer:tabby" not in completed:
        key = "consumer:tabby"
        details, payload = prepare_tabby(
            tabby_consumer,
            mappings,
            backups / "tabby.yaml",
            Path(__file__).with_name("tabby-profile-sync.py"),
        )
        start_step(journal, events, key, details)
        apply_prepared_file(details, payload, mode=Path(details["path"]).stat().st_mode & 0o777)
        finish_apply_step(context, key, details)


def apply_database_consumers(
    plan: dict[str, Any],
    mappings: dict[str, str],
    backups: Path,
    context: tuple[Path, list[dict[str, Any]], set[str]],
) -> None:
    """Apply every incomplete database mutation."""
    journal, events, completed = context
    for index, consumer in enumerate(plan["consumers"].get("databases", [])):
        key = f"consumer:database:{index}"
        if key in completed:
            continue
        details = prepare_database(consumer, mappings, backups / f"opencode-{index}.db")
        start_step(journal, events, key, details)
        update_database(details)
        finish_apply_step(context, key, details)


def apply_marker_consumers(
    plan: dict[str, Any],
    mappings: dict[str, str],
    backups: Path,
    context: tuple[Path, list[dict[str, Any]], set[str]],
) -> None:
    """Apply every incomplete recovery-marker mutation."""
    journal, events, completed = context
    for index, consumer in enumerate(plan["consumers"].get("markers", [])):
        key = f"consumer:marker:{index}"
        if key in completed:
            continue
        details, payload = prepare_marker(consumer, mappings, backups / f"recovery-{index}.json")
        start_step(journal, events, key, details)
        apply_prepared_file(details, payload, mode=0o600)
        finish_apply_step(context, key, details)


def restore_file(details: dict[str, Any]) -> None:
    """Idempotently restore an authenticated backup without overwriting drift."""
    path = Path(details["path"])
    backup = Path(details["backup"])
    if file_sha256(backup) != details["before_sha256"]:
        raise MigrationError(f"Receipt backup drift blocks rollback: {backup}")
    observed = file_sha256(path)
    if observed == details["before_sha256"]:
        return
    if observed != details["after_sha256"]:
        raise MigrationError(f"Post-plan drift blocks rollback: {path}")
    atomic_write(path, backup.read_bytes(), mode=path.stat().st_mode & 0o777)
    if file_sha256(path) != details["before_sha256"]:
        raise MigrationError(f"File rollback verification failed: {path}")


def rollback_database(details: dict[str, Any]) -> None:
    """Idempotently reverse rows still holding receipt-owned after values."""
    path = Path(details["path"])
    state = database_change_state(path, details["changes"])
    if state == "before":
        return
    if state != "after":
        raise MigrationError(f"Post-plan database drift blocks rollback: {path}")
    try:
        connection = sqlite3.connect(path, timeout=2)
        connection.execute("BEGIN IMMEDIATE")
        for change in details["changes"]:
            table, column = validated_sql_target(change["table"], change["column"])
            query = f"UPDATE {table} SET {column} = ? WHERE id = ? AND {column} = ?"
            cursor = connection.execute(query, (change["value"], change["id"], change["after"]))
            if cursor.rowcount != 1:
                raise MigrationError(f"Post-plan database drift blocks rollback: {path}")
        if not scoped_integrity_ok(connection, sorted({c["table"] for c in details["changes"]})):
            raise MigrationError(f"SQLite integrity check failed: {path}")
        connection.commit()
    except sqlite3.Error as exc:
        if "connection" in locals() and connection.in_transaction:
            connection.rollback()
        raise MigrationError(f"Database rollback failed: {path}") from exc
    finally:
        if "connection" in locals():
            connection.close()
    if database_change_state(path, details["changes"]) != "before":
        raise MigrationError(f"Database rollback verification failed: {path}")


def restore_linked_pointers(details: dict[str, Any]) -> None:
    """Idempotently restore receipt-owned linked-worktree pointer content."""
    for pointer in details["pointer_changes"]:
        path = Path(pointer["path"])
        content = path.read_text(encoding="utf-8")
        if content == pointer["before"]:
            continue
        if content != pointer["after"]:
            raise MigrationError(f"Linked pointer drift blocks rollback: {path}")
        atomic_write(path, pointer["before"].encode(), mode=path.stat().st_mode & 0o777)


def rollback_repository(item: dict[str, Any], details: dict[str, Any]) -> None:
    """Idempotently return an unchanged repository and pointers to its source."""
    source = Path(item["source"])
    stage = Path(item["stage"])
    self_nested = bool(details.get("self_nested"))
    prepare_repository_rollback(item, details)
    if self_nested and stage.exists():
        remove_created_directories(details, strict=True)
        if source.exists():
            raise MigrationError(f"Nested rollback source remains occupied: {source}")
        os.rename(stage, source)
    restore_linked_pointers(details)
    if repository_fingerprint(source, nested_exclusions(item)) != item["fingerprint"]:
        raise MigrationError(f"Repository rollback verification failed: {source}")
    if not self_nested:
        remove_created_directories(details, strict=False)


def prepare_repository_rollback(item: dict[str, Any], details: dict[str, Any]) -> None:
    """Restore or stage the repository according to its durable move state."""
    source = Path(item["source"])
    destination = Path(item["destination"])
    stage = Path(item["stage"])
    self_nested = bool(details.get("self_nested"))
    case_only_same = (
        source != destination
        and str(source).lower() == str(destination).lower()
        and same_existing_path(source, destination)
    )
    if source.is_dir() and not destination.exists() and not stage.exists():
        restore_linked_pointers(details)
    elif stage.is_dir() and not source.exists() and not destination.exists():
        if not self_nested:
            raise MigrationError(f"Unexpected rollback stage: {stage}")
    elif destination.is_dir() and (
        not source.exists() or self_nested or case_only_same
    ):
        if repository_fingerprint(destination, nested_exclusions(item)) != details["post_fingerprint"]:
            raise MigrationError(f"Post-plan repository drift blocks rollback: {destination}")
        validate_rollback_pointers(details)
        if self_nested:
            os.rename(destination, stage)
        else:
            os.rename(destination, source)
    else:
        raise MigrationError(f"Repository rollback collision or missing destination: {source}")


def validate_rollback_pointers(details: dict[str, Any]) -> None:
    """Require every linked pointer to retain its receipt-owned after value."""
    for pointer in details["pointer_changes"]:
        if Path(pointer["path"]).read_text(encoding="utf-8") != pointer["after"]:
            raise MigrationError(f"Linked pointer drift blocks rollback: {pointer['path']}")


def remove_created_directories(details: dict[str, Any], *, strict: bool) -> None:
    """Remove receipt-owned parents, optionally rejecting unexpected content."""
    for directory_name in details.get("created_directories", []):
        directory = Path(directory_name)
        if strict and not directory.exists():
            continue
        try:
            directory.rmdir()
        except OSError as exc:
            if strict:
                raise MigrationError(
                    f"Unexpected content blocks nested rollback: {directory}"
                ) from exc


def assert_private_owned_path(path: Path, *, directory: bool) -> None:
    """Require an existing non-symlink owner-private file or directory."""
    try:
        details = path.lstat()
    except OSError as exc:
        raise MigrationError(f"Receipt path is unavailable: {path}") from exc
    expected_type = stat.S_ISDIR(details.st_mode) if directory else stat.S_ISREG(details.st_mode)
    if (
        path.is_symlink()
        or not expected_type
        or details.st_uid != os.getuid()
        or details.st_mode & 0o077
    ):
        raise MigrationError(f"Receipt path is not owner-private: {path}")


def validate_receipt_event_targets(
    plan: dict[str, Any], directory: Path, events: list[dict[str, Any]]
) -> None:
    """Bind every receipt event to exact paths and rows from its stored plan."""
    expected = expected_receipt_targets(plan, directory)
    for event in events[1:]:
        if event.get("event") not in {"started", "completed"}:
            raise MigrationError("Receipt contains an unsupported event")
        key = str(event.get("key", ""))
        base_key = key.removeprefix("rollback:")
        if base_key in {"migration:complete", "migration:rolled-back", PRUNED_KEY}:
            continue
        target = expected.get(base_key)
        details = event.get("details")
        if not target or not isinstance(details, dict):
            raise MigrationError(f"Receipt contains an unsupported step: {key}")
        if target["kind"] == "repository":
            validate_repository_event_details(plan, target["item"], details, key)
        else:
            validate_consumer_event_details(target, details, key)


def expected_receipt_targets(
    plan: dict[str, Any], directory: Path
) -> dict[str, dict[str, Any]]:
    """Build the exact receipt target specification from a stored plan."""
    mappings = migration_mappings(plan["repositories"])
    expected = {
        f"repository:{index}": {"kind": "repository", "item": item}
        for index, item in enumerate(plan["repositories"])
    }
    consumers = plan["consumers"]
    if consumers.get("repos_json"):
        expected["consumer:repos_json"] = {
            "kind": "file",
            "path": consumers["repos_json"]["path"],
            "backup": str(directory / "backups/repos.json"),
        }
    if consumers.get("tabby"):
        expected["consumer:tabby"] = {
            "kind": "file",
            "path": consumers["tabby"]["path"],
            "backup": str(directory / "backups/tabby.yaml"),
        }
    for index, consumer in enumerate(consumers.get("databases", [])):
        expected[f"consumer:database:{index}"] = {
            "kind": "database",
            "path": consumer["path"],
            "backup": str(directory / f"backups/opencode-{index}.db"),
            "changes": [
                {**row, "after": mappings[row["value"]]} for row in consumer["rows"]
            ],
        }
    for index, consumer in enumerate(consumers.get("markers", [])):
        expected[f"consumer:marker:{index}"] = {
            "kind": "file",
            "path": consumer["path"],
            "backup": str(directory / f"backups/recovery-{index}.json"),
        }
    return expected


def validate_repository_event_details(
    plan: dict[str, Any], item: dict[str, Any], details: dict[str, Any], key: str
) -> None:
    """Validate one repository receipt event against its planned identity."""
    expected_nested = path_is_inside(Path(item["source"]), Path(item["destination"]))
    expected_nested = expected_nested and item["source"] != item["destination"]
    observed_identity = (
        details.get("source"),
        details.get("destination"),
        details.get("post_fingerprint"),
        bool(details.get("self_nested")),
    )
    expected_identity = (
        item["source"],
        item["destination"],
        item["fingerprint"],
        expected_nested,
    )
    if observed_identity != expected_identity:
        raise MigrationError(f"Receipt repository target mismatch: {key}")
    validate_pointer_event_details(item, details, key)
    validate_created_directories(plan, item, details, key)


def validate_pointer_event_details(
    item: dict[str, Any], details: dict[str, Any], key: str
) -> None:
    """Validate linked-worktree pointer changes in one receipt event."""
    planned = {entry["path"]: entry["content"] for entry in item["linked_pointers"]}
    changes = details.get("pointer_changes", [])
    for pointer in changes:
        before = planned.get(pointer.get("path"))
        expected_after = (
            before.replace(
                f"gitdir: {item['source']}/.git/",
                f"gitdir: {item['destination']}/.git/",
                1,
            )
            if before
            else None
        )
        if (pointer.get("before"), pointer.get("after")) != (before, expected_after):
            raise MigrationError(f"Receipt linked pointer target mismatch: {key}")
    if len(changes) != len(planned):
        raise MigrationError(f"Receipt linked pointer set mismatch: {key}")


def validate_created_directories(
    plan: dict[str, Any], item: dict[str, Any], details: dict[str, Any], key: str
) -> None:
    """Validate every receipt-owned destination parent."""
    workspace = Path(plan["workspace"])
    destination_parent = Path(item["destination"]).parent
    for created in details.get("created_directories", []):
        created_path = Path(created)
        valid = created_path != workspace and path_is_inside(workspace, created_path)
        valid = valid and path_is_inside(created_path, destination_parent)
        if not valid:
            raise MigrationError(f"Receipt directory target mismatch: {key}")


def validate_consumer_event_details(
    target: dict[str, Any], details: dict[str, Any], key: str
) -> None:
    """Validate one file or database receipt event target."""
    if (details.get("path"), details.get("backup")) != (
        target["path"],
        target["backup"],
    ):
        raise MigrationError(f"Receipt consumer target mismatch: {key}")
    if target["kind"] == "database" and details.get("changes") != target["changes"]:
        raise MigrationError(f"Receipt database target mismatch: {key}")


def validate_receipt_bundle(
    receipt_id: str,
    directory: Path,
    journal: Path,
    expected_plan: dict[str, Any] | None = None,
    repair_incomplete_tail: bool = False,
) -> tuple[dict[str, Any], list[dict[str, Any]]]:
    """Authenticate an owner-private receipt against its immutable stored plan."""
    assert_private_owned_path(directory.parent, directory=True)
    assert_private_owned_path(directory, directory=True)
    plan_path = directory / "plan.json"
    assert_private_owned_path(plan_path, directory=False)
    assert_private_owned_path(journal, directory=False)
    plan = load_json(plan_path)
    validate_plan(plan, plan.get("plan_sha256", ""))
    expected_id, expected_directory, expected_journal = receipt_paths(plan)
    observed_paths = (receipt_id, directory, journal, expand_path(plan["state_dir"]))
    expected_paths = (expected_id, expected_directory, expected_journal, directory.parent)
    plan_matches = expected_plan is None or canonical_bytes(expected_plan) == canonical_bytes(plan)
    if observed_paths != expected_paths or not plan_matches:
        raise MigrationError("Receipt does not match its stored plan")
    events = read_events(journal, repair_incomplete_tail=repair_incomplete_tail)
    if not events:
        raise MigrationError("Receipt journal has no complete creation event")
    created = events[0]
    if (
        created.get("event") != "created"
        or created.get("receipt_id") != receipt_id
        or created.get("plan_sha256") != plan["plan_sha256"]
    ):
        raise MigrationError("Receipt creation event does not match its stored plan")
    validate_receipt_event_targets(plan, directory, events)
    return plan, events


def locate_receipt(receipt: str, state_dir: str | None) -> tuple[str, Path, Path]:
    """Resolve only a strict receipt ID below the configured private state root."""
    if not re.fullmatch(r"layout-[a-f0-9]{32}", receipt):
        raise MigrationError("Invalid receipt ID")
    root = (
        expand_path(state_dir)
        if state_dir
        else Path.home() / ".aidevops/.agent-workspace/work/repo-layout-migrations"
    )
    receipt_id = receipt
    directory = root / receipt_id
    return receipt_id, directory, directory / "receipt.jsonl"


def receipt_status(receipt_id: str, directory: Path, journal: Path) -> dict[str, Any]:
    """Return machine-readable receipt state and its current confirmation hash."""
    plan, events = validate_receipt_bundle(receipt_id, directory, journal)
    completed = done_keys(events)
    if "migration:rolled-back" in completed:
        state = "rolled-back"
    elif "migration:complete" in completed:
        state = "applied"
    else:
        state = "partial"
    created = events[0]
    if state == "partial":
        next_actions = [
            {
                "action": "resume",
                "plan": created.get("plan_path"),
                "confirm": created.get("plan_sha256"),
            },
            {"action": "rollback", "confirm": file_sha256(journal)},
        ]
    elif state == "applied":
        next_actions = [{"action": "rollback", "confirm": file_sha256(journal)}]
    else:
        next_actions = []
    return {
        "receipt_id": receipt_id,
        "state": state,
        "last_verified_step": next(
            (event.get("key", event.get("event")) for event in reversed(events)), "created"
        ),
        "receipt_sha256": file_sha256(journal),
        "receipt_directory": str(directory),
        "next_actions": next_actions,
        **external_reference_summary(plan),
    }


def status_command(args: argparse.Namespace) -> int:
    """Print current receipt state."""
    receipt_id, directory, journal = locate_receipt(args.receipt, args.state_dir)
    print(json.dumps(receipt_status(receipt_id, directory, journal), sort_keys=True))
    return 0


def run_rollback_step(
    context: tuple[Path, list[dict[str, Any]], set[str]],
    key: str,
    details: dict[str, Any],
    operation: Any,
) -> None:
    """Persist, execute, and complete one idempotent rollback step."""
    journal, events, completed = context
    rollback_key = f"rollback:{key}"
    if rollback_key in completed:
        return
    start_step(journal, events, rollback_key, details)
    operation(details)
    maybe_inject_post_mutation_failure(rollback_key)
    complete_step(journal, events, completed, rollback_key, details)


def rollback_command(args: argparse.Namespace) -> int:
    """Mechanically reverse receipt-owned changes after exact confirmation."""
    receipt_id, directory, journal = locate_receipt(args.receipt, args.state_dir)
    plan, _events = validate_receipt_bundle(receipt_id, directory, journal)
    lock = acquire_lock(plan, receipt_id)
    try:
        if file_sha256(journal) != args.confirm:
            raise MigrationError("Receipt SHA-256 confirmation does not match")
        plan, events = validate_receipt_bundle(
            receipt_id, directory, journal, repair_incomplete_tail=True
        )
        completed = done_keys(events)
        context = (journal, events, completed)
        if "migration:rolled-back" in completed:
            print(json.dumps(receipt_status(receipt_id, directory, journal), sort_keys=True))
            return 0
        if PRUNED_KEY in completed:
            raise MigrationError(
                "database backups pruned; rollback is unavailable for this receipt"
            )
        resume_arguments = [
            "aidevops",
            "repos",
            "migrate-layout",
            "rollback",
            "--receipt",
            args.receipt,
            "--confirm",
            args.confirm,
        ]
        if args.state_dir:
            resume_arguments.extend(["--state-dir", args.state_dir])
        assert_no_active_path(plan, shlex.join(resume_arguments))
        for index in reversed(range(len(plan["consumers"].get("markers", [])))):
            key = f"consumer:marker:{index}"
            event = event_for_key(events, key)
            if event:
                run_rollback_step(
                    context, key, event["details"], restore_file
                )
        for index in reversed(range(len(plan["consumers"].get("databases", [])))):
            key = f"consumer:database:{index}"
            event = event_for_key(events, key)
            if event:
                run_rollback_step(
                    context,
                    key,
                    event["details"],
                    rollback_database,
                )
        for key in ("consumer:tabby", "consumer:repos_json"):
            event = event_for_key(events, key)
            if event:
                run_rollback_step(
                    context, key, event["details"], restore_file
                )
        for index in reversed(range(len(plan["repositories"]))):
            key = f"repository:{index}"
            event = event_for_key(events, key)
            if event:
                run_rollback_step(
                    context,
                    key,
                    event["details"],
                    lambda details, item=plan["repositories"][index]: rollback_repository(
                        item, details
                    ),
                )
        append_event(journal, {"event": "completed", "key": "migration:rolled-back"})
        print(json.dumps(receipt_status(receipt_id, directory, journal), sort_keys=True))
        return 0
    finally:
        release_lock(lock)


def retention_days(value: int | None) -> int:
    """Resolve the database-backup retention window in days."""
    if value is not None:
        days = value
    else:
        raw = os.environ.get(RETENTION_ENV, str(DEFAULT_RETENTION_DAYS))
        try:
            days = int(raw)
        except ValueError as exc:
            raise MigrationError(f"{RETENTION_ENV} must be a non-negative integer") from exc
    if days < 0:
        raise MigrationError("Retention days must be a non-negative integer")
    return days


def applied_receipts(root: Path) -> list[dict[str, Any]]:
    """Return validated applied receipts below a state root, oldest first."""
    found: list[dict[str, Any]] = []
    if not root.is_dir():
        return found
    for entry in sorted(root.iterdir()):
        if not re.fullmatch(r"layout-[a-f0-9]{32}", entry.name) or entry.is_symlink():
            continue
        if not entry.is_dir():
            continue
        journal = entry / "receipt.jsonl"
        plan, events = validate_receipt_bundle(entry.name, entry, journal)
        completed = done_keys(events)
        if "migration:complete" not in completed or "migration:rolled-back" in completed:
            continue
        finished = next(
            int(event.get("timestamp", 0))
            for event in reversed(events)
            if event.get("event") == "completed" and event.get("key") == "migration:complete"
        )
        files = [
            path
            for path in sorted((entry / "backups").glob("opencode-*.db"))
            if path.is_file() and not path.is_symlink()
        ]
        found.append(
            {
                "receipt_id": entry.name,
                "directory": entry,
                "journal": journal,
                "plan": plan,
                "finished": finished,
                "pruned": PRUNED_KEY in completed,
                "files": files,
            }
        )
    found.sort(key=lambda item: (item["finished"], item["receipt_id"]))
    return found


def prune_reason(
    item: dict[str, Any], newest: dict[str, Any], cutoff: int
) -> str | None:
    """Explain why a receipt's database backups are expendable, if they are."""
    if item["receipt_id"] != newest["receipt_id"]:
        return "superseded"
    if item["finished"] < cutoff:
        return "expired"
    return None


def prune_receipt(item: dict[str, Any], reason: str, apply: bool) -> dict[str, Any]:
    """Report, and with apply remove, one receipt's database backups."""
    sizes = [path.stat().st_size for path in item["files"]]
    report = {
        "receipt_id": item["receipt_id"],
        "reason": reason,
        "files": [str(path) for path in item["files"]],
        "bytes": sum(sizes),
        "applied": False,
    }
    if not apply:
        return report
    lock = acquire_lock(item["plan"], item["receipt_id"])
    try:
        if not item["pruned"]:
            append_event(
                item["journal"],
                {
                    "event": "completed",
                    "key": PRUNED_KEY,
                    "details": {"reason": reason, "rollback": "unavailable"},
                },
            )
        for path in item["files"]:
            path.unlink()
    finally:
        release_lock(lock)
    report["applied"] = True
    return report


def prune_command(args: argparse.Namespace) -> int:
    """Remove large database backups from superseded or expired applied receipts."""
    root = (
        expand_path(args.state_dir)
        if args.state_dir
        else Path.home() / ".aidevops/.agent-workspace/work/repo-layout-migrations"
    )
    days = retention_days(args.retention_days)
    cutoff = int(time.time()) - days * 86400
    receipts = applied_receipts(root)
    results: list[dict[str, Any]] = []
    if receipts:
        newest = receipts[-1]
        for item in receipts:
            reason = prune_reason(item, newest, cutoff)
            if reason and item["files"]:
                results.append(prune_receipt(item, reason, args.apply))
    print(
        json.dumps(
            {
                "mode": "apply" if args.apply else "dry-run",
                "retention_days": days,
                "pruned": results,
                "bytes": sum(result["bytes"] for result in results),
            },
            sort_keys=True,
        )
    )
    return 0


def build_parser() -> argparse.ArgumentParser:
    """Build the versioned command-line contract."""
    parser = argparse.ArgumentParser(description=__doc__)
    subparsers = parser.add_subparsers(dest="command", required=True)
    plan = subparsers.add_parser("plan")
    plan.add_argument("--workspace", required=True)
    plan.add_argument("--output", required=True)
    plan.add_argument("--source", action="append", help="Exact source repository; repeat for a scoped plan")
    plan.add_argument("--include-registered-paths", action="store_true")
    plan.add_argument("--allow-external-references", action="store_true")
    plan.add_argument("--repos-json")
    plan.add_argument("--tabby-config")
    plan.add_argument("--opencode-db")
    plan.add_argument("--isolated-root")
    plan.add_argument("--recovery-root")
    plan.add_argument("--opencode-config", action="append")
    plan.add_argument("--buzz-app-data-dir", action="append")
    plan.add_argument("--custom-dir")
    plan.add_argument("--launch-agents-dir")
    plan.add_argument("--state-dir")
    plan.add_argument("--discovery-lib", required=True)
    plan.set_defaults(handler=plan_command)
    apply = subparsers.add_parser("apply")
    apply.add_argument("--plan", required=True)
    apply.add_argument("--confirm", required=True)
    apply.add_argument("--discovery-lib", required=True)
    apply.set_defaults(handler=apply_command)
    rollback = subparsers.add_parser("rollback")
    rollback.add_argument("--receipt", required=True)
    rollback.add_argument("--confirm", required=True)
    rollback.add_argument("--state-dir")
    rollback.add_argument("--discovery-lib", required=True)
    rollback.set_defaults(handler=rollback_command)
    status = subparsers.add_parser("status")
    status.add_argument("--receipt", required=True)
    status.add_argument("--state-dir")
    status.add_argument("--discovery-lib", required=True)
    status.set_defaults(handler=status_command)
    prune = subparsers.add_parser("prune")
    prune.add_argument("--state-dir")
    prune.add_argument("--retention-days", type=int)
    prune.add_argument("--apply", action="store_true")
    prune.add_argument("--discovery-lib")
    prune.set_defaults(handler=prune_command)
    return parser


def main() -> int:
    """Run one migration command with concise fail-closed diagnostics."""
    arguments = build_parser().parse_args()
    try:
        return int(arguments.handler(arguments))
    except MigrationError as exc:
        print(f"repo layout migration refused: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
