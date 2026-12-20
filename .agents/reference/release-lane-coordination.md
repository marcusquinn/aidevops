<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2026 Marcus Quinn -->

# Release-lane merge coordination

## Publisher isolation, not a merge freeze

GH#31472 replaces the exact-tip merge fence introduced by GH#31377 with
immutable snapshot releases. Ordinary PRs may merge in every release phase,
including failed or unavailable publication state. Their existing collaborator,
review and exact-head CI checks remain mandatory. Merge queues are not a
dependency of publisher reservation.

The remote lane still serializes **release publishers**. Competing sources
cannot reserve another version, overwrite the active transaction, replace a tag,
or bypass publication authorization. Source ownership and compare-and-swap
fencing remain independent of main branch activity.

## Snapshot contract

1. After publisher reservation, fetch main and select its commit SHA. Pin that
   SHA and the baseline release tag name, tag-object SHA and peeled commit using
   the lane's ownership token before worktree creation or source discovery.
2. Build the detached worktree from the pinned SHA, not a subsequently refreshed
   `origin/main`. Reclaimed reserved retries reuse the same pin and baseline.
3. Verify the baseline tag through GitHub's signed-tag identity and derive the
   merged-PR manifest over the immutable baseline-to-snapshot range. For each
   first-parent commit, verify GitHub's introducing-PR association and its merged
   tip within the range. Rebase-merged commits deduplicate to one verified PR.
   Unknown, unmerged, foreign-base, conflicting, or incomplete records stop
   publication rather than silently omitting changes.
4. Include all those merged PRs automatically after explicit release consent.
   An explicit `--expected-sources` remains an exact integrity assertion, not an
   allowlist that silently drops other merged changes.
5. The signed bump tag binds the source SHA, full manifest, and
   `Aidevops-Snapshot-Base`. Its release commit stays a direct child of the
   snapshot. A protected-main integration PR preserves that commit and normal
   merge gates; it never rebases or retags the published artifact.
6. A cryptographically verified snapshot tag may publish after main gains a
   different descendant tree. The tag must still be reachable from main, and
   package publication repeats provenance verification. Deployment uses the exact
   tag, not the current main tree. Later PR merges are included in the next release.

The baseline can be a signed bump commit preserved as a merge's second parent.
The range excludes all commits already reachable from that baseline; it does
not require the tag itself to be on main's first-parent chain.

## Bounded recovery owner

Existing release reconciliation remains the recovery owner. Historical tags
without snapshot provenance retain their original direct/aggregation semantics
and exact-tree protected-publication check. Never reinterpret or rewrite them
as snapshot releases. A failed legacy lane may still require its authorized
owner to complete recovery, but it no longer freezes ordinary PR merges.

For a stale, open, reviewed aggregation, the existing
`aidevops release refresh-aggregate STALE_AGGREGATION_PR` operation performs one
bounded successor transaction in `scripts/full-loop-release-aggregate-recovery.sh`:

1. Verify the reviewed manifest against reserved intent and the current main tip.
2. Allocate/reuse one lane-CAS successor slot and deterministic exact-tip branch.
3. Create/reuse one draft metadata-only PR with immutable source trailers.
4. Stop for independent review and guarded merge. It neither publishes nor
   recursively creates successors. A changed tip or competing transaction must
   be reconciled, not overwritten or retried in an unbounded loop.

The already-authorized release owner uses `recover-aggregate` only with validated
source evidence and its existing publication authority. An implementation brief
does not grant that authority. Never mutate an already published immutable tag
to repair drift. A terminal receipt releases the publisher lane through the
existing finalization contract.

## Executor liveness and abandoned reservations (GH#31464)

An active publisher lane is **not** evidence of an active release executor. Status
and competing-release diagnostics report `RELEASE_EXECUTOR` separately: `live`,
`dead`, or `unknown`. A matching host digest, PID and process start time establish
local process identity; a reused PID is not the original executor. Foreign hosts,
legacy records, missing dependencies or permission failures remain unknown.
Process liveness alone does not prove useful progress; retain phase/PR evidence.

New reservations record an executor and the `fenced-prepublication/v1` contract.
For an untouched `reserved` lane older than the existing five-minute grace period,
with a verifiably dead local executor, no tag, no terminal receipt and no recovery
transaction, the write-authorized recovery operation is:

```bash
aidevops release recover-reservation SOURCE_PR
```

It re-reads remote state and verifies write authority, then uses the existing
compare-and-swap to persist `abandoned-prepublication` and make the lane inactive.
It does not publish, alter tags, or change the source PR's release receipt. A
concurrent transition to preparing/adoption wins the CAS and blocks recovery.
The publisher must enter preparing successfully before invoking publication.
Competing release starts use the same bounded recovery for eligible reservations;
ordinary merge guards do not read or mutate publisher ownership. Status remains read-only.

If release preparation refuses before entering `preparing` (including an
expected/observed source mismatch), the exiting executor releases its own untouched
reservation immediately with the same `abandoned-prepublication` receipt. This
owner-only path re-reads the lane, requires the operation token and exact local
host/PID/start identity, and uses CAS; it cannot release another live executor,
foreign/legacy ownership, recovery state, or a concurrent `preparing` transition.
It performs no publication or tag mutation. After successful cleanup, retry the
authorized same-source release command without waiting. If the abandoned lane has
a pinned snapshot and persisted authorization, the retry preserves that snapshot,
baseline and authorization audit even if ordinary merges have advanced `main`.
Omit the optional expected-sources assertion or supply the original exact manifest;
a refreshed `release sources` preview describes current `main`, not permission to
repin the abandoned snapshot. A different manifest is refused before version/tag
mutation. Acquisition validates the modern abandonment proof, retains the pin and
prior receipt, and rotates executor ownership through the existing remote CAS.
Conflicting artifacts, recovery transactions or mismatched authorization refuse.
If an executor dies without this cleanup, the ordinary dead-owner grace still
applies; status prints the reservation timestamp and guarded recovery command,
not a `patch` retry that cannot resume the reserved lane.

Age alone never unlocks a lane. Live/recent reservations, legacy/foreign owners,
publication phases and aggregation recovery are not automatically released. A
competing authorized release may instead finalize a `remote-publication` or
`exact-tag-deployment` lane when its local executor is verifiably dead and its
exact tag is published on GitHub, npm and Homebrew. It calls the existing
source-PR reconcile path, which checks the persisted authorization and uses
compare-and-swap writes. Only an inactive lane with a terminal receipt lets the
new release proceed; unknown ownership, partial publication, failed or deferred
reconciliation, and lost races still refuse the competing start. This does not
free a publication lane without verified finalization or grant new publication
authority.

A stale `preparing` lane is resumable only by the exact same authorized source and
increment when the local executor is verifiably dead, its deterministic detached
worktree remains isolated at the pinned snapshot, no release process survives,
the persisted source manifest still matches, and the intended tag, protected
release branch, GitHub release, npm version, and Homebrew version are all proven
absent. The publisher rotates the operation token through the lane compare-and-swap,
retains durable `preparing_recovery` evidence, and restarts from a fresh copy of
the pinned commit; lookup uncertainty or any existing artifact refuses recovery.

### Foreign-host preparing recovery (GH#41580)

`aidevops release recover-reservation SOURCE_PR` also accepts a foreign-host
`preparing` attempt with the **`fenced-preparing/v1` launcher contract**. Every
lane write renews `lease_at`; recovery requires a lease at least **two hours
(7,200 seconds)** old. Only a missing lease falls back to `updated_at`; malformed,
null, future or fresh timestamps refuse. The caller must have repository write
authority and a stable host digest different from the recorded executor.

All seven remote artifacts must be proven absent: the recorded `intended_tag`,
`refs/aidevops/release-tags/<tag>`, `chore/release-<tag>-provenance`, its PR (open
or closed), the GitHub release, the npm version and the Homebrew version. Network,
authorization or lookup uncertainty refuses. Recovery CAS-rotates the operation
token, marks the lane inactive with `abandoned-prepublication`, and records the
observed head, caller digest, lease age and absence proofs in `foreign_recovery`.
Only the recovery CAS winner may send the source-PR comment; a retry checks its
trusted-author marker instead of posting again. A missing marker after an
interrupted/uncertain notification reports `RELEASE_RECOVERY_NOTICE=unconfirmed`
without undoing recovery or risking a duplicate POST. This operation never
publishes or grants publication authority.
Same-source retries retain the reviewed snapshot; competing authorized releases
can acquire the inactive lane through the ordinary acquisition path.

The contract is asserted only by the new launcher, which must CAS from
`preparing` into **`publication-committing` before invoking version-manager**.
Recovery and that claim compete against the same remote head: if recovery wins,
the late original executor cannot launch its child; if publication wins, foreign
recovery refuses, even when no artifact exists yet. A crash after the publication
claim requires reconciliation, not automatic abandonment. The intended tag is
derived from the pinned snapshot and the authorized increment before claiming.

**Historical preparing lanes cannot be upgraded in place.** Their pinned
version-manager can create publication artifacts before the parent's next token
check. Absence checks alone cannot stop that old executor waking after recovery.
Consequently, a missing launcher contract (including the original #41508 attempt)
still requires the existing owning-host recovery path. Timestamp fallback never
confers the new contract or makes a legacy executor safe to recover remotely.

### Claimed-then-failed fenced attempts (GH#41636)

The claim writes `tag` before version-manager runs. When version-manager then
exits non-zero, the parent writes `reconcile-required` and keeps that tag, so
`tag` alone proves nothing was published. The executor host's authorized
same-source retry (`aidevops release <type> <pr> incremental`) treats
`phase == reconcile-required`, `preparing_contract == fenced-preparing/v1` and
`tag == intended_tag` as a failed pre-publication lane only when all of these hold:

- the recorded executor is observed dead on this host;
- the failure evidence's `attempted_tag` equals the lane tag;
- the remote tag, GitHub release, npm and Homebrew versions are absent; and
- the staging ref, the `chore/release-<tag>-provenance` branch and every PR from
  that branch are also absent.

The reopen CAS rotates the token, nulls `tag`, drops `intended_tag` and
`preparing_contract` (kept as `prepublication_recovery.fenced_claim_tag`), and
re-arms a fresh contract on the next launch. A lane still in
`publication-committing` (a crash rather than a failed exit) remains
reconcile-only. Without a signed tag there is nothing to reconcile.

If the original host has the verified signed snapshot and the protected branch
was pushed before the publisher stopped (GH#42742), run `aidevops release
reconcile <source-pr>` there. Only an exact fenced claim with a dead executor,
no surviving process, unchanged authorization, absent publication channels,
no staged ref and no PR qualifies. Reconciliation verifies the branch against
the signed commit or its clean merge into main, pins the head through the
preserved-tag CAS and queues the normal protected PR. It never starts a new
bump, abandons the claim or replaces a mismatching branch.

If a failed publisher already staged the signed envelope but never created a
PR (GH#43378), use the same `reconcile` command on the original host. A tagged
`reconcile-required` lane needs both fences, the exact local failed attempt
for that source and snapshot, the byte-identical staging envelope, and the
signed release commit itself as branch head, in addition to the normal
owner, manifest, signature, channel and no-PR checks. An absent staging ref
or a different head is not evidence for this path. Never delete either ref.

The publisher can also stop after signing locally but before pushing anything,
for example when a runtime bundle refresh retires the plugin generation that owned
its bounded operation (GH#42808). Run the same reconcile on the original host.
When there is no earlier pinned head and the staging ref, protected PR and
release branch are all proven absent, recovery pins no head and the preserved-tag
claim queues the normal protected PR from the signed tag. A failed lookup, a
staged ref, an existing PR or an earlier pin still refuses without writes.

### Core-quota deferral (GH#41648)

Prevention for the case below: after preparation and before the `preparing`
transition, the launcher reads `gh api rate_limit` once. When core `remaining` is
below `AIDEVOPS_RELEASE_MIN_CORE_QUOTA` (default 500; unmeasured), it prints
`RELEASE_DEFERRED=core-quota remaining=<n> reset=<epoch>`, releases the untouched
`reserved` lane through the abandon path and exits `77`. No claim, tag or failure
evidence is written, so the normal command retries after `reset`. An unreadable
rate limit never blocks.

### Lost failure transitions (GH#41643)

The parent's `reconcile-required` write is best effort. If it fails (for example
a GitHub quota 403), a cleanly failed attempt still looks like a crash in
`publication-committing`. The parent then prints
`RELEASE_LANE_FAILURE_TRANSITION=unrecorded` and still writes local failure
evidence, which it does only after observing the child's exit. The same-source
retry on the executor host replays that write, keeping the token, tag and
contract unchanged, only when:

- the lane is the exact fenced claim (`preparing_contract == fenced-preparing/v1`,
  `tag == intended_tag`, no recovery, aggregate or refresh marker);
- the executor is observed dead on this host; and
- this host's failure evidence names the same repository, source PR and
  `attempted_tag`, with `recorded_at` at or after the lane's `updated_at`.

The replay records `lost_failure_transition` provenance. The GH#41636 path then
re-proves every condition above before reopening. Without matching evidence the
claim stays reconcile-only.

### Foreign-host failed pre-publication recovery (GH#41598)

A failed attempt reopened by `release_lane_reopen_failed_prepublication` sits in
`reserved` with `prepublication_recovery.previous_phase == "reconcile-required"`
and a semver `attempted_tag`. No version-manager runs in `reserved`: every
launcher must first win the token-checked `release_lane_update ... preparing` CAS.
Token rotation therefore fences a late reopener of any version, so
`recover-reservation` accepts this shape from another host with the same lease
(two hours, `updated_at` fallback), write-authority and seven-artifact absence
proofs as above, checked against `attempted_tag`. The receipt is
`abandoned-prepublication` with reason `verified-foreign-failed-prepublication`.

Any other `reserved` lane with `prepublication_recovery`, including an incomplete
record, an aggregate or authorization-refresh transaction, or the executor's own
host, refuses. The failed attempt's snapshot is not reusable: a same-source
acquisition refuses, and the next release reserves fresh from a different source PR.

### Foreign untouched-reservation recovery and host identity (GH#41775)

An untouched `reserved` lane (`fenced-prepublication/v1`, no
`prepublication_recovery`/`preparing_recovery`, tag and receipt null, semver
`snapshot_base_tag`) never reached version-manager, so token rotation fences any
surviving executor. `recover-reservation` accepts it from a foreign or unrecognised
identity under the same two-hour lease and write-authority checks. Instead of the
seven per-tag proofs it requires that the remote has the exact `snapshot_base_tag`
and no release or prerelease tag with a newer numeric core; an unreadable tag list
refuses. The receipt reason is `verified-foreign-untouched-reservation`. A local
identity, a fresh lease or an incomplete shape delegates to the local dead-owner
path (exit 3). Like a dead-executor abandonment, the receipt lets the same source
PR reacquire with its pinned snapshot, but only while the recorded evidence
(observed head, lease age, absent newer tag, matching base tag) still validates.

On macOS `host_id` derives from `IOPlatformUUID` (`ioreg`, resolved via
`trusted_executable` with `/usr/sbin`), so hostname or network-adapter changes no
longer change it. `observe` and `foreign-lease` still accept the legacy
hostname+MAC digest of the current host for lanes reserved by older code. Linux
identity is unchanged.

### Executor-bound preparation lifetimes and dead-preparing recovery (GH#41921)

The control and preparation worktrees are created with
`AIDEVOPS_WORKTREE_CREATE_OWNER_PID` set to the release executor process itself
(`$$`), the same PID captured in the lane's `.executor`. Their managed lifetimes
therefore drain when the executor is proven dead, not when the long-lived
interactive session that launched the release eventually exits. A genuinely live
owner still fails the drain proof, so a live session or live executor remains a
hard refusal.

Recovery of a dead `preparing` lane runs on the executor host that owns those
lifetimes; `aidevops release status <pr>` reports the executor `host_id` and says
so when the local host differs. Never transfer a lifetime across hosts.

`begin_creation` treats an empty directory bound by
`AIDEVOPS_WORKTREE_CREATE_RESERVED_PATH` as absent for the retirement decision
(GH#41921). Reserved-path recovery reserves the directory before Git, so the
present-path branch would otherwise demand an already sealed generation and
leave a dead unsealed one unrecoverable. The drain proof still decides: a dead
generation retires without manual sealing, while a live owner refuses and the
recovery diagnostic names `preparation-owner-alive` with the owner kind (session
or executor) and the host to clear it. Existing stuck lanes whose lifetime owner
is a live session still need that session to end once.

An already-signed local candidate interrupted before its protected-main PR is a
different checkpoint: status reports pending without creating the PR. Authorized
same-source reconciliation verifies its local source provenance, exact persisted
manifest and snapshot, dead local executor/no surviving release process, write
permission, and absent publication channels. It rotates the lane token with CAS,
records the unchanged tag object/commit in `preserved_tag_recovery`, and resumes
the existing protected-main queue without another bump. Every queue mutation
rechecks the token and tag identity; live/unknown owners, competing sources,
legacy contracts, source drift, and uncertain remote state remain blocked.
Interruption after this claim can resume the same fenced tag; no tag is rewritten.

The protected-main PR may itself already be durable while the lane still says
`preparing`. For an explicitly authorized same-source reconcile, recovery first
verifies that existing PR without mutation: its metadata and head must bind the
unchanged signed tag, and a merged PR must preserve both release and PR-head
ancestry on `main`. Only then may the same dead-executor, source-manifest,
snapshot, absent-channel, permission, and remote-CAS checks rotate the lane into
`remote-publication`. An open exact PR remains queued; a merged exact PR resumes
the existing tag publication. Unknown or conflicting PR, ancestry, channel,
executor, or CAS evidence leaves the preparing lane unchanged.

For an active `remote-publication` lane with no local tag candidate, discovery
uses its exact source PR and tag to locate the merged, collaborator-authored
same-repository protected provenance PR. Before opening that PR, version-manager
stores the original signed object at `refs/aidevops/release-tags/v<semver>` using
create-only CAS; an existing different object is never overwritten. Discovery
fetches that ref and checks both tag-object and release-commit identities. Older
PRs without a staging ref may recover the API's signed payload plus signature,
but only the exact pinned tag-object hash is adopted. A conflicting staging ref,
untrusted PR, malformed marker or changed payload refuses recovery. This local
adoption never publishes: the existing candidate verifier still checks signatures,
manifests and merged-head ancestry before any public tag push. Merge-helper
post-merge handling resumes only the matching active source lane once; pending
publication remains queued, not a terminal receipt. Native auto-merge without a
merge-helper observation still needs the same-source reconcile command.

Same-source reservation reclaim still removes automatic eligibility, but now
records a `same-source-reclaim/v1` marker when it removes a modern fenced
contract. For lanes reclaimed before that marker existed, recovery must verify
the bounded authoritative release-lane history: every intervening file revision
must remain active, tagless and pre-publication while retaining the immutable
snapshot provenance back to a
`fenced-prepublication/v1` ancestor. Missing, truncated, divergent or unreadable
lineage fails closed. A pre-binding ancestor may retain only its compatible
legacy source subset; once `snapshot_manifest_bound` is true, every revision must
match the current exact manifest. Successful recovery restores the fenced
contract and keeps the lineage proof in `reservation_contract_recovery` within
the same lane CAS.
For a reservation without a recorded tag, tag-based `reconcile` may
have nothing to resume: the authorized release owner must restart the same
source with its original increment and persisted intent. This does not grant a
new session publication authority. Do not report background progress without
an observed executor or current recovery evidence. A resumed legacy transaction
does not gain automatic-recovery eligibility merely by acquiring new metadata.

### Legacy authorization on a pinned snapshot (GH#31479)

An authorized same-source retry may encounter an implicit singleton authorization
record from before snapshot support. When the lane is pinned, reserved, tagless
and nonterminal with no legacy recovery transaction, capture verifies the complete
snapshot and requires the old immutable source set to be a compatible subset.
It binds the complete manifest through the publisher CAS before migrating the
local authorization, retaining the previous authorization in its existing recovery
audit record. If local persistence fails, retry the same command: the identical
lane-bound snapshot resumes without rollback or selecting a newer main tip.

Current explicit `--expected-sources` remains an exact assertion; it is never
silently widened. Conflicting source SHAs, stale owner tokens, mismatched pins,
publication state and uncertain reads fail closed. This migration changes neither
signed tags nor an established snapshot range and adds no publication authority.

Post-release runtime convergence preserves a changed-tree descendant of the
immutable release commit only when its full manifest SHA exactly equals the
freshly fetched protected `main` tip and the existing bundle verifier proves the
deployed files, sentinel and deployment stamp match that commit. This covers a
protected release merge that combines the pinned release with later ordinary
merges without downgrading the active runtime. A stale descendant, fetch failure,
concurrent replacement or unrelated history remains a hard failure.

When the refusal is specifically an older changed-tree descendant of freshly
fetched protected `main`, reconciliation records a forward-only `stale-runtime/v1`
deferral for the exact `exact-tag-deployment` lane revision. The reservation and
all provenance checks remain intact; generic failures, conflicting identity, or
an intervening lane revision cannot create the deferral.

## Terminal cross-host local adoption

An inactive terminal published lane cannot be reactivated just to fill another
host's local state. Use the separate interactive-maintainer command
`aidevops release adopt-published <SOURCE_PR> --tag vX.Y.Z`; the active-lane
publication intent validator remains unchanged. A public tag or copied publisher
receipt is never authorization. See `workflows/release.md` "Local convergence
after publication on another host" for preconditions and exit code **10**.

Adoption verifies the signed manifest, source membership, all channels, actual
exact-tag postflight and materialized local deployment without dispatching or
deploying. It reads the lane before verification and immediately before writing,
binding evidence to both ref head and canonical JSON digest. A final read checks
for drift after detached evidence persistence, before committing the consumable
terminal receipt; successor consumption independently re-verifies the
same fence. This is optimistic fencing, not an atomic cross-host transaction;
drift fails closed and never rewrites terminal history. An active competitor or
different terminal tag requires status/reconciliation of that lane, not a local
override. Distinct local adoption intent/evidence cannot become publication intent.

## Verification

Run from the repository root:

```bash
bash .agents/scripts/tests/test-release-snapshot-helper.sh
bash .agents/scripts/tests/test-release-snapshot-migration.sh
bash .agents/scripts/tests/test-release-lane-reservation.sh
bash .agents/scripts/tests/test-release-lane.sh
python3 .agents/scripts/tests/test-release-lane-owner.py
bash .agents/scripts/tests/test-release-lane-liveness.sh
bash .agents/scripts/tests/test-full-loop-release-aggregate-recovery.sh
bash .agents/scripts/tests/test-full-loop-release-reconcile.sh
shellcheck .agents/scripts/release-lane-helper.sh .agents/scripts/tests/test-release-lane-reservation.sh
```

Snapshot fixtures exercise frozen range discovery, rebase associations, signed
publication after main changes, idempotent pins and stale-owner rejection.
Reservation fixtures exercise queue independence, competing actors, same-source
resume, and terminal recovery. Existing
lane/aggregation fixtures cover permitted provenance and metadata-only recovery,
CAS ownership, exact-tip/source-manifest rejection, and successor convergence.
No live release or package writes are needed to verify these contracts.
