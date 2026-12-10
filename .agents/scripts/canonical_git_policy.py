#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
"""Repository-target and subcommand policy for the canonical Git guard."""

from __future__ import annotations

import os
import re

from canonical_git_clone import is_clone_outside_canonical
from canonical_git_init import classify_init
from canonical_git_invocation import (
    GLOBAL_VALUE_OPTIONS,
    is_version_query,
    repository_values,
    split_invocation,
)
from canonical_git_readonly import CANONICAL_CHECKS
from canonical_git_repository import git_output as _git_output
from canonical_git_repository import is_canonical as _is_canonical
from canonical_git_repository import real_git as real_git
from canonical_git_repository import reset_probe_memo
from canonical_git_snapshot import (
    is_isolated_opencode_snapshot, is_isolated_opencode_snapshot_init,
)
from canonical_git_worktree import (
    classify_linked_operation as _classify_linked_operation,
    git_repo_identity as _git_repo_identity,
    is_linked_worktree_remove_for_canonical as _is_linked_worktree_remove_for_canonical,
)

BLOCK_EXIT = 42
READ_ONLY = frozenset(
    {
        "status",
        "diff",
        "diff-files",
        "diff-tree",
        "log",
        "show",
        "rev-parse",
        "show-ref",
        "for-each-ref",
        "cat-file",
        "check-attr",
        "check-ignore",
        "check-mailmap",
        "check-ref-format",
        "ls-files",
        "ls-remote",
        "ls-tree",
        "rev-list",
        "merge-base",
        "describe",
        "grep",
        "blame",
        "shortlog",
        "whatchanged",
        "name-rev",
        "count-objects",
        "version",
        "help",
    }
)


def _is_allowed_canonical(subcommand: str, args: list[str]) -> bool:
    if subcommand in READ_ONLY:
        return True
    checker = CANONICAL_CHECKS.get(subcommand)
    return bool(checker and checker(args))


def _is_isolated_prospective_merge_tree(
    real_git_path: str,
    effective_cwd: str,
    prefix: list[str],
    subcommand: str,
    args: list[str],
) -> bool:
    """Allow the full-loop read probe only in its private temporary bare repo."""
    if (
        subcommand != "merge-tree"
        or len(args) != 3
        or args[0] != "--write-tree"
        or not all(re.fullmatch(r"[0-9a-fA-F]{40,64}", value) for value in args[1:])
    ):
        return False
    if (
        _git_output(
            real_git_path,
            effective_cwd,
            *prefix,
            "rev-parse",
            "--is-bare-repository",
        )
        != "true"
    ):
        return False
    git_dir = _git_output(
        real_git_path,
        effective_cwd,
        *prefix,
        "rev-parse",
        "--path-format=absolute",
        "--git-dir",
    )
    if not git_dir or os.path.basename(git_dir) != "repository.git":
        return False
    context_dir = os.path.dirname(os.path.realpath(git_dir))
    if not os.path.basename(context_dir).startswith("aidevops-prospective-todo."):
        return False
    import tempfile  # deferred: only needed on this rare path

    return os.path.dirname(context_dir) == os.path.realpath(tempfile.gettempdir())


def _is_isolated_routines_publisher(
    real_git_path: str,
    effective_cwd: str,
    prefix: list[str],
    subcommand: str,
) -> bool:
    """Allow bounded mutations only in the routines publisher's private clone."""
    if subcommand not in {"add", "commit", "fetch", "push"}:
        return False
    git_dir = _git_output(
        real_git_path,
        effective_cwd,
        *prefix,
        "rev-parse",
        "--path-format=absolute",
        "--git-dir",
    )
    repo_dir = _git_output(
        real_git_path,
        effective_cwd,
        *prefix,
        "rev-parse",
        "--path-format=absolute",
        "--show-toplevel",
    )
    if not git_dir or not repo_dir:
        return False
    repo_dir = os.path.realpath(repo_dir)
    context_dir = os.path.dirname(repo_dir)
    import tempfile  # deferred: only needed on this rare path

    return bool(
        os.path.basename(repo_dir) == "repo"
        and re.fullmatch(r"routines-publisher\.[A-Za-z0-9]+", os.path.basename(context_dir))
        and os.path.dirname(context_dir) == os.path.realpath(tempfile.gettempdir())
        and os.path.realpath(git_dir) == os.path.join(repo_dir, ".git")
    )


def _target_label(real_git_path: str, cwd: str, prefix: list[str]) -> str:
    """Name the repository a refused command would have mutated (GH#41602)."""
    for flag in ("--show-toplevel", "--git-dir"):
        found = _git_output(
            real_git_path, cwd, *prefix, "rev-parse", "--path-format=absolute", flag
        )
        if found:
            return found
    return "an unresolved repository"


def _unresolvable_target_reason(
    argv: list[str], cwd: str, prefix: list[str], subcommand: str
) -> str:
    """Why the Git target cannot be resolved from this vector, or empty."""
    if not subcommand and argv and argv[-1] in GLOBAL_VALUE_OPTIONS:
        return f"option '{argv[-1]}' has no value"
    #aidevops:trust-boundary: `git init` validates `-C` paths (including not-yet-created
    # directories from `mkdir -p dir && git -C dir init`) inside `classify_init`;
    # keep missing `-C` directories fail-closed for all other subcommands (GH#42167).
    if subcommand == "init":
        return ""
    target = cwd
    for option, value in zip(prefix, prefix[1:]):
        target = os.path.join(target, value) if option == "-C" else target
    if os.path.isdir(target) or "-C" not in prefix:
        return ""
    return f"the '-C' path '{target}' is not a directory"


def _early_decision(
    argv: list[str], cwd: str, prefix: list[str], subcommand: str
) -> tuple[bool, str] | None:
    """Decide before any probe: read-only, unresolvable target or no subcommand."""
    if subcommand in READ_ONLY:
        # Allowed in canonical and linked worktrees alike; skip the 2-spawn probe.
        return True, "read-only Git operation"
    problem = _unresolvable_target_reason(argv, cwd, prefix, subcommand)
    if problem:
        return False, f"unresolvable Git repository target: {problem}"
    if not subcommand:
        return False, "unable to classify Git subcommand"
    return None


def _classify_canonical_operation(
    real_git_path: str, cwd: str, prefix: list[str],
    command: tuple[str, list[str]], check_unresolved: bool,
) -> tuple[bool, str]:
    """Classify narrow exceptions after the repository identity is established."""
    subcommand, args = command
    result = False, (
        f"canonical worktree mutation via 'git {subcommand}' "
        f"in {_target_label(real_git_path, cwd, prefix)}"
    )
    if _is_isolated_prospective_merge_tree(
        real_git_path, cwd, prefix, subcommand, args
    ):
        result = True, "isolated prospective merge-tree probe"
    elif _is_isolated_routines_publisher(real_git_path, cwd, prefix, subcommand):
        result = True, "isolated routines publisher mutation"
    elif is_isolated_opencode_snapshot(real_git_path, cwd, prefix, subcommand, args):
        result = True, "isolated OpenCode snapshot maintenance"
    elif subcommand == "worktree" and _is_linked_worktree_remove_for_canonical(
        real_git_path, cwd, prefix, args
    ):
        result = True, "linked-worktree removal for canonical repository"
    elif subcommand == "clone":
        allowed = is_clone_outside_canonical(
            real_git_path, cwd, prefix, args, check_unresolved
        )
        reason = (
            "clone to an explicit destination outside canonical checkouts"
            if allowed else
            "clone requires an explicit absent or empty destination outside canonical "
            "checkouts and safe options; clone into a path outside this checkout "
            "(the workspace layout in reference/repo-organization.md), "
            "or run it from that path's parent"
        )
        result = allowed, reason
    elif _is_allowed_canonical(subcommand, args):
        result = True, "read-only canonical operation or linked-worktree creation"
    return result


def _classify_init_command(
    real_git_path: str, cwd: str, prefix: list[str], args: list[str], check_unresolved: bool
) -> tuple[bool, str]:
    """Classify `git init`: private OpenCode snapshot stores, else the init policy."""
    if is_isolated_opencode_snapshot_init(cwd, prefix, args):
        return True, "isolated OpenCode snapshot initialisation"
    # GH#41602: init acts on its explicit destination, never on the caller's cwd.
    return classify_init(real_git_path, cwd, prefix, args, check_unresolved)


def classify_git_argv(
    argv: list[str], cwd: str, real_git_path: str, check_unresolved: bool = False
) -> tuple[bool, str]:
    """Classify one Git argv vector against canonical-worktree policy."""
    reset_probe_memo()  # probe results never span argv vectors
    prefix, effective_cwd, subcommand, args = split_invocation(argv, cwd)
    repo_values = repository_values(prefix)
    if check_unresolved and any(
        value.startswith("~") or re.search(r"[$`*?\[\]{}]", value)
        for value in repo_values
    ):
        return False, "unresolved shell syntax in Git repository target"
    if is_version_query(argv):
        return True, "read-only Git version query"
    early = _early_decision(argv, cwd, prefix, subcommand)
    if early:
        return early
    if subcommand == "init":
        return _classify_init_command(
            real_git_path, effective_cwd, prefix, args, check_unresolved
        )
    try:
        is_canonical = _is_canonical(real_git_path, effective_cwd, prefix)
        if not is_canonical:
            result = _classify_linked_operation(
                real_git_path, effective_cwd, prefix, (subcommand, args)
            )
        else:
            result = _classify_canonical_operation(
                real_git_path, effective_cwd, prefix, (subcommand, args), check_unresolved
            )
    except RuntimeError as error:
        result = False, str(error)
    return result
