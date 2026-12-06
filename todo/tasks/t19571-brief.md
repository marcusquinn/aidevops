# t19571: worktrees: O(1) reclaim retirement via same-filesystem trash rename and background reaper

Issue: GH#41612. Parent: t19545 (GH#41528).

## What

O(1) retirement for the finished-worktree reclaim pass: once a tree passes the
final removal-time re-check, rename it into a same-filesystem trash directory
(`<worktree-base>/.reclaim-trash/`), deregister it from Git, and let a separate
low-priority reaper delete the files. Design item 2 of #41528; #41452 closed
after fixing its other items, with this part still outstanding (its last
comment lists "Removal latency: per-file unlink of large trees" as still open).

## Why (live evidence, 2026-12-06)

- `cleanup_worktrees.log`: every pressure pass since 2026-12-05T16:36Z removed
  only 2-5 trees (`Finished-worktree reclaim: removed=3 ... refused=1`) while
  828 entries stay under the worktree base.
- A dry-run `worktree-reclaim.py --limit 8` with cProfile judged 8 trees in
  22 s (about 2 s each, mostly `git status` fingerprinting). Judgement is not
  the bottleneck.
- A large downstream worktree is 7.3 GB with 423,781 entries (71,543 tracked,
  the rest dependency clones). The applied reclaim gets a third of the 900 s
  pressure budget and spends about 90 s per removal unlinking those entries in
  `git worktree remove --force`, falling back to `shutil.rmtree`
  (`.agents/worker-lifecycle/worker_lifecycle/reclaim/host.py:165-170`).

## How

1. `reclaim/host.py` `remove()`: after `_removal_blocked()` returns None,
   rename the tree into `<path.parent>/.reclaim-trash/<name>.<random>` with
   `os.rename` (same directory parent, so same filesystem), then run
   `git --git-dir <common> worktree prune` so the registration goes at once.
   Fall back to the existing `git worktree remove --force` path for symlinks,
   cross-device errors or any rename failure.
2. New reaper (`reclaim/trash.py` + `worktree-trash-reap.py` entry point):
   holds an exclusive non-blocking `flock`, lowers its priority, and deletes
   each trash entry with `rm -rf`. Concurrent launches collapse to one reaper;
   an interrupted reap resumes on the next launch.
3. `pulse-cleanup-worktree-removal.sh` `_cleanup_reclaim_finished_worktrees`:
   right after the reclaim pass (also after a failed one), launch the reaper in
   its own session when the trash directory has entries. This covers both
   `cleanup_worktrees` callers (the async cleanup helper and the inline pulse
   preflight stage), and the cleanup lock and stage watchdog never wait for
   deletion. The base resolves exactly as `worktree-reclaim.py`'s default.
4. Fence the trash directory from directory scanners: `reclaim/progress.py`
   `listing()` and `legacy_discovery`. Shell globs skip the dot-prefixed trash
   and trashed trees are no longer registered with Git, so `worktree-paths.sh`
   needs no change.

## Acceptance

- One applied reclaim pass retires trees at a rate independent of per-tree file
  count; the path and Git registration are gone immediately.
- The reaper deletes trash entries outside the cleanup lock and budget, and
  never follows a symlink out of the trash directory.
- Directory scanners never treat `.reclaim-trash` or its entries as candidates.
- Existing reclaim tests pass; ShellCheck is clean.
