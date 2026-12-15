"""Repository-local cleanup passes: narrow a pass, never authorize one."""

from __future__ import annotations

from collections.abc import Callable
from contextvars import ContextVar
from pathlib import Path

from .retirement import _git

_REPOSITORY: ContextVar[Path | None] = ContextVar("cleanup_repository", default=None)


def _linked_paths(checkout: Path) -> set[str]:
    """Exclude the canonical checkout and the caller's own trees."""
    listing = _git("-C", str(checkout), "worktree", "list", "--porcelain", "-z")
    paths = [Path(field.removeprefix("worktree ")) for field in listing.split("\0")
             if field.startswith("worktree ")]
    if not paths or paths[0] != checkout:
        raise ValueError("canonical-worktree-mismatch")
    cwd = Path.cwd()
    return {str(path) for path in paths[1:] if path.is_absolute()
            and path != checkout and path != cwd and path not in cwd.parents}


def narrow(
    repositories: dict[str, tuple[str, str]], repository: Path | None,
) -> tuple[dict[str, tuple[str, str]], set[str] | None]:
    """Return the repositories and linked paths a local pass may examine."""
    if repository is None:
        return repositories, None
    checkout = repository.resolve(strict=True)
    common = str(checkout / ".git")
    if common not in repositories:
        raise ValueError("repository-not-in-cleanup-scope")
    return {common: repositories[common]}, _linked_paths(checkout)


def only_paths(rows: list[dict], paths: set[str] | None) -> list[dict]:
    """Keep rows inside the repository-local path set, when one applies."""
    return rows if paths is None else [row for row in rows if row["path"] in paths]


def cleanup_repository_pass(run: Callable[..., dict], repository: Path, *args: object) -> dict:
    """Run a cleanup pass limited to one repository's linked worktrees."""
    token = _REPOSITORY.set(repository)
    try:
        return run(*args)
    finally:
        _REPOSITORY.reset(token)
