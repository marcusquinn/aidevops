"""Lifecycle registry CLI; writes only an opt-in private store, never legacy state."""

from __future__ import annotations

import argparse
from collections.abc import Callable, Mapping
import json
from pathlib import Path
import sqlite3
import subprocess  # nosec B404 # exception type only; Git execution is audited in enrollment.py
import sys
import time
from typing import TypedDict
from uuid import uuid4

from . import cleanup_cli
from .admission import wait_out_contention
from .process import ObservationUnavailable, ProcessIdentity
from .events import ingest
from .enrollment import GenerationEnrollment
from .cleanup_plan import prepare_cleanup
from .cli_errors import error_details as _error_details
from .launch import initialize_or_open
from .owner_bridge import NOT_ENROLLED, unenrolled_optional_owner
from .runtime import adapter_for, require_ready
from .storage import DEFAULT_MAX_EVENTS, MAX_EVENT_BYTES, LifecycleRegistry, StoreConflict
from .upgrade import upgrade_registry


class ReconciliationResult(TypedDict, total=False):
    mode: str
    processed: int
    deferred: int
    cleanup_authorized: bool
    budget_exhausted: bool


def reconcile(store: LifecycleRegistry, limit: int = 100, budget: float = 5) -> ReconciliationResult:
    if not 0 < budget <= 60:
        raise ValueError("invalid-pass-budget")
    adapter = adapter_for(store.installation_id())
    # No rows are processed if the environment is globally unavailable.
    require_ready(adapter)
    deadline = time.monotonic() + budget
    result: ReconciliationResult = {"mode": "observe-only", "processed": 0, "deferred": 0, "cleanup_authorized": False}
    observations = {}
    for row in store.pending(limit):
        if time.monotonic() >= deadline:
            result["budget_exhausted"] = True
            break
        identity = ProcessIdentity.from_dict(json.loads(row["identity"]))
        if identity not in observations:
            observations[identity] = adapter.observe(identity)
        observation = observations[identity]
        try:
            if not store.refresh_unchanged(row["run_id"], row["version"], observation):
                store.observe(str(uuid4()), row["run_id"], row["version"], observation)
            result["processed"] += 1
        except StoreConflict:
            result["deferred"] += 1
    return result


Handler = Callable[[LifecycleRegistry, argparse.Namespace], Mapping[str, object]]


def _command(
    commands: argparse._SubParsersAction, name: str, handler: Handler, *,
    help_text: str | None = None,
) -> argparse.ArgumentParser:
    """Bind the store operation and its transaction policy alongside its flags."""
    parser = commands.add_parser(name) if help_text is None else commands.add_parser(name, help=help_text)
    parser.set_defaults(handler=handler, auto_upgrade=False, retry=False)
    return parser


def argument_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--state-dir", type=Path, required=True)
    commands = parser.add_subparsers(dest="operation", required=True)
    _store_commands(commands)
    _runs_commands(commands)
    _worktrees_commands(commands)
    _cleanup_commands(commands)
    _maintenance_commands(commands)
    return parser


def _store_commands(commands: argparse._SubParsersAction) -> None:
    initialize = commands.add_parser("init", help="create a NEW private directory/store after readiness")
    initialize.set_defaults(standalone=_initialize)
    initialize.add_argument("--max-events", type=int, default=DEFAULT_MAX_EVENTS)
    _command(
        commands, "status", _status,
        help_text="report aggregate registry state",
    )
    reuse = commands.add_parser("reuse-status", help="read-only worktree reuse preflight; never admits launch")
    reuse.set_defaults(standalone=_read_only)
    reuse.add_argument("--path", required=True, type=Path)
    compact = _command(
        commands, "compact", _compact,
        help_text="preview archive-first retention (at most 1000 events per batch)",
    )
    compact.add_argument("--min-age-seconds", type=int, default=None,
                         help="default: AIDEVOPS_LIFECYCLE_RETENTION_SECONDS or 86400")
    compact.add_argument("--apply", action="store_true", help="archive, verify, then delete eligible event rows")
    capacity = _command(
        commands, "raise-capacity", _capacity,
        help_text="preview a backed-up capacity increase; never lower the cap",
    )
    capacity.add_argument("--max-events", type=int, required=True)
    capacity.add_argument("--apply", action="store_true")
    upgrade = _command(
        commands, "upgrade", _upgrade,
        help_text="back up and upgrade schema-1 state",
    )
    upgrade.add_argument("--backup-dir", type=Path,
                         help="NEW private directory; defaults to a unique directory inside state")
    attribution = commands.add_parser(
        "attribution", help="read-only report of which pass removed worktrees; never writes",
    )
    attribution.set_defaults(standalone=_read_only)
    attribution.add_argument("--since", help="ISO8601 start (default: 7 days ago)")
    attribution.add_argument("--path", help="show the full event history for one worktree path")
    attribution.add_argument("--json", action="store_true", help="machine-readable output")


def _runs_commands(commands: argparse._SubParsersAction) -> None:
    _command(
        commands, "ingest", _ingest,
        help_text="accept one stable event envelope from stdin without recapturing its PID",
    )
    register = _command(
        commands, "register", _register,
        help_text="capture an explicit run's process",
    )
    register.add_argument("--event-id", required=True)
    register.add_argument("--run-id", required=True)
    register.add_argument("--pid", type=int, required=True)
    bind = _command(
        commands, "bind", _bind,
        help_text="record a hypothetical binding; no ownership claim",
    )
    bind.add_argument("--event-id", required=True)
    bind.add_argument("--run-id", required=True)
    bind.add_argument("--generation-id", required=True)
    bind.add_argument("--path", required=True)
    scan = _command(commands, "reconcile", _reconcile)
    scan.set_defaults(auto_upgrade=True)
    scan.add_argument("--limit", type=int, default=100)
    session = _command(
        commands, "admit-session", _session,
        help_text="admit a runtime-identified owner before writes",
    )
    session.set_defaults(auto_upgrade=True, retry=True)
    session.add_argument("--path", required=True, type=Path)
    session.add_argument("--pid", required=True, type=int)
    session.add_argument("--session-id", required=True)
    session.add_argument("--initialize", action="store_true")
    session.add_argument(
        "--if-enrolled", action="store_true",
        help="admit only into an existing enrolled generation; an unenrolled "
             "tree is a no-op (GH#43068)",
    )
    relinquish = _command(
        commands, "relinquish-session", _session,
        help_text="end the calling session's own run on a tree; never closes, archives or removes",
    )
    relinquish.add_argument("--path", required=True, type=Path)
    relinquish.add_argument("--pid", required=True, type=int)
    relinquish.add_argument("--session-id", required=True)
    relinquish.add_argument(
        "--if-enrolled", action="store_true",
        help="an unenrolled tree is a no-op instead of an error (GH#43068)",
    )


def _worktrees_commands(commands: argparse._SubParsersAction) -> None:
    create = _command(
        commands, "create-worktree", _create,
        help_text="create and admit a fresh tree",
    )
    create.set_defaults(auto_upgrade=True)
    create.add_argument("--repo", required=True, type=Path)
    create.add_argument("--path", required=True, type=Path)
    create.add_argument("--ref", required=True)
    create.add_argument("--pid", required=True, type=int)
    create.add_argument("--session-id", required=True)
    create.add_argument("--initialize", action="store_true")
    create.add_argument("git_options", nargs=argparse.REMAINDER)
    prepare = _command(
        commands, "prepare-cleanup", _prepare,
        help_text="close quiescent admission; never delete",
    )
    prepare.add_argument("--path", required=True, type=Path)
    preserve = _command(
        commands, "preserve-wip", _preserve,
        help_text="close admission and verify a WIP archive; never delete",
    )
    preserve.add_argument("--path", required=True, type=Path)
    preserve.add_argument("--repo", required=True)
    preserve.add_argument("--base-branch", required=True)
    preserve.add_argument("--output-root", required=True, type=Path)
    retire = _command(
        commands, "retire-worktree", _retire,
        help_text="archive and remove a controlled generation",
    )
    retire.add_argument("--path", required=True, type=Path)
    retire.add_argument("--generation-id", required=True)
    retire.add_argument("--repo", required=True)
    retire.add_argument("--base-branch", required=True)
    retire.add_argument("--output-root", required=True, type=Path)
    foreign = _command(
        commands, "retire-foreign-worktree", _foreign,
        help_text="archive and remove a copied foreign-generation tree after rescue proof",
    )
    foreign.add_argument("--path", required=True, type=Path)
    foreign.add_argument("--repo", required=True)
    foreign.add_argument("--base-branch", required=True)
    foreign.add_argument("--output-root", required=True, type=Path)
    foreign.add_argument("--rescue-bundle", type=Path,
                         help="verified rescue bundle; omit only for a clean, pushed tree")
    foreign.add_argument("--generation-id", help="resume after relocation only")


def _cleanup_commands(commands: argparse._SubParsersAction) -> None:
    cleanup = _command(
        commands, "cleanup", cleanup_cli.cleanup,
        help_text="retire controlled registry candidates",
    )
    cleanup.add_argument("--repos-config", required=True, type=Path)
    cleanup.add_argument("--output-root", required=True, type=Path)
    cleanup.add_argument(
        "--limit", type=int, default=None,
        help="rows to review (default 1000); with --adopt-base-dir, trees to adopt (default 25)",
    )
    cleanup.add_argument("--budget-seconds", type=float, default=120)
    scope = cleanup.add_mutually_exclusive_group()
    scope.add_argument(
        "--repository", type=Path,
        help="restrict review to linked worktrees of this configured checkout",
    )
    scope.add_argument(
        "--adopt-base-dir", type=Path, default=None,
        help="instead of the registry pass, enroll and retire archive-first the "
             "unenrolled worktrees under this directory whose PRs are all "
             "merged or closed; bounded by --limit and --budget-seconds, "
             "idempotent, branches kept (GH#41980)",
    )
    targeted = _command(
        commands, "cleanup-worktree", cleanup_cli.cleanup_worktree,
        help_text="retire only the current controlled generation",
    )
    targeted.add_argument("--path", required=True, type=Path)
    targeted.add_argument("--repos-config", required=True, type=Path)
    targeted.add_argument("--output-root", required=True, type=Path)
    enrolled_only = _command(
        commands, "retire-enrolled-only", cleanup_cli.retire_enrolled_only,
        help_text="preview or confirm archive-first retirement of a never-owned enrolled tree",
    )
    enrolled_only.add_argument("--path", required=True, type=Path)
    enrolled_only.add_argument("--repos-config", required=True, type=Path)
    enrolled_only.add_argument("--output-root", required=True, type=Path)
    enrolled_only.add_argument("--confirm", action="store_true")
    unowned = _command(
        commands, "reclaim-unowned", cleanup_cli.reclaim_unowned,
        help_text="archive-first retirement of a never-owned enrolled tree on checked evidence",
    )
    unowned.add_argument("--path", required=True, type=Path)
    unowned.add_argument("--repos-config", required=True, type=Path)
    unowned.add_argument("--output-root", required=True, type=Path)


def _maintenance_commands(commands: argparse._SubParsersAction) -> None:
    prelaunch = _command(
        commands, "release-prelaunch-abort", cleanup_cli.release_prelaunch_abort,
        help_text="close the still never-bound generation of a worker that aborted before "
             "launch, journaling the cause; never archives or deletes (GH#42465)",
    )
    prelaunch.add_argument("--path", required=True, type=Path)
    prelaunch.add_argument("--cause", required=True)
    prelaunch.add_argument("--attempt-id", required=True)
    vacant = _command(
        commands, "release-vacant-path", cleanup_cli.release_vacant_path,
        help_text="release the stale reservation of an absent path before re-creating it; never deletes",
    )
    vacant.add_argument("--path", required=True, type=Path)
    vacant.add_argument("--restore-proof", help=argparse.SUPPRESS)  # Producer telemetry, never authority.
    replaced = _command(
        commands, "release-replaced-path", cleanup_cli.release_replaced_path,
        help_text="preview or confirm releasing a reservation whose tree was replaced; never deletes",
    )
    replaced.add_argument("--path", required=True, type=Path)
    replaced.add_argument("--confirm", action="store_true")
    proof = _command(
        commands, "verify-retirement", _verify,
        help_text="verify dated cleanup-receipt evidence; never delete",
    )
    proof.add_argument("--path", required=True, type=Path)
    proof.add_argument("--repo", required=True)
    proof.add_argument("--branch", required=True)
    proof.add_argument("--receipt-created-at", required=True)
    _command(
        commands, "verify-retirement-batch", _verify_batch,
        help_text="verify many dated cleanup receipts from stdin TSV in one pass; never delete",
    )
    rebind = _command(
        commands, "rebind-moved-worktree", cleanup_cli.rebind_moved_worktree,
        help_text="re-bind a same-installation tree after its canonical checkout moved; never deletes",
    )
    rebind.add_argument("--path", required=True, type=Path)
    enrollment = _command(
        commands, "enroll", enrollment_result,
        help_text="enroll or resolve a linked worktree; schema 2 required",
    )
    enrollment.set_defaults(auto_upgrade=True, retry=True)
    enrollment.add_argument("--path", required=True, type=Path)
    enrollment.add_argument("--initialize", action="store_true",
                            help="create absent state; existing schema 1 is backed up and upgraded")
    enrollment.add_argument("--allow-schema-1-observation", action="store_true",
                            help="legacy compatibility flag; enrollment now requires automatic upgrade")
    resolve = _command(
        commands, "resolve-generation", enrollment_result,
        help_text="enroll or resolve a linked worktree; schema 2 required",
    )
    resolve.add_argument("--path", required=True, type=Path)


def _initialize(args: argparse.Namespace) -> Mapping[str, object]:
    require_ready(adapter_for(str(uuid4())))
    return LifecycleRegistry.initialize(args.state_dir, max_events=args.max_events).summary()


def _read_only(args: argparse.Namespace) -> str:
    from .attribution import read_only_output

    return read_only_output(args)


def enrollment_result(store: LifecycleRegistry, args: argparse.Namespace) -> Mapping[str, object]:
    enrollment = GenerationEnrollment(store)
    generation = enrollment.resolve(args.path, create=args.operation == "enroll")
    return {"generation_id": generation, "cleanup_authorized": False}


def _status(store: LifecycleRegistry, args: argparse.Namespace) -> Mapping[str, object]:
    return store.summary()


def _compact(store: LifecycleRegistry, args: argparse.Namespace) -> Mapping[str, object]:
    return store.compact(age=args.min_age_seconds, apply=args.apply)


def _capacity(store: LifecycleRegistry, args: argparse.Namespace) -> Mapping[str, object]:
    return store.raise_capacity(args.max_events, apply=args.apply)


def _upgrade(store: LifecycleRegistry, args: argparse.Namespace) -> Mapping[str, object]:
    return upgrade_registry(store, args.backup_dir)


def _register(store: LifecycleRegistry, args: argparse.Namespace) -> Mapping[str, object]:
    adapter = adapter_for(store.installation_id())
    require_ready(adapter)
    store.register(args.event_id, args.run_id, adapter.capture(args.pid))
    return store.summary()


def _bind(store: LifecycleRegistry, args: argparse.Namespace) -> Mapping[str, object]:
    store.bind(args.event_id, args.run_id, args.generation_id, args.path)
    return store.summary()


def _ingest(store: LifecycleRegistry, args: argparse.Namespace) -> Mapping[str, object]:
    ingest(store, sys.stdin.read(MAX_EVENT_BYTES + 1))
    return store.summary()


def _reconcile(store: LifecycleRegistry, args: argparse.Namespace) -> Mapping[str, object]:
    return reconcile(store, args.limit)


def _session(store: LifecycleRegistry, args: argparse.Namespace) -> Mapping[str, object]:
    from .owner_bridge import session_operation

    operation = session_operation(args)
    return operation(store, args.path, args.pid, args.session_id)


def _create(store: LifecycleRegistry, args: argparse.Namespace) -> Mapping[str, object]:
    from .creation import WorktreeSpec, create_worktree

    options = args.git_options
    if options[:1] == ["--"]:
        options = options[1:]
    return create_worktree(
        store, WorktreeSpec(args.repo, args.path, args.ref, tuple(options)),
        args.pid, args.session_id,
    )


def _prepare(store: LifecycleRegistry, args: argparse.Namespace) -> Mapping[str, object]:
    return prepare_cleanup(store, args.path)


def _preserve(store: LifecycleRegistry, args: argparse.Namespace) -> Mapping[str, object]:
    from .wip_capture import preserve_wip

    return preserve_wip(store, args.path, args.repo, args.base_branch, args.output_root)


def _retire(store: LifecycleRegistry, args: argparse.Namespace) -> Mapping[str, object]:
    from .retirement import ArchiveTarget, retire_worktree

    archive = ArchiveTarget(args.repo, args.base_branch, args.output_root)
    return retire_worktree(store, args.path, args.generation_id, archive)


def _foreign(store: LifecycleRegistry, args: argparse.Namespace) -> Mapping[str, object]:
    from .retirement import ArchiveTarget
    from .foreign_retirement import retire_foreign_worktree

    archive = ArchiveTarget(args.repo, args.base_branch, args.output_root)
    return retire_foreign_worktree(
        store, args.path, archive, args.rescue_bundle, args.generation_id,
    )


def _verify(store: LifecycleRegistry, args: argparse.Namespace) -> Mapping[str, object]:
    from .retirement_proof import verify_retirement

    return verify_retirement(
        store, args.path, args.repo, args.branch, args.receipt_created_at,
    )


def _verify_batch(store: LifecycleRegistry, args: argparse.Namespace) -> Mapping[str, object]:
    from .retirement_proof_batch import verify_retirement_batch

    return verify_retirement_batch(store)


def execute_operation(store: LifecycleRegistry, args: argparse.Namespace) -> Mapping[str, object]:
    handler = getattr(args, "handler", None)
    if handler is None:
        raise ValueError("unsupported-registry-operation")
    if args.auto_upgrade:
        upgrade_registry(store)
    # Only idempotent admissions retry, never the schema upgrade (GH#38086).
    if args.retry:
        return wait_out_contention(lambda: handler(store, args))
    return handler(store, args)


def main() -> int:
    args = argument_parser().parse_args()
    result: Mapping[str, object] | str
    try:
        if unenrolled_optional_owner(args):
            result = dict(NOT_ENROLLED)
        elif hasattr(args, "standalone"):
            result = args.standalone(args)
        else:
            if getattr(args, "initialize", False):
                require_ready(adapter_for(str(uuid4())))
                store = initialize_or_open(args.state_dir)
            else:
                store = LifecycleRegistry(args.state_dir)
            result = execute_operation(store, args)
        print(result if isinstance(result, str) else json.dumps(result, sort_keys=True))
        return 0
    except (ValueError, OSError, sqlite3.Error, subprocess.SubprocessError, ObservationUnavailable) as error:
        print(json.dumps(_error_details(error, args.operation), sort_keys=True))
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
