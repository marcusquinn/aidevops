# Protected Linux process CWDs during worktree cleanup

The worktree removal guard must prove that no live process has its working
directory inside the candidate. On Linux, same-user `gpg-agent`, `sshd`, and
`sd-pam` processes can deny unprivileged `/proc/<pid>/cwd` reads. Their name,
parent, or apparent daemon role is not proof of their working directory. The
process observer therefore reports degraded visibility. This is **not a global
cleanup prohibition**: the removal guard also accepts the candidate's validated,
sealed managed-lifetime receipt as described below. Without that alternative
evidence it fails closed with `cwd-visibility-degraded`.

To see which processes currently cause this, run
`worktree-helper.sh recovery unreadable-processes`. It lists PID, sanitized
`comm`, review label, four UIDs (real,effective,saved,filesystem), and TID for
unreadable CWDs across all visible processes and threads, including foreign UIDs
(GH#40571). Match PID/TID to the native refusal. `foreign-review` means every
UID is foreign; the census may already exclude that task. Other entries use
`unprivileged-review`; unavailable UID fields are shown as `unknown`. A root-owned
`sudo` can retain the caller's real UID, so `/proc` ownership alone is not proof
that it is unrelated. Private thread CWDs are checked even if the leader's CWD
is readable. The listing never invokes sudo or the optional inspector, on any
platform, and never authorizes stopping a service or removing a worktree. An
empty CWD listing does not prove census completeness: FD-only denials or other
observation failures can still block retirement.

## Saved lifetime evidence: the rootless cleanup path

Diagnose the candidate's lifecycle **before** considering process permissions.
Managed workers persist their worktree identity and generation, boot identity,
systemd user unit, cgroup, invocation ID and completion evidence in the existing
worktree registry. The contract uses `ExitType=cgroup`, `RemainAfterExit=yes` and
`Restart=no`; completion must account for descendants, not just the main PID.
Sealing closes admission to that generation. A PID, process name, old start time,
or a merely present registry row is not a substitute for this contract.

Read-only entrypoints:

```bash
bash .agents/scripts/worktree-lifecycle-helper.sh report --summary
python3 .agents/scripts/worktree-managed-lifetime.py status /absolute/worktree
python3 .agents/scripts/worktree-managed-lifetime.py proof /absolute/worktree
```

`status` displays recorded evidence; `proof` validates it. Status exit 3 means
not enrolled, not idle. `no matching sealed generation` means the recorded state
or source identity does not meet the proof contract; it does **not** mean `/proc`
permissions must be changed. Do not manually mark a record sealed, backdate idle
evidence, or enroll a legacy tree retroactively to manufacture removal proof.

Two consumers already use this rootless alternative:

- `audit-worktree-removal-helper.sh`, `worktree_removal_guard`: after checking
  readable positive CWD matches, accepts `worktree_managed_lifetime_proof` when
  the remaining visibility is degraded.
- `worktree-recovery-lifecycle-helper.sh`,
  `_worktree_recovery_plan_process_state`: checks source, archive and bucket CWD
  matches first, then accepts the saved source-path/inode lifetime proof. The
  source may already be absent; its recorded physical identity must still match.

`worktree_lifetime_proof.py` owns receipt validation. A recorded `sealed` state
alone is not proof: invocation/completion evidence and, when present, the
restore-verified archive operation are also checked. An unusable scan is not
the supported degraded-scan fallback. A readable positive match always blocks.

For ordinary idle archival, the configured confirmed-idle window and independent
restoration checks remain separate gates. `running` is a registry lifecycle
state, not a claim that a process is currently consuming CPU. Inspect its launch
receipts and idle evidence instead of inferring activity from that label.
Legacy or unenrolled paths retain their existing conservative guards. Fix
missing producer enrollment or incomplete finalization at its owning lifecycle
transition; do not weaken the global process observer.

The provider may therefore continue reporting degraded visibility while eligible
managed worktrees are safely cleaned. Success means verified preservation and
removal for the candidate, not making every protected process CWD readable.
See `scripts/worktree-archive-helper.md` for archive and idle-window contracts.

### Reconcile recorded launches, not unrelated process CWDs

`worktree-managed-lifetime.py reconcile-processes /absolute/worktree` persists
completion of each recorded owner process by boot UUID, PID and process start
identity. Missing PIDs, reused PIDs and previous boots are distinct outcomes;
permission failures or malformed identities remain unknown. Completed launches
stay in history and are not polled again. Lock expiry does not complete a launch,
and a later admission does not erase earlier launches.

For a bounded registry scan, run:

```bash
python3 .agents/scripts/worktree_lifecycle_status.py reconcile-processes --limit 1000
```

The ordinary lifecycle `reconcile` operation also reconciles process completion
within its existing bounded, rotating batch. Writes use the registry transaction,
revalidate source identity and do not seal generations or remove data. Reports
show saved completions separately from fresh observations of unfinished launches.

Parent completion is not descendant completion. Managed user-service invocations
retain their existing completion contract. An observation-only legacy launch can
prove all its old processes ended after its recorded boot has ended; a missing,
empty or replaced cgroup during the same boot is insufficient. The resulting
legacy receipt is distinct from a systemd `InvocationID` receipt and still must
pass admission fencing, ownership, policy and archive checks. No reboot or service
stop is performed by reconciliation.

Legacy compact migration only preserves and compares data; its journal does not
clear degraded CWD visibility, manufacture lifetime evidence or authorize source
retirement. See [the migration contract](storage-lifecycle-worktree-recovery.md#explicit-compact-migration-no-retirement).
The separate [confirmed retirement](storage-lifecycle-worktree-recovery.md#confirmed-retirement-of-migrated-buckets)
transition reuses the existing process observer and saved lifetime proof. It checks
both original and claimed paths: a positive CWD match overrides a valid receipt,
and missing/invalid receipts under degraded visibility keep the transaction intact.
Neither planning nor retirement creates new lifetime enrollment.

### Compact producer evidence does not relax process guards

New recoverable captures use the [compact producer transaction](../scripts/worktree-archive-helper.md#recoverable-producer-transactions)
for all four existing callers. A verified journal or printed archive path is recovery
evidence, not proof that the source is idle or removed. Positive CWD matches, Git
locks, ownership and exact lease/lifetime rechecks still precede native Git removal.
`--force` does not bypass the process guard. Unsupported states retain the source;
there is no full-copy fallback and no new privilege or enrollment path.

Producer journals live under `.producer-transactions`, separately from historical
full-copy reservations below. Neither kind may be deleted to force a fresh attempt.
Code merge alone does not change deployed helpers or retire installed recovery data.

## Unprivileged NixOS adapter

On Linux with exact `ID=nixos` in `/etc/os-release`, process observation does
not invoke the privileged inspector. Selection is automatic with no opt-in flag.
The release file is parsed as data, never sourced as shell code. Other Linux
systems and macOS retain their existing observation paths.

The diagnostic reports `unprivileged-review` on NixOS. This does not prove that
a denied process is idle or unrelated. Readable CWD matches still block cleanup,
and unreadable same-user processes still produce degraded evidence. Existing
candidate-local lease, Git, terminal-PR and archive checks remain authoritative;
this adapter alone does not fix archive failures or authorize permanent removal.
Do not stop login/session services merely to silence the diagnostic.

Implementation boundaries:

- `scripts/worktree-process-policy.sh`: platform selection and inspector policy.
- `scripts/worktree-process-providers.sh`: shared procfs/lsof observation adapters.
- `scripts/worktree_process_proc.py`: Linux procfs collector using only Python
  stdlib, without per-process subprocesses; its `paths` scan is selected only on
  NixOS, its `cwdmap` serves the shared procfs loop, and both share the census
  attestation of privileged-session tasks (see the census section below).
- `scripts/audit-worktree-removal-helper.sh`: identity, ownership and removal guards.

Providers retain the existing stdout and exit-status contract: readable CWDs,
with status 0 for complete, 2 for degraded, and 1 for unusable evidence. Future
platform adapters must preserve uncertainty and positive matches rather than
duplicating or weakening removal policy. The modules are sourced through the
audit helper, not standalone cleanup commands.

Verification: `bash .agents/scripts/tests/test-worktree-removal-audit.sh`;
on non-FHS hosts set `AIDEVOPS_TEST_GIT_BIN` to the installed real Git executable.
Run the isolated suite with native Git first on its subprocess PATH: the agent's
Git shim can reject the suite's temporary race-injection wrappers before they
exercise late-lock protection. Do not change the interactive session's Git guard.
Run `worktree-helper.sh recovery unreadable-processes` for read-only host evidence.

The local verification matrix is native NixOS plus an unprivileged Ubuntu 26.04
LTS container. Install `python3`, `git`, `jq`, `lsof` and `sqlite3` in the disposable
container, mount the scripts read-only, and run the suite as a non-root user with
a disposable HOME. SQLite is required for the live lease test. This checks Ubuntu
userspace portability, not a separate kernel or a real macOS host. Do not add a
CI/CD matrix or change the other platforms' runtime selection for this rollout.

### Recovery reservation failures are separate from process visibility

In the legacy full-copy path on NixOS, a failed reservation emits `recovery-reservation-unavailable` with
`stage=reserve` in the cleanup audit log, before the existing aggregate archive
failure. This distinguishes an archive prerequisite from an actual copy failure.
External deletion of archive directories can leave retained attempt records
pointing to missing buckets. Process observation cannot resolve that storage state.

An existing `.archive-attempt-*.json` is not disposable cache. A missing bucket
fails validation with `archive bucket unavailable`; repeated cleanup cannot
repair it by waiting. Preserve the source and reservation, inspect historical
removal/retention evidence, and obtain an explicit recovery decision before
replacing an attempt. Do not silently reset reservations, recreate completion
markers, or claim that a newly captured source restores missing historical data.
The isolated archive-copy test covers this case and verifies that the reservation
and source remain intact without allocating another bucket.

Any operator-authorized one-time removal of stale records must use the existing
producer lock, validate record schema and identity-derived filename, and confirm
that the referenced direct-child bucket is absent immediately before mutation.
Permission errors and dangling symlinks are not absence. Retention transaction
state needs separate review. Preserve records for existing buckets and do not
delete source worktrees or create new snapshots as a side effect. This adapter
does not add automatic reservation repair or a new recovery command.

Recovery stores and their PID-based producer locks are **host-local**. Multiple
pulse hosts must use separate local stores/worktrees; sharing the recovery root
over NFS is not supported by this change. Cross-host task claims are a separate
boundary (see `cross-runner-coordination.md`); local process absence never proves
that a task on another host is inactive. GitHub App authentication is separate
work and is not introduced here.

## Optional privileged read-only inspector

`.agents/scripts/worktree-cwd-inspect.py` reads **one** process CWD. It accepts
only a numeric PID whose real UID is the invoking `SUDO_UID` and whose
effective, saved and filesystem UIDs are each that user or root (`0`). The root
allowance covers same-user setuid-root helpers, such as a FUSE mount's
`fusermount3 auto_unmount` watcher or an open `sudo` parent, which keep root
privileges but were started by the user
(GH#32871). Any other UID, including a root real UID, is another identity and
is refused. It verifies that the process identity remains stable during the
read, rejects control-character/non-absolute output, and neither edits files nor
authorizes deletion. The ordinary guard still checks the candidate, Git
registration/locks, ownership, process CWDs, and recovery requirements.

This is an **opt-in operator installation on supported non-NixOS Linux**, not
part of automatic setup and not a prerequisite for managed-lifetime cleanup.
Do not propose this installation when the operator has no privilege authority:

1. Review the inspector from a trusted release. Copy it to
   `/usr/local/libexec/aidevops-worktree-cwd-inspect` as root, with root
   ownership and mode `0755`. Ensure the executable **and every parent
   directory** cannot be replaced or written by the cleanup user; never grant
   sudo access to a script inside a writable Git checkout. Line 1 must name an
   absolute, root-owned `python3 -I` (never `/usr/bin/env`, which would follow
   the caller's PATH under sudo). If the host has no `/usr/bin/python3`, set it
   to `realpath "$(command -v python3)"` after confirming that file and its
   parent directories are root-owned and not group/other writable.
2. Using `visudo`, allow only the dedicated executable as root with
   `NOPASSWD`, restricted to the intended local user. Example sudoers entry
   (replace `operator` with that user):

   ```text
   operator ALL=(root) NOPASSWD: /usr/local/libexec/aidevops-worktree-cwd-inspect
   ```

   With no argument list, both sudo.ws and sudo-rs allow any arguments; the
   executable is the argument validator. Legacy mode requires exactly one
   `[1-9][0-9]*` PID; `--cwds PID...` applies that same per-PID read to up to
   4096 distinct PIDs in one call; the separately enabled reference mode below takes
   `--references PID CANDIDATE`. All refuse cross-user process reads. Do not add an
   argument pattern such as `[1-9]*`: sudo-rs (the default `sudo` on Ubuntu
   25.10+ and 26.04 LTS) rejects wildcards in command arguments and ignores
   the whole line, and sudo.ws wildcards match more than digits anyway (GH#34621).
   Do not use `""` either, which permits no arguments. Do not grant a generic
   `readlink`, shell, Python interpreter, or broad sudo command instead. Keep
   `SUDO_UID` managed by sudo, not caller-provided.

   Validate the file with the target host's own implementation before relying
   on it: `visudo -c -f <file>` must report it parsed OK with no warnings.
   `sudo --version` names `sudo-rs` when that implementation is active (on
   Ubuntu, `readlink -f /etc/alternatives/sudo` also resolves to
   `/usr/lib/cargo/bin/sudo`).
3. Verify an authorized protected same-user PID via
   `sudo -n -- /usr/local/libexec/aidevops-worktree-cwd-inspect <pid>` and
   verify a foreign PID fails. Avoid sharing CWD output if it contains private
   paths. Retry the **normal guarded remover**, not `git worktree remove
   --force` or direct filesystem deletion.

On supported non-NixOS Linux, the guard invokes the inspector only after a normal CWD read fails and the
process cannot be proved foreign or zombie. Uninstalled, rejected, timed-out,
or empty privileged reads retain `cwd-visibility-degraded`. No global `/proc`
permission or ptrace setting changes are needed. Revoke the sudoers rule and
remove the installed copy when privileged inspection is no longer needed.

Each capture pass first sends the remaining PIDs in `--cwds` calls of at most
4096 PIDs each (GH#38918), so N pending PIDs take `ceil(N/4096)` calls, each
validated on its own. Each PID gets the legacy checks and the legacy output, and a
refused or failed read is an opaque `F` line with no reason. The child arms a
five-second deadline and prints only a completed response, bounded by a
versioned header and a count trailer; the caller bounds the sudo wait to six
seconds and accepts the response only when every PID appears once, in order.

A timed-out batch, whether the caller's six-second wait (exit 124, for example
slow sudo or PAM) or the child's own deadline (SIGALRM, exit 142), makes no
per-PID calls and sends no further batches (GH#39335). Every link of it and of
later batches that still exists stays degraded (status 2), and vanished links
are skipped as before; one legacy call per PID would hit the same delay up to
5 s each. An installed copy older than this mode refuses `--cwds`. A refused or
malformed batch falls back to one legacy call per PID, so results are unchanged
until the operator reviews and reinstalls the inspector. On a Linux fixture with
106 protected same-user processes, one pass dropped from 106 sudo calls (about
3.9 s) to one (about 0.4 s).

### Registry full-reference inspection (separate opt-in)

Registry-proven retirement (`retirement.py`) no longer runs a process census
(GH#41439): `registered-runs-ended`, closed admission, the archive snapshot
comparison, inode/marker binding and deletion-only removal prove no writer and no
change, so an unrelated same-UID process such as `ssh-agent` cannot block it.
Unregistered writers are not inferred from cwd; a write after archiving changes the
snapshot and retains the tree.

Classes with no registry run history (never-owned, legacy inventory/cleanup/resume,
foreign) also run no process CWD or open-file census (GH#41439). Never-owned reclaim
checks no prior binding or creation receipt, clean remote-contained Git state and
an unchanged evidence fingerprint before closing admission. Legacy paths retain
their age, ownership/admission, work-preservation or reconstructibility checks;
foreign retirement requires a foreign unregistered marker and verified rescue or
clean-pushed proof. Identity binding, snapshot comparisons and journaled removal
remain; these paths do not provide a live-process guard.

After explicit operator review and installation of the updated root-owned inspector,
`AIDEVOPS_PROTECTED_PROC_INSPECTION=1` enables its `--references PID CANDIDATE` mode
for explicit diagnostic callers, not lifecycle retirement. This flag does not install
anything or grant privilege. The mode is disabled by default, on NixOS and during explicit
maintenance. It uses only the validated fixed inspector path and resolved trusted
sudo executable; no PATH-selected executable, interactive prompt or broad sudo fallback.

The inspector accepts only a canonical directory owned by the invoking user. It
rechecks process/thread start identities, the thread inventory and candidate identity;
it returns versioned `clear`/`held` evidence bound to PID, start ticks and directory
device/inode. It emits no CWDs, descriptor targets, arguments or environment data.
The child arms its own two-second deadline; the caller bounds the sudo wait to three seconds.
The caller validates the binding again. This is a fresh bounded census, not an
atomic snapshot, future-writer exclusion, reusable lifetime proof or deletion permit.
Unknown, partial, timed-out, mismatched or legacy-only output cannot establish that
references are clear. This optional diagnostic does not replace the lifecycle owner,
admission, preservation or repeated retirement checks.

Existing root-owned copies are not updated by a source merge or ordinary user-space
deployment. Review the expanded privilege scope before any operator-owned upgrade;
an older installed copy simply refuses the new mode. Do not invoke a source-checkout
copy through sudo. Remove the opt-in flag to disable reference inspection. Actual
protected-process verification and retirement require their own operation authority.

### Same-boot cleanup census (GH#38428)

Sealing a managed worktree during `worktree-helper.sh clean --auto` requires a
same-boot census with no references **and no uncertain tasks** for the invoking
UID. On shared Linux hosts, non-dumpable same-UID tasks such as `ssh-agent`,
`gpg-agent`, `sshd` session children and `(sd-pam)` hide their CWD and descriptors,
which used to leave every candidate uncertain. Skips now name the cause, with counts
and classes only, for example:

```text
Skipped <branch> - cleanup lease was not acquired: same-boot process census active or unavailable: status=available references=0 uncertain=2(nondumpable=2) excluded_nondumpable=3(pam-session-keeper=1,privsep-session=1,user-manager=1) privileged_census=inspection-not-enabled
```

`worktree_process_census.py` excludes an unreadable task only when
`worktree_process_attestation.py` proves, from facts the user cannot forge, that it
runs root-installed session code. A census running as root, or in a non-initial
user namespace, never attests a task:

- `user-manager`: the exec'd child of a root `systemd` PID 1 that PID 1 itself
  records as both `MainPID` and `ExecMainPID` of `user@UID.service` (read with a
  root-owned `systemctl` and an empty environment), unchanged across that query.
  Names, the user-delegated cgroup and root-owned executables are not evidence;
  without `systemctl` the task stays uncertain.
- `pam-session-keeper`: the first child of that manager, forked within five seconds
  of the manager starting and never exec'd.
- `privsep-session`: an unprivileged, never-exec'd child of a root `sshd` or
  `sshd-session`.

Process names alone never grant an exclusion: renamed, exec'd, re-parented or late
look-alikes stay `nondumpable` uncertain. Agents such as `ssh-agent` and `gpg-agent`
run user-controllable code, so only the root census below can clear them.

The removal guard and maintenance observer (`worktree_process_proc.py`, both
`cwdmap` and `paths`/`denied`) apply the same predicate (GH#39034): a denied
same-user process is excluded only when every thread attests, with the same
non-root, initial-namespace, PID-namespace and `hidepid` preconditions. A failed
precondition disables attestation, so denied processes stay degraded.
`python3 .agents/scripts/worktree_process_proc.py denied` lists only unattested
processes. A degraded guard result logs `worktree-degraded: … — cwd-visibility-degraded
— mode=recoverable-required`; only a final refusal logs `worktree-skipped`. The async
summary reports `refused=N skip_reasons=<reason:count,…>` (top five per worktree)
and `outcome=no-progress` when a pass refused candidates and removed or archived
none; the finished-worktree reclaim line adds `reasons=`. Since GH#41391 that
summary also counts the reclaim and observation-era refusal decisions, with any
path-free observation cause appended (for example
`proc-observation-unavailable/inspection-not-enabled`). On Linux, when such a
reason is reported, `aidevops cleanup report` names the cause, whether the root
inspector is installed and matches the deployed copy, and the opt-in section above.

With the reviewed inspector installed as above and
`AIDEVOPS_PROTECTED_PROC_INSPECTION=1` set, any remaining uncertainty triggers one
`--census CANDIDATE` call. The root inspector checks every task of the invoking UID
(CWD, descriptors, `PWD`/`AIDEVOPS_WORKTREE`) and returns only counts bound to the
directory device and inode, within its own five-second deadline. It refuses a `/proc`
from another PID namespace or a `hidepid`/`subset` mount rather than count a partial
view. Like the unprivileged census, it sees only its own PID namespace; processes in
other namespaces sharing a bind-mounted tree are outside both views. `privileged_census=clear`
resolves the uncertainty; `held` keeps the tree; any other value
(`inspection-not-enabled`, `inspector-unavailable`) leaves the original uncertainty
in place. An installed copy older than this mode refuses `--census` and keeps the tree,
so upgrade it through the same review steps. Do not stop session agents or relax the
census to clear a skip.

## Runtime verification on non-Linux hosts

Procfs observer changes (`worktree_process_proc.py`, `worktree_process_attestation.py`,
the lease census) need Linux runtime evidence. From any host with Docker run
`linux-procfs-runtime-check.sh --base <base-scripts-dir> [--forged]`. It starts a stock
Debian container, builds fixtures (root `sshd` parent with a setuid privsep child that
never execs, an unattested non-dumpable `gpg-agent`, optionally a forged `sshd`-named process under a non-`sshd` parent),
runs `denied`, `paths` and `cwdmap /proc` as UID 1000, and prints pid-normalised
base and head reports plus a diff to paste into `--testing`. It exits 1 with a clear
message when Docker is unavailable.
