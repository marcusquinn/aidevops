<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2025-2026 Marcus Quinn -->

# Warm worktree pool (GH#41530)

Opt-in per repository and class: `dispatch_classes.<class>.worktree_pool: N` (integer 1-64,
beside the `max_share_pct`/`max_workers` caps in `repos.json` or `.aidevops.json`; anything
else is off). A high-volume class then keeps at most N trees and reuses a free one for the
next issue instead of creating and retiring a full checkout per issue. Pooling needs the
managed (systemd) backend; otherwise the class uses per-issue trees unchanged.

**Generation contract.** A pooled tree is one directory with one *managed-lifetime generation
per issue*. Sealing stays terminal and a sealed generation is never reopened; reuse is a
rotation, never a reopening:

1. `worktree-managed-lifetime.py pool-mark PATH CLASS SLOT` runs once on a freshly enrolled,
   never-launched `pulse` generation and records `pool: {class, slot, rotations}`. The path
   slug is `<repo>-pool-<class>-<n>` (created on branch `pool/<class>-<n>`, full checkout, then
   moved to the issue branch). Names only nominate; membership is registry evidence
   (`pool-status`, exit 3 for non-members).
2. Release is evaluated at acquire time (no separate release step). Candidate order of checks,
   each fail-closed, refusal = skip tree, never an error for the dispatch: generation is
   `running` or `sealed`, or `created` and stale (default 3600 s, `AIDEVOPS_WORKTREE_POOL_CREATED_STALE_SECONDS`);
   the lifecycle registry's `reuse-status` is `eligible` (open admission); the tree is not
   sparse; **preservation proof** holds (below).
3. `seal PATH` (the existing observed seal: drains the last attempt, refused while any worker
   process or unit is live) closes the previous generation. Only then does
   `pool-rotate PATH CLASS SLOT` run in one writer transaction: it requires `state=sealed`,
   all launches quiescent or admission-cancelled, no `archive_operation`/`creation_pending`,
   and the new task identity from the launch environment; it replaces the record with a new
   UUID generation (`created`, empty launches, same physical identity) and keeps a bounded
   `pool_history` of previous generations. Because the replaced record is no longer sealed, the
   `worktree_owners` fence lifts only after the old generation was terminally sealed; the new
   owner is then registered through the normal precreate owner path. The lifecycle (schema 2)
   registry generation is bound to the physical directory and is not touched: its admission
   must be open (`eligible`), and each launch still takes a fresh attempt/run on the new
   managed generation.
4. After rotation the tree is moved with `git checkout -f -B <feature/auto-...-gh<N>> <base>`,
   `git reset --hard`, and `git clean -ffdx -e node_modules`. The base is the seed head
   or the freshly fetched default branch. If a lockfile differs between the previous HEAD and
   the base, dependency dirs are cleaned too so the existing bounded restore rebuilds them.
   Status must then be empty and HEAD must equal the base; otherwise the new generation is
   sealed (the existing sealed-tree retirement handles it) and the dispatch falls back to
   per-issue creation.

**Preservation proof** (all required): clean status including untracked files; HEAD is either
contained in the fetched default branch, or is the exact head of a *closed* (merged or
unmerged) PR in the same repository with **no open PR** on that head; any PR lookup failure
refuses. A tree whose previous PR is open, whose work is unpublished, or whose evidence is
unavailable is never reacquired. A delta-ref proof (O(1) retirement child) is a future
additional proof and is not accepted yet.

**Bounds.** New slots are built only while the registry-recorded member count is below N and
only for an unused slot number; when every member is busy the dispatch uses a normal
per-issue tree, so class trees stay at or below N plus live workers. A failed slot build
retries once as a normal creation. After rotation, an enrolment or owner-registration failure
skips the dispatch cycle; the same-issue path resumes that tree next cycle (never a second tree).

**Retirement.** Pool trees follow normal retirement: the managed-lifetime idle window is at
least 24 h, and the lifecycle registry's own worker-idle reclaim windows still apply, so a pool
tree may retire earlier than 24 h under that path; acquire then simply builds a new slot.
Extending the reclaim window for pool members is a separate change in `worker_lifecycle`.

Logs (`pulse.log`): `WORKTREE_POOL_ACQUIRED`, `WORKTREE_POOL_SKIP reason=...`,
`WORKTREE_POOL_SLOT_CREATED`, `WORKTREE_POOL_SLOT_FAILED`.
