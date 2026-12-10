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

## Reclaim of finished worktrees (interim, always on)

`cleanup_policy.py` requires six proofs that no production collector supplies, so
`decide_cleanup` always holds and nothing is ever retired. On a busy host that is
unbounded growth, not slow cleanup: 101 of 143 worktrees were finished but
retained, and free space fell 24 GB in 50 minutes.

`.agents/worker-lifecycle/worktree-reclaim.py` (logic in `worker_lifecycle/reclaim/`) is the interim answer, and it has two entry points.
Run directly it reports only, unless `--apply`. The pulse cleanup stage always runs
it as a third pass sharing the budget in thirds (stage minimum budget 3), and that
pass always applies: unattended, archive-free deletion with no opt-out flag.

To fit the budget, references are resolved up front with one batched GraphQL query
per repository (20 per query), with the owner and name bound as variables so a slug
can never be parsed as query syntax. A failed or partial batch is parsed regardless
of exit status and leaves absent references to the per-reference fallback. Per-tree
size walks are gone: `reclaimed_bytes` is the free-space delta on the base
directory across the pass, and is 0 when nothing was removed.

Those two changes are what make an always-on pass affordable. Measured on a busy
host: `gh issue view` costs 1.05s per reference against 1.14s for a 20-reference
batch, and a per-tree size walk cost 4.3s on a 5 GB worktree. A full 98-candidate
scan fell from 442s to 45s, well inside a third of the 900s pressure budget. The
local state checks were never the cost: `git status --untracked-files=all` takes
0.2-0.3s even on those trees, because the large directories are gitignored and Git
never walks them. Because GitHub is asked before local state, those checks run only
for candidates whose work has finished.

It removes a worktree only when every one of these holds, and names the first
failure as its refusal reason:

- The path is a linked worktree, not a symlink and not a main checkout, and Git
  holds no lock on it.
- Every issue and pull request number encoded in the directory name is finished:
  an issue `CLOSED`, a pull request `MERGED`. A pull request closed without
  merging is not finished work. Adjacent references sharing one separator are all
  read, so one closed reference cannot authorize removal while another is open.
  One exception: a review worktree (`<repo>-pr<N>-review-<slug>`, `<repo>` being
  the origin's repository name) is judged by PR N alone, since the head-branch
  references later in its name describe the same work. If PR N is confirmed
  `OPEN`, it qualifies once Git has not moved its `HEAD` or index for 2 hours
  (`review-idle`), re-checked just before removal (`changed-review-active`).
  Unknown PR state still refuses, and every other check below still applies.
  Two more idle rules share that mechanism and re-check at removal
  (`changed-worker-active`, `changed-unreferenced-active`): a worker tree
  (`<repo>-feature-auto-<timestamp>-gh<N>`) whose issue N is confirmed `OPEN`
  qualifies after 6 hours idle (`worker-idle`; a redispatch creates a fresh
  tree), and a `<repo>-feature-auto-<timestamp>-<pid>` tree with no reference
  qualifies after 72 hours idle (`unreferenced-idle`), its repository still
  resolving to a GitHub origin. Other shapes, such as `ci-repair-pr<N>`, refuse
  until the tree has been idle for 30 days (`aged-idle`, GH#41686). After that, a
  refusal that came only from reference state (unknown, open or unresolved)
  gives way, whatever the name, and an idle-shape label above becomes
  `aged-idle` so its local state is archived. A 30-day-idle tree the registry never enrolled
  (`owner-not-enrolled`) also passes the owner check: no run was registered
  there, which is the same registry evidence as runs that all ended. An
  unenrolled tree's observation-only runs (bound to its path by
  `launch._run_observed`) are observed first, so a live one refuses
  `owner-alive`. Judgement and both removal stages re-check that any tree judged
  aged is still aged (`aged-active`), whatever its reason. The other checks above
  and below still apply, so a live, unobservable or unreadable owner, a lock or
  a non-GitHub origin still refuses. Its local state goes to the archive stage
  instead of being refused, and removal re-checks the quiet period
  (`changed-aged-active`). The issue, branch or PR and that archive are the
  record; the tree is a disposable cache.
  Under disk or quota pressure (GH#41728) the pulse passes `--idle-mode
  pressure` and the three name-shape windows shrink to 30 minutes
  (`review-idle`, `worker-idle`) and 6 hours (`unreferenced-idle`), at
  judgement and at the removal re-check alike. Pressure is
  `aidevops_worktree_reclaim_idle_mode` in `disk-capacity-lib.sh`, probed at the
  worktree base: blocked admission (quota exhausted, below the df or quota
  floor, a blocking soft overrun), usage above a soft quota limit under any
  soft policy, or `aidevops_worktree_cleanup_headroom_low` (effective headroom,
  the lower of df and quota). Unmeasured capacity, an unknown mode value or an
  older caller passing none keeps the normal windows; `AIDEVOPS_RECLAIM_IDLE_MODE=normal|pressure`
  overrides the probe (`auto`, the default, probes; any other value keeps the
  normal windows with `idle_signal=override-invalid`). The owner, lock and nothing-to-lose checks and the
  30-day `aged-idle` window never change. The `Finished-worktree reclaim:` log
  line ends with `idle_mode=`, `idle_signal=` (the probe reason, or `override`)
  and `idle_windows=`.
  A worker tree (`<repo>-feature-auto-<timestamp>-gh<N>`) whose issue N is
  confirmed `OPEN` is finished at once (`merged-attempt`, GH#41729) when its
  checked-out named branch has pull requests, every one `MERGED`, and one's
  recorded head is exactly `HEAD`: a reopened or redispatched issue is future
  work in a fresh tree. A detached `HEAD`, a later commit, an open or
  closed-unmerged pull request, none at all, or an unreadable issue or pull
  request state keeps the refusal. Local state goes to the archive stage, and
  removal re-reads the pull requests (`changed-merged-attempt-changed`).
  Reclaim runs Git with `GIT_OPTIONAL_LOCKS=0`, so its own status reads never
  rewrite the index and reset that clock.
- The origin is a GitHub remote. A hostless slug would query an unrelated
  repository of the same name.
- No registered owner can still be working there. Ownership comes from the
  lifecycle registry, never a host process scan: the worktree's generation
  (`GenerationEnrollment.inspect_retirement`) lists its admitted runs, and the
  platform `ProcessAdapter` observes each run not recorded as ended. Refusals:
  `owner-alive`, `owner-unobservable`, `owner-not-enrolled` (except for trees
  idle 30 days, above), `owner-registry-unreadable`. The registry is opened and the adapter's
  readiness checked once per pass; if either fails, every candidate refuses with
  `owner-observation-unavailable`. Owners are read only for candidates whose work
  has finished, after GitHub.
- No uncommitted changes, no untracked files (requested explicitly, since
  configuration can suppress them) and no commits absent from every remote.

Ownership and repository state are both re-verified immediately before deletion:
a run that became live refuses with `owners-appeared`, and an edit landing after
judgement refuses with `changed-*`. Git subprocesses run without inherited
`GIT_DIR`-style redirects, which would otherwise answer every question from
another checkout.

Retirement is O(1) (GH#41612). A tree that passes the re-check is renamed into
`<worktree-base>/.reclaim-trash/<name>.<random>` (same parent directory, so the
same filesystem) and only its own Git admin directory is dropped at once, never a
repository-wide prune; that rename is the point of no return, exactly like the
removal it replaces. `worktree-trash-reap.py`
(`worker_lifecycle/trash.py`, shared with registry retirement since GH#42504)
then deletes trash entries with `rm -rf` at niceness 19, but only once they are
older than the grace period. Age counts from the later of mtime (every move
stamps it) and ctime (the rename itself sets it), so an entry is never reapable
before its stamp. Entries younger than `AIDEVOPS_WORKTREE_TRASH_GRACE_SECONDS`
(default 172800, 48 h; the launchers pass it as `--grace-seconds`) are kept and
counted as `deferred_grace`; that includes expired orphan-quarantine buckets,
which wait one grace period after their move like every other entry. Within the
grace period one `mv` back recovers a tree's files, not its worktree: its Git
administration is already dropped, so a usable worktree is re-created with `git
worktree add` (registry retirements from their `refs/aidevops/wip/<generation>`
ref) and anything else copied over. It
is launched in its own session by `pulse-cleanup-worktree-removal.sh` right after
every reclaim pass, including one that failed part-way, from both the async
cleanup helper and the inline pulse preflight stage, so it runs outside every
cleanup lock, budget and stage watchdog. Its base resolves exactly as
`worktree-reclaim.py`'s does. A `flock` on the trash directory keeps
one reaper at a time; an interrupted reap resumes on the next launch. Measured
before this change: a dependency-heavy tree held 424k entries and took about 90 s
to unlink, so a 300 s reclaim share retired 3 trees. Directory scanners
(`reclaim/progress.py` `listing()`, `legacy_discovery`) skip the trash. Forced
per-file removal remains only as the fallback when the rename cannot happen
(symlink, cross-device, rename error); it is retained because ignored build
artifacts are expected and Git refuses them otherwise, and runs only after a
fresh clean verdict. Free space returns as the reaper runs, so a pass's
`reclaimed_bytes` now stays near 0; the reaper's receipt reports `freed_bytes`.

Removal is archive-free by explicit operator decision, so those checks are the
only protection and each fails closed. Reclaimed removals are counted as removed
but never as archived.

This pass deliberately claims less than it deletes on: it supplies none of the six
`CleanupEvidence` proofs, reports no `cleanup_authorized`, and does not meet the
prerequisites in the section above. One residual gap is known and reported rather
than assumed away: processes that never registered a run (an ad-hoc shell, an
interactive session, an orphan outliving its launcher) are not observed. Every
receipt states this as `"residual_risk": "unregistered-processes-unobserved"`, and
`owner_observation` reports `registry` or `unavailable`. Registered runs are
covered wherever their working directory is, which a working-directory scan
cannot do. Measured on 2026-11-13 across 89 worktrees: the registry found 10 live
owners in 13.8s; the former `/proc` scan saw 2 of the 6 live owners it was
compared against and none the registry missed. The pass exists so the real
collector can be designed deliberately rather than under disk pressure; running
it accepts that risk on every host.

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
