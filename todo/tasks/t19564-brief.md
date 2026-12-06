## What

`aidevops release recover-reservation <PR>` should recover a stale foreign-host `reserved` release lane whose `prepublication_recovery` records a verified failed pre-publication attempt. Today no audited path covers this state, so a dead collaborator executor can block every release indefinitely.

## Why (observed 2026-12-06)

- The lane for source PR #41508 is `reserved`, `tag: null`, `reservation_contract: fenced-prepublication/v1`, with `prepublication_recovery.previous_phase = reconcile-required` and `attempted_tag = v3.39.339`.
- The attempt ran on a collaborator host whose account is not the `v*` tag-ruleset bypass actor. It tagged locally, then failed at the atomic push (#41593 prevents new cases). Its executor process is gone on that host, and no release process survives there.
- Every recovery path refuses this state because each requires `prepublication_recovery == null`:
  - `release_lane_recover_reservation` / `_release_lane_untouched_reservation` (`.agents/scripts/release-lane-liveness.sh`)
  - `release_lane_abandon_owned_reservation` (owner exit path)
  - `release_lane_recover_dead_preparing` (preparing only)
  - `_full_loop_release_recover_foreign_preparing` (GH#41584; `preparing` with `fenced-preparing/v1` only)
- A same-source retry from the owner host is refused because the reopen path requires the collaborator host's operation token. A retry from the collaborator host fails again at the protected tag push.
- Latest published release remains v3.39.338, while 60+ merged PRs wait.

## How

Extend `_full_loop_release_recover_foreign_preparing` in `.agents/scripts/full-loop-release-foreign-recovery.sh` with a second eligible shape, using the same fence and evidence as GH#41584:

1. Shape: `active == true`, `phase == reserved`, `tag == null`, `terminal_receipt == null`, `reservation_contract == fenced-prepublication/v1`, `aggregate_recovery`, `aggregate_successor` and `reserved_authorization_refresh` all null, and `prepublication_recovery` an object with `previous_phase == reconcile-required` and a semver `attempted_tag`. Any other `reserved` lane keeps returning 3 so untouched reservations still use the local dead-owner path.
2. Eligibility: `release-lane-owner.py foreign-lease` (caller host differs from the executor host; lease at least 7,200 s old), write permission, and all seven remote artifacts for `attempted_tag` proven absent (tag, staging ref, protected branch, protected PR, GitHub release, npm, Homebrew). Any uncertainty refuses without a write.
3. Action: CAS-rotate the operation token to `active=false`, `phase=terminal`, `terminal_receipt=abandoned-prepublication`, a `foreign_recovery` evidence block, and `reservation_recovery.reason = verified-foreign-failed-prepublication`. A reserved lane cannot publish without first winning a CAS to `preparing`, so the rotation fences a late executor or reopen.
4. Same-source snapshot reuse is not granted for this reason (`_release_lane_abandoned_snapshot_reservation` is unchanged), so the next release reserves fresh from current `main`.
5. Post the existing single source-PR notice.

## Files Scope

- `.agents/scripts/full-loop-release-foreign-recovery.sh`
- `.agents/scripts/tests/test-release-foreign-preparing-recovery.sh`
- `.agents/reference/release-lane-coordination.md`

## Verification

- `shellcheck .agents/scripts/full-loop-release-foreign-recovery.sh .agents/scripts/tests/test-release-foreign-preparing-recovery.sh`
- `bash .agents/scripts/tests/test-release-foreign-preparing-recovery.sh` covers: reserved failed-prepublication recovered when stale and all artifacts absent; refused for a fresh lease, the executor's own host, a present artifact, a missing or malformed `prepublication_recovery`, an untouched reservation (delegates with 3), and a lost CAS; a later same-source acquisition does not reuse the snapshot.
- Runtime: run `aidevops release recover-reservation 41508` from the owner-account host after the lease passes two hours, then confirm `aidevops release status 41508` shows an inactive lane with receipt `abandoned-prepublication`.

## Acceptance

- The stale reserved failed-prepublication lane is recoverable from another write-authorized host after two hours, with no publication or tag mutation.
- Fresh leases, the executor's own host, any present or uncertain artifact, and untouched reservations are unchanged (refused or delegated).
- Existing GH#41584 preparing recovery behaviour and tests are unchanged.
