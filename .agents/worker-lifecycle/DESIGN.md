---
description: Portable worker lifecycle replacement design and observe-only acceptance contract
status: proposed
---

<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2026 Marcus Quinn -->

# Worker Lifecycle

## Decision and scope

Build a replacement, not another permanent authority alongside the current
worktree lifecycle. Ship Linux first, with a portable core and a later macOS
adapter, entirely in user space, with a structurally non-destructive observe-only
implementation. This document specifies intended behavior;
it does not claim implementation, deployment, or proven reliability.

The replacement owns worker-run lifecycle tracking, worktree-generation bindings,
reconciliation, and eventually admission to cleanup. Archive and removal remain
separate executors. Neither executor independently guesses worker liveness.

Observe-only mode may write only its private database and bounded diagnostics. It must
not update the old registry, acquire real worktree ownership, create or remove
worktrees, signal processes, archive data, or authorize deletion. Initially there
is no executor implementation or switch that enables destructive behavior.

## Architecture

One Python package, one CLI, one private SQLite database on a local filesystem.
Use the Python standard library, with thin native OS adapters and no psutil
dependency. No broker, network service, privileged
agent, microservices, or collection of Bash helpers. Existing launchers may call
one thin adapter; lifecycle rules reside only in the package.

Logical modules: domain transitions, transactional storage, platform observations,
event ingestion/reconciliation, and CLI reporting. These are modules, not services.
Prefer short bounded invocations initially; add a persistent monitor only after
measuring a need. Different hosts have independent authorities in v1; a shared
network SQLite file and cross-host ownership are unsupported.

Keep design, implementation and tests under `.agents/worker-lifecycle/`. The
Python package is `worker_lifecycle`; avoid version suffixes and new modules in
the legacy scripts directory. Integration and deployment are explicit later
steps, not implied by placing this directory in the repository.

### Portability boundary

Domain transitions, persistence, ingestion and reports must not import Linux
adapters or interpret procfs fields. Select a platform adapter explicitly at the
application boundary. Unsupported platforms return an actionable unsupported
result, never a Linux fallback or an empty process list.

The adapter contract captures a versioned process identity and observes it as
`alive`, `ended`, or `unknown`, with a reason and sampling context. Identity has
portable fields (installation, platform, boot generation, PID, process-generation
token, user identity) and adapter-specific evidence. Tokens are opaque outside
their adapter; Linux start ticks are not a portable timestamp. Observations from
another installation, platform, or unsupported evidence version remain unknown.

| Capability | Linux first | macOS later |
|------------|-------------|-------------|
| Process generation | procfs starttime plus boot identity | `proc_pidinfo()` start metadata and `kern.bootsessionuuid`; native ABI and availability to verify |
| Optional live notification | pidfd when available | Native notification if justified; not required by the core |
| Persistent state | Local SQLite | Local SQLite with platform durability settings verified |
| Scheduling | External user-space invocation | External user-space invocation; no systemd dependency in core |
| No-writers evidence | Separate execution contract, not PID death | Separate execution contract; no assumed cgroup equivalent |

Do not implement speculative macOS native calls now. Before declaring support,
verify native API access without administrator rights, process-generation and
reboot semantics, sleep/wake timing, SQLite flush behavior (including fullfsync
where appropriate), and filesystem identity/path semantics. Run the same domain
contract tests on both systems plus native adapter tests on each actual platform.
Mocked macOS results on Linux are not macOS support evidence.

The first implementation slice is read-only process observation, not a deployed
lifecycle authority. See [PROTOCOL.md](PROTOCOL.md) for its precise contract and
[README.md](README.md) for executable commands and current limitations.

## Trust and failure model

Processes crash, events repeat or arrive late, observations race, disks fill,
clocks change, and the machine reboots. The observer can stop for an arbitrary
period. SQLite durability depends on a functioning local filesystem and honest
storage flushes; this is not protection against media loss or malicious same-user
processes. Database corruption or I/O errors must not become empty-success state.

PID absence proves only the saved process generation ended. An expired lease or
heartbeat proves neither process death nor loss of filesystem access. A fencing
number in a database cannot fence arbitrary file writes by an old process.

### Managed launch contract

Lifecycle accounts for explicitly registered runs, not inferred process trees.
Every independent process that writes a managed worktree must be admitted through
the launch system with its own run identity and generation binding before writing.
A process intended to outlive its launching job is an independent run, not an
implicitly inherited owner of that job's worktree.

Ordinary child commands belong to their launching runtime. Waiting for and stopping
those commands remains that runtime's responsibility, including failure and
cancellation handling. Lifecycle neither registers each child PID nor discovers
or terminates unregistered descendants. An unregistered background writer violates
this contract; generic process containment is outside this subsystem's scope.

Cleanup guarantees are conditional on participation in this protocol, not physical
exclusion of arbitrary same-user processes. Closing admission must prevent new
managed runs, and every registered run bound to the generation must be confirmed
ended before cleanup can proceed. Missing registration or unknown identity remains
incomplete evidence, not implicit completion. This contract does not itself enable
cleanup or establish that every existing launch path already participates.

## Domain model

| Entity | Identity and meaning |
|--------|----------------------|
| Worktree generation | Opaque generation ID for one physical incarnation; a reused path is not the same generation |
| Run | Opaque run ID for one worker job, independent of PID and AI-runtime retries |
| Binding | Run-to-generation relationship, with a monotonic ownership epoch for protocol ordering |

Process evidence binds a run to installation identity, platform, boot generation,
PID, process-generation token and user identity. On Linux these include boot ID,
starttime and UID in a known proc/PID-namespace context. Cross-namespace identity
is unsupported until explicitly designed. Do not persist prompts, environment
variables, credentials, or raw process command lines.

The worker-job supervisor is distinct from an individual OpenCode invocation.
Capture identity at the controlled worker entrypoint, not by guessing from a
process name or PPID. Do not invent identities for runs missed by the observer.

## Facts, observations, and decisions

Keep these separate:

1. Launcher facts: run reserved, identity bound, worktree bound, exit reported.
2. Kernel observations: exact process alive, absent, reused, previous boot, unknown.
3. Derived run state, including evidence references and observation freshness.
4. Hypothetical cleanup eligibility, including every unresolved prerequisite.

An exit report is not proof that all worktree writers have stopped. Unknown is an
observation result, not a destructive state transition. Retain the last confirmed
fact when a new observation is unavailable.

## State machines

| Run state | Transition and precondition |
|-----------|-----------------------------|
| Reserved | Durable run intent exists; process identity may not yet be known |
| Bound | Verified process identity has been attached to this run |
| Ended | Exact recorded process ended, with stable evidence; terminal for this run ID |
| Cancelled | Admission was closed before work began; only valid under a protocol preventing delayed admission |

Missing identity does not allow reserved-to-ended inference. In observe-only mode,
missed or uncertain admission stays explicitly unresolved. Duplicate events are
no-ops only when their payloads match; conflicting reuse of an event ID is an error.
An ended run never becomes bound again; a retry gets a new run ID.

Worktree generation has a separate lifecycle: open, closing, sealed, retired.
Future active mode must atomically close admission before checking quiescence.
Sealing requires all admitted runs tracked and completed under the managed launch
contract. Retirement belongs after the archive/removal executor's verified
receipt, not after observing a dead PID. Observe-only mode only predicts these changes.

### PR-bound finished work

The registry, not reclaim, decides when a PR-bound worktree is finished
(`cleanup.finished_candidate`, GH#41980). This applies to generations without
owner proof (never-owned, or runs never admitted), which the established
owner-proved retirement reports as a coverage gap; a generation whose admitted
runs all ended keeps that established path and the open-PR hold. Such a
generation is retirable only when all hold:

1. The run is enrolled and its generation verified against the physical tree.
2. Admission is closed and every bound run ended. A never-owned tree has no run
   to end; its recorded never-bound authorization stands in, and unregistered
   writers are not inferred from process cwd.
3. Every PR whose head is the tree's branch (or detached commit) is MERGED or
   CLOSED. An open PR, no PR, an unreadable lookup or any other state holds, so
   the unknown case never removes. The lookup reuses the pass-shared cache.
4. The work is preserved: HEAD reachable from a remote ref with a clean tree, or
   an archive that retirement creates and verifies before any removal.
   Uncommitted changes or unpushed commits always mean archive-first. Branches
   stay.

`cleanup_policy.decide_cleanup` takes these as `CleanupEvidence`
(`pull_request` defaults to `unknown`); `finished_pull_requests.finished_evidence` collects
them. Names, idle windows and age thresholds are never evidence. Repositories
outside the maintenance scope stay refused. Closing admission is permanent, so it
happens only after the PR lookup proved the PRs finished.

Reclaim reports an enrolled tree as `registry-owned` and neither judges nor
removes it; trees the registry has not enrolled keep the reclaim evidence path
until the legacy decision code is removed (parent phase 4).

### Cleanup pass phases

The registry cleanup pass has two phases (GH#42463). The review gives every
ready row (`--limit`, default 1000) its decision: hold, reconciliation,
never-bound closure, failure. A row that reaches archive-first retirement (a
new plan's WIP preservation, or a journaled plan's verification, relocation
and removal) is queued instead (`worker_lifecycle/retirement_queue.py`). The
queue then retires in order, an interrupted removal first, while the budget
lasts and always at least one per pass. Each row passes every guard again
right before mutation, so a queued result authorizes nothing. Rows not reached
are reported as `retirement_deferred` and reviewed again next pass. The Pulse
log shows `examined=`, `queued=` and `deferred=`. One slow retirement no
longer ends the review of every other row.

### Removal: rename into the trash (GH#42504)

Registry retirement no longer deletes. A new plan journals `retirement-planned`
with `removal_mode: trash-rename` and its fixed `trash_target`,
`<worktree-base>/.reclaim-trash/<name>.<generation_id>`. Right before mutation
it re-verifies the WIP ref, owner evidence, Git locks, directory identity and
snapshot, then renames the tree there (the commit point; same parent, so the
same filesystem). One transaction journals `worktree-retired` and releases the
closed admission; `git --git-dir <common> worktree prune` follows, best-effort
(`worktree_prune_pending` when it fails). A pass killed between the rename and
that transaction finishes from the trash entry, bound by its inode, on the next
run. A `.retirement-pending-<entry>` sidecar published before the rename prevents
reaping that recovery entry even after grace expiry. Only durable retirement
completion removes the guard; a retired-plan replay also removes a leftover guard.
A failed rename (`EXDEV` included) keeps the tree and refuses; nothing
falls back to recursive deletion. Pre-GH#42504 plans with a private
`.lifecycle-retire-*` container still resume through the native move/remove
path. The shared `worker_lifecycle/trash.py` executor stamps each entry's mtime
at the move, and the reaper deletes only entries older than the grace period
(default 48 h, `AIDEVOPS_WORKTREE_TRASH_GRACE_SECONDS` or `--grace-seconds`);
age counts from the later of mtime and ctime, so an entry is never reapable
between the rename and the stamp. Within the grace period one `mv` recovers the
files, not the worktree: the prune already removed its Git administration, so a
usable worktree is re-created with `git worktree add <path>
refs/aidevops/wip/<generation>` and any other file copied from the trash entry.
An operator `git worktree lock` taken between the lock check and the rename is
caught by the same check on the moved tree, which renames it back and refuses.
A replayed retired plan retries the best-effort prune.

### Age-based TTL actions

"Age is never evidence" still holds for every removal decision above. Its one
deliberate replacement (#41982 item 5) is the hold-policy TTL action `retire`
(`worker_lifecycle/hold_policy.py`), enabled only for `pull-request-not-found`
(no PR, runs ended). It is allowed because removal is now recoverable twice
over: the uncommitted state is a verified `refs/aidevops/wip/<generation>` ref
(GH#42502) and the tree itself stays restorable in the trash for the grace
period. Preservation failures, Git locks and unknown reasons keep `report` and
are never retired by age. The expiry names the action; it removes nothing
outside a retirement that passes every guard.

### Never-bound generations

A crash, reboot or refused lease between enrollment and the worker's `admit`
leaves an open generation that no run will ever bind (GH#42309). The cleanup
pass closes it unattended with the `reclaim-unowned` authorization
([CLEANUP.md](CLEANUP.md#registry-driven-cleanup-pass)) when all hold:

1. The path is a direct child of the managed worktree base
   (`AIDEVOPS_WORKTREE_BASE_DIR` or its default, as `absence.py` resolves it).
2. Admission is open, with no binding, run or `created-worktree` receipt, so
   interactive worktrees never qualify.
3. Its `open-admission` event is older than `NEVER_BOUND_GRACE_SECONDS` (6 h).
   The grace is liveness only, so the pass does not pre-empt a launch about to
   admit; it is never authority.
4. No Git lock, and the pass's open-PR hold did not apply.
5. Reclaim's nothing-to-lose check and fingerprint compare pass, and closure
   commits in the same writer transaction as `admit`. A launch that admitted
   first makes closure refuse; one arriving after closure gets `AdmissionClosed`.

The tree then joins the pass's retirement queue and retires archive-first,
keeping its branch (`never_bound_authorized` in the report, `never_bound=N` in
the Pulse log; queue: [Cleanup pass phases](#cleanup-pass-phases)). A
crash after closure leaves a standing authorization that the next pass retires.
A refusal keeps admission open, the finished-PR decision applies unchanged, and
a hold names the refusal as `never_bound`. Inside the grace the hold reason is
`never-bound-grace`, re-checked hourly, so the tree is examined soon after the
grace rather than on the finished-PR reason's daily schedule (GH#42370). No
name, issue or launcher signature is evidence.

A worker attempt that aborts at prelaunch (before its `admit`) releases its own
tree at once instead of waiting for the grace (GH#42465). Its not-launched exit
(`_hrw_finish_not_launched`, and the exit trap's prelaunch branch) runs
`worker-registry.py release-prelaunch-abort --path <tree> --cause <reason>
--attempt-id <id>` (`never_bound.release_prelaunch_abort`). It closes admission
only while the generation is still never-bound: marker and registered path
unchanged, admission open and recorded, no binding, run or `created-worktree`
receipt, no Git lock, and nothing to lose under the fingerprint compare. The
`reclaim-unowned-authorized` event carries `prelaunch_abort` (cause and attempt
ID) as evidence, so the next cleanup pass retires the tree archive-first
through the never-owned path, keeping its branch. A replay reports
`already-released`. The worker never removes the tree, and a refusal or error
is only logged (`prelaunch_generation_release` line): the exit status and
claim release are unchanged and the grace-based closure stays the fallback.

Backlog adoption is `worker-registry.py cleanup --adopt-base-dir <dir>`: one
bounded, idempotent pass that enrolls each unenrolled in-scope linked tree whose
PRs are finished and retires it archive-first. Trees whose work is not finished
are not enrolled or touched, and a rerun after the backlog retired is a no-op.

## Persistence and concurrency

Review checklist for changes here, and how to choose between a registry fix and
a remediation rule: [worktree removal triage](../reference/worktree-removal-triage.md).

Persist a minimal event journal and its materialized state in the same SQLite
transaction. This is not a general-purpose event-sourcing platform. Each event
has schema version, event ID, run/generation identity, type and bounded payload.
Acknowledgement follows commit. A caller retry uses the same event ID.

Use schema migrations, foreign keys, uniqueness constraints and conditional
updates against expected versions. Serialize writes with short transactions and
a bounded busy timeout. Never hold a write transaction across process sampling,
Git commands or other slow operations. Recheck record versions before committing
sampled evidence; outdated samples do not authorize a transition.

Use WAL and FULL synchronous durability only on a supported local filesystem;
configure both explicitly and verify the effective settings. State directories
are private to the user. Initialization must not replace an existing or corrupt
database. Unsupported schema versions fail closed.

Use monotonic time within a boot for deadlines; wall time is for diagnostics,
not proof of termination. Define suspend/resume behavior per adapter; elapsed
time alone never proves death. Reboot invalidates monotonic deadlines. Bound journal
growth with documented retention/checkpoint rules that preserve terminal evidence
and idempotency guarantees; do not silently discard deduplication history.

## Linux observation

Read only the recorded PIDs from procfs. Compare boot, PID, starttime and UID;
sample defensively against exit/reuse races. A readable matching process is alive.
Confirmed absence, replacement, or a boot transition ends that recorded process.
Unavailable procfs, permission errors, malformed data and ambiguous races remain
unknown. Recheck context before accepting negative evidence.

Use pidfd where available for in-process monitoring, not as a persistent identity
or a requirement for restart recovery. A pidfd does not establish descendant
quiescence. Define zombie handling explicitly before implementation acceptance.

No full-machine CWD scan, worktree content walk, Git call, or subprocess per PID
belongs in the normal reconciliation path. Terminal runs are not polled again.
Reconciliation is indexed, batched, resumable and bounded by time and count.

## Observe-only integration

Stage A is an isolated kernel receiving explicit events and sampled identities.
Stage B adds best-effort events at existing controlled launch/bind/exit boundaries.
Registry failures must not block the old execution path, but must be visible as
coverage gaps. Do not promise complete capture without durable producer delivery.
Sampling alone can miss a short-lived run entirely.

Read-only imports of legacy records retain their origin and uncertainty; they are
not native admission facts. Missing historical provenance cannot be reconstructed
as a successful admission. Keep existing worktree generations on the old authority
unless an explicit migration establishes their new contract.

## Failure acceptance matrix

| Fault | Required result |
|-------|-----------------|
| Crash before transaction commit | No partial event/state update |
| Crash after commit before acknowledgement | Retry returns the already committed result |
| Duplicate or reordered events | No duplicate binding, resurrection, or overwritten newer fact |
| Concurrent claim/reconcile | One valid version transition; conflicts retry or defer |
| Worker exits without final event | Kernel reconciliation ends its recorded run |
| PID reuse or reboot | No attribution to the replacement process |
| Inaccessible procfs | Unknown with reason and bounded retry |
| Database busy, full, unavailable or corrupt | Explicit failed/deferred lifecycle tracking; no false success |
| Observer restart | Continue from durable state without resetting identities |
| Missed launcher event | Report incomplete coverage, never fabricate provenance |
| Independent registered process outlives its launcher | Its own run and generation binding remain active; launcher exit does not complete it |
| Late old owner after timeout | Timeout alone grants neither replacement nor cleanup authority |

## Promotion and replacement

1. Observe-only lifecycle tracking with zero worktree/process mutations.
2. Fault injection and comparison against independently verified outcomes;
   disagreement with the old system is not automatically a new-system defect.
3. Explicit canary authority for selected NEW generations only.
4. Expansion after safety, recovery, coverage and latency gates pass.
5. Drain legacy generations, disable and then remove superseded code.

Exactly one subsystem controls a generation. Record authority routing explicitly.
Rollback must quiesce the new authority and reconcile its admitted runs before
handoff; an application flag alone is not a safe ownership rollback.

Before active promotion, verify participation of all supported independent launch
paths, registered-run completion, and rejection of launches after admission closes.
Ordinary child-command cleanup belongs to the runtime, not a new lifecycle process
supervisor. These checks do not establish containment of arbitrary outside writers.

## Delivery slices and measurements

1. Review this protocol and enumerate state-transition preconditions.
2. Implement isolated storage, ingestion, Linux observation and JSON status in one
   package/CLI; no scheduler, old-system mutation or executor.
3. Exercise crash/replay/concurrency cases with existing test tooling and isolated
   fixtures; record results rather than claiming reliability from uptime.
4. Add explicit registry launch events, coverage diagnostics and bounded scheduling.
5. Measure before choosing canary scope or promotion thresholds.

Track reconciliation p50/p95, process reads per pass, transaction latency/busy
rate, unprocessed-event age, unknown reasons, coverage gaps, recovery time, journal
growth, and hypothetical unsafe cleanup decisions. Establish numerical budgets
on this host before canary promotion. Routine work must scale with due unfinished
runs, not all historical runs or the size of worktree contents.

Acceptance requires both safety (no unjustified cleanup eligibility in the fault
matrix) and progress (ended runs converge after observations become available).
No claim of active-mode readiness is allowed until the no-writers contract,
legacy migration, rollback and retention protocols are verified.
