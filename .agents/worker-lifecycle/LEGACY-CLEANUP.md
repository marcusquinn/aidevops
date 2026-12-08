# Temporary observation-era worktree cleanup

`worker-legacy-cleanup.py` inventories legacy worktrees, including directories never
recorded before admission-controlled creation. It is a transition tool, not another permanent lifecycle
system. It reads the existing `generations`, `bindings`, `runs` and `events` tables.
It does not create a database, migrate the schema, invent creation events or insert
historical rows into `generation_admissions`.

## Algorithm

1. Union Git's linked-worktree registrations for configured maintenance repositories,
   immediate directories/symlinks in `AIDEVOPS_WORKTREE_BASE_DIR` (by default the
   `_worktrees` directory beneath the user's `Git` directory), and historical registry paths.
   Deduplicate by pathname;
   Git registrations also cover sibling and temporary worktrees outside the central
   directory. Main checkouts are not added by Git discovery. Unregistered/orphan
   directories receive explicit inspection results, not silent omission.
2. Select old linked worktrees within the configured maintenance repositories.
   The default age is one hour since the latest recorded event or worktree/HEAD/index
    modification. Modern generations may use the guarded reconstructible takeover
    described below; their configured age threshold still applies.
3. Recheck every recorded process using the native Linux/macOS identity adapter.
   Alive or unknown results retain the directory. A cached `ended` row or a missing
   PID alone is insufficient. There is no global process-cwd scan or descendant census.
   Automatic passes retain sources with missing owner records. Explicit operator
   confirmation can authorize a named legacy source without historical registration;
   it never overrides a recorded alive/unknown owner or modern admission.
   Discovery does not fabricate process records or `created-worktree` events.
4. Archive using the existing Git-only archive helper and verify captured payloads
   with `verify-local`, without a full checkout or shared-repository `fsck`.
   Preserve unpublished commits, index state and non-ignored working files;
   ignored files remain excluded. Pin the archive base in the common repository.
5. Recheck the registered writers, directory identities and content snapshot.
   Journal the operation, move the worktree to its recorded private sibling, then
   remove that private worktree with native Git. Never recursively remove a public
   pathname that might have been reused.

The existing SQLite writer transaction serializes registration changes during
native move. Non-destructive archive capture and verification release it. Native
removal, which can run up to its 300-second limit, also runs without the writer
(GH#38158): every pre-removal guard runs under the writer, the removal start is
journaled, and only then is the writer released, so unrelated admissions and
bounded operations are not refused with `database-locked` meanwhile. A timeout or
crash before the retired receipt resumes through the interrupted-removal path.
After committing a checkpoint or releasing the writer and reacquiring it, the
script checks the bindings and native identities again. This transition uses
**recorded processes**, not a claim that historical observation proves complete
writer coverage. As with the managed lifecycle contract, independent unregistered
writers are not inferred from cwd, age or Git state.

## Pulse and manual operation

### Remote-reconstructible class (Linux)

Unrecorded/unbound legacy worktrees can retire without writer history only when
their complete content is remote-recoverable and current liveness is observable.
For legacy sources this class is independent of the ordinary legacy age threshold.
Modern takeover still requires the configured age threshold, closed admission and
complete ended owner evidence (or existing explicit enrolled-only authorization).
With `--apply`, takeover first closes a still-open admission only when the shared
`prepare_cleanup` path re-samples every bound run as admitted and ended; otherwise
the source stays retained as `managed-admission-not-closed`. Preview never closes.
Detached modern sources additionally require verified creation evidence. These
authority checks are not waived for clean or pushed sources, and no
`--confirm-legacy-path` is needed for a modern source whose guards already hold.
An interrupted operator-confirmed archive operation still requires confirmation;
automatic cleanup cannot inherit that permission.
It requires a canonical owned linked worktree beneath the managed base, no Git
lock, and an empty Git status including untracked files and submodule state.
Ignored files (dependency trees, caches, build output) do not retain the source;
non-forced removal discards them, as in ordinary cleanup. HEAD must be contained
in a remote-tracking ref. All pages of
GitHub open PRs must be fetched successfully; either a matching branch or head
SHA retains the source. API failures never prove PR absence.

Names containing `preserved`, `readonly`, `recovery` or `review` are retained,
case-insensitively. `AIDEVOPS_WORKTREE_PRESERVE_PATTERNS` adds comma-separated
literal substrings (not regular expressions); the systemd launcher forwards it.
No process cwd or fd table is inspected (GH#41439); liveness comes only from the
recorded process identities above.

GitHub PR lookups release the registry writer, because SQLite does not serialize
GitHub state and a lookup can outlast the admission busy timeout (GH#36921).
Under the reacquired registry writer, eligibility, the fetched GitHub PR absence,
registered writers are checked again immediately before
native `git worktree remove` **without `--force`**. Branches are never deleted. The event
journal records the exact plan before deletion, then a
`reconstructible-worktree-removing` start (with its validation boundary) that
commits as the writer is released for the removal, and a
`reconstructible-worktree-retired` receipt after verifying directory absence,
commit presence and the unchanged branch ref under the reacquired writer. A
removal that timed out or was interrupted resumes on a later pass ahead of other
class checks, like the private-tree path: the remaining tree must keep its
identity and ended registered writers (no process census, GH#41439), and every remaining
Git-visible path must predate the boundary (deletions only) before a forced
removal finishes it. Any later change retains the tree as
`interrupted-removal-content-changed`; preview reports `pending-retry`. Results identify the class; receipts
remain in the existing journal, not a new database or fabricated admission.

Before batch mode on each host/installation, one source is removed and its commit
is checked out at a fresh private probe path, verified, and removed non-forcibly.
Only then is `reconstructible-host-probe-verified` journaled. Failed/interrupted
verification blocks further removals until that original plan is reverified;
replacement sources never inherit its authority. Failed probe trees are retained,
not recursively erased. A later pass can reverify and resume.

At the cleanup threshold (the lower of 80% of `AIDEVOPS_MAX_WORKTREES`, default
1000, and `AIDEVOPS_WORKTREE_CLEANUP_THRESHOLD`, default 150 registered
worktrees), or below existing disk thresholds, dispatch
kicks the existing isolated async cleanup launcher once per executor. Admission
still fails closed at the cap/disk limit; it never spends its 60-second budget on
heavy cleanup. Pressure bypasses routine cadence, not the cleanup lock or safety
checks. The async helper also checks pressure before honoring its cadence so
preflight kicks continue draining a backlog over bounded passes. Production
rollout evidence is the count falling below 80% and disappearance of
`local_capacity_gate`; disposable-repository tests do not claim host deployment.

Pulse calls the temporary pass before admission-based cleanup. Each receives half
the worktree-cleanup budget; the existing outer watchdog remains responsible for
hard termination. The temporary pass attempts at most 25 worktrees per invocation.
A private `legacy-cleanup-position` cursor in the existing state directory prevents
one failing candidate from starving the remaining backlog. It grants no deletion
authority and is not a database.
The limit counts attempted retirements, not examined entries; retained entries do
not consume it. Preview does not advance the cursor. Each retained modern result
reports its concrete guard in `reason` and retains the ownership classification in
`ownership: managed-by-current-cleanup`. Missing paths without a pending archive
plan report `already-absent`, without claiming removal or preservation; normal
admission cleanup owns registry absence reconciliation.

A present tree whose Git administration is gone (no `.git` link, or a linked
`.git` naming a missing administration directory) and which no journal can resume
is a structural half-removal, not a guard refusal. It is reported as
`status: needs-resume` with `reason: git-administration-absent` (or
`git-administration-unreadable`) and `classification: terminal`, never as
`retained`. In apply mode the pass journals `legacy-worktree-half-removed` once, so
later passes report `already-escalated` instead of re-deciding the same structure;
the top-level `needs_resume` count surfaces the residue. The journal grants no
removal authority: nothing is deleted while no archive or deletion-only evidence
exists (GH#40569).

Each apply pass also sweeps private retirement containers
(`.lifecycle-retire-*`, `.legacy-retire-*`) under the managed base before the
candidate rotation. Enumeration is filesystem truth, so a container is found even
when its generation left the rotation; each one re-enters its own journaled
retirement path (all dirty-content, identity and idle guards apply) or, when no
journal owns it and it holds content, is reported as `needs-operator-review` with
`reason: staging-container-unjournaled` and is never deleted. The sweep is
bounded to two retirement attempts per pass and does not consume the attempt limit.
Empty-container removals and terminal reports (`needs-operator-review`,
`already-escalated`) spend no attempt, so persistent residue cannot starve a
retirement that can still progress; a pass examines at most ten containers.

Convergence rules (GH#41958), implemented in `retirement_containers.py`; nothing
here deletes recursively:

- **Empty container** (no `tree`, no other entry): the pass removes it with `rmdir`,
  which refuses a non-empty directory, and journals `retirement-staging-removed`
  (`reason: empty-container`, status `removed`). A journaled container must first
  have lost its Git administration (a live retirement still holds it) and match its
  recorded inode; an unjournaled one must be older than one hour, so a concurrent
  `mkdtemp` -> journal sequence is never raced. The retirement's own `_finish`
  applies the same removal when `container_cleanup_pending` was left behind.
- **Deletion-only tree**: a journaled retirement refused with `private-worktree-changed`
  or `interrupted-removal-content-changed` is finished with native
  `git worktree remove --force` (never a second force, so Git locks hold) and then
  `rmdir` when the tree's `.git` link, the administration backlink and the plan agree,
  every Git-visible change is a deletion (no untracked, modified or added path) and
  HEAD is contained in a remote-tracking ref. The result is `status: removed`,
  `reason: deletion-only-remote-contained`. Any other tree stays
  `needs-operator-review` with its recovery command.
- **Tree without Git administration** (`staging-tree-without-administration`): Git
  can describe nothing, so no automated evidence exists. It is escalated once with an
  inspection-only command and never removed.

Reclaim (`worktree-reclaim.py`) excludes these containers from its candidate universe;
they belong to this path. `aidevops cleanup` reports `stale-retire-containers` (count
older than 24 h of the total, and the oldest age).

Before re-entering a journaled retirement, the sweep observes the generation's
unfinished admitted runs (`reconcile_owner_runs`): a run whose recorded process
identity is gone becomes `ended`, while a live or unobservable owner is left
untouched. A killed owner's unfinished teardown therefore stops stranding the
container. When the journaled retirement is still refused by a guard
(`ValueError`, for example `retirement-owner-evidence-changed` or
`interrupted-removal-content-changed`), the pass journals
`retirement-staging-escalated` once and reports `status: needs-operator-review`,
`classification: terminal`, the concrete `reason` and a `recovery` command that
resumes the same journaled retirement (`reconcile` first for owner-evidence
refusals, then `retire-worktree` with the plan's own path, generation, repository,
base branch and archive root). Later passes keep retrying and report
`already-escalated`; transient I/O and database failures stay
`retained` and are never escalated (GH#41374). The recovery command runs every
dirty-content, identity and idle guard; it grants no removal authority.

Dispatch never reuses these containers. `worker-registry.py reuse-status` reports a
tree whose generation is not the open one bound to its path (a relocated private
container, or a closed or unregistered generation) as `reuse: excluded`, and the
dispatcher's reuse selection also skips any candidate under `.lifecycle-retire-*` or
`.legacy-retire-*` before classification. Neither refuses the launch, so the issue
gets a fresh branch from base while the container retires. Any other unavailable
evidence still refuses the launch, except for a candidate whose head the launcher
already retires from reuse (closed-PR rejected head or delivered merged-partial
head). The dispatcher also counts consecutive same-reason `worktree_precreation_failed`
outcomes per issue (`AIDEVOPS_DISPATCH_PRECREATE_STREAK_THRESHOLD`, default 3, within
six hours): at the threshold it logs one `WORKTREE_PRECREATION_REPEATED` line and
reports later attempts as `worktree_precreation_repeated`; a ready worktree clears
the streak.

Preview (no filesystem or registry writes):

```bash
python3 -E -s -B ~/.aidevops/agents/worker-lifecycle/worker-legacy-cleanup.py --state-dir ~/.aidevops/.agent-workspace/worker-lifecycle --repos-config ~/.config/aidevops/repos.json --output-root ~/.aidevops/recovery/archives
```

Add `--apply` to archive and remove the selected worktrees. `--min-age-seconds`,
`--limit` and `--budget-seconds` bound a manual invocation. The budget starts
before inventory and discovery, which consume it and can overrun it; items start
only before it expires, so once discovery ends a pass finishes within at most one
item's work. The outer watchdog is the hard termination bound. `budget_exhausted`
reports that the budget expired (GH#38158). Both cleanup passes
use the same read-only archive-path validation described in [CLEANUP.md](CLEANUP.md).
An owned archive root with mode 0755 is accepted without changing permissions;
individual archives remain private. Unsafe paths prevent source retirement.
Exception messages name the offending component; per-item JSON `reason` values
report `ValueError`. No existing permissions are automatically changed.
Preview does not create the root or change its permissions.

### Operator-confirmed legacy transition

Legacy worktrees may predate owner registration. For an operator-approved source,
repeat `--confirm-legacy-path /absolute/worktree/path` on the command above, then
add `--apply` to perform archive, verification and retirement. This selects **only**
the named paths, not all discovered worktrees. Preview remains read-only.

The operator decision authorizes the transition without requiring historical owner
records; it is not proof that an unregistered writer is absent. The operator must
stop independent unregistered writers before approving the source. Recorded native
owners must still be ended. Modern admissions, age, Git locks, directory identity,
archive verification and source-content comparisons remain enforced. No root or
process-CWD scan is introduced. Ignored files remain excluded.

The existing archive/retirement journal records `operator_confirmed: true` with the
exact source identity and fingerprint. No generation or owner is manufactured.
An interrupted operator transaction requires the same explicit path confirmation
to resume; Pulse cannot adopt its permission. Retries preserve replacements at the
original path. The new lifecycle and ordinary `worktree-helper.sh remove --force`
are unchanged. After backlog migration this option leaves with the temporary tool.

The JSON report distinguishes historical generation count, unique path count,
eligible candidates, attempted operations and actually retired worktrees. Its
`counts` field groups specific retention reasons. `incomplete` means another
bounded pass is needed, not that the remaining directories have been examined.
Discovery failures appear in `discovery_errors` and also set `incomplete`; other
sources are still inspected. Discovery and preview do not create registry rows.

## Interruptions and removal of the transition tool

Archive and retirement receipts live in the existing event journal. A retry uses
the recorded archive and private target, verifies them again and honors current
repository scope. A replacement at the old public path is never removed by a
completed operation. A failed archive or changed source is retained; if relocation
already happened, the private tree and its journal remain available for recovery.
Archives still require their common repository and retained base ref.

After the observation-era backlog and pending retirements have been resolved,
remove `worker-legacy-cleanup.py`, `worker_lifecycle/legacy_cleanup.py`,
`worker_lifecycle/legacy_inventory.py`, `worker_lifecycle/legacy_discovery.py`,
`worker_lifecycle/legacy_options.py`, `worker_lifecycle/legacy_takeover.py`,
their focused test, this document and the
temporary Pulse call. Restore the full Pulse budget to admission-based cleanup.
Retain completed archive receipts and historical registry events; do not rewrite
the evidence or delete archives as part of removing this code.
