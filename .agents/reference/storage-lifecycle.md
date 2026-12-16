---
description: Ownership, safety classes, lifecycle contracts, and convergence rules for aidevops-managed storage
---

<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2025-2026 Marcus Quinn -->

# Storage Lifecycle Architecture

This document defines the framework boundary for diagnosing and bounding data
created during aidevops operation. It is an architecture contract, not authority
to delete data. Store-specific helpers remain responsible for proving that an
artifact is reclaimable before any mutation.

## Design Goals

- Make framework-owned growth measurable and convergent under normal use.
- Preserve active sessions, runtime leases, rollback state, worker recovery,
  and required audit evidence regardless of configured soft limits.
- Distinguish protected, recoverable, cache, and disposable bytes in one
  read-only operator view before adding aggregate cleanup.
- Keep third-party stores visible when useful without claiming ownership or
  deleting data that aidevops cannot classify safely.
- Give leak fixes a conservative, attributable migration path for leftovers.

## Ownership Classes

| Class | Meaning | Allowed framework action |
|---|---|---|
| `framework` | Created and exclusively managed by aidevops | Report, archive, and prune under the store contract |
| `joint` | Aidevops writes or coordinates data owned by a host runtime | Report known components; mutate only through a runtime-aware contract |
| `external` | Package-manager, browser, OS, or user-owned data | Report as context only; never include in automatic reclamation |
| `unknown` | Attribution cannot be proved | Report separately and fail closed |

Path location alone never establishes ownership. For example, an npm cache may
grow because bundle installation used it, but it remains external unless the
package manager provides a scoped and safe cleanup contract.

## Safety Classes

Every reported artifact must have one safety class. When evidence overlaps, the
most protective class wins.

| Class | Examples | Default lifecycle |
|---|---|---|
| `active` | Current bundle, active OpenCode DB/WAL, live session files | Never reclaim |
| `leased` | Runtime bundle with a live process lease | Never reclaim while the lease is valid |
| `rollback` | Previous runtime bundle, most recent deploy snapshot | Retain until a newer rollback point is verified |
| `recovery` | Worker recovery DB, dirty-worktree backup, pending replay data | Retain until terminal state and recovery verification |
| `audit` | Required lifecycle/error evidence and signed operation records | Retain or compact only under an explicit audit contract |
| `archive` | Deliberately retained historical data | Apply documented age/count/byte policy; deletion remains explicit |
| `cache` | Reproducible dependencies, indexes, derived reports | Reclaim after proving no active reference |
| `scratch` | Attributable temporary files with no live owner | Reclaim after owner-death and age checks |
| `unknown` | Unclassified files or ambiguous references | Never reclaim automatically |

Age, count, or byte thresholds are soft limits: they select candidates only.
Reference, lease, recovery, and audit checks remain hard vetoes.

## Task scratch directories

Project tooling and large verification harnesses must create task bases with
`bash task-temp-helper.sh create TASK --max-age 24h --owner-pid "$OWNER_PID"`.
Use the long-lived task/session PID, not a short-lived command-substitution shell.
The helper prints a private 0700 directory under
`${AIDEVOPS_TEMP_DIR:-$HOME/.aidevops/.agent-workspace/tmp}` and records the owner
PID, process generation, task/session, creation time and expiry. This is ordinary
scratch, not a replacement for `sensitive-temp-helper.sh`'s private hierarchy.
Keep durable small receipts (for example `report.json`) outside the disposable
task base; do not retain source exports, dependency trees or builds there.

`system-cleanup.sh` defaults to dry-run; `--force` reclaims ownerless task bases
on its next pass, without waiting seven days. Live ownership is a hard veto,
including after the soft max-age deadline and under pressure. Unknown process
identity or malformed task manifests fail closed. Unmanaged entries retain the
seven-day inactivity policy; old legacy locks/leases no longer protect forever,
while recognised live owner manifests still veto cleanup. Checkpoints, locks,
pulse and repository-campaigns remain excluded.

Below 10% free space (override `AIDEVOPS_TMP_MIN_FREE_PERCENT`) or
`AIDEVOPS_TMP_MIN_FREE_GB` free GiB (default 0), eligible entries are processed
largest first. Linux deletes them to actually free space under pressure. Above
the thresholds, Linux also deletes eligible entries when their `st_dev` matches
the user Trash location (`$XDG_DATA_HOME/Trash`, default `~/.local/share/Trash`).
For a not-yet-created Trash, compare its nearest existing ancestor. A move to
same-filesystem Trash would free no space, so no Trash backend is needed in this
case. Cross-filesystem entries and macOS retain Trash; unknown device evidence
does not authorise same-filesystem deletion. Neither threshold nor device match
authorises deleting live or unidentified managed data.

`worktree-artefact-reclaim.sh` uses the same Linux same-device decision for
already-verified ignored output in idle linked worktrees, preserving all owner,
cwd, Git, nested-repository and mount vetoes. Other devices/platforms retain the
native cleaner/Trash path. Neither helper empties existing user Trash or claims
to recover space from earlier Trash copies.
The scheduled pulse and `aidevops cleanup tmp --apply` share this policy and emit
one summary line, with per-entry details in `system-cleanup.log`.

## Initial Store Inventory

| Store | Owner | Primary classes | Existing authority | Required next contract |
|---|---|---|---|---|
| `~/.aidevops/runtime-bundles` | framework | active, leased, rollback, cache | Deployment protects current, previous, and live-leased bundles; unreferenced bundles converge under 30-day, 30-bundle, and 8 GiB soft limits | Keep the limits operator-configurable and preserve fail-closed reporting when references or sizing are unavailable |
| `~/.aidevops/.agent-workspace/observability` | framework | audit, archive, cache | Part streams and tool metadata are bounded at ingestion; runtime events use a 30-day active candidate window, verified immutable archive partitions, compacted low-value summaries, pinned recovery state, and append-only manifests | Measure defaults across routine/high-activity installations before changing the active window or adding any archive deletion policy |
| `~/.aidevops/agents-backups` | framework | rollback, archive | Setup computes a dry-run plan under 10-snapshot, 180-day, and 4 GiB soft limits; the newest snapshot is always protected | Tune defaults from broader measurements without weakening rollback or attribution checks |
| `~/.aidevops/logs/worker-failure-excerpts` | framework | recovery, archive | Excerpts are capped at 64 KiB; each session retains its newest evidence while older duplicates converge under 3-excerpt, 30-day, and 192 KiB soft limits | Add terminal issue/PR awareness before reclaiming the newest evidence for any session |
| `~/.aidevops/.agent-workspace/tmp/dirty-main-backups` | framework | recovery, archive | `dirty-worktree-backup-helper.sh prune` removes only acknowledged/restored backups past 30 days or with a terminal PR; open backups and `.keep` markers stay; the tmp age sweep excludes the store; `aidevops cleanup dirty-backups` reports and runs prune (`reference/dirty-worktree-preservation.md` "Backup retention") | Payload deduplication for repeated identical untracked captures remains a separate optimisation |
| `~/.aidevops/recovery/worktrees` (Linux and non-macOS) | framework | recovery, unknown | Archive-first removal copies worktree and Git administrative state into an attributable bucket; exact terminal evidence supports manual plans and bounded producer-owned automatic maintenance | Preserve exact-evidence deletion, bounded scans, resumable receipts, and fail-closed handling for every protected or unknown bucket |
| Pulse active logs and `~/.aidevops/logs/pulse-archive` | framework | active, archive | Pulse preserves active descriptors while gzip-rotating 50 MiB hot/wrapper logs and 1 MiB timing logs; cold archives converge under 1 GiB | Keep rotation producer-owned and never replace it with generic unlink-by-age cleanup |
| OpenCode data under its application-data root | joint | active, recovery, archive, unknown | OpenCode owns session and DB formats; aidevops archive/maintenance helpers coordinate selected operations | Separate logical retention from WAL/fragmentation maintenance; report only classifications proven through OpenCode-aware queries |
| Linux `opencode-interactive/project-*/Trash` | joint | recovery, unknown | An isolated `XDG_DATA_HOME` redirects Trash away from the desktop; cleanup report and storage inventory account for it separately from OpenCode data | Report bytes, entries and oldest valid deletion date; never delete from routine cleanup because Trash may hold a user's only recoverable copy |
| npm and other package-manager caches | external | cache | Package manager owns lifecycle; npm cache status has a configurable 10 GiB advisory threshold; Go build and uv caches appear in storage inventory, and a below-minimum worktree capacity refusal names caches of 1 GiB or more with each tool's own clean command (GH#41417) | Context-only reporting; offer tool-owned verification or explicitly confirmed cleaning, never aidevops aggregate deletion |
| Docker images and BuildKit cache | joint | cache, scratch | Builds labelled `sh.aidevops.owner=1` (`docker-resource-helper.sh labels`) are aidevops-owned; unlabelled worker builds are not yet covered; Docker owns unlabelled images, volumes and the engine disk | `aidevops cleanup docker`: remove labelled images whose issue is closed or past TTL, prune cache unused 168h+; never unlabelled images or volumes |
| OS temporary and Trash locations | external or joint | scratch, unknown | Eligible aidevops scratch and ignored worktree output bypass same-device Trash on Linux; existing Trash remains OS/user-owned | Reclaim only aidevops-attributable artifacts through an owner-aware migration; never broad-clean a directory |

The inventory is intentionally conservative. A child implementation may split a
row when one path contains artifacts with different owners or safety classes.

## Detailed Store Contracts

Load the focused references before changing the corresponding producer or
operator workflow:

- `reference/storage-lifecycle-worktree-recovery.md` — recovery archive
  evidence, bounded planning, confirmation-bound apply, automatic maintenance,
  and cache-pruning contracts.
- `reference/storage-lifecycle-store-policies.md` — npm cache monitoring,
  runtime-bundle retention and rollback, and coordinated backup/log policies.

These references extend this architecture contract. They do not grant generic
cleanup authority or weaken the ownership and safety classes above.

## Store Lifecycle Contract

Each framework-owned store must eventually publish the following information to
a shared read-only reporting surface:

1. Stable store and producer identifiers.
2. Root path or runtime-aware query used for inventory.
3. Ownership class and rationale.
4. Artifact safety class and the evidence that established it.
5. Total, protected, reclaimable, and unknown byte counts.
6. Existing age/count/byte limits and the next evaluation time, where relevant.
7. Protection reasons such as current target, previous target, live lease,
   active session, pending replay, or audit requirement.
8. Dry-run candidate details and a store-specific cleanup command, if one exists.
9. Migration marker or version when a fixed leak leaves attributable leftovers.

Inventory failures must leave artifacts `unknown`; they must not turn an
unreadable or unavailable reference into a reclaimable candidate.

## Convergence Contract

A store is bounded when a synthetic steady workload reaches a stable envelope
after its retention window while protected references remain unchanged.
Convergence tests must specify workload, elapsed policy time, protected set,
candidate set, and measured bytes. A passing test demonstrates all of these:

- unreferenced framework-owned artifacts eventually fall within the selected
  age/count/byte policy;
- exceeding a soft limit does not remove active, leased, rollback, recovery, or
  required audit artifacts;
- a failed ownership/reference query produces unknown bytes and no deletion;
- repeated dry runs are idempotent and explain the same candidate decisions;
- cleanup interruption is recoverable or leaves the original artifact intact;
- Linux and macOS fixtures make the same policy decision without relying on
  GNU-only filesystem output.

Defaults should be selected from measurements across both routine and
high-activity installations. Until that evidence exists, implementations may
add reporting and opt-in limits but must not infer aggressive defaults from one
installation.

## Operator Surface

The first cross-store feature is a read-only report, integrated into an existing
status or maintenance path unless implementation evidence justifies a new
command. It should show:

- store, producer, owner, safety class, and policy;
- total, protected, reclaimable, and unknown bytes;
- the exact reason protected data is not reclaimable;
- whether sizing is exact, sampled, estimated, or unavailable;
- a non-destructive next action owned by the responsible subsystem.

Aggregate cleanup is explicitly deferred. A future coordinator may invoke
store-specific dry-run/apply contracts, but it must not implement a generic
filesystem age or size deletion loop.

## Rapid disk-loss runbook (GH#43103)

Use this when free space drops fast and the cause is not obvious. The goal is
evidence first: what is growing on this volume, how fast, and which safe
preview to run next. Do not assume the largest file or directory is the cause.

```bash
aidevops cleanup diagnose                 # one sample: sizes, unknowns; rates unknown
aidevops cleanup diagnose --interval 30   # two in-memory samples: signed rates
aidevops cleanup diagnose --interval 30 --json --path DIR   # add a suspect root
```

`diagnose` is read-only and on demand. It is not part of `cleanup all`, store
cleaners, the apply lock or the r922 routine, and it refuses `--apply`. It
keeps no baseline or state file. Limits: interval up to 60s, each probe
`--probe-timeout` (default 10s), total `--max-runtime` (default 90s),
`--max-entries` per store per sample. Scans never follow symlinks, never cross
mounts and never overlap. Each root is measured once, and nested store roots
are skipped by their parents. Output redacts the home path and user name. It
never reads process names or arguments, and it opens no database (`*.db` and
`-wal` sizes come from `stat`).

How to read it:

1. **Growth ranking** orders stores by signed allocated bytes per second,
   measured between two comparable scans. A small file that keeps growing
   outranks a huge file that does not change. A partial, absent or
   remounted store has no delta (`incomparable-*`). It is never counted as
   zero growth.
2. **Current size** is listed separately and is not a growth signal. Compare
   allocated and apparent bytes: `sparse-or-compressed` means the apparent size
   overstates pressure. A sparse VM or container image can be terabytes
   apparent but use only a few GiB.
3. **Residual** is the free-space loss not explained by comparable stores
   or deleted-open files. Snapshots, other users, system stores, shared or
   cloned blocks and unscanned paths may hold it. It is never attributed to a
   store.
4. **Probes** lists every capability as measured, unknown (with a reason
   such as `not-installed`, `timeout`, `permission-denied`,
   `requires-privilege`) or not-applicable. Unknown is never zero. A timed-out
   or denied probe keeps the other evidence.

Delayed reclaim: freed space can appear minutes later, after a snapshot thins,
an open file closes, a VM image is compacted or a log rotates. A cleanup exit
status alone does not prove space was reclaimed. After any timeout (for
example a manual `tmutil thinlocalsnapshots` that timed out), rerun
`diagnose` to recheck current free space and snapshot counts before you
consider a retry. Only retry when the fresh evidence still shows the same
pressure. Never retry a mutating command blindly.

Protected stores (worktrees with active work, orphan quarantine, retirement
backlog in grace, dirty-worktree backups, recovery data and session-history
databases) are reported with their protection reason. The only next steps are
the owning store's existing preview (`aidevops cleanup <store>`) or a
read-only inspection. Never delete them by hand.

### Platform capability matrix

| Signal | macOS | Linux | WSL2 | Windows (native) | BSD |
|---|---|---|---|---|---|
| Free/available bytes, inodes | `statvfs` | `statvfs` | guest `statvfs` only | manual (host tools) | `statvfs` |
| Account quota | n/a | `quota` via disk-capacity-lib | guest `quota` | manual | manual |
| Purgeable gap | important-usage (disk-capacity-lib) | n/a | n/a | n/a | n/a |
| Snapshots | `diskutil apfs listSnapshots` (fallback `tmutil`); Time Machine vs `com.apple.os.update-*` | ZFS `usedbysnapshots`; Btrfs/LVM manual (root) | host VSS manual | `vssadmin list shadowstorage` manual (admin) | ZFS `usedbysnapshots` |
| Swap | `vm.swapusage` plus dynamic `swapfile*` count (grows) | `/proc/swaps` (fixed, preallocated) | guest `/proc/swaps`; host pagefile manual | pagefile manual | manual |
| Deleted-open files | manual (`lsof +L1`, own processes) | own-user `/proc/*/fd` count and bytes | guest only | manual | manual |
| Containers/VMs | Docker Desktop and OrbStack image allocation, `docker system df` | container storage, `docker system df` | guest layers; host `ext4.vhdx` allocation manual | manual | manual |
| Indexing/backup memory | `optimise-indexing-backups-helper.sh health` (fseventsd, backup client) | n/a | n/a | n/a | n/a |

Platform checks (all read-only):

- **macOS:** Compare `df` available with important-usage available. The gap is
  purgeable space (local snapshots and purgeable caches), which macOS reclaims
  only under pressure. Time Machine local snapshots
  (`com.apple.TimeMachine.*`) are reclaimable; `com.apple.os.update-*` may be
  the active boot snapshot. A directory backup exclusion does not prevent
  volume snapshots. OrbStack and Docker Desktop images are sparse, so judge
  them by allocated bytes. A runaway fseventsd or backup client memory
  footprint shows under indexing health.
- **Linux:** Check inode pressure as well as bytes. Deleted-but-open files keep
  space until the process exits. Configured snapshots (Btrfs, ZFS, LVM thin,
  snapper) can hold deleted blocks. Container layers and build cache are
  previewed by `aidevops cleanup docker`. A swap file is fixed-size and does not
  grow on demand.
- **WSL2:** Guest `df` excludes the Windows host. The `ext4.vhdx` file grows on
  the host and does not shrink automatically, so check host free space, VHDX
  allocation, VSS shadow storage and the pagefile from Windows.
- **BSD/ZFS:** `usedbysnapshots` shows bytes held only by snapshots. Other
  probes report unknown.

Escalation: when growth remains unexplained after an interval run, or the
residual dominates, record the JSON output (it is redacted) and the platform
checks above on the storage issue. Ask the owner of the volume to run the
privileged manual checks listed under `manual`. aidevops never escalates
privilege, thins snapshots, compacts images, restarts services or prunes
stores from `diagnose`.

## Implementation Sequence

1. Build the shared read-only inventory/report contract and fixtures.
2. Bound runtime bundles and evaluate lock-keyed dependency reuse while retaining
   current, previous, and live-leased protections.
3. Define observability audit retention, payload limits, and archival or
   partitioning semantics before compacting append-only evidence. The initial
   contract is implemented by `runtime-events-retention.mjs`; future changes
   must preserve its dry-run, integrity, interruption, and protected-envelope
   tests.
4. Maintain coordinated policies for framework backups, Pulse logs, and worker
   failure excerpts, including conservative attributable-only migration.
5. Coordinate OpenCode-owned storage through runtime-aware reporting and
   maintenance; keep logical session deletion out of framework cleanup.

These are separate child tasks. The parent architecture issue remains open until
the accepted child set is complete or explicitly re-scoped by a maintainer.

## Non-Goals

- A generic disk cleaner or recursive home-directory scanner.
- Automatic deletion of OpenCode sessions or unknown runtime data.
- Limits that override leases, rollback, recovery, or audit invariants.
- Making aidevops responsible for npm, uv, Playwright, browser, or OS caches.
- Content-addressed dependency storage before measurements show that its
  complexity is justified.
