## What

Give every linked worktree a terminal reclaim path. A tree whose HEAD and index have been idle for 30 days is disposable whatever its name or reference state. Today it is only removable when its name matches one of three idle shapes.

- Clean trees (nothing uncommitted, nothing unpushed) are removed.
- Trees with local work go through the existing stage-2 archive: bundle, `verify-local`, journal `reclaim-archived`, remove only if the tree still matches the archive.

Owner, lock, symlink, linked-worktree and repository checks keep refusing exactly as today. This is the unfiled second half of design item 2 in #41528 ("uncertain trees keep only their delta ... expiring after 30 days"). It reuses the existing verified recovery archive store rather than adding a second `_orphan/` store.

## Why

Observed 2026-12-06 on the maintainer host (macOS, 4 TB APFS):

- 718 linked worktrees. 99 were created more than 30 days ago, the oldest 223 days ago.
- Read-only classification of those 99 (`git status --porcelain -uno`, `@{upstream}`, HEAD):
  - 34 clean with an upstream, 41 clean with none (mostly detached), 14 dirty with an upstream, 10 dirty with none.
  - 19 still carry `node_modules`.
  - 5 have an unreadable HEAD.
- Name shapes the reclaim pass never ages out:
  - detached `<repo>-observe-gh<N>-<sha>`, `<repo>-release-<N>-<pid>`, `<repo>-canonical-preserve-<sha>`, `<repo>-pr<N>-verify`
  - `chore/plan-*`, `chore/workflow-sync-*`, `feature/enrichment-*` branches, branches in third-party forks, and named feature branches
- Last cleanup pass: `refused=41 skip_reasons=reference-unknown:22,owner-not-enrolled:5,owner-alive:4,compact-recovery-capture-failed:1,issue-<N>-open:1`.

Cause:

- `.agents/worker-lifecycle/worker_lifecycle/reclaim/review.py:40-47` defines only three idle shapes (review, `feature-auto-...-gh<N>`, unreferenced `feature-auto`), and its docstring says "Unlisted shapes refuse" (`review.py:11`).
- `evidence.py:162-171` refuses every other unreferenced tree with `reference-unknown`. `derive` (`reclaim/branch.py`) only helps when the head branch has a merged PR.
- `unfinished` (`review.py:88-119`) keeps refusing open or unresolved references.

None of these refusals has an age limit, so the trees stay forever.

The maintainer's 2026-12-05 direction: every worktree was created from an issue or TODO, so a tree is a cache. The durable record is the issue, the branch/PR and the archived delta. A tree older than 30 days is disposable and can be recreated.

## How

- `reclaim/review.py`:
  - Add `AGED_IDLE_SECONDS = 30 * 24 * 60 * 60` and an `AGED` `Shape(reason="aged-idle", active="aged-active", kind=None)`.
  - Keep `AGED` out of `SHAPES` so `idle_shape` and name matching are unchanged, but register it in `BY_REASON`. `idle_verifier` then re-checks the 30-day quiet period plus `nothing_to_lose` at removal.
  - Add `aged(path)`, which reuses `still_idle` (HEAD/index mtime). An unreadable idle time never qualifies.
- `reclaim/evidence.py` `evidence()`:
  - After the identity, derive and `unfinished` steps, if the refusal came from reference state and `aged(path)` holds, clear the reason and label the tree `aged-idle`.
  - "Came from reference state" means the verdict already records a repository, so preconditions and `repository-unknown` never reach the fallback.
  - The owner check (`_unsafe_to_remove`) still runs after the fallback.
- `_unsafe_to_remove`: treat `aged-idle` like `work-finished` for `verdict["finished"]`, so local state goes to `archive` (`decision.classify`) instead of refusing.
- An aged tree whose idle shape already authorized it (`review-idle`, `worker-idle`, `unreferenced-idle`; `review.IDLE_REASONS`) is relabelled `aged-idle` as well. Otherwise its local state refuses forever (host judge: 7 such trees). Removal then re-checks the 30-day quiet period.
- Never-enrolled aged trees (added after the host judge): `review.aged_owner(owner)` turns `owner-not-enrolled` into a pass while `aged(path)` holds, and refuses `aged-active` for any passing outcome once the tree is no longer aged. `owners.RegisteredOwners` first observes unended runs bound to the path (`generations.path`, written by `launch._run_observed` without enrollment), so a live observation-only run refuses `owner-alive`. Every other owner reason (`owner-alive`, `owner-unobservable`, `owner-registry-unreadable`) still refuses. `evidence` records `verdict["aged"]` and uses it for an aged tree, whatever its reference reason.
  - Evidence: a read-only judge of the 98 trees older than 30 days on the maintainer host refused 22 as `owner-not-enrolled` after their references cleared (an earlier pass counted 79). Without this, the aged fallback would leave the largest old-tree group in place.
- Removal paths:
  - Stage 1 uses `idle_verifier("aged-idle")` (30-day re-check, then nothing-to-lose) behind the fingerprint CAS. For `verdict["aged"]`, `sweep._act` passes `aged_owner(owner)`, so the owner re-check matches judgement.
  - Stage 2 uses `source_matches` behind the same CAS; `archive._archive_and_remove` wraps the owner the same way.
- Out of scope; file follow-ups if evidence warrants:
  - Non-GitHub origins (`repository-unknown`).
  - Broken trees with an unreadable HEAD (`not-a-linked-worktree`).
  - Archive retention policy (`storage.worktree_archive_retention_mode` defaults to `dry-run`, `cleanup-worktrees-async-helper.sh:315-349`).

### Files Scope

- .agents/worker-lifecycle/worker_lifecycle/reclaim/review.py
- .agents/worker-lifecycle/worker_lifecycle/reclaim/evidence.py
- .agents/worker-lifecycle/worker_lifecycle/reclaim/sweep.py
- .agents/worker-lifecycle/worker_lifecycle/reclaim/archive.py
- .agents/worker-lifecycle/worker_lifecycle/reclaim/owners.py
- .agents/worker-lifecycle/tests/test_reclaim.py
- .agents/reference/worktree-registry.md

## Acceptance

- A clean linked worktree with an unknown reference, HEAD and index older than 30 days, and no live owner is judged `remove` with reason `aged-idle`.
- The same tree with an uncommitted change is judged `archive` with reason `uncommitted-changes`.
- Negative: the same tree idle for less than 30 days still refuses `reference-unknown`.
- Negative: an aged tree with a live registered owner refuses `owner-alive`; an aged locked tree refuses `worktree-locked`; an aged tree with no GitHub origin refuses `repository-unknown`.
- Negative: removal-time re-check refuses `aged-active` when HEAD or the index moved after judgement.
- An aged never-enrolled tree is removed (clean) or archived then removed (local state); a younger never-enrolled tree still refuses `owner-not-enrolled`, including at the removal-time re-check.
- `python3 -m pytest .agents/worker-lifecycle/tests/test_reclaim.py` passes, along with the existing worker-lifecycle tests.
- On the maintainer host, a dry-run of the reclaim sweep reports `aged-idle` candidates for the trees above. Verify with `aidevops cleanup worktrees` after deploy.
