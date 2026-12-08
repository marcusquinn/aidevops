# Cleanup and preservation contract

## Status and authority

Registering launchers, including Pulse and interactive launchers, supply facts, not separate safety rules.
Private or disabled workloads remain unobserved; standalone commands are outside the registered-writer
contract. Only the new registry and native OS adapter supply lifecycle evidence: legacy registries, dispatch
ledgers and old owner statuses cannot fill gaps or authorize operations. Git/filesystem evidence proves
content, not process liveness.

The [managed launch contract](DESIGN.md#managed-launch-contract) defines ownership coverage.
Independent writers, including jobs outliving their launcher, must register separate runs before writing;
ordinary children remain the runtime's responsibility. Lifecycle neither discovers nor controls process
trees: unregistered independent writers are outside the contract, not owners inferred from PID, PPID or cwd.

`worker_lifecycle/cleanup_policy.py` is a **report-only decision table**: no I/O, always `cleanup_authorized=False`.
Its assertions are inputs for future verified collectors, not CLI flags or proof objects. No production
collector or destructive executor is connected; its tests do not validate archive/restore.

`directory_handle.py` compares a read-only descriptor's device/inode with the canonical path for one operation.
Replacement, lost access, process change or closure invalidates it. It is not persistent generation identity,
a snapshot, Git identity check or admission lock: matching identity neither freezes content nor prevents
later pathname races. Re-establish evidence after crash/restart; saved device/inode values are insufficient.
Retained reports qualify only their recorded Linux/macOS Intel artifacts and environments.

Default observe-only bindings use per-attempt UUIDs, not verified physical generations. Enrollment lookup
must confirm an unregistered, unmarked path; failure denies execution. Subsequent `record()` failure reports
`observation-gap` but executes the original command. These bindings cannot supply `generation_verified`,
`ownership_complete` or `admission_closed`. Future active admission must deny closed/unavailable managed
launches without silently changing the observe-only contract.

## Simple algorithm

1. Verify physical generation and complete ownership; missing registration or path reuse means hold.
2. Require every admitted run to be ended. Independently registered jobs remain owners after launcher exit;
   shared runtimes need explicit session-completion semantics, not just PID polling. Close admission only if
   the exact nonempty run set remains ended in the admission transaction; a racing new owner means retry,
   not closure over live work.
3. Inventory all results; incomplete inventory means hold, not an empty worktree.
4. Propose archive for unpreserved results, removal for verified preservation, hold for unknowns.
5. A future executor must revalidate evidence and perform the protected operation; reports never authorize deletion.

| Evidence | Report |
|----------|--------|
| Unknown generation, uncovered owner, open admission | Hold |
| Any alive/unknown run, no recorded runs, possible remaining writers | Hold |
| Failed or incomplete content inventory | Hold |
| All safety preconditions proved; unique local results | Archive candidate |
| All safety preconditions proved; results demonstrably preserved | Remove candidate |

`ended` means process termination, not task success. Without a push/PR, local work may be the only copy;
a push/PR still does not prove the latest work preserved. With squash merges, ancestry alone cannot prove
loss or unpublished work.

## Transactional admission core

`admission.py` serves cooperating callers, tested in private stores, using the
registry's SQLite transaction and journal, not a second database:

- `open_generation` reserves a canonical path for one generation ID. Closed paths
  remain reserved; assigning another UUID cannot bypass closure. Verified
  retirement releases the reservation atomically with its completion event;
  it never reopens the old generation. Historical generation/run records remain.
- `admit` checks open admission and registers the run/binding in one writer
  transaction. Unknown/closed admission, unavailable schema or capacity errors
  reject the request and roll back partial events.
- `close_generation` closes admission and returns all non-ended bindings in the
  same transaction. A racing admission either commits first and is included, or
  observes the closed gate and fails. An empty result does not prove no writers.
  Cleanup supplies `expected_ended_runs`: closure then requires the exact nonempty
  observed run set to remain ended inside that same writer transaction. A new
  owner or unfinished run rejects closure without writing a close event.
- Exact replay of admission returns `False`: acknowledgement of existing state,
  **not permission for a second exec**. Lost acknowledgements need original-run
  recovery. Replaying an old open event cannot reopen closed admission.

Schema 2 supports this API; schema 1 requires the explicit transactional upgrade in
[REGISTRY.md](REGISTRY.md). No production migration occurred. Explicit launches and
automatically resolved enrolled generations use it; unmanaged observe-only launches
bypass it. It proves neither system-wide exclusion, physical generation nor cleanup
authority. Production launcher coverage, run completion, restart recovery and
closing-versus-exec integration remain unqualified; retained reports (see above)
cover only recorded admission, directory-handle and disposable archive/retirement
source, not production AI launchers, unregistered writers or rollout.

### Explicit admitted launch

After a controller has reserved a generation in a schema-2 store, invoke the
existing entry point with its **canonical worktree path**, independently of cwd:

```bash
python3 -E -s -B /absolute/path/to/worker-launch.py \
  --state-dir /absolute/private/state \
  --worktree /absolute/canonical/worktree \
  --generation-id GENERATION_UUID --run-id ATTEMPT_UUID -- native-command
```

Supply both IDs together and retain the attempt ID across delivery retries. This
mode disallows `--initialize`, verifies the reserved path, holds a directory handle
until exec and records exact pre-exec process identity. Cwd proves neither ownership
nor admission; native working-directory options remain separate from registration.
Closed/unknown admission, missing state, schema 1, replay, capacity failure or
unavailable observations return 75 without executing the native command. Invalid
CLI combinations return 2. Successful exec preserves native output and exit code;
native exec failures retain the existing 126/127 convention. Reconciliation records
the process ending, including a launch that failed after committing admission.

The non-inheritable directory descriptor closes on exec; it is NOT a lifetime writer
lock. A run reaching exec after admission closes remains a registered non-ended owner,
so closure cannot authorize removal. Independently continuing jobs need their own
admitted runs; ordinary child-command cleanup remains the runtime's responsibility.
These changes do not enable this mode for any installed hook used by a launcher.

### Bare and sandbox integration

Both source launch paths use `worker_lifecycle_prepare_launch` in the existing
`scripts/worker-lifecycle-state.sh`. A controller supplies the **new registry's**
`AIDEVOPS_LIFECYCLE_GENERATION_ID` and `AIDEVOPS_LIFECYCLE_RUN_ID` after reserving
admission. These are per-launch metadata, not a global feature toggle or legacy
dispatch IDs. Their presence selects mandatory admission; partial context denies
execution. Disabling observation cannot bypass a mandatory admission request.
Private workloads with this public-store context are refused rather than logged
into that store. Existing private/disabled observation without admission metadata
retains its previous behavior.

The shim preserves sandbox environment clearing, egress/seatbelt policy, native-command
permissions and isolation; bare launch still needs sandbox-policy permission. Fixtures
stub only upstream policy/runtime setup (the sandbox fixture exercises the command-line
helper), using disposable state and `touch`, not AI workers. Linux evidence covers these
shell integrations; the portable Mac report does not cover shell hooks.

Without explicit controller metadata, the shim checks the new admission table.
A registered generation must pass enrollment validation and admission; a closed
or damaged enrollment cannot fall back to hypothetical registration. Unregistered
paths and valid, unmarked schema-1 stores still use observe-only registration.
Bootstrap or registry lookup failures deny launch. Private/disabled workloads
remain unobserved, but their guard refuses enrolled or marked worktrees instead
of bypassing admission. Switching registries cannot bypass an existing marker.
OpenCode and Claude launch boundaries require an explicit work directory; they
do not infer ownership from inherited cwd. Standalone commands outside these
managed entry points remain outside the registered-writer contract. The tested
boundaries do not establish coverage of interactive writers or ad-hoc commands.

### Interactive tool admission

The source OpenCode pre-tool hook registers the runtime PID and runtime session
ID before direct file mutations, Bash calls and bounded-operation starts. File
tools supply explicit targets; command tools supply their working directory and
explicit Git repository options, including repeated `git -C`. The existing shared
command parser and Git identity probes resolve these options; no second shell
parser is introduced. Directory-changing shell builtins
remain prohibited by the shared command policy. The helper uses the same physical
generation and admission registry as managed launches, without legacy ownership.

The Claude guard uses the native parent of its short-lived hook process and the
runtime-provided session ID. Framework-managed hook commands use `exec` so an
intermediate shell is not mistaken for the owning runtime. Custom command
wrappers are not qualified by this integration.

Session/process replay is idempotent even after closure, not a new independent run.
New owners cannot enter closed generations. Shared runtimes remain conservatively
retained until native process termination; session completion/release is unimplemented.

The existing bounded-operation supervisor also registers its own native identity
before spawning the command. Its lifetime remains governed by the existing
operation drain; lifecycle adds no process-tree supervision. Admission failure
returns 75 without starting the command. Restoration supervisors must also pass
admission. Linux fixtures verify independent registration, ended-supervisor/live-UI
reconciliation, and refusal to start another operation after admission closes.

These hooks do not establish complete writer coverage. Opaque programs must obey
the declared-worktree contract; their internal file accesses are not inferred.
Disposable Linux hook tests are not evidence of live Claude/OpenCode SDK deployment
or macOS qualification. Pre-existing unregistered writers remain uncovered.
Scheduled Pulse cleanup can retire registered generations that satisfy the registry checks.

### Restartable generation enrollment

`worktree_create_registered` invokes `worker-registry.py enroll --initialize --allow-schema-1-observation`
after creation and retains the tree if enrollment fails. Private/disabled
observation is excluded. An absent store can be initialized; schema 1 is never
implicitly migrated. With this flag, and in interactive session admission and
hooks (GH#36349), an un-enrolled schema-1 tree stays observe-only: a
`coverage-gap: schema-upgrade-required` diagnostic, no admitted generation, no
cleanup authority. OpenCode logs this gap for Bash, explicit `git -C`, bounded
commands and Write/Edit inside or outside the worktree base; command/canonical-write
policy still applies. Schema-1 markers or admission tables refuse; ordinary `enroll`
stays schema-2-only. Inspection and coordinated recovery: [REGISTRY.md](REGISTRY.md).

`enroll --path PATH` publishes a private `aidevops-generation.json` in the Git
administrative directory, not among worktree files. It contains a UUID and the
installation, canonical paths and directory inodes (marker format 2). Publication does not
overwrite another creator's marker. Repeating after an interruption between marker
publication and the SQLite transaction finishes registration with the same UUID.
`resolve-generation --path PATH` performs validation without creating metadata.
Closed admission, damaged markers and detected directory replacement are refused.
Format-1 compatibility and operation-local device checks are described in
[REGISTRY.md](REGISTRY.md). Device-renumbering tests simulate the identity comparison;
they do not establish native reboot/remount coverage on macOS.

The fingerprint neither excludes copied metadata/inode reuse outside cooperating
creation nor registers the creator's writer lifetime; it is not everlasting physical identity.

OpenCode's shell environment, bounded-operation supervisor, native launcher, Pulse script-routine
runner and release executor declare their own `AIDEVOPS_LIFECYCLE_RUNTIME_PID` and `AIDEVOPS_LIFECYCLE_SESSION_ID`.
The routine runner and release executor clear these when lifecycle is disabled, prerequisites fail
or the workload is private; automatic retirement is not expected then. Otherwise their trees become
eligible for registry retirement after they exit (GH#36494, GH#37365).
For a new path, the shared helper invokes `create-worktree`: it exclusively creates the directory, runs native Git,
captures the owner's start identity and binds it before returning the new tree.
Only successful controlled creation records a `created-worktree` event; enrollment or
admission of an existing tree cannot mint it. `prepare-cleanup` exposes the validated receipt as
`creation_verified`, not deletion authority, a PID-only liveness test or a legacy ownership lookup.
Independent launches replace inherited creator identity; excluded launches clear it.
Partial declarations fail without removal; missing declarations bind the creating shell for a fresh
path, not later writers, who need their own admission. Callers with pre-reserved directories
retain their creation path without controlled-creation provenance.
Failed construction retains partial results; repeating it cannot adopt even an empty existing directory.

Managed producers use `worker-lifecycle-state.sh` to enter the native launcher before execution.
Parent runtime/session identity is replaced; explicit generation/attempt requirements remain mandatory.
Post-completion callbacks run outside that identity; legacy receipts cannot replace registry creation, admission or retirement checks.

Claude creator integration is outside this rollout; standalone creators and unknown pre-enrollment
writers still prevent a claim of complete registered-owner coverage. Linux disposable-Git tests
cover creation, enrollment and native launch; portable reports do not qualify enrollment.

### Remaining rollout boundaries

These verified integration points (paths relative to `scripts/`) are not an exhaustive writer inventory.

| Boundary | Existing entry points | Required new-registry contract |
|----------|-----------------------|--------------------------------|
| Native creation | `shared-worktree-create.sh:worktree_create_registered` | Bind the declared runtime, or the actual creating shell; preserve partial results on failure |
| Existing-tree adoption | `worktree-helper-add.sh`, `dispatch-single-issue-helper.sh`, `pulse-dispatch-worker-launch.sh` | Verify the generation independently; never translate legacy ownership into proof |
| Runtime launch | `headless-runtime-invoke.sh`, `sandbox-exec-helper.sh` | Supply generation and attempt IDs from the new controller, with per-attempt retry semantics |
| Other creators | Release/recovery, scratch, workflow-sync and archive restore callers of `worktree_create_registered` | Cover their actual writer lifetime, not merely the short-lived creation subprocess |
| Removal consumers | `pulse-cleanup-worktree-removal-lifecycle.sh`, `worktree-helper-cmds.sh`, `pulse-temp-worktree-cleanup.sh` | Replace legacy ownership authority only after coverage and generation checks are proven |

Implement enrollment and identity propagation before switching cleanup consumers.
`open_generation` reserves an existing canonical directory, not a pre-creation lock
or persistent physical identity. Never use fresh UUIDs per launch, infer generation
from path equality or automatically reopen closed paths. Interrupted creation and
intentional path reuse need explicit recovery contracts; see [ABSENCE.md](ABSENCE.md)
for terminal absence reconciliation and fixed-path reuse recovery (GH#37706).

## Preparation and WIP preservation commands

The registry CLI provides three non-destructive operations:

- `prepare-cleanup --path PATH` validates the physical generation and reconciles its registered runs. Empty
  registrations and observation-only bindings report `coverage-gap`; active or unknown runs report `waiting-for-runs`,
  adding `detail: waiting-for-caller` when every unfinished run is an ancestor of the invoking command (still blocking:
  one runtime process can serve several sessions; GH#37022). Read-only git inspection of another tree (`READ_ONLY_VERBS`
  in `worker_lifecycle_command_targets.py`) admits no owner. These outcomes leave open admission open, so preparation
  cannot strand a newly created worktree before its first launch. Once all runs are ended, closure rechecks their exact
  set in the admission transaction; a racing new owner reports `retry-required` without closing admission. Successful
  closure is permanent. `registered-runs-ended` describes registered runs, not coverage of unregistered writers or
  permission to remove anything.
- `relinquish-session --path PATH --pid PID --session-id ID` ends only the caller's own run: the PID must be an ancestor
  of the command and the session ID selects one run of it (`relinquished`, `already-ended` or `not-owner`). Ending is
  permanent (re-admission of that session refuses with `session-owner-already-ended`) and never closes admission,
  archives or removes. Explicit `worktree-helper.sh remove` opts in (`WORKER_LIFECYCLE_RELINQUISH_CALLER=1`), relinquishing
  only on `waiting-for-caller` and retrying once; Pulse and release cleanup do not (GH#37432).
- `preserve-wip --path PATH --repo OWNER/REPO --base-branch BRANCH --output-root DIR` performs preparation, creates a
  WIP archive and verifies its captured payloads against the source fingerprint and retained base. `DIR` must already
  exist, be canonical, owned and outside the source worktree and its administration directory. Missing evidence or
  failed verification leaves the source intact.

`archive_path.validate_archive_path` is shared by preservation, retirement and both cleanup passes; it checks every component without following symlinks or changing permissions.
The root and descendant directories must belong to the current user and deny group/other writes. Root/intermediate mode 0755 is allowed; individual archives must deny all group/other access.
Ancestors must belong to root/current user and deny external writes, except sticky ancestors such as system temporary directories. Same-UID processes and administrators remain trusted.
These POSIX ownership/mode-bit checks do not evaluate extended macOS/NFSv4 ACLs; effective access must match the mode-bit policy for these guarantees to hold.
The archive producer remains unchanged. Unsafe paths prevent source retirement rather than triggering permission repair.

All three require `--state-dir` before the subcommand; none initializes/migrates state, reopens admission, removes worktrees nor consults
legacy ownership. Closure survives failure: do not use on trees needing more launches. Repeating preservation for the same
generation/content/destination rechecks the archive; old registry receipts are not current proof. Results retain `cleanup_authorized=false`
(preparation and preservation also `common_repository_required=true`).

Archives pin `refs/aidevops/wip-base/OPERATION_ID` through branch deletion/Git GC but
still need the common repository. Retain pins while dependent archives exist; neither
is retired automatically. Git/filesystem work stays outside SQLite write transactions;
only verified receipts publish transactionally.

## Explicit guarded retirement

`worker-registry.py retire-worktree` executes the registered-writer contract for
a **specified generation**, not whichever resource currently occupies a pathname:

```bash
python3 -E -s -B /absolute/path/to/worker-registry.py --state-dir /absolute/private/state retire-worktree --path /absolute/canonical/worktree --generation-id GENERATION_UUID --repo OWNER/REPO --base-branch main --output-root /absolute/private/archives
```

This unscheduled destructive command requires controlled creation, ended admitted owners, closed admission and
verified Git-only preservation, not enrollment alone. It neither consults legacy ownership nor deletes branches.

Configured `cleanup`/`cleanup-worktree` additionally recover missing creation receipts only after all bound runs
are admitted and ended, and admission is closed. `worktree-recovery-authorized` binds the physical directory, Git
administration and exact run set; it never fabricates `created-worktree`. The same archive, source-recheck, relocation
and retry protections apply. Empty/observation-only registrations, live/unknown runs and invalid existing creation receipts remain held.

The executor journals intent, then claims a private sibling via native `git worktree move`. Metadata/content must match
before native removal; never target the public name. Per-generation OS locks serialize controllers without SQLite writer
transactions across filesystem work. Archives/base pins remain. Explicit helpers inherit the lock descriptor, so after controller
death no other controller acquires it until surviving helpers close it (kernel descriptor lifetime, not process discovery).

Retry the same command/generation after interruption: relocation tolerates public-name reuse and completed removal
tolerates lost acknowledgements. Completion releases the path reservation; old-UUID retries never target a new generation.

Owner evidence gates relocation only: `prepare_cleanup` proves it before the private move; afterwards a run row that can never reach `ended` no longer strands the tree, while inode, marker and deletion-only checks still gate removal; no process census runs on the registry path (GH#40569). The legacy pass also enumerates private containers from the filesystem each apply pass, completing or terminally reporting each and never deleting an unjournaled one.

Incomplete Git updates, changed archives/private trees or uncertain outcomes stop with journal, archive and surviving data
retained. No repository-wide repair or unrelated metadata pruning runs. Git locks remain effective: relocation is not forced;
removal uses only the single force needed for archived dirty state. Ignored files are discarded with the worktree, never archived.

Limits scale with tracked index entries, read from the index header without spawning Git (`worker_lifecycle/helper_budget.py`, GH#41452): snapshot/archive/verify calls and their inner Git calls get 120 s plus 2 s per 1,000 entries (cap 900 s); native removal, which also unlinks ignored payloads, gets 300 s plus 8 s per 1,000 (cap 1,800 s).
`AIDEVOPS_LIFECYCLE_HELPER_TIMEOUT` / `AIDEVOPS_LIFECYCLE_REMOVAL_TIMEOUT` (seconds, 60-3600) replace the scaled values. A timeout reports retryable `detail=git-timeout` with the helper name and limit; tree and archive stay retained for the next pass.

A native removal of a multi-GB tree interrupted after its journaled start resumes
instead of stranding the private tree (GH#37326): identity, marker and handles are re-checked (no process census), a `.git`
link Git already deleted is restored from the plan-bound administration backlink, and no Git-visible path that still
exists may have changed (inode ctime) after the boundary journaled from before the final snapshot check (less one second
of clock slack; older journals use plan time), else it fails closed as `interrupted-removal-content-changed`. Admission
cleanup resumes one such removal per pass without moving its cursor; one that does not retire backs off like an archive
failure. The legacy backlog pass journals the same start checkpoint and boundary.

`tests/test_retirement.py` exercises real Git/CLI interruption and name reuse in disposable repositories; it does not qualify production scheduling or existing worktrees.

## Archive payload qualification

`tests/test_preservation.py` tests `scripts/worktree-archive-helper.sh` and new registry orchestration, not legacy controllers.
Private Git fixtures use an invalid legacy-state sentinel and unregistered `--verification-copy` restores;
they touch no production data, grant no cleanup authority, and the portable validator includes them.
Linux checks cover unpublished commits, independent staged/unstaged changes, binary edits, unusual filenames,
symlinks, corrupt payload rejection and late source changes. Round trips make the original path unavailable
while retaining its contents and common Git repository.

Untracked symlinks retain PAX modes/targets, not a umask-derived allowlist. Restore sets and verifies the mode
without following links; unsupported restoration fails without changing targets, normalizing permissions or modifying sources.
`untracked_symlink_modes` binds modes into verification; older fingerprints verify content only, not current preservation evidence.
Portable tests cross creation/restoration masks `022`, `077`, `002`, including dangling links and ordinary untracked files.

Ignored-file exclusion is deliberate; its test verifies policy, not a defect. WIP archives
are not full environment backups: they need retained base Git objects, and round-trip tests
do not prove recovery after common-repository loss. Evidence must name the WIP payload and
actual Git-object dependencies, never claim self-contained backup or preservation of excluded data.

### Compact deletion payloads

New non-merge archives with deleted files declare `deletion_policy: compact-v1`.
`deletions-v1.json` contains separate staged/unstaged lists of hex-encoded pathname,
Git mode and pre-deletion blob ID. Other changes remain in the existing patches.
Artifact hashes cover this file; verification rejects unsafe/duplicate paths and mismatched index identities.
Capture refuses gitlink deletions rather than publishing unrestorable submodule records.
Restore removes staged paths from index and working tree before the staged patch, then unstaged paths
only from the working tree before its patch. Untracked replacements come last; ignored files stay excluded.

Older archives retain their full-patch reader. Fingerprints are unchanged: local verification reconstructs
full diffs in memory against an isolated index, reducing storage but not all fingerprinting CPU/memory costs.
Capture and reconstruction pin default rename detection and pathname order, independent of local diff configuration.
Old archives are not automatically rewritten; retained Git base objects remain required for recovery.

## Preservation policy and executor invariants

An archive must preserve local commits and required Git objects, index/staging
state, unstaged modifications, deletions, non-ignored untracked files,
symlinks and executable modes. Submodules, external dependencies and unsupported
filesystem features must be handled explicitly or block the operation.

Honor Git ignore policy, including local configuration/databases: no filename exceptions
or content-based guesses may add ignored files. Exclusion is not a secret scanner; archives
stay local/private, with no automatic public push, PR or upload.

The executor must:

- Bind a durable operation ID to a verified physical generation and inventory.
- Close admission atomically with respect to every supported launcher, retaining
  that exclusion through final removal. A boolean or expiring lease does not fence
  uncooperative writers; full coverage and an enforceable no-writers contract are
  prerequisites. Unregistered/ad-hoc access remains outside that guarantee.
- Write the archive to a private temporary destination; check space and errors.
  Publish a durable receipt only after artifact integrity, unique-object coverage
  and captured-state checks. Cleanup uses `verify-local`: an isolated index and
  the retained common base, without a full checkout or common-repository `fsck`.
  Full restoration remains a format/recovery test; repository-wide integrity
  auditing is a separate operation, not a per-worktree cleanup prerequisite.
- Revalidate generation and content before removal; content changes, path reuse, lost
  exclusion or incomplete evidence invalidate the plan. Keep the original on archive,
  verification, I/O or disk-full failure; never delete it to make room for its own unverified archive.
- Resume idempotently after crashes: an interrupted archive is not a verified
  receipt; a verified archive with an existing source must be revalidated before
  removal; partial removal must be reconciled without touching a replacement
  generation. An archive must not depend on objects deleted with the source.
- Record retirement only after verified removal. Archive retention and deletion are
  separate policies, not implicit consequences of `ended`.

Keep slow filesystem/Git work outside SQLite write transactions; persistent exclusion
and revalidation provide safety, not one long transaction. This is local-host, not distributed SQLite.

## Registry-driven cleanup pass

`worker-registry.py cleanup` selects registered generations from the lifecycle database, not
filesystem age or legacy ownership records. It requires `--repos-config` and `--output-root`;
`--budget-seconds` and `--limit` bound the pass. The budget stops admitting candidates, not a
running filesystem operation; the caller keeps its hard watchdog.

Before a new retirement plan, the pass applies one fail-closed PR hold (GH#36851):
a tree whose branch name or HEAD commit matches an open PR in the configured slug
is held with reason `open-pull-request`, and a failed or malformed PR lookup holds
it with `pull-request-state-unavailable`. Holds are not failures and do not enter
quarantine. The lookup is one paginated call per slug per pass. A failed REST call
(including `gh` deferral, exit 75) falls back to complete GraphQL evidence: every
page, the whole fork chain, the same validation (GH#37385); failure there holds.
Checkouts without a remote have no pushed branch to protect and skip the lookup.
Planned retirements always resume; operator-targeted `cleanup-worktree`, `retire-worktree`,
`retire-enrolled-only` and `reclaim-unowned` keep their explicit-intent semantics.

Repository configuration defines scope only: `maintenance: false` or `local_only: true`
entries are excluded, and missing or detached canonical checkouts establish no scope. The
archive receives the canonical checkout's actual branch name, never a guess or commit ID.

Controlled-creation receipts use normal retirement. A missing creation receipt can
use the explicit recovery-evidence path above when all bound owners are admitted and
ended. Enrollment alone remains a coverage gap; live or uncertain owners hold the source.
Never-owned enrolled trees (no bound run or `created-worktree`) retire via `reclaim-unowned
--path P --repos-config C --output-root R` (GH#38405). Reclaim requires no process census (GH#41439),
nothing to lose (clean, HEAD in a remote) and an unchanged evidence fingerprint, then
journals `reclaim-unowned-authorized` (owner check, git state, references, fingerprint,
time) and closes admission in one registry transaction; a racing `admit-session` wins or
finds admission closed. A refused fact keeps the tree with admission open (exit 0, `status:
reclaim-refused` plus reason); otherwise it archives and removes, keeping the branch. The
legacy `retire-enrolled-only --confirm` path (GH#36516) stays until the legacy cleanup path
is removed. Retries use the recorded plan, including its archive root, and never redirect an
interrupted operation to a replacement at the public path. A private cursor rotates
candidates across bounded passes (not deletion authority); a pass lock prevents overlap.

Pulse's `cleanup_worktrees` calls this operation without initializing/migrating the
registry. Missing state/configuration or invocation failure never falls back to old
passes. Disposable tests exercise refusal and preservation/removal via the shell entrypoint.

`cleanup-worktree --path PATH --repos-config CONFIG --output-root ROOT` selects only that path's
validated generation, sharing the collector's policy/executor without adopting unknown trees or
scanning unrelated candidates. For an already moved source, use `retire-worktree --generation-id`
to retry, never guess from a missing public path. A linked tree without a marker or modern history
refuses with `detail: not-enrolled`; manual removal prints the operator-confirmed
[LEGACY-CLEANUP.md](LEGACY-CLEANUP.md) command (GH#36494). With modern history, the refusal is
`generation-marker-missing`: inspect metadata/history instead of using legacy retirement.
`worktree-locked` requires inspecting Git's lock reason; unlock the listed path only when the
lock is no longer needed, then retry. Neither refusal overrides the registry checks.

The shared native-removal compatibility entrypoint, manual `worktree-helper.sh
remove`, and the central/temp Pulse removal primitives use this targeted command.
Legacy proof, archive and force arguments cannot authorize deletion or bypass a
missing registry. Manual removal retains branches and external resources; their
cleanup is a separate operation, not an unverified path-based post-removal step.

Retirement runs no process cwd or fd census and has no privileged inspector:
[contract and operator cleanup](../reference/worktree-cwd-visibility.md).

Legacy candidate selectors still exist and may hold work before the registry gate;
this is not their removal, a Git-invocation inventory, or rollout qualification.

## Warm worktree pool (GH#41530)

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

## Coverage matrix

| Scenario | Evidence or remaining work |
|----------|----------------------------|
| Identity across exec; natural exit; zombie | Native process validator on qualified hosts |
| Hidden PID / permission ambiguity | Injected tests; real denial remains unqualified |
| Reboot, real PID reuse, generation-token collision | Not exercised by the current native validation |
| Duplicate events, conflicts, stale observations, concurrent writers | Existing registry contract tests |
| Crash before/after SQLite commit | Owned subprocess tests; not machine power-loss testing |
| One run with many worktrees; multiple runs sharing a process | Existing registry contract tests |
| Missing registration, mixed alive/ended owners, missing safety proofs | Simulated decision-table tests |
| Ended worker with unpublished local work | Archive/restore tests and disposable retirement CLI tests |
| Archive corruption, interrupted relocation/removal, public-name reuse | Disposable retirement integration tests; no production or power-loss qualification |
| Archive disk-full and interrupted restore | Fault qualification still required |
| Directory replacement, disappearance and symlink substitution | Native disposable-directory tests; operation-local only |
| Admission racing close; duplicate admission; closed-path UUID bypass | SQLite concurrency/transaction tests in isolated stores |
| Explicit launcher denial, native output/exit, retry, missing state, mismatched generation path, cwd independence | Real short-lived subprocess tests in disposable state |
| Real launcher admission racing removal; durable generation after restart | Launcher/generation integration tests still required |

## Integration and replacement

Ordinary OpenCode worker hooks register automatically; Pulse reconciles boundedly.
This excludes some interactive sessions, retries, private workloads and alternate
runtimes: maintain an explicit coverage matrix before enabling destructive behavior.
Logical sessions sharing a process need distinct run IDs; shared process liveness
cannot prove each session active.

Unregistered existing worktrees stay unresolved. A future adoption procedure must
establish fresh generation and exclusive admission evidence; it must not import
legacy claims as truth or infer death from age or missing records.

Rollout order: report-only policy, verified registration/generation coverage,
admission and writer exclusion, archive/restore qualification, guarded executor,
then removal of superseded lifecycle readers/writers/schedules. Existing archive
mechanics may be reused only after auditing them for hidden legacy dependencies.
Do not claim the legacy mechanism has been retired while it remains scheduled.
