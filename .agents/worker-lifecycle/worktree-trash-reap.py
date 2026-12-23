"""Reclaim-trash reaper entry point without modifying PYTHONPATH (GH#41612).

The executor is shared by reclaim and registry retirement (GH#42504);
``--grace-seconds`` or ``AIDEVOPS_WORKTREE_TRASH_GRACE_SECONDS`` (default 48 h)
keeps recently trashed trees restorable.
"""

from worker_lifecycle.trash_cli import main


if __name__ == "__main__":
    raise SystemExit(main())
