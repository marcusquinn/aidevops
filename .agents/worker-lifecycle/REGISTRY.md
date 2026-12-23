# Explicit lifecycle registry

The registry tracks worker runs in a local private database and is the single authority
for retiring linked worktrees ([DESIGN.md](DESIGN.md)). It never modifies the legacy registry.
Tracking commands such as `register`, `bind`, `reconcile` and `status` never move or remove a
worktree. `cleanup`, `cleanup-worktree`, `retire-worktree`, `retire-foreign-worktree`,
`retire-enrolled-only` and `reclaim-unowned` do, once every guard passes ([CLEANUP.md](CLEANUP.md)).

`cleanup_authorized: false` and the stored `mode='observe-only'` are fixed compatibility values.
No result permits its reader to delete anything, but the registry itself does retire worktrees.
An un-enrolled launch is observe-only: it is recorded but supplies no proof for retirement.

## Commands

Run from `.agents/worker-lifecycle/`. Replace placeholders with explicit values.
State must live in a new directory under an existing canonical, user-controlled
parent on a local filesystem, not NFS or a shared-host volume.

```bash
python3 -B -m worker_lifecycle.registry --state-dir /absolute/new-private-state init --max-events 100000
python3 -B -m worker_lifecycle.registry --state-dir /absolute/new-private-state status
python3 -B -m worker_lifecycle.registry --state-dir /absolute/new-private-state register --event-id EVENT_UUID --run-id RUN_UUID --pid PID
python3 -B -m worker_lifecycle.registry --state-dir /absolute/new-private-state bind --event-id OTHER_EVENT_UUID --run-id RUN_UUID --generation-id GENERATION_UUID --path /absolute/worktree
python3 -B -m worker_lifecycle.registry --state-dir /absolute/new-private-state reconcile --limit 100
python3 -B -m worker_lifecycle.registry --state-dir /absolute/new-private-state enroll --path /absolute/linked-worktree
python3 -B -m worker_lifecycle.registry --state-dir /absolute/new-private-state resolve-generation --path /absolute/linked-worktree
```

Identifiers are canonical UUIDs, allocated once by the caller per logical event,
run and generation. Repeat delivery uses the same event ID and exact payload.
Changing a payload under the same event ID is a conflict. CLI `register` samples
live identity, so retrying that command after process exit cannot reproduce the
original payload. Use `ingest` with a saved envelope for exact retries, including
after the process exited. Durable producer delivery/outbox is not implemented yet;
do not pretend ingestion alone solves lost admission end to end.

## Removal attribution (read-only)

```bash
python3 -B -m worker_lifecycle.registry --state-dir /absolute/state attribution [--since ISO8601] [--path /absolute/worktree] [--json]
```

Uses `mode=ro` without the cleanup lock. Daily counts since `--since` (default 7 days):
`registry` = `worktree-retired`, `reclaim` = `reclaim-removed`, `legacy` =
`reconstructible-worktree-retired`. Each `worktree-absence-reconciled` lists its
earlier same-path removal or is **unattributed** (e.g. manual removal or
`worktree-helper.sh clean`, logged separately in `cleanup_worktrees.log`).
`restore-proof` identifies a producer's own verification copy only when its
post-removal receipt matches the sealed creation, slot and generation. It is not
a cleanup pass or preservation proof. No backfill. `--path` lists one path's
history; the report gives the earliest retained event and omits compacted events.

## Cleanup hold policy (GH#42174)

`worker_lifecycle/hold_policy.py` holds one table that maps each hold reason a
`cleanup` pass reports (the `reason` of a `held` result, otherwise
`status[/reason]`) to a re-check interval, a TTL and a TTL action:

| Hold reason | Re-check | TTL | TTL action |
|---|---|---|---|
| junk admission (`parent-retired`, see [ABSENCE.md](ABSENCE.md)) | — | 0 | reconciled when examined |
| `pull-request-state-unavailable` / `-unknown` (deferred network) | next pass | none | never counts toward a TTL |
| `open-pull-request` / `pull-request-open` | 6 h | 14 d | report |
| `pull-request-not-found` | 24 h | 7 d | retire (enabled by GH#42504: WIP ref verified first, trash grace) |
| `waiting-for-runs` / `runs-not-confirmed-ended` | 1 h | 7 d | report |
| `retry-required` | next pass | none | never counts toward a TTL |
| `persistent-agent-worktree`, `outside-maintenance-scope` | 24 h | none | — |
| `parent-missing`, `coverage-gap`, `preservation-unknown`, Git locks (`git_admin:*`), anything else | 24 h | 3 d | report |

The pass keeps per-generation state in the private `cleanup-holds` file next to
`cleanup-quarantine` (same atomic, bounded pattern): reason, hold start, last
check, accrued hold seconds, next check and an attention flag. Rows whose next
check is in the future are dropped before `--limit` applies and counted as
`hold_deferred`, so held rows no longer starve the rotation; an interrupted
removal is never deferred. A reason change restarts the hold. A reason that does
not count toward a TTL keeps the earlier reason and its accrued time, so an
unavailable PR lookup never ages a tree. Retired or reconciled rows are
forgotten; failures leave the entry to the quarantine's backoff.

When accrued time reaches the TTL the row is reported as `needs-attention`
(`needs_attention`, `needs_attention_reasons`) with its `ttl_action`; the expiry
removes nothing (`retire` contract: [DESIGN.md](DESIGN.md)). The schedule
only delays examination; an unreadable file means every row is examined. The
Pulse line `Lifecycle cleanup:` carries `needs_attention=<n>`, and at most once
per day `Cleanup needs-attention: <reason>=<count>,...` lists the reasons.

## Stable event ingestion

`python3 -B -m worker_lifecycle.registry --state-dir /absolute/new-private-state ingest`
reads one JSON object from stdin (at most 16 KiB UTF-8). The envelope fields are:

- Common: `schema: 1`, `type`, `event_id`, `run_id`.
- `type: register`: additionally `identity`, the unchanged capture result.
- `type: bind`: additionally `generation_id` and an absolute `path`.

Unknown fields, duplicate JSON keys, unsupported schema and producer-supplied
terminal observations are rejected. Registration must precede binding; an
out-of-order binding fails without saving its event, so delivery can retry it
after registration. No new PID observation occurs during replay: the historical
identity is stored as a claimed fact, then reconciliation checks its liveness.
This is a trusted, same-user producer interface, not authentication of arbitrary
JSON. No cleanup authorization can result from it.

Run identity here means a caller-assigned worker/session ID backed by one process.
Bindings are hypothetical and caller-provided. Paths are recorded, not inspected,
and generation IDs are not yet verified against Git/filesystem identity. Multiple
claims on the same generation are reported as conflicts, never forcibly resolved.
An unknown observation does not end a run. Shared-runtime session completion needs
an additional session protocol: process survival alone cannot settle it.

## Filesystem validation and diagnostics

`worker_lifecycle/filesystem.py` provides read-only checks shared by registry and
cleanup code; it never creates paths or changes permissions. `checked_directory()`
walks the directory chain using descriptor-relative, no-follow opens, rejecting
untrusted ownership and externally writable components. Trusted sticky ancestors
are allowed above the protected archive root, not at or below it.

`validate_private_path()` checks that chain and requires the final object to be
the expected type, owned by the current user, with no group/other permissions.
Ancestors need integrity, not 0700: an owned 0755 parent is valid. Compared with
leaf-only validation, unsafe ancestors now also cause a refusal. Explicit registry
initialization checks the parent chain before creating state.

`validate_archive_path()` keeps a separate policy: owned 0755 archive roots and
intermediate directories are valid; the final archive directory remains private.
The archive producer and SQLite schema are unchanged by these shared checks.

Filesystem refusals retain machine-readable `reason` codes and add
`filesystem_path`, optionally `filesystem_violation` and numeric `errno`, to local
CLI JSON. Cleanup's source-worktree `path` is not overwritten. Diagnostics do not
serialize arbitrary exception text, subprocess arguments or output. Private-path
absence remains `FileNotFoundError` for callers that initialize missing state.
These POSIX mode-bit checks trust the same UID and administrators; they do not
evaluate extended ACLs or sandbox hostile same-user processes.

## Persistence and recovery

- Initialization exclusively creates a 0700 directory and 0600 database. Existing
  directories are rejected, not repurposed. Failure may leave an incomplete private
  directory; later operations reject invalid identity/schema instead of resetting it.
- Application ID, schema version and `observe-only` mode metadata gate use of the database.
- WAL, FULL synchronous durability, foreign keys and a bounded busy timeout are
  explicit. On macOS fullfsync is requested. Supported storage must provide real
  local locking and durability semantics; no claim of protection against disk loss.
- Event append and state update share one transaction. An exception rolls both back.
- Observations occur outside writer transactions. A conditional version update
  rejects samples made stale by another state change. Terminal runs cannot revive.
- Each bounded pass checks readiness before processing rows, samples each distinct
  process identity once, and rotates unfinished runs by a scheduling cursor.
- Events have a UTC `recorded_at` timestamp generated at insertion, not a claim
  about when the producer performed the action. Sequence orders events; wall-clock
  changes are never used as evidence of process death.
- New-event admission stops at `max_events` (default and schema maximum 100,000).
  A store still at the original 10,000 default is lifted to 100,000 inside its next
  event write; `status` reports that effective limit. Other explicit limits are kept.
  Payloads are capped at 16 KiB; binding paths at 4,096 characters. Existing exact
  replays still succeed at capacity. No history is silently evicted, and a refused
  observation cannot partially change a run. Status reports capacity and last event.
  This bounds logical journal growth, not a byte-exact disk quota or filesystem WAL
  behavior under a stalled reader. SQLite disk errors remain explicit failures.
- Failed passes are reported. A full journal prevents new events, but unchanged
  observations can still refresh scheduling metadata. Unmanaged observe-only execution continues;
  mandatory admitted execution is refused when registration cannot commit.
  Archive-first compaction preserves evidence while recovering journal headroom.

### Journal retention

`compact` previews eligible events; `compact --apply` writes, fsyncs and verifies a
new private immutable checksum archive before inserting replay-conflict digest
tombstones and deleting journal rows in the writer transaction. Automatic
compaction uses the same path at 90% capacity or below three-event admission
headroom. Default retention is one day, configurable with
`AIDEVOPS_LIFECYCLE_RETENTION_SECONDS` (manual `--min-age-seconds` overrides it).
Each pass selects at most 1,000 ended-run events plus 1,000 generation events.

- Ended-run `register`, `bind`, `admit` and `observe` events are eligible after
  retention when no bound peer still owns their generation. Run/binding projections
  remain online; archived run replays cannot resurrect ended owners.
- `open-admission` events stay online as immutable admission-time evidence for
  cleanup-receipt retirement proof (`retirement_proof.py`).
- Generation `close-admission`, `created-worktree`,
  `retirement-removing` and `worktree-recovery-authorized` events are eligible only
  after both the event and its `worktree-retired` receipt have aged past retention,
  with no admission reservation (even closed) and no bound owner.
- `worktree-retired`, `retirement-planned` and `wip-preserved` receipts remain
  online: explicit retirement retries read the plan and preservation evidence
  before the final receipt. Absence reconciliation receipts remain online too;
  absence is not proof of retirement. Unretired/pending recovery events are kept.
- Legacy archive/removal-plan events use their matching archive path, not a
  generation ID. An aged `legacy-worktree-retired` receipt permits their retention
  only when the source path has no admission reservation or bound owner. The final
  legacy receipt remains online to fence repeated cleanup of replacement trees.
- Exact archived generation-event replays return duplicates without appending;
  conflicting payloads still raise `StoreConflict`. Unknown event types stay online.

Archives, digest tombstones, projections and retained retry/final receipts still
grow with history; this is journal headroom maintenance, not a total disk quota.

`LifecycleRegistry` stores state in `registry.sqlite3` in `observe-only` mode.
New stores use schema 2. Observation still accepts schema 1 without upgrading it;
other versions are rejected. The explicit `upgrade_schema()` API transactionally
adds the admission table to schema 1 and updates the version, retaining existing
events, runs and bindings. It never adopts historical bindings as admission proof.
After updating aidevops, the first Pulse reconciliation or registry CLI enrollment,
creation or session admission automatically backs up and upgrades schema 1 before
continuing. Both current schemas are supported by the updated clients. This is
an additive migration: live runs need not drain, and their records remain intact.
Repeated upgrades are no-ops. Older schema-1-only clients reject schema 2; do not
roll back to those clients or reset/downgrade live state.
Before that upgrade, OpenCode tool-owner checks retain their validated schema-1
observe-only compatibility path: unmarked linked worktrees report
`coverage-gap: schema-upgrade-required` without admission, enrollment or migration.
This applies to Bash (including explicit `git -C` targets), bounded commands and
direct Write/Edit, independent of the configured worktree base. Canonical-write
policy still applies. Use
`python3 -E -s -B "$HOME/.aidevops/agents/worker-lifecycle/worker-registry.py" --state-dir <state-directory> status`
for read-only inspection, replacing `<state-directory>` with the quoted absolute
state path; no upgrade is required for this compatibility path.
Schema-1 generation markers or admission state remain conflicting-state refusals;
coordinate recovery of conflicting state with all clients, without reset or downgrade.
Event envelope schema 1 is separate and unchanged. Admission requirements and
current integration limitations are documented in [CLEANUP.md](CLEANUP.md).

### Automatic and manual schema upgrade

`status` is read-only and reports `schema_version` and `upgrade_required`.
The same upgrade can be requested explicitly from the installed `worker-lifecycle/`
package, without waiting for Pulse:

```bash
python3 -E -s -B -m worker_lifecycle.registry --state-dir /absolute/private-state upgrade
```

An optional `--backup-dir /absolute/private-parent/new-backup` selects a new backup
directory. Otherwise a unique `schema-1-backup-UUID` directory is created inside
the selected registry directory, with mode 0700 and a 0600 `registry.sqlite3`.
SQLite's backup API includes committed WAL data. Integrity, foreign keys, schema
and installation identity are checked and the standalone backup is synced before
migration. One writer lock covers backup and migration, so competing writers cannot
slip records between them. Concurrent upgraders recheck the schema under that lock;
only the winning upgrader creates a backup. Lock contention can refuse an invocation
and is retried by a later ordinary Pulse tick or command.

Backup/migration failure refuses the requested operation and retains schema 1;
partial backup artifacts are retained for investigation, never overwritten. A
process interrupted after commit may already have schema 2; inspect `status` and
retry safely. Backups are evidence, not permission to restore an old database over
new writes. They are not automatically deleted. Pulse creates no absent store.
Previously unenrolled worktrees are not adopted by migration, and historical
bindings do not grant admission or cleanup authority. Only subsequent normal
enrollment establishes a generation under the existing identity checks.

Generation marker format 2 records the directory inodes alongside canonical paths,
installation and generation UUIDs. Device numbers may change between mounts and
are checked only by the live directory handles during each operation. Format-1
markers are interpreted in memory without rewriting them: valid nonnegative integer
pairs supply their inode components, while every other identity field and the Git
backlink must still match. Closed admission stays closed. This is cooperative
protocol identity, not proof against copied metadata, volume clones or inode reuse.
Older clients cannot read format 2; coordinate clients before new enrollment.

The store is not a trust boundary against malicious same-user code. Installation
UUIDs must not be cloned onto another host; host binding/migration is not enforced
in this prototype. Never use these caller-supplied identities as deletion proof.

## Verification and next boundary

Existing unittest tooling verifies duplicate/conflicting events, transaction
rollback, natural process observation, stale-version rejection, shared processes,
concurrent duplicate writers, and real owned-process crashes before/after commit.
Tests use disposable stores, never production data. Crash tests are not power-loss
or disk-full simulations. The latest native evidence is linked in
[COMPATIBILITY.md](COMPATIBILITY.md). Each report applies only to its recorded
artifact and environment.

Before treating collection as complete lifecycle evidence: implement durable
launch-boundary event delivery, session completion semantics, physical generation capture,
host/context binding, retention and bounded scheduling. Until then, a tracking record
alone never justifies cleanup: retirement needs the enrollment, admission and preservation
evidence described in [CLEANUP.md](CLEANUP.md).

## Automatic pre-exec observation

`worker-launch.py --state-dir STATE --worktree WORKTREE -- NATIVE_COMMAND ...`
automatically validates and admits a generation registered by the new enrollment
protocol. Without such enrollment it records a hypothetical binding. Both paths
capture the launcher's own process identity and then use `exec` to
replace itself with the native command. PID and start identity survive exec;
native stdout, exit status and signal handling are not proxied by a supervisor.
This records an attempted launch, not proof that exec or the AI task succeeded.
If the native command spawns a separate runtime rather than execing it, that child
is NOT tracked. No cleanup decision may use the wrapper's completion.

The OpenCode and Claude launch paths enable lifecycle checks by default on
supported Linux/macOS installations, independent of systemd or launchd. Both
require an explicit work directory, matching the public `run --dir` contract;
inherited cwd is not used to infer resource ownership.
The default private state is `~/.aidevops/.agent-workspace/worker-lifecycle`;
when `AIDEVOPS_WORKSPACE_DIR` is set, its `worker-lifecycle` subdirectory is used.
`AIDEVOPS_LIFECYCLE_STATE_DIR` optionally overrides the path, not activation.
For a persistent host-level override, put the desired registry directory on the
first line of `~/.config/aidevops/lifecycle-state-dir` (a regular file owned by the
current user, not a symlink). Both worker launchers and scheduled Pulse services
read this same file at runtime; no plist/systemd environment override or service
restart is needed. The location deliberately uses the user's home, not
`XDG_CONFIG_HOME`, which a scheduled service may not inherit. Precedence is the
explicit `AIDEVOPS_LIFECYCLE_STATE_DIR` environment override, then this host file,
then the workspace/default path above. For matching reconciliation, use the host
file rather than a worker-only environment override. The file contains path data,
never shell code; spaces are preserved and expressions are not evaluated. Use an
absolute path or a literal leading `~/`; relative host-configured paths (including
option-like values such as `-registry`) refuse launch rather than leaving native
execution unwrapped. An empty/unreadable file or inaccessible parent directory
also refuses launch instead of silently selecting a different registry.
Only a confirmed absent setting permits workspace/default resolution.
Remove the file to restore workspace/default resolution, after draining the old
registry as described below.
The launchers and Pulse expand a literal leading `~/` in either setting using
the current user's home directory; no shell expression evaluation is performed.
Agent installation prepares the framework workspace before bundle activation and
exports its canonical path to subsequent setup steps. It does not create the
private registry. An explicit custom state path still requires an existing,
canonical parent. Each machine uses its own local state: do not share or copy
this database between hosts. Linked worktrees copied by a machine migration or
restore refuse with `generation-directory-mismatch`; rescue their uncommitted
work with `worktree-rescue-helper.sh` per `../reference/machine-migration.md`.
With lifecycle observation explicitly disabled, workspace preparation failures
produce a warning without blocking bundle activation.
Both hooks pass `--initialize`: after platform readiness, the first launch creates
the private store. Concurrent initializers briefly wait for the winning initializer's
commit. Existing state is validated, never replaced, migrated or repaired; interrupted
initialization refuses launch and requires explicit investigation.
Direct CLI calls without `--initialize` still require an initialized store.
The bare hook comes after the existing sandbox-required guard. For sandbox execution, the
launcher supplies a worktree hint via `AIDEVOPS_LIFECYCLE_WORKTREE` to
`sandbox-exec-helper.sh`; it is not added to the child's env allowlist. Original argv
passes normal admission before the exec shim is inserted inside env clearing, egress
containment and optional seatbelt. Protected/private workloads are excluded from
observation. Their native guard permits only an unregistered worktree; it does not create
state or record private runs. An enrolled or marked worktree cannot bypass admission
through private mode or observation opt-out. Never disable sandbox policy to exercise
observation. No producer queue is enabled or shipped; durable delivery is a later boundary.

The hooks start the native gate with `python3 -E -s -B`. They resolve the Python
executable and check launcher bootstrap with `--help` before wrapping the command. An
unavailable entry or incompatible interpreter refuses execution with status 75. The same
resolved executable is used after sandbox environment clearing. Python-specific
environment variables and user-site customization cannot alter observer startup; these
flags do not remove variables from the native command's environment. The installed
interpreter and system packages remain trusted. Interpreter/bootstrap failures before the
handler is entered are not fail-open; the wrapper does not retry a native command whose
execution may have begun.

Only after a successful lookup confirms an unregistered, unmarked path may an
observation failure print `observation-gap` and still exec the native command.
Unknown registration, failed bootstrap, or a marker belonging to a different
registry refuses execution. The launcher uses `register_attempt` to commit registration and
its initial binding together. A binding error, capacity failure or crash before
commit leaves neither event nor projection from that attempt. Database lock waits
are bounded per connection: 15 seconds by default, set with
`AIDEVOPS_LIFECYCLE_BUSY_TIMEOUT_SECONDS` (0-60; invalid values raise
`invalid-busy-timeout`), so a brief writer is absorbed by SQLite itself and a stuck
writer still fails closed (GH#41346). Startup
latency is not zero. Initialization retries have a 2-second deadline checked between
attempts; an in-flight SQLite wait can extend that deadline. The reads that precede
admission (generation enrollment and installation id) each retry contention for
their own admission-wait window instead of denying on the first lock, so the
worst case before denial is four windows plus SQLite busy timeouts for automatic
discovery (the enrollment lookup adds one) and three for explicit admitted launches.
Invalid busy-timeout configuration is a hard denial, never contention. Admission to a
reserved generation retries only writer contention (`database-locked`) for up to
30 seconds, `AIDEVOPS_LIFECYCLE_ADMISSION_WAIT_SECONDS` (0-300; invalid values deny).
Each retry is the complete idempotent admission transaction: a closed generation
still denies, and a committed earlier attempt replays without executing again.
Each retry logs `admission-retry`; contention past the deadline exits 75 as before
(GH#36921). The headless runtime classifies exit 75 with an
`admission-denied ... category=contention` line as `admission_contention`: the
child never started, so the issue is requeued as a not-launched deferral with no
fast-fail increment and no provider backoff. Other denials, such as
`incomplete-or-excluded-context`, stay hard `local_error` failures (GH#41346).
The registry CLI's `enroll` and `admit-session`, and the admission
and provenance write after `create-worktree`'s `git worktree add`, wait under the
same bound and variable and log `contention-retry`; contention past it still
refuses with `database-locked` (GH#38086). The detached bounded-operation
supervisor waits under the same bound and variable, measured from its first
attempt, retrying only `database-locked` with 0.5-4 second backoff before
refusing with exit 75; the
synchronous Bash/Edit/Write hook admission is unchanged (GH#38158). No scheduler or persistent
global environment is installed. Set `AIDEVOPS_LIFECYCLE_DISABLED=1` to disable launch
observation and Pulse reconciliation; preserve the store. This is not permission
to run on enrolled worktrees without admission. Observation on unregistered paths
remains best-effort: journal capacity is unchanged, and full stores report gaps
rather than deleting evidence.

### Changing or removing the host setting

Pulse observes one selected registry at a time; changing the path does not migrate
records or keep reconciling the old store. Before any cutover (including removing
the setting to return to defaults):

1. Pause new worker dispatch through the existing scheduler controls, keeping the
   old setting in place. Let existing workers finish normally; do not kill them or
   disable lifecycle observation to force a drain.
2. Reconcile the old registry while it is still selected. Allow normal Pulse ticks
   or invoke the existing CLI from the installed `worker-lifecycle` package:
   `python3 -E -s -B -m worker_lifecycle.registry --state-dir OLD_ABSOLUTE_PATH reconcile --limit 100`.
   Each invocation is bounded, so a large registry may require multiple passes.
3. Inspect the same old registry with
   `python3 -E -s -B -m worker_lifecycle.registry --state-dir OLD_ABSOLUTE_PATH status`.
   Do not switch while any runs remain unfinished (including `alive` or `unknown`);
   investigate unknown identities rather than treating them as ended. Draining
   records never grants cleanup authority.
4. With dispatch still paused and the old registry drained, change/remove the
   host setting. Remove conflicting per-process overrides, confirm the new path
   has its required canonical parent, then resume dispatch. Verify new launches
   and Pulse use the same selected registry. Keep the old store intact as evidence;
   do not copy, merge, delete or repair it as part of this configuration change.

### Periodic reconciliation in Pulse

Normal Pulse invocations call `_pulse_reconcile_worker_lifecycle` from
`pulse-wrapper-cycle-gates.sh` before refill, busy, idle and rate-limit early exits.
This local pass is independent of new dispatch work or GitHub availability. It uses
the same state-path precedence as the launchers and requires an absolute state path.
Dry-run, canary, private-workload and lifecycle-disabled invocations skip it.

Each pass considers at most 100 unfinished runs, using the registry's 5-second
cooperative budget and a portable 10-second outer timeout. Existing cursor/version
checks preserve fair batch rotation and reject stale concurrent observations.
Unchanged `alive` or `unknown` results refresh only the optimistic version and
rotation cursor, without appending journal events or replacing prior evidence.
The cursor is a scheduling ordinal, independent of journal sequence numbers.
First observations, changed results/reasons and terminal transitions remain
journaled. Explicit event ingestion retains its existing replay contract.
No store is created by a tick. Missing state is a no-op; invalid state, unavailable
runtime, capacity exhaustion and timeouts are logged without blocking Pulse or
replacing evidence. Unknown process observations never imply termination.

After a worker exits, its record becomes `ended` on a subsequent successful pass,
not through an immediate exit callback. With Pulse stopped there is no periodic
reconciliation. This adds no daemon or scheduler, never signals workers, and does
not change legacy ownership or `cleanup_authorized=false`.

### Atomic attempt contract

`LifecycleRegistry.register_attempt(run_id, identity, generation_id, path)` uses
the existing database and schema, not an outbox or another service. It appends the
existing `register` and `bind` events in one transaction. Their event UUIDs are
UUIDv5 derived from the run UUID with the fixed names `register` and `bind`.
They are idempotency keys, not authentication or secrecy. Retrying requires the
same run ID and unchanged identity, generation ID and path; changed payloads fail.
Exact replay after commit (including after an ended observation) does not change
the run version or revive a terminal run. Two event slots are required for a new
attempt; insufficient capacity rolls back both writes. Existing CLI `register`,
`bind` and single-envelope ingestion remain separate operations, not atomic pairs.

Resolve the worktree path and capture process identity before acquiring the write
transaction. A committed attempt is process evidence plus a hypothetical binding,
not successful exec, application readiness, job completion or no-writers proof.

| Failure point | Result |
|---------------|--------|
| Before commit, including after both SQL writes | Transaction rolls back; no partial attempt |
| After commit, before acknowledgement | Exact replay retains one event pair and binding |
| After commit, before exec | Attempt remains recorded; native launch is unconfirmed |
| Native exec fails | Existing diagnostic/exit status reports failure; recorded attempt remains |
| Registry unavailable | Observe-only launch continues with a coverage-gap diagnostic |

The wrapper allocates a fresh run ID per invocation. It does not persist a retry
request outside the registry or retry native execution; store-level idempotency
does not guarantee capture when storage is unavailable. An observe-only launch may
continue with a coverage-gap diagnostic. Explicit admitted launches instead refuse
execution when admission cannot be confirmed. Neither mode provides an atomic
transaction spanning SQLite and exec. Universal mandatory admission remains a
separate rollout requiring authorization and acceptance tests.

Before admitted native execution, the launcher consumes
`AIDEVOPS_LIFECYCLE_RUN_ID` and `AIDEVOPS_LIFECYCLE_GENERATION_ID`: neither is
inherited by the command. All other environment variables remain unchanged.
A nested launcher must obtain a fresh admission attempt rather than replay its
parent's IDs. This does not establish descendant containment or writer coverage.

The existing tests include actual owned-process crashes before and after commit,
concurrent replay, conflicting bindings and full-journal launch continuation.
See [COMPATIBILITY.md](COMPATIBILITY.md) for tested artifact fingerprints,
environments and remaining limitations.

For a controlled experiment, initialize a dedicated store and set
`AIDEVOPS_LIFECYCLE_STATE_DIR` to its path for ONE already-approved ordinary worker invocation, then run the
explicit `reconcile` and `status` commands above. Do not invent a new worker task
or bypass its normal admission guards. Check the registration/gap log and compare
the runtime's PID, exit and output with the ordinary launcher evidence. The shell
`worker_pid` is NOT the runtime identity: it names a supervisory subshell.

The registry tests exercise live identity across exec, natural exit,
unavailable/full storage and preserved native exit/output. Native macOS AI-worker
and sandbox launcher checks remain separate and unverified. Passing these tests
does not validate Pulse issue dispatch/claim transfer, every egress backend,
protected workloads, automatic scheduling or long-term reliability.
