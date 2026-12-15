"""Dispatch the registry's cleanup CLI operations."""

import argparse
from collections.abc import Mapping

from . import cleanup, never_bound, never_owned, path_release, rebind
from .admission import wait_out_contention
from .cleanup_repository import cleanup_repository_pass
from .storage import LifecycleRegistry
from .upgrade import upgrade_registry


def _cleanup(store: LifecycleRegistry, args: argparse.Namespace) -> Mapping[str, object]:
    if args.adopt_base_dir is None:
        # The review covers every ready row; retirements are budgeted (GH#42463).
        pass_args = (store, args.repos_config, args.output_root,
                     1000 if args.limit is None else args.limit, args.budget_seconds)
        if args.repository is None:
            return cleanup.cleanup_pass(*pass_args)
        return cleanup_repository_pass(cleanup.cleanup_pass, args.repository, *pass_args)
    # Adoption enrolls, so it needs the enrollment schema.
    upgrade_registry(store)
    return never_owned.adopt_backlog(
        store, args.repos_config, args.output_root, args.adopt_base_dir,
        never_owned.AdoptionLimits(25 if args.limit is None else args.limit,
                                   args.budget_seconds),
    )


def cleanup_operation(store: LifecycleRegistry, args: argparse.Namespace) -> Mapping[str, object]:
    operations = {
        "rebind-moved-worktree": lambda: rebind.rebind_moved_admin(store, args.path),
        "cleanup-worktree": lambda: cleanup.cleanup_worktree(
            store, args.repos_config, args.output_root, args.path,
        ),
        "retire-enrolled-only": lambda: never_owned.retire_enrolled_only(
            store, args.repos_config, args.output_root, args.path, args.confirm,
        ),
        "reclaim-unowned": lambda: never_owned.reclaim_unowned(
            store, args.repos_config, args.output_root, args.path,
        ),
        "release-vacant-path": lambda: path_release.release_vacant_path(
            store, args.path, restore_proof=args.restore_proof,
        ),
        "release-replaced-path": lambda: path_release.release_replaced_path(
            store, args.path, args.confirm,
        ),
        # Idempotent: a retried attempt replays as already-released.
        "release-prelaunch-abort": lambda: wait_out_contention(
            lambda: never_bound.release_prelaunch_abort(
                store, args.path, args.cause, args.attempt_id,
            )
        ),
        "cleanup": lambda: _cleanup(store, args),
    }
    operation = operations.get(args.operation)
    if operation is None:
        raise ValueError("unsupported-cleanup-operation")
    return operation()
