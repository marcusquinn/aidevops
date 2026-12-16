# Worktree registry boundaries

The registry records ownership evidence. A missing row is not proof that a
worktree is unused, and a successful read is not permission to archive or delete.

## Current module responsibilities

| Module | Responsibility |
| --- | --- |
| `scripts/shared-worktree-registry.sh` | Existing shell API, ownership mutations and compatibility adapters |
| `scripts/shared-worktree-registry.py` | Read-only path resolution and ownership snapshots using Python standard library |
| `scripts/shared-worktree-registry-owner.py` | Atomic claim and compare-and-swap transfer transactions |
| `scripts/shared-worktree-registry-platform.py` | Path normalization, conservative PID absence and process-time comparison |
| `scripts/worktree-owner-contract-remove.py` | Existing exact-owner transaction around native Git removal |
| `scripts/worktree-managed-lifetime.py` | Pulse creation provenance, user-systemd admission and durable descendant-quiescence evidence in the same SQLite database |
| `scripts/pulse-cleanup-worktree-removal.sh` | Cleanup policy; retains its uncertainty and ownership guards |

Do not add another registry, a service daemon, or a generic persistence layer for
these local reads. Path lookup and snapshot lookup share one reader. Keep the
shell facade and same-stem Python companions together when packaging fixtures;
the shared test-copy helper supports explicit lazy-loaded siblings and families.

## Snapshot contract

`check_worktree_owner_snapshot PATH` preserves its six-field pipe-delimited
output. `check_worktree_owner PATH` preserves the historical five-field output.
Both propagate these exit codes:

- `0`: an ownership row was read successfully.
- `1`: the database or requested ownership row is absent.
- `2`: evidence is unavailable, including inaccessible/corrupt databases,
  incompatible schemas or an unavailable Python reader.

An error must not grant cleanup authority. Existing callers which collapse
nonzero statuses still need individual review before using registry absence to
replace process visibility checks. Legacy schemas are migrated by existing
mutation paths, not by the new snapshot reader.

The reader opens SQLite using an encoded `mode=ro` URI and reads inside one
transaction. Normalized keys use the primary-key index. Legacy alias resolution
scans stored paths only after an indexed miss. This preserves alias compatibility
without imposing a full scan on every current-key lookup.

## Scope and future decomposition

The shell library retains API validation, migration and simple SQLite operations.
Its embedded Python has been extracted into separate reader, owner-transaction
and platform modules, verified with existing claim/transfer/release suites. Keep
transactions, process-generation checks and cleanup policy as explicit boundaries;
do not turn the read module into a catch-all command dispatcher.

The existing removal transaction locks database writers, not just one worktree.
Replacing it requires a complete lifetime protocol spanning launch, descendants,
handoff and cleanup. This read-side change does not implement that protocol,
remove global process checks, or opt old worktrees into automatic cleanup.

## Management authority

Pulse is responsible only for its own worktrees. Users are responsible for their
own worktrees; Pulse must not automatically archive or remove them. This is the
selected management boundary, not an optional degraded-visibility bypass.

Persistent creator/manager provenance and a current process owner are distinct:
releasing a worker's active claim must not erase management provenance, and a
missing claim must not transfer management authority to Pulse. Managed-repository
membership, branch names, task IDs and age are not creator proof. Legacy trees
without explicit provenance remain outside automatic cleanup eligibility.

Creation must record Pulse provenance before launch. Reuse must validate it,
never manufacture it from an existing user worktree. Every automatic archive and
removal entry point must enforce the same scope check before mutation. Provenance
is necessary but not sufficient: active work and uncertain descendant state still
block cleanup of Pulse-owned trees.

New Linux systemd-dispatched worktrees record persistent provenance. Existing
trees are not enrolled retroactively; their existing visibility and ownership
guards remain in force. This does not establish provenance for every historical
Pulse cleanup path or authorize removal of user-created trees.

### Managed Linux lifetime contract

`worktree-managed-lifetime.py` stores generation, source/admin inode identities,
boot ID, unit name and invocation in `worktree_managed_lifetimes` beside the
existing owner table. Creation enrolls before launch; reservation and the in-unit
binder commit under `BEGIN IMMEDIATE` before the worker executes. An enrolled
generation cannot switch to the detached backend. Missing/corrupt evidence is a
refusal; status `3` means confirmed absence, not a read failure.

The native user service uses `ExitType=cgroup`, `Restart=no` and
`RemainAfterExit=yes`. Cleanup first acquires existing ownership, then seals
admission and records quiescence of the whole cgroup. SQLite triggers reject new
worker claims after sealing but permit exact cleanup retry contracts. A delayed
unbound launch cannot execute work once its admission has been cancelled.
Readable positive CWD matches still veto removal; only matching sealed evidence
can replace the unknown portion of a degraded process scan. Archive identity,
content, publication and retention guards are not bypassed.

This is a **cooperative** contract: managed workers must not transfer work or
worktree access to an external service, container, separate systemd unit, or
another shell outside their cgroup. Creation skips automatic external preview
services. Arbitrary external same-user processes are not proven absent.

A bound launch has four quiescence evidence classes: a drained snapshot of its
loaded unit, a durable release receipt (GH#39702), an ended-boot receipt, and,
for a same-boot unit unloaded without a receipt (a user-manager restart or a
manual `reset-failed`), a `unit-unloaded-same-boot` receipt (GH#41144). That
last class needs a successful `systemctl --user show` reporting
`LoadState=not-found`, an absent or unpopulated recorded cgroup, a gone recorded
owner process and two empty path censuses of the worktree generation. Any
systemctl error, other load state or live process still refuses, so such a
worktree self-recovers on the next reuse or cleanup. `reset-failed` is not a
recovery tool: it discards the unit result and quiescence fields. Retained exited units
are not automatically stopped by name: systemd has no invocation-conditional
stop, and a check followed by stop could target a replacement. They contain no
remaining worker processes; automatic unit-object retirement is not implemented.

Owner-observed launches (`owner-cgroup-v1`) record the host kernel `boot_id`
before PID and cgroup inspection (GH#42339), so a launch whose cgroup evidence
was unavailable still reconciles as `previous-boot` after a host reboot without
weakening same-boot liveness checks. Historical bootless records created before
this change (`evidence: "unavailable"`, `reason: "owner-descendant-evidence-unavailable"`,
no `unit`/`invocation`/`completion_evidence`) are admitted by the explicit
operator-confirmed, archive-first `worktree-maintenance.py plan` / `apply` path
rather than wall-clock heuristics in automatic `reconcile-processes`.

Run `AIDEVOPS_TEST_SYSTEMD=1 python3 scripts/tests/test-worktree-managed-lifetime.py`
on a host with a working user-systemd manager. The opt-in fixture exercises the
production launch wrapper, a surviving `setsid` child, the removal guard and
archive/native removal while retaining an unsaved file. No root is required.

### Shared Pulse and manual launch (GH#35295)

Pulse and `dispatch-single-issue-helper.sh dispatch|resume` share the launcher in `pulse-dispatch-worker-systemd.sh`;
each keeps its own task selection, claims, authorization, prompt and runtime arguments.

- **Backend first:** `_dlw_managed_creation_env` chooses before creation. systemd hosts enroll with
  `AIDEVOPS_WORKTREE_MANAGER=pulse-cgroup-v1`; others or `AIDEVOPS_WORKER_BACKEND=detached` create explicit legacy
  worktrees. Failed managed admission never falls back to `nohup`/`--detach`.
- **Admission:** enroll -> `reserve` (rechecks `AIDEVOPS_EXPECTED_GENERATION`) -> service -> `bind-exec` (invocation,
  cgroup) -> drained quiescence -> `sealed`. Sealing is terminal and never reopened; sequential resume reserves another
  attempt only from `running` after the previous invocation drained.
- **Generation vs attempt:** a record is one generation; each `launches[]` entry is one attempt (`attempt`, `retry_of`,
  `backend`, `reserved_at`, `bound_at`, invocation), numbered independently of the trigger.
- **Provenance:** `created_by` and per-attempt `provenance` hold only allowlisted `entrypoint` (`pulse`,
  `dispatch-single-issue`), `trigger` (`scheduled`, `manual`) and `trigger_evidence` (`pulse-cycle`,
  `interactive-terminal`). Manual dispatch is `manual` only from an interactive non-headless, non-CI terminal; other
  callers record `unknown`. No actor, credential, prompt or host path; provenance and names never authorize deletion.
- **Reuse:** `gh<N>` branches only nominate. `worktree-managed-lifetime.py match <path> <issue> [owner/repo]` prints
  `<generation> exact|unrecorded` (pre-contract record) or exits 3 not enrolled, 4 other task, 5 sealed. Refusals:
  `worktree_reuse_ambiguous`, `worktree_reuse_sealed_generation`, `worktree_reuse_evidence_unavailable`. Legacy
  worktrees stay legacy; nothing is enrolled retroactively.
- **Archive lookup:** the retained record binds generation/source identity to `archive_operation` (ID, directory,
  verification/removal phases); `worktree-lifecycle-helper.sh report` adds a `lifecycle` provenance summary.
- **Naming:** `feature/auto-<date>-gh<N>` is unchanged; a future neutral name applies only to new generations with
  readers accepting both forms. No bulk rename.

Same-UID cgroup accounting is evidence, not a sandbox against equally privileged hostile processes. Native demo:
`AIDEVOPS_TEST_SYSTEMD=1 python3 scripts/tests/test-worktree-managed-lifetime.py`.

## Lifecycle audit and removal prerequisites

`headless-runtime-worker-prepare.sh` claims ownership before launch.
`_hrw_claim_worker_worktree` in `headless-runtime-worker.sh` handles dispatcher
handoff and generation-checked continuation. Continuation now allows its
absent-owner fallback only for snapshot status `1`; status `2` or empty successful
output reports `worker_worktree_owner_unavailable` without claim or transfer.

The dispatcher also propagates snapshot errors through
`_dlw_capture_reused_worktree_owner`: unavailable evidence stops reuse before
claim or preparation, with `worktree_owner_unavailable`. Its existing atomic
repair of a successfully read but incomplete ownership row is unchanged.

`_hrw_finish_cleanup` releases the registry ownership via an exact-owner contract.
That function does not itself verify descendant quiescence. The sandbox execution
path has process-group cleanup and sampled descendant identities in
`sandbox-exec-helper.sh`; `headless-runtime-invoke.sh` also has a bare execution
path. Therefore registry release alone is not a universal descendant-drained
receipt. This is a limitation of using registry evidence for removal, not proof
that the current process-guarded cleanup deletes active trees.

Before replacing the global process guard, require all of the following:

- Explicit enrollment in a managed lifetime protocol; legacy and unmanaged trees
  remain unknown rather than becoming eligible by age or absent registry row.
- One shared exclusion boundary for launch, transfer and removal, with a
  generation token preventing a stale owner from releasing a replacement.
- Ownership retained until descendants are verified stopped or their ownership
  is explicitly transferred; expiry or a dead wrapper PID alone is insufficient.
- An exclusive cleanup phase preventing new claims between the last check,
  archive creation and native Git removal. Unknown evidence aborts that phase.
- Verification through existing runtime, ownership-transfer and sandbox suites,
  including crash, bare-runtime, surviving-child and concurrent-claim cases.

Do not introduce a second independent lease database. Reuse the registry's
identity contract and keep process containment separate from SQLite queries.
Cooperative locks cannot prove that arbitrary external shells are absent.

## Single-authority worktree retirement

`worker-registry.py cleanup` is the single worktree retirement authority
(GH#41956, GH#42505, GH#42621). The temporary observation-era legacy pass and
interim reclaim decision pass (`worktree-reclaim.py` / `worker_lifecycle/reclaim/`)
have been deleted; their reusable read-only Git/PR/fingerprint probes and
unowned-evidence helpers live in `worker_lifecycle/worktree_git.py` and
`worker_lifecycle/unowned_evidence.py`.

Pulse's `cleanup_worktrees` runs `worker-registry.py cleanup` with the full pass
budget (capped at 900 s), then launches `worktree-trash-reap.py`
(`worker_lifecycle/trash.py`) outside the cleanup lock and pass budget.

Retirement is O(1) (GH#41612, GH#42504):

- Before removal, uncommitted state is preserved as a verified Git ref
  (`refs/aidevops/wip/<generation>`) in the common repository (GH#42502);
  branches are never deleted.
- The tree is renamed atomically into `<worktree-base>/.reclaim-trash/<name>.<generation_id>`
  (commit point), `worktree-retired` + admission release are journaled, and
  `git worktree prune` drops the stale registration.
- `worktree-trash-reap.py` deletes trash entries at niceness 19 once they pass
  `AIDEVOPS_WORKTREE_TRASH_GRACE_SECONDS` (default 172800, 48 h; or oldest-first
  down to `AIDEVOPS_WORKTREE_TRASH_PRESSURE_GRACE_SECONDS` under capacity
  pressure, GH#42975). A `flock` on the trash directory serialises concurrent
  reapers, and an interrupted reap resumes on the next launch.
- Within the grace period, moving the entry back and running `git worktree add`
  (or checking out `refs/aidevops/wip/<generation>`) recovers the state.

### Shared-registry owner admission (GH#43068)

Retirement reads only lifecycle runs, so a live shared-registry owner must also
hold a lifecycle run or cleanup could trash-rename its cwd. Ownership written
through `shared-worktree-registry.sh` (`register_worktree`,
`claim_worktree_ownership`, `transfer_worktree_ownership_if_expected`) and
`worktree-helper.sh adopt` is bridged into the lifecycle registry by
`_wt_admit_lifecycle_owner` (`shared-worktree-registry-lifecycle.sh`) with
`admit-session --if-enrolled --path PATH --pid PID --session-id ID`:

- `--if-enrolled` never enrolls. A path without a linked-worktree enrollment
  marker returns `not-enrolled` before the store is opened; legacy trees and
  plain directories stay untouched.
- Once a marker exists the call fails closed: a closed generation
  (`generation-not-open`), a missing or foreign store, or an unobservable PID
  refuses. `register_worktree` admits before writing its row, so a refusal leaves
  no ownership; claims, transfers and adoption admit only after winning the row
  and remove it again on refusal, so a rejected claimant is never admitted.
- The open-generation check runs inside the admission transaction, so a racing
  `prepare-cleanup` either counts the new run (`waiting-for-runs`) or the owner
  sees the closed gate. No process cwd/fd census is added (GH#41439).
- The session ID replays `AIDEVOPS_LIFECYCLE_SESSION_ID` when the owner PID is
  `AIDEVOPS_LIFECYCLE_RUNTIME_PID` and no distinct session was named, otherwise
  the registry session, otherwise `owner-pid:<pid>`.
- Skipped: `AIDEVOPS_LIFECYCLE_DISABLED=1`, `AIDEVOPS_PRIVATE_WORKLOAD=1`,
  creation-time registration (`AIDEVOPS_WORKTREE_CREATING=1`, which enrolls and
  admits itself), cleanup's own `worktree-removal` lock, `--no-lifecycle-admit`
  and `AIDEVOPS_WORKTREE_LIFECYCLE_ADMIT=0`. Transient Pulse pre-creation and
  headless prelaunch handoffs pass `--no-lifecycle-admit`, so pre-created trees
  stay never-bound until `worker-launch.py` admits the worker run.
- Caller-owned releases (`unregister_worktree_if_owner_pid`, `_if_owner_contract`,
  `_if_owner_session`) and the full-loop completion handoff best-effort run
  `relinquish-session --if-enrolled` for the same PID and session, so a finished
  owner of a shared long-lived runtime does not hold its tree until the app exits.
  The registry still requires the PID to be an ancestor of the command.

Detached build or test scripts registered with `--owner-pid` release naturally:
their run ends as `pid-absent` when the process exits, and the next cleanup pass
retires the tree.

## Linux containment feasibility

An isolated local probe on 2026-10-13 verified a working systemd 260.4 user
manager without sudo. A transient service with `Type=exec`, `ExitType=cgroup`,
`KillMode=control-group`, `RuntimeMaxSec` and `systemd-run --user --wait --pipe`
continued tracking a child after its launcher exited. The child completed after
two seconds; the service reported success after 2.048 seconds. A second probe
started a child in a new session: the three-second runtime limit reported timeout
after 3.184 seconds despite the launcher itself exiting successfully. Both
probe units were subsequently collected and reported inactive/not-found.

This supports a native user-cgroup backend rather than another sampled-PID
supervisor. It is feasibility evidence, not an implemented cleanup permission.
In particular, launcher exit status alone must not be interpreted as success.

Integration must bind the unit invocation generation to the Pulse worktree's
persistent provenance, preserve the final unit result and quiescence evidence
before collecting the unit, and retain exclusion through archive/removal. A
missing or collected unit without a matching durable receipt is unknown, not
inactive proof. Environment forwarding, cancellation, worker retries and abnormal
supervisor exit need explicit integration tests. Missing user-systemd support
must retain the existing fail-closed path; these probes establish no macOS or
container-host coverage.

## Verification

Run the existing shell suites `test-worktree-registry-session-claim.sh`,
`test-worktree-registry-dead-owner.sh`, `test-worktree-registry-prune-batch.sh`,
`test-worktree-registry-unset-home.sh`, `test-test-helpers.sh`, and
`test-profile-readme-boundary.sh` under `scripts/tests/`.

Run `test-headless-runtime-helper.sh` for continuation behavior, including
unavailable/empty snapshots, genuine absence, and a concurrent replacement owner.
Run `test-precreation-failure-skip.sh` for dispatcher read failures and the
prelaunch ownership boundary.

The reader uses no procfs, platform-specific subprocesses or external packages.
Local Linux tests are not evidence of execution on macOS or Windows. Keep the
Python 3.9 annotation gate and shell portability checks enabled.
