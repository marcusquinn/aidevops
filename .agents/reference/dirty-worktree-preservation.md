<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2025-2026 Marcus Quinn -->

# Dirty Canonical Worktree Preservation

Use when a canonical checkout contains unexpected tracked, staged, untracked,
or local-commit state. Canonical checkouts are read-only service mirrors on any
branch name; implementation sessions belong in linked worktrees.

## Safety rule

Do not stash, reset, clean, or include unexpected files in another PR. Process
cwd does not make a canonical checkout session-owned. Preserve and verify every
byte before removing only the matching state.

## Preserve without mutation

```bash
.agents/scripts/dirty-worktree-backup-helper.sh backup \
  --repo /path/to/repo \
  --reason "unexpected canonical mirror state" \
  --issue <issue-if-known> \
  --task <task-id-if-known>
```

The backup command does not mutate the checkout. It records the original HEAD,
index tree, full worktree tree, status fingerprint, binary patches, copied
untracked files, and stable `refs/aidevops/dirty-worktree-backups/<id>` commits.
When an untracked `.gitignore` controls ignored descendants, those descendants
join the copied, mode- and type-sensitive payload inventory. Capture fails
closed before mutation if that inventory exceeds 10,000 paths or 1 GiB by
default; the `AIDEVOPS_DIRTY_BACKUP_MAX_UNTRACKED_FILES` and
`AIDEVOPS_DIRTY_BACKUP_MAX_UNTRACKED_BYTES` environment variables can lower or
raise those explicit bounds. It prints the backup ID and exact restore command.
Use `verify` and `matches` before any explicit `clean` operation.

An untracked nested Git repository stays **in place**, even with no first
commit. A v4 backup records its roots in `nested-roots.nul` and its files,
directories, modes, symlinks, ignored data and literal `.git` entries in a
private `nested.tar` under the same shared limits. Never share this archive:
it can contain secrets. A linked worktree's external Git store is not copied.
Ordinary backups remain v3. Clean, sync and rollback verify the protected
roots instead of deleting or extracting over them. Missing, replaced or
changed roots and overlapping tracked paths block the operation. For manual
recovery inspect the archive in isolation, not over a live checkout.
Local-only three-way replay refuses these backups before cleanup.

## Audited mirror synchronization

The scheduled `repo-sync-helper.sh check` remains **read-only by default**.
For a registered clean default-branch checkout, it reports
`CONVERGENCE_ELIGIBLE` only when the exact remote tip is already present in
the local object store and `HEAD` is its ancestor. It never fetches or merges
canonical refs: a missing remote object leaves ancestry unverified, not
implicitly eligible. Dirty (including untracked), diverged, detached and
non-default-branch checkouts are not convergence-eligible. The operator uses
the audited `sync-mirror` route below for a confirmed eligible mirror, rather
than bypassing its backup, identity and compare-and-swap guards with `git merge`.

An explicit request to synchronize the canonical mirror authorizes this route:

```bash
.agents/scripts/canonical-recovery-helper.sh sync-mirror \
  --repo /path/to/canonical-checkout \
  --issue 123 \
  --confirm SYNCHRONIZE_CANONICAL_MIRROR
```

The helper structurally refuses linked worktrees. It resolves the allowed branch
from registered repository config, committed `HEAD:.aidevops.json`, or
`origin/HEAD`; an untracked/modified project config and arbitrary `--branch`
cannot select the target. Under the canonical recovery lock it:

1. fetches and pins the exact allowed `origin/<branch>` tip;
2. creates and verifies a lossless backup before cleaning matching noise;
3. removes only structurally canonical ownership rows without signalling PIDs;
4. preserves divergent/local-only commits at an audited recovery ref;
5. compare-and-swaps the local ref and updates the worktree to the pinned tip;
6. verifies branch, HEAD, remote ref, worktree cleanliness, and the audit chain;
7. reinstates preserved untracked files on top of the new tip without
   overwriting anything.

`fast-forward-current` uses the same preservation and reinstatement for
untracked-only state; tracked or staged changes still block it. Reinstatement
never overwrites or writes through links: a path that now exists, or sits under
a new non-directory or symlinked directory, stays in the backup and is reported as an
`UNTRACKED_LEFT_IN_BACKUP=` line next to `UNTRACKED_RESTORED=<n>`. The backup is
acknowledged (so retention can prune it) only when every untracked path was
reinstated and it held no tracked edits, or on the routine-update route. Tracked
and staged edits remain only in the backup.

`RESTORE_COMMAND` is a full pre-operation rollback: it restores the captured
HEAD, index, worktree and untracked state, so it also undoes the
synchronization. Use it to roll back, not to recover a file. It accepts a
checkout whose only state is untracked files reinstated, byte-identical, from
the same backup, and refuses if any backed-up path now differs, including a
path the new tip ignores.

### Incoming project-config untracking (GH#35659)

When the pinned tip removes the index entry for `.aidevops.json` and adds an
explicit, non-negated root ignore rule for it (the supported migration), a
plain worktree update would silently delete the local file. Before any backup,
clean or ref change, `sync-mirror`, `fast-forward-current`, `restore-default`
and `fast-forward-local` copy the local file into a private directory under the
recovery root (`PROJECT_CONFIG_PRESERVED_DIR=`), record it in the audit entry,
and after the verified update reinstate its exact bytes, mode and mtime as
ignored local state (`PROJECT_CONFIG_REINSTATED=.aidevops.json`). Reinstatement
never overwrites or follows links; anything in the way leaves the copy in place
(`PROJECT_CONFIG_LEFT_IN_BACKUP=`). A symlinked, non-regular or foreign-owned
config is refused before anything changes. `fast-forward-local` also refuses a
locally edited config, which its three-way re-apply cannot keep. A deletion
without the ignore rule is intentional and is not reinstated; an already-absent
config stays absent. Explicit restores still use
`project-config-restore-helper.sh`.

A clean canonical checkout whose resolved default branch is still unborn is a
supported bootstrap input for `sync-mirror` and `fast-forward-current` (an
unborn branch is an ancestor of every tip, so full-loop's post-merge
fast-forward initializes it; GH#36289). The helper requires symbolic
`HEAD` to name that exact branch, an absent local ref, and a completely empty
index and worktree. It records `local_state=unborn`, creates the local ref with
zero-object compare-and-swap semantics, and materializes only the pinned remote
tree. Other recovery operations, detached or mismatched `HEAD`, dirty state,
branch occupancy, identity ambiguity, and ref drift remain blocked. A failure
after ref creation deletes that ref only when it still points to the pinned tip
and verifies the original clean unborn state before returning.

### Local-only repositories (no `origin`)

Repos registered with `"local_only": true` have no remote, so `sync-mirror`
cannot pin a tip. When the user has authorized making a reviewed linked-worktree
branch live, use the remote-less route:

```bash
.agents/scripts/canonical-recovery-helper.sh fast-forward-local \
  --repo /path/to/canonical-checkout --from-branch feature/branch \
  --task t123 --confirm FAST_FORWARD_LOCAL_CANONICAL
```

It refuses any repository that has a remote (use `sync-mirror`), any branch not
checked out in a linked worktree, and any branch that is not a pure fast-forward
of the canonical default branch. Under the recovery lock it verifies the audit
chain, records the authorization with `--task` in place of `--issue`, backs up
and verifies dirty state, cleans it, compare-and-swaps the local ref, updates the
worktree, then re-applies the preserved tracked edits with a three-way merge and
restores untracked files. On a merge conflict it leaves the default ref at the new
tip with a clean worktree, prints `CONFLICT_PATH=` lines, and keeps the edits in
the printed backup ID (`RESTORE_COMMAND` restores the pre-run state).

Clean records an in-progress transition before its first worktree mutation. Any
reset, removal, hook, final-status, or evidence-finalization failure immediately
restores and verifies the complete pre-clean snapshot. The manifest audits the
clean start, rollback, and completion. If interruption also prevents automatic
rollback, run the printed `recover-clean` command with its confirmation token;
it resumes rollback from the verified backup before another clean attempt.

If synchronization stops after a completed cleanup, the old ref remains
unchanged and the printed backup ID/restore command remains valid. Retry the
same command: stable operation IDs reuse matching evidence rather than
overwriting it. A failed compare-and-swap rolls the local ref back. Safe retry
means either verified automatic rollback or an explicit successful
`recover-clean`; never continue from partially cleaned state or bypass the
helper with direct `git pull`, reset, or clean.

## Audited deployment to a non-Git target

Repository editing and runtime deployment are separate boundaries. Keep edits in
a linked worktree, then use `deployment-copy-helper.sh` when reviewed content must
converge into a stable directory that is intentionally outside every Git
worktree. Never point the pre-edit tool at the runtime directory or weaken its
worktree requirement.

The destination must appear exactly in an owner-controlled, non-symlink allow
file with mode `0600` or stricter. For committed source subtrees, the helper
materializes the expected Git tree and refuses untracked, ignored, content or
executable-mode changes, Git metadata, symlinks, special entries, and special
permission bits. Generated artifacts require a separately reviewed tree digest:

```bash
deployment-copy-helper.sh manifest \
  --source /path/to/linked-worktree/build \
  --expected-sha <full-commit-sha> --machine

deployment-copy-helper.sh deploy \
  --source /path/to/linked-worktree/build \
  --destination /path/to/stable-runtime \
  --expected-sha <full-commit-sha> \
  --allow-file ~/.config/aidevops/deployment-copy-targets \
  --reviewed-tree-sha256 <manifest-digest> --dry-run
```

Remove `--dry-run` only after reviewing the add/change/delete set. The helper
stages on the destination filesystem, serializes by canonical destination,
records a private operation receipt, preserves the previous tree, activates by
rename, and verifies the complete path/type/mode/content manifest. Output names
the operation ID rather than private rollback paths. Recover interrupted work or
restore the prior destination with the same allow file:

```bash
deployment-copy-helper.sh recover \
  --operation-id <operation-id> --confirm RECOVER_DEPLOYMENT_COPY \
  --allow-file ~/.config/aidevops/deployment-copy-targets

deployment-copy-helper.sh rollback \
  --operation-id <operation-id> --confirm ROLLBACK_DEPLOYMENT_COPY \
  --allow-file ~/.config/aidevops/deployment-copy-targets
```

This does not make replacement of a non-empty directory continuously atomic:
there is a bounded rename interval between preserving the old directory and
activating the staged directory. The durable receipt and recovery command own
that interruption case.

## Converged stale rebase recovery

When a clean canonical checkout has completed an interactive rebase but stale
metadata still blocks `restore-default`, use the separately confirmed cleanup:

```bash
.agents/scripts/canonical-recovery-helper.sh clear-stale-rebase \
  --repo /path/to/canonical-checkout \
  --issue 123 \
  --confirm CLEAR_CONVERGED_STALE_REBASE
```

Under the canonical recovery lock, the helper fetches and pins the configured
default branch, verifies the audit chain, and requires `HEAD`, the local default
ref, and the pinned remote tip to be identical. It accepts only a completed,
clean, structurally valid `rebase-merge` state for that default branch. Active,
dirty, divergent, branch-mismatched, malformed, or changing state fails closed.

Before cleanup, the helper copies and fingerprints all rebase metadata under
`~/.aidevops/.agent-workspace/recovery/canonical/` and creates durable
`refs/aidevops/canonical-recovery/issue-<N>/stale-rebase/<sha>` refs for commit
IDs found in that metadata. It then proves cleanup did not change HEAD, local or
remote refs, the index tree, or worktree content. Run `restore-default` with its
own confirmation token after this command succeeds. Never use direct
`git rebase --quit`, reset, clean, or metadata deletion on a canonical checkout.

## Abandoned active rebase recovery

Use the distinct abandoned-state operation only when a clean canonical mirror
is detached at the pinned remote default tip but old interactive-rebase markers
still describe an incomplete stopped sequence:

```bash
.agents/scripts/canonical-recovery-helper.sh clear-abandoned-rebase \
  --repo /path/to/canonical-checkout \
  --issue 123 \
  --confirm CLEAR_ABANDONED_STALE_REBASE
```

This command does not relax `clear-stale-rebase`. It requires complete stopped
`rebase-merge` metadata for the configured default branch, a matching
`REBASE_HEAD` and `stopped-sha`, metadata whose newest marker is at least 24
hours old, HEAD at the exact pinned remote tip and beyond the stopped commit,
and a local default ref that remains an ancestor of that tip. Fresh, attached,
dirty, divergent, malformed, ambiguous, or changing state fails closed.

Before removal, the helper copies and fingerprints the complete metadata plus
`REBASE_HEAD`. It resolves full or abbreviated commit IDs from todo, done,
backup, stopped, and rewritten metadata and creates durable issue-scoped refs
for every reference. After a final HEAD/ref/index/worktree check, it
compare-deletes only the expected `REBASE_HEAD`, quarantines the metadata,
re-fingerprints the quarantined snapshot, and restores it if concurrent state
appears. After success, run the separately confirmed `restore-default`
operation to attach and fast-forward the configured default branch. Never
substitute `git rebase --quit` or manual `.git` deletion.

Restore preserved state only to a clean checkout on the recorded branch:

```bash
.agents/scripts/dirty-worktree-backup-helper.sh restore \
  --repo /path/to/repo \
  --backup <backup-id> \
  --confirm RESTORE_DIRTY_WORKTREE_BACKUP
```

## Worktree cleanup archives

Closed-issue worktree cleanup preserves a dirty linked worktree with the same
non-mutating `backup` command (operation ID `worktree-cleanup`) before native
`git worktree remove --force`; the backup ID is recorded as `dirty_backup=` in
the cleanup audit log. Cleanup refuses locked or unreadable worktrees before
archiving, and an unchanged worktree whose removal is refused reuses its
verified backup on later runs, so archives never accumulate (GH#34572). To
restore, re-create the worktree at its recorded path on the preserved branch,
then run `restore` with the logged backup ID.

Before GH#34572, cleanup wrote `aidevops worktree cleanup archive` entries to
`git stash` and could repeat them every run. Report, then drop, only exact
duplicates (same base, worktree, index, and untracked trees as a newer kept
archive); distinct archives and other stashes are never touched:

```bash
.agents/scripts/stash-audit-helper.sh dedupe-archives --repo /path/to/repo
.agents/scripts/stash-audit-helper.sh dedupe-archives --repo /path/to/repo --apply
```

## Backup retention

Backups live under:

```text
~/.aidevops/.agent-workspace/tmp/dirty-main-backups/
```

Open backups are never pruned automatically, including when a linked PR closes.
Only explicitly acknowledged or restored evidence becomes eligible for terminal
PR/age pruning. Use `.keep` inside a backup directory for indefinite retention.

Retention belongs to this helper alone. The tmp age sweep (`task-temp-helper.sh`
via `system-cleanup.sh`) excludes `dirty-main-backups/`, because a backup can
hold the only copy of ignored or untracked files (GH#40957).
`aidevops cleanup` reports the store as `dirty-backups`, with counts and sizes
per state. `aidevops cleanup dirty-backups [--apply]` runs `prune --dry-run` or
`prune --force`. The daily r922 storage routine (`cleanup all --apply`) runs
the same prune. So does an `aidevops update` mirror sync, after it acknowledges
its own sync backup.

`prune --force` also removes interrupted `.capture.*` / `.verify.*` scratch
directories older than the retention window. One backup that fails
verification does not stop the pass: prune prints the failing check, keeps
that backup, continues with the rest, and exits 1.

A repository moved to a new location with a symlink left at its recorded
`repo_path` stays usable: verification accepts a manifest path that resolves
to the same physical repository. The backup ref, commits and trees must still
match, so a different repository is refused with the reason on stderr.

Consecutive backups of one repository share unchanged payload files (GH#40967).
A capture hard-links an untracked or ignored file to the newest open or
acknowledged backup of that repository when the earlier copy has the same path,
bytes, size, mode and mtime on the same filesystem. Otherwise it copies, and a
failed link never fails the capture. Backup files are never modified after
capture, and restore always copies out, so live files never share an inode with
a backup. Deleting or pruning one backup only drops a link count, and the
others stay verifiable. `du` across the store counts each shared file once. The
per-state sizes from `aidevops cleanup` charge it to the oldest backup listed,
so pruning that backup can free less than its reported size.

Orphan refs (a `refs/aidevops/dirty-worktree-backups/*` ref whose backup
directory is gone) are invisible to `prune`/`delete`. Audit and remove them with:

```bash
dirty-worktree-backup-helper.sh orphans --repo PATH
dirty-worktree-backup-helper.sh delete-orphan --repo PATH --ref REF \
  --confirm DELETE_ORPHAN_DIRTY_BACKUP_REF
```

`delete-orphan` compare-and-deletes the ref. Confirmation may be omitted only
when the snapshot adds nothing but zero-byte untracked files. Refs with a live
backup directory are never listed or deleted.

Manual prune:

```bash
.agents/scripts/dirty-worktree-backup-helper.sh prune --dry-run
.agents/scripts/dirty-worktree-backup-helper.sh acknowledge \
  --backup <backup-id> --confirm ACKNOWLEDGE_DIRTY_WORKTREE_BACKUP
.agents/scripts/dirty-worktree-backup-helper.sh prune --force
```

Targeted removal of one acknowledged/restored backup (refuses `open` backups
and `.keep` markers; `--dry-run` prints `Would remove` without mutation):

```bash
.agents/scripts/dirty-worktree-backup-helper.sh delete --dry-run \
  --backup <backup-id> --confirm DELETE_DIRTY_WORKTREE_BACKUP
.agents/scripts/dirty-worktree-backup-helper.sh delete \
  --backup <backup-id> --confirm DELETE_DIRTY_WORKTREE_BACKUP
```

## Removing a dirty linked worktree

`worktree-helper.sh remove <path>` refuses a worktree with uncommitted changes
before any recovery archive or producer reservation is created, and names
`--force`. Use `remove <path> --force` to archive the changes and remove it.

If an earlier attempt was interrupted after the archive was reserved, and the
tree was then cleaned or edited, a retry reports
`producer:source-drift; existing archive retained`. The reservation pins the
recorded source state. Recover by restoring that state, then forcing removal:

```bash
git -C <worktree> apply <archive>/diff.patch   # plus any recorded untracked files
worktree-helper.sh remove <worktree> --force   # reuses the existing archive
```

The archive lives under the recovery root's `.producer-archives/`. Alternatively
review the archive and retire the reservation through the recovery lifecycle
helpers; never delete the archive by hand.

Compact retention (`worktree-archive-helper.sh prune`) expires a producer
archive only after its source and Git registration are gone: an empty delta
at the next apply pass, any other archive 30 days after capture
(`AIDEVOPS_WORKTREE_PRODUCER_ARCHIVE_TTL_DAYS`). It also retires the matching
`.producer-transactions/<id>/` journal. Create `<archive>/.keep` to retain one
indefinitely. Details: `scripts/worktree-archive-helper.md` "Retention".

## Stale Git locks and canonical gc

Crashed Git processes leave `*.lock` files in the shared Git directory; while a
reflog lock remains, automatic gc fails with `failed to run reflog`. The guard
blocks direct canonical `git gc`/`git maintenance`; use the audited path
(GH#39722), dry run first:

```bash
.agents/scripts/canonical-recovery-helper.sh repair-stale-locks --repo /path/to/canonical-checkout
.agents/scripts/canonical-recovery-helper.sh maintenance-gc --repo /path/to/canonical-checkout --apply
```

Scope is the common Git directory: `refs/**.lock`, `logs/refs/**.lock`,
`packed-refs.lock`, the canonical `index.lock`, a `gc.pid` naming a dead local
PID, and `objects/pack` `tmp_*`/`.tmp-*` files. A candidate must be a regular
file owned by the current user whose real parent stays inside the common
directory, older than `--min-age-minutes` (default 60; pack temporaries use
`--tmp-min-age-days`, default 2), with no `lsof`/`fuser` holder and no live Git
process for this repository that started before the file was written. A failed
process listing or holder check keeps the file. `--apply` re-checks every gate
under the canonical recovery lock, re-stats the file just before removal, and
records one audit entry per file (relative path, size, mtime, hashed repository
ID).
`maintenance-gc --apply` then runs foreground `git gc --auto`. The r922
`gitlocks` store runs `repair-stale-locks` for every registered canonical repo.

`maintenance-gc` also reports `PACK_COUNT`/`PACK_SIZE_KIB` (with a hint when the
count exceeds `gc.autoPackLimit`, so a multi-hour repack is not mistaken for a
hang) and handles `gc.log` (GH#40596). A daemonized gc writes its stderr there,
and Git skips every automatic gc until the file is older than `gc.logExpiry`
(default 1 day). When every line is `warning: reflog of '<ref>' references
pruned commits`, the helper probes the live state with `git rev-list --no-walk
--reflog`. `--apply`, only while no live gc holds `gc.pid`, drops just the
entries that name missing objects
(`git reflog expire --stale-fix --expire=never --expire-unreachable=never <refs>`),
re-probes, and removes `gc.log`, auditing both steps. A clean probe means the log
recorded a transient state, and only the file is removed. Empty or unknown
content, an unsupported ref name or a failed probe keeps the file. Read-only
`git reflog [show|list|exists]` queries are allowed in canonical checkouts;
`expire` and `delete` stay blocked.

`maintenance-incremental --repo PATH [--apply]` (GH#41734) carries out the
`INCREMENTAL_MAINTENANCE=recommended` hint that the canonical guard otherwise
blocks. It refuses while any gc/repack/pack-objects process is live, then writes
a scoped include file (`gc.auto=0`, `maintenance.auto=false`,
`maintenance.strategy=incremental`) wired into `~/.gitconfig` by `includeIf
gitdir:<canonical>/` (so linked worktrees inherit it), runs
`git maintenance run --task=loose-objects --task=incremental-repack` and
`git commit-graph write --reachable --split=replace`, registers the canonical
path (never a worktree) and installs the timers. It verifies with a bounded
`rev-list --objects --filter=blob:none --missing=error HEAD`, not `git fsck`,
which reports false positives on a live canonical. The guard names this command
instead of `maintenance-gc` for partial clones and repos above `gc.autoPackLimit`.

## Rebuilding a canonical checkout with missing `.git` metadata (GH#43285)

When a registered canonical directory exists on disk without `.git` metadata
(for example after an interrupted move or accidental `.git` removal), Pulse's
canonical diagnostic classifies it as `missing-git` and files a local advisory
(`canonical-recovery-<basename>.advisory`) instead of silently skipping it.
Use the audited `reclone` route to rebuild the canonical checkout in place:

```bash
.agents/scripts/canonical-recovery-helper.sh reclone \
  --repo /path/to/canonical-checkout \
  --slug owner/repo \
  --issue 123 \
  --confirm RECLONE_CANONICAL
```

The helper verifies that `--repo` is a non-symlink directory registered in
`repos.json` with a matching `--slug` (refusing unregistered paths, slug
mismatches, local-only repos, or any directory where `.git` already exists).
Under the canonical recovery lock and tamper-evident audit chain it:

1. clones the pinned GitHub remote (`--no-checkout`) into a same-filesystem
   staging directory before modifying `--repo`;
2. moves gitignored entries (such as `node_modules/` or `.env`) into temporary
   same-filesystem parking and moves any non-ignored leftover files into a
   durable recovery backup (`RECLONE_BACKUP_DIR=`);
3. installs the cloned `.git` metadata, checks out the remote default branch at
   the pinned tip, and runs `git worktree prune`;
4. restores parked gitignored entries back into `--repo` without overwriting
   tracked paths (any colliding entry stays in the backup and is reported via
   `IGNORED_LEFT_IN_BACKUP=`);
5. scans worktree roots read-only and prints `ORPHANED_LINKED_WORKTREE=` for
   any linked worktrees whose `.git` file still references the lost `.git`
   directory so you can inspect or remove them explicitly.
