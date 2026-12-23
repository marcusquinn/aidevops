"""Dispatch the registry's cleanup CLI operations."""

import argparse
from collections.abc import Mapping

from .admission import wait_out_contention
from .storage import LifecycleRegistry
from .upgrade import upgrade_registry


def cleanup(store: LifecycleRegistry, args: argparse.Namespace) -> Mapping[str, object]:
    from . import cleanup, never_owned
    from .cleanup_repository import cleanup_repository_pass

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


def cleanup_worktree(store: LifecycleRegistry, args: argparse.Namespace) -> Mapping[str, object]:
    from . import cleanup

    return cleanup.cleanup_worktree(store, args.repos_config, args.output_root, args.path)


def retire_enrolled_only(store: LifecycleRegistry, args: argparse.Namespace) -> Mapping[str, object]:
    from . import never_owned

    return never_owned.retire_enrolled_only(
        store, args.repos_config, args.output_root, args.path, args.confirm,
    )


def reclaim_unowned(store: LifecycleRegistry, args: argparse.Namespace) -> Mapping[str, object]:
    from . import never_owned

    return never_owned.reclaim_unowned(store, args.repos_config, args.output_root, args.path)


def release_vacant_path(store: LifecycleRegistry, args: argparse.Namespace) -> Mapping[str, object]:
    from . import path_release

    return path_release.release_vacant_path(store, args.path, restore_proof=args.restore_proof)


def release_replaced_path(store: LifecycleRegistry, args: argparse.Namespace) -> Mapping[str, object]:
    from . import path_release

    return path_release.release_replaced_path(store, args.path, args.confirm)


def release_prelaunch_abort(store: LifecycleRegistry, args: argparse.Namespace) -> Mapping[str, object]:
    from . import never_bound

    return wait_out_contention(
        lambda: never_bound.release_prelaunch_abort(store, args.path, args.cause, args.attempt_id)
    )


def rebind_moved_worktree(store: LifecycleRegistry, args: argparse.Namespace) -> Mapping[str, object]:
    from . import rebind

    return rebind.rebind_moved_admin(store, args.path)
