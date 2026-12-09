## Task

Add a read-only attribution report to `worker-registry.py`: per-path removal history by pass and a list of unattributed absences, for diagnosing "who removed this tree" and as Start Gate evidence for #41982 4e. Child 4f of #41982.

<details>
<summary>Full task brief</summary>

## Task Brief

<!-- aidevops:brief-schema=v2 -->

## Pre-flight

- [x] Memory recall: `worktree removal attribution registry events`
- [x] Evidence: the SQL below was run read-only on the maintainer host, 2026-12-08
- [x] File refs verified at `main` a6747f1a66
- [x] Tier: `tier:standard` (read-only report over an existing journal)

## Origin

- **Created:** 2026-12-08, session opencode:interactive, maintainer-approved ("1да")
- **Question it answers:** "а сможем мы разобраться если wt удалят claim или legacy после того как registry пропустил?"
- **Parent:** #41982 (phase 4 of #41956)

## What

New subcommand, e.g. `worker-registry.py --state-dir <dir> attribution [--since ISO8601] [--path PATH] [--json]`, opening the registry read-only (`file:...?mode=ro`). Event types already journal the remover with the path:

| Event type | Remover |
|---|---|
| `worktree-retired` | registry (path via `generation_id` → admission/`open-admission` event) |
| `reclaim-removed` | reclaim (`path` in payload) |
| `reconstructible-worktree-retired` | observation-era legacy pass (`source` in payload) |
| `worktree-absence-reconciled` | nobody; path was already gone |

Output:

1. Counts per day per remover since `--since`.
2. Every `worktree-absence-reconciled` after `--since`, with the earlier removal event for the same path if any; rows with none are **unattributed** (removed outside the three passes, e.g. manual `git worktree remove` or `worktree-helper.sh clean`).
3. `--path`: full event history for one path.

Reference SQL used for the evidence (adapt, do not shell out to sqlite3):

```sql
SELECT json_extract(r.payload,'$.path'), json_extract(x.payload,'$.type'), x.recorded_at
FROM events r JOIN events x ON x.sequence < r.sequence
 AND instr(x.payload, json_extract(r.payload,'$.path')) > 0
 AND json_extract(x.payload,'$.type') IN ('reclaim-removed','reconstructible-worktree-retired','worktree-retired')
WHERE r.recorded_at >= :since AND json_extract(r.payload,'$.type')='worktree-absence-reconciled';
```

`worktree-helper.sh clean` logs `worktree-removed: <path> ... removal=trash` to `cleanup_worktrees.log` but writes no registry event; report its removals as unattributed (optionally cross-reference that log line and label them `worktree-helper`).

## Why

On 2026-12-08 the same query showed: after the phase-3 deploy, registry removed 3 trees, reclaim 0, legacy 0, and all 10 absence reconciliations were trees reclaim had removed earlier. Phase 4's Start Gate needs this evidence for 7 days; today it requires ad-hoc SQL.

## How

- **Read first:** `.agents/worker-lifecycle/worker_lifecycle/registry.py` (CLI wiring), `cleanup_cli.py` (subcommand pattern), `journal.py` (event types), `retirement_proof_paths.py` (`RECLAIM_TYPE`, `RECONSTRUCTIBLE_TYPE`).
- Journal compaction (`test_wave12_journal_compaction.py`) may archive old events; report the earliest available event time so a short history is visible.

### Hazards and Compatibility

- Read-only: never open the registry for writing or take the cleanup lock.
- Bounded: `--since` default 7 days; stream rows, no full-table materialisation beyond the window.

### Verification

```bash
python3 -m unittest discover -s .agents/worker-lifecycle/tests
.agents/scripts/linters-local.sh --changed
```

- Run on a host with `--since` = phase-3 deploy and paste the output in the PR.

### Files Scope

- .agents/worker-lifecycle/worker_lifecycle/attribution.py
- .agents/worker-lifecycle/worker_lifecycle/registry.py
- .agents/worker-lifecycle/REGISTRY.md

## Acceptance Criteria

- [ ] The report reproduces the 2026-12-08 evidence (per-remover counts and the 10 attributed reconciliations) on the maintainer host.
- [ ] An absence with no earlier removal event is listed as unattributed (negative case covered by a unit test on a fixture journal).
- [ ] The command works while a cleanup pass holds the registry lock.
- [ ] Worker-lifecycle tests pass; changed-file lint is clean.

## Dependencies

- **Parent:** #41982
- **Used by:** Start Gate of 4e in #41982

</details>
