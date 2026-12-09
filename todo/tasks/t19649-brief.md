<!-- aidevops:brief-schema=v2 -->

# docs: worktree removal triage (registry core vs producer fix vs remediation) and registry reliability checklist

## Pre-flight (auto-populated by briefing workflow)

- [x] Memory recall: `worktree removal registry remediation triage docs atomicity` → 5 hits — no existing triage guide
- [x] Discovery pass: no open PR touches the target files
- [x] File refs verified: 3 refs checked, all present
- [x] Tier: `tier:standard` — documentation only
- [x] Seeded draft PR decision recorded: implemented interactively on `docs/worktree-removal-triage`

## Origin

- **Created:** 2026-12-09
- **Created by:** ai-interactive (maintainer request)
- **Parent task:** #41982 (t19626)
- **Conversation context:** The maintainer asked for documented agent behaviour when worktrees are not removed, including how to choose between a registry fix, a remediation rule (#42308) or both, and for registry changes to be reviewed for atomicity and reliability like distributed systems.

## What

- New `.agents/reference/worktree-removal-triage.md`: prohibitions, read-only evidence collection, "is the hold correct", classification by "can a crash produce this state", remediation rule constraints, and a 12-item reliability review with test patterns (interrupted run, repeat, overlap) for registry changes.
- Pointers from `.agents/workflows/worktree-cleanup.md` ("Refused retirement") and `.agents/worker-lifecycle/DESIGN.md` ("Persistence and concurrency").

## Why

Agents met stuck worktree backlogs (45 never-bound admissions on one runner) without a procedure and with pressure to clean up by hand. Applying the new rule already reclassified #42309 from a remediation rule to a registry core change.

## Tier

**Selected tier:** `tier:standard`

**Tier rationale:** documentation only; no code.

## PR Conventions

Leaf child of #41982: the PR closes this issue and references `For #41982`.

## How (Approach)

### Files to Modify

- `NEW: .agents/reference/worktree-removal-triage.md`
- `EDIT: .agents/workflows/worktree-cleanup.md`
- `EDIT: .agents/worker-lifecycle/DESIGN.md`

### Complete Write Surface

- **Callers/readers:** agents reading cleanup docs; no code reads these files.
- **Writers/mutation paths:** none.
- **Existing verification/tests:** markdown lint via `linters-local.sh`.
- **Schemas/config:** none.
- **Generated/deployed mirrors:** deployed via `setup.sh`.
- **Migrations/backfills:** none.
- **Cleanup/rollback paths:** revert the PR.

### Hazards and Compatibility

- **Concurrency/atomicity:** none (docs).
- **Migration/rollback:** none.
- **Mixed-version/backward compatibility:** none.
- **Idempotency/retry:** none.
- **Partial failure/recovery:** none.

### Verification Before Dispatch

```bash
.agents/scripts/linters-local.sh --changed
```

- **Surface mapping:** markdown lint over the three changed files.
- **Broad verification trigger:** Not required.

### Scope Boundaries

**Hard boundaries:** documentation only; no change to `CLEANUP.md` (touched by #42309).

**AI brief owner:** maintainer interactive session.

**Recovery:** preserve the current PR and use the structured runtime request in `reference/worker-discipline.md` when local recovery is unsafe.

### Files Scope

- `.agents/reference/worktree-removal-triage.md`
- `.agents/workflows/worktree-cleanup.md`
- `.agents/worker-lifecycle/DESIGN.md`

## Acceptance Criteria

- [ ] The triage guide exists and is linked from both pointers.

  ```yaml
  verify:
    method: codebase
    pattern: "worktree-removal-triage"
    path: ".agents/workflows/worktree-cleanup.md"
  ```

- [ ] Negative: the guide never instructs manual removal or direct registry edits.
- [ ] `linters-local.sh --changed` is clean.

## Dependencies

- **Blocked by:** none
- **Blocks:** none
- **External:** none
