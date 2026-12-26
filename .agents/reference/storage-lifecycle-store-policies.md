---
description: npm cache, runtime bundle, backup, and log storage lifecycle policies
---

<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2025-2026 Marcus Quinn -->

# Storage Lifecycle Store Policies

## npm Cache Monitoring

`aidevops status` gives the npm cache a bounded ten-second size probe and warns
when an exact measurement exceeds 10 GiB. Set
`AIDEVOPS_NPM_CACHE_WARN_BYTES` to tune that advisory threshold. A timeout stays
visible and never becomes cleanup authority; run `npm-cache-helper.sh status`
for an explicit longer scan after npm-heavy work.

The helper keeps npm in control of every mutation. `verify` runs `npm cache
verify`, which checks integrity and garbage-collects unneeded data. `clean` is a
dry run unless both `--apply` and `--confirm clean-npm-cache` are present; the
confirmed path invokes `npm cache clean --force` rather than deleting files
directly. Neither shared inventory nor scheduled maintenance cleans external
package-manager data automatically.

The advisory escalates from `warning` to `critical` when the cache exceeds the
threshold and the volume holding it has less than 5% free
(`AIDEVOPS_NPM_CACHE_LOW_DISK_PERCENT`). `json` reports `disk_free_percent`.
Escalation changes only the message; mutation stays on the confirmed path.

## Docker Images and Build Cache

`aidevops cleanup` reports a `docker` row with a bounded read-only
`docker system df` summary (a timeout or unreachable daemon is shown, never
hidden). `aidevops cleanup docker` previews and `--apply` runs
`docker-resource-helper.sh`:

- `reap --images-only` removes only images labelled `sh.aidevops.owner=1` whose issue or PR
  is closed and worktree is gone, or whose `sh.aidevops.ttl-hours` has expired,
  and which no container (even stopped) uses. Unlabelled images, volumes and
  containers are never removed.
- `prune-cache` runs `docker builder prune --force --filter until=<window>`
  (default 168h, `AIDEVOPS_DOCKER_BUILD_CACHE_HOURS`). Build cache carries no
  labels, so Docker's own age filter is the only gate; dry run only reports.

Producers must label images they build with `docker-resource-helper.sh labels`
output; an unlabelled worker image is invisible to retention. Read the lines
into an array so labels containing spaces survive:

```bash
labels=()
while IFS= read -r line; do labels+=("$line"); done < <(docker-resource-helper.sh labels --ref GH#N)
docker build "${labels[@]}" -t "name:tag" .
```

Status: no framework script builds worker images yet (the only `docker build`
calls are user deployments in `coolify-cli-helper.sh`), so retention applies
once worker build paths adopt the labels; until then it covers only images that
sessions label themselves.

## Runtime Bundle Retention Overrides

The 30-day, 30-bundle, and 8 GiB runtime-bundle limits are project defaults, not
universal recommendations. Operators can set integer environment overrides for
the update or setup process without changing framework policy:

```bash
AIDEVOPS_RUNTIME_BUNDLE_RETENTION_SECONDS=604800 \
AIDEVOPS_RUNTIME_BUNDLE_MAX_COUNT=5 \
AIDEVOPS_RUNTIME_BUNDLE_MAX_BYTES=1073741824 \
aidevops update
```

Invalid values fall back to the project defaults. These remain soft candidate
limits: the active bundle, previous rollback bundle, Pulse-pinned bundle, and
every live-leased bundle remain protected even when an override is lower than
the protected bundle count or bytes.

On macOS, persist these values for scheduled updates under the
`com.aidevops.aidevops-auto-update` label in
`~/.config/aidevops/plist-env-overrides.json`; the generated auto-update
LaunchAgent injects them into its environment. See
`reference/plist-env-overrides.md` for the file format and setup steps.

## Runtime Bundle Dependency Decision

Runtime activation continues to verify the OpenCode host's existing dependency
tree first and installs declared dependencies inside a staged bundle only when
that verification fails. A new lock-keyed shared dependency store is deferred:
it would introduce shared mutable ownership, concurrent-install locking, cache
integrity, and offline rollback dependencies into otherwise immutable bundles.
The measured duplication is instead bounded by pruning unreferenced bundles.
This preserves atomic activation and makes each retained rollback bundle
self-verifying without making npm's global cache framework-owned.

## Explicit Runtime Bundle Rollback

Normal setup remains monotonic: it rejects an older framework version or a
strict ancestor of the active source commit. Operators can inspect eligible
retained bundles and perform the separate audited transition with:

```bash
aidevops runtime-bundle list
aidevops runtime-bundle rollback --bundle-id <id> --reason "<operator reason>"
```

The command accepts a bundle ID from the managed inventory, never a path. It
requires matching validated manifests, a manifest-bound bundle ID, the retained
source commit, matching version and runtime sentinel hashes, and CLI/plugin
integrity before taking the same mutation lock as setup. The active link,
previous-runtime link, and deployed-SHA stamp are then changed atomically per
file and verified as one transaction. Any post-switch failure restores the
captured active root, previous link, and stamp.

The former active bundle becomes the new rollback point. Existing process
leases and the bounded Pulse runtime pin continue naming their immutable roots;
rollback neither deletes nor rewrites them. Every allowed or blocked attempt is
recorded in the hash-chained runtime-bundle rollback audit log with the operator
reason, outcome, mode, and source/target bundle IDs, versions, and Git SHAs.
Retention can remove an unreferenced bundle before an operator selects it, so
`runtime-bundle list` is the authoritative eligibility inventory at execution
time. A later successful setup or update may move the global link forward again.

## Explicit Runtime Bundle Prune

Retention normally runs only inside a successful activation. To apply it on
demand, without a deploy or unrelated update work:

```bash
aidevops runtime-bundle prune --max-count 5 --dry-run
aidevops runtime-bundle prune --max-count 5
```

Options: `--max-count N`, `--max-bytes N`, `--retention-days N`, `--dry-run`;
unset limits use the `AIDEVOPS_RUNTIME_BUNDLE_*` values above. The command runs
the same prune as activation under the runtime transition lock, so the active,
previous, Pulse-pinned, and live-leased bundles are kept. It prints each removed
(or, with `--dry-run`, would-be removed) bundle with its size.

It also removes abandoned `.staging.<bundle-id>.XXXXXX` directories left by an
interrupted stage: older than 24 hours
(`AIDEVOPS_RUNTIME_BUNDLE_STAGING_MAX_AGE_SECONDS`) and whose creator PID, the
last `-` field of the bundle ID, is not live. Activation applies the same
cleanup.

## Coordinated Backup and Log Policies

Setup, headless-runtime failure evidence, and Pulse remain separate storage
producers. Coordination means they publish compatible inventory records; it does
not grant a generic helper authority to delete across `~/.aidevops`.

- Setup accepts only timestamp-named snapshot directories that it created. It
  measures all candidates, protects the newest rollback snapshot, computes an
  oldest-first dry run, validates a producer-specific confirmation token, and
  stages exact paths in `.retention-trash` before removal. A symlink, unexpected
  name, sizing failure, or metadata failure preserves every snapshot.
- Headless runtime applies the same plan/confirm/stage sequence only to older
  excerpts for the same sanitized session key. The newest excerpt is unresolved
  recovery evidence and remains protected regardless of age or size. Ambiguous
  names and symlinks are unknown rather than cleanup candidates.
- Pulse retains its descriptor-preserving gzip-and-truncate implementation.
  Active files are never unlinked, so concurrent writers retain valid file
  descriptors, and its existing combined cold-archive byte cap remains the only
  cleanup authority for Pulse logs.

An interrupted staged cleanup leaves either the original or an attributable
producer-local trash copy. Inventory includes trash bytes as protected until a
producer can complete or an operator can diagnose the interrupted action.

## OpenCode archive segments (GH#40419)

With `OPENCODE_ARCHIVE_SEGMENTED=1`, `opencode-db-archive.sh` writes new archive
batches to `opencode-archive-YYYY-MM.db` for the current month. Run
`opencode-db-archive.sh seal` (grace: `OPENCODE_ARCHIVE_SEAL_GRACE_DAYS`, default 7)
to checkpoint, VACUUM, `quick_check`, record `{segment, sessions, bytes, sha256,
sealed_at}` in `opencode-archive-manifest.tsv`, then `chmod 0444` completed months.
Sealed segments are never written: restore copies from them without deleting, and
the archiver refuses to write to one. The legacy `opencode-archive.db` stays one
unsealed segment until migrated.

`opencode-db-archive.sh migrate-segments [--apply]` splits a legacy archive into
monthly segments by UTC `time_updated` (dry run by default). It refuses when a
target segment exists or a populated table has no session linkage, verifies
`quick_check` and per-table row counts, then moves the original (and WAL/SHM) to
`OPENCODE_ARCHIVE_TRASH_DIR` (default `~/.Trash`), never `rm`. Run `seal` after.

`opencode-archive-index.db` (`session_id -> segment, restored_at`) is the only
archive-side file that changes after sealing. Segmented archive passes record
their sessions in it; restore sets `restored_at` there, never in a sealed
segment; re-archiving replaces the row so the newest copy wins.

## macOS local snapshots and purgeable space (GH#41319)

Deleting files frees little `df` space while Time Machine local snapshots still
hold the blocks. Finder's "available" figure includes purgeable space (snapshots
and purgeable caches) that macOS reclaims on demand, so it can far exceed `df`.
`aidevops cleanup report` prints a read-only `snapshots` row: snapshot count, `df`
available beside important-usage available (the gap is purgeable), and the manual
command. It reads `unknown` off macOS or when `tmutil` is missing or slow.

aidevops never thins snapshots, and `cleanup all --apply` never touches them. To
reclaim, run it yourself (it can take over 10 minutes on a large volume, so run it
in the background):

```bash
tmutil thinlocalsnapshots / <bytes> 4
```

`com.apple.os.update-*` is not proof of a pending update: the active boot snapshot
of `/` may use that prefix and is not reclaimable. Only update-preparation snapshots
clear when the update installs; Time Machine snapshots (`com.apple.TimeMachine.*`)
are the reclaimable ones.

A thin that times out may still have reclaimed space. Before you consider a retry,
run `aidevops cleanup diagnose` to recheck current free space and snapshot counts.
A directory backup exclusion does not stop volume snapshots from holding blocks.
For other platforms (Btrfs, ZFS, LVM, WSL VHDX, VSS), protected-store handling
and growth sampling, see the rapid disk-loss runbook in
[storage-lifecycle.md](storage-lifecycle.md#rapid-disk-loss-runbook-gh43103).

## Rapid disk-loss warning and duplicate-install triage (GH#43104)

`aidevops cleanup report` ends with a read-only "Growth and duplication
diagnostics" block (`storage-growth-diagnostics.py report`; direct Python
invocation also works on Windows). The scheduled worktree cleanup records one
aggregate free-space sample per pass (timestamp and free bytes keyed by an opaque
volume id, max 96 samples / 48 h, under the cleanup log directory) and logs one
advisory warning per 6 h when free space on the worktree volume fell across at
least two intervals of 10+ minutes, by at least 2 GiB and 0.5 GiB/h
(`AIDEVOPS_GROWTH_MIN_DROP_BYTES`, `AIDEVOPS_GROWTH_MIN_RATE_BYTES_H`). A single
dip, a recovery, stale samples or a changed volume never warn; report mode never
writes history. Without a scheduler the trend is shown as unknown.

Triage: (1) compare retired (`.reclaim-trash`) vs active tree counts and the last
completed pass in the log; a busy lock is not an empty backlog. (2) Several
distinct or worker-temporary pnpm stores plus single-reference files suggest
duplicate installs; this is a risk signal, not proof, and logical sizes are never
reclaimable bytes. (3) If free space stays low after deletion, suspect retained
blocks: macOS local APFS snapshots and purgeable space, Btrfs/ZFS/LVM snapshots
or deleted-but-open files on Linux, the WSL host virtual disk (guest free space
is separate), and VSS or ReFS block sharing on Windows. Snapshot-only entries are
reported separately and never added to live or purgeable totals; probes that are
missing return unknown. Nothing here thins snapshots, evicts caches or changes
backup exclusions.

## Protected stores during disk pressure (GH#43103)

Disk pressure never makes protected data reclaimable. `aidevops cleanup diagnose`
reports these stores with their protection reason and recommends only the
owning store's existing preview:

- linked worktrees (active work): `aidevops cleanup worktrees`;
- orphan quarantine and dirty-worktree backups (recovery data):
  `aidevops cleanup trash` and `aidevops cleanup dirty-backups`;
- retirement containers within their grace period: converged by the scheduled
  worktree cleanup;
- OpenCode and other history databases: `aidevops cleanup opencode`; never
  delete a database or its `-wal` file by hand;
- agent work packs under `~/.aidevops/.agent-workspace/work`: reported
  read-only; never auto-deleted by framework cleanup;
- recovery copies under `~/.aidevops/recovery`: inspect read-only.

Allocation inside a store is not proof of exclusive ownership: clones, hard links,
compression and snapshots can share blocks. Do not sum overlapping stores.

## Agent Workspace Pack Hygiene (GH#43754)

Long-running agent packs under `~/.aidevops/.agent-workspace/work/<pack>/` can
accumulate hundreds of gigabytes of renders, builds, datasets, or intermediate
artifacts if left unmanaged. `aidevops cleanup report` shows a bounded,
read-only `work` row (top packs by allocated size, an advisory warning above
`AIDEVOPS_WORK_WARN_GIB`, default `50`, and same-volume `_Archive` detection),
and `aidevops cleanup diagnose` includes `aidevops-work` and `opencode-v2-data`
so workspace or V2 session growth is never hidden in unexplained residual loss.
Framework cleanup never deletes pack working data automatically.

Agent packs and domain workflows producing large local artifacts should enforce
five hygiene invariants:

1. **Forward-only draft deletion:** When an iterative workflow moves strictly
   forward toward an approved target (models, media outputs, generated assets,
   draft builds), superseded unissued trials and intermediate versions become
   redundant once a newer version is approved — delete them outright rather than
   accumulating local recovery copies on the OS volume. Protect only vendor
   originals, issued/submitted records, and live external shares.
2. **Never archive onto the same volume:** Packing or moving superseded work
   into a local `_Archive/` folder on the same filesystem (`st_dev`) frees zero
   bytes, syncs wastefully if inside a cloud-synced tree, and under
   copy-on-write snapshot filesystems temporarily doubles physical disk usage
   until local snapshots thin. Cold archives must target a separate physical or
   external volume (`st_dev` check before offload) with readback verification.
3. **Zero duplication of large binary assets:** Never copy large binary project,
   model, or dataset files into per-shard, per-job, or per-attempt directories.
   Keep one canonical file per active stage or option and reference it by path
   plus SHA-256 (or link when read-only).
4. **Bounded streaming scratch for loose sequences:** Never accumulate unbounded
   loose frame, chunk, or artifact sequences on the OS volume. Encode or pack
   per bounded batch, verify output integrity (frame/record count and digest),
   and unlink transient scratch immediately. Keep metadata and compute ledgers
   strictly lightweight.
5. **Centralised hygiene helpers over ad-hoc scripts:** Put workspace audit,
   pruning, and verified external-offload logic in one shared pack or framework
   helper instead of generating one-off per-project cleanup scripts.

When high-churn local databases (such as legacy runtime session stores) are
intentionally retained on the OS volume, exclude them from backup transfer
schedules (for example, `tmutil addexclusion` on macOS) to avoid backup churn,
while remembering that directory exclusions do not prevent OS volume snapshots.
