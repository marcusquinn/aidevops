<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2025-2026 Marcus Quinn -->

# Worktree removal triage

Use this when worktrees are not removed, a removal is refused, a removal went
wrong, or cleanup counters show a stuck backlog. It decides which of three things
to change: the **registry core**, a **remediation rule**, or the **producer** that
created the state. Often more than one applies.

Per-reason refusals and their operator steps: `workflows/worktree-cleanup.md`
"Refused retirement and helper-retained worktrees". Registry contracts:
`worker-lifecycle/DESIGN.md`, `worker-lifecycle/CLEANUP.md`,
`worker-lifecycle/REGISTRY.md`.

## Never do

- Remove trees by hand (`rm -rf`, `git worktree remove --force`, `git worktree
  prune` on a managed tree) or edit `registry.sqlite3`. Open the registry only
  with `mode=ro`.
- Close admission, write events or retire a tree to make a counter go down.
  Every write goes through an existing registry command with its own checks.
- Treat age, idle time, branch names or a dead PID as proof that work is
  finished. They may narrow a match; they never authorize removal
  (`DESIGN.md` "PR-bound finished work").
- Fix a stuck backlog in the legacy path. It is being deleted (GH#41982).
- Manually retire a dirty or unpushed tree without the user's consent, even
  when the helper would archive it first.

## 1. Collect evidence (read-only)

For a sample of affected trees (at least 3, and all of them when there are
fewer than 20):

1. Hold reason and counts: the latest `[cleanup-worktrees-async]` and registry
   rows in `~/.aidevops/logs/cleanup_worktrees.log`; `needs-attention` counts
   from the hold policy (`REGISTRY.md` "Cleanup hold policy").
2. Registry state per path. Event history: from `~/.aidevops/agents/worker-lifecycle`
   (or `.agents/worker-lifecycle` in a checkout), run `python3 -B -m
   worker_lifecycle.registry --state-dir STATE_DIR attribution --path PATH --json`
   (read-only, no lock). It returns at most the oldest 1,000 events for a path,
   so its last entry is not necessarily the latest. For the generation, admission
   state, bindings, runs, receipts and the latest event, open
   `STATE_DIR/registry.sqlite3` read-only (`file:...?mode=ro` URI) and read
   `generation_admissions` (generation, state), `bindings` and `runs` for that
   generation, and its `events` by `json_extract(payload,'$.generation_id')`,
   newest first. Never open it writable.
3. Disk and Git: does the path exist; `git -C PATH status --porcelain
   --untracked-files=all`; `git -C PATH rev-list --count HEAD --not --remotes`;
   `git worktree list --porcelain` (lock, prunable); admin directory present.
4. Producer: the worker, pulse or helper log for the run that created the tree
   (issue number from the branch), especially its last lines.

Write down the **state tuple** the trees share, for example "admission open,
only `open-admission` event, no binding, tree clean and pushed, producer log
ends with lease denial". Triage the tuple, not single trees.

## 2. Will the hold ever release?

Check the tuple against `CLEANUP.md` "Simple algorithm" and the hold policy.
Holding is not the same as being stuck:

- **Waiting hold:** an open PR, a live or unknown run, or a recent tree. A future
  event (merge, exit, time) releases it. Nothing is broken: report it and stop.
  A long hold is a reason to read the hold policy TTL, not to remove.
- **Stuck archive candidate:** every precondition is proved and the tree has
  unique local results, so it should be archived, but archiving keeps failing.
  Diagnose the archive path (for example `archive_failed` rows, the
  `worktree_archive_snapshot.py` error class). Do not retire it by hand.
- **Dead-end hold:** a hold that no future event can release, for example an
  open admission whose owner will never bind. This is a convergence gap even
  though each individual hold is correct. Continue to step 3.

Diagnosis never authorizes removal; any fix goes through step 3.

## 3. Classify the cause

Ask one question: **could a correct implementation of the protocol, including
a crash, kill, timeout, reboot, full disk or lost network at any step, produce
this state?**

The registry's failure model treats all of those as normal (`DESIGN.md` "Trust
and failure model", "Failure acceptance matrix"). So:

| Answer | Change | Example |
|--------|--------|---------|
| Yes: a correct run or a crash at some step can reach it | **Registry core**: add the missing transition or reconciliation so every pass converges | GH#42299: planned retirement whose source, container and admin directory are gone |
| No: only a code defect produces it, and the defect is identified | **Producer fix** to stop new cases + **remediation rule** for the residue already on hosts | A released helper wrote a malformed event payload or left a known foreign file in the Git admin directory |
| Both: a defect produces it often, but a crash at the same step could too | **Registry core** for the general case + **producer fix**; no remediation rule | GH#42301: a lease denial leaves a never-bound generation, and so does a worker killed between enrollment and admission |
| Unknown | Stop. File a diagnosis task with the state tuple; change nothing | — |

Rules:

- If the same tuple is reachable by a crash, a remediation rule is the wrong
  tool: it expires, and the crash case does not.
- A remediation rule never replaces the producer fix. It cleans what exists;
  the producer fix stops new cases. File both, link them, and have the rule name
  the defect (`GH#<N>`).
- A registry core change never encodes one bug's signature (branch shape,
  log message, a specific outcome string). Those belong in a remediation rule.

## 4. Remediation rule constraints

No rule exists yet. Design decisions are recorded in GH#42308 (closed until
needed): when triage confirms the first defect-only state, file a new parent that
links it and build `worker-lifecycle/worker_lifecycle/remediation/` together with
that rule. A rule:

- Matches only the evidenced tuple of one defect and refuses on any extra
  owner evidence (binding, run, receipt, lock, dirty or unpushed state).
- Writes only through existing evidence/authorization primitives (for example
  `reclaim.unowned.authorize`). It never removes; the ordinary archive-first
  retirement removes later.
- Is idempotent: rerunning it on the same state writes nothing new.
- Records `fixed_in` and `expires`. After expiry it keeps counting matches and
  warns; delete it when matches stay at zero on all hosts.
- Respects the global report-only switch.

## 5. Reliability review for registry changes

The registry coordinates SQLite, the filesystem, Git admin metadata, GitHub and
several concurrent processes on one or more hosts. Only SQLite is transactional.
Review every registry change as a small distributed system: walk through the
questions below while designing the change, and add a short "Reliability" section
to the PR description with one line per question (`n/a` where it does not apply),
so the reviewer can check the reasoning without reconstructing it.

1. **Step list and crash points.** List each side effect in order (journal
   event, `git worktree add/remove`, archive write, directory rename). For a
   crash after every step, name the resulting state and the pass that finishes
   or safely holds it. A state no pass classifies is a defect.
2. **Write-ahead intent.** Journal the intent before an irreversible side
   effect and the completion after it. Recovery reads the intent and either
   completes or reconciles; it never guesses from the filesystem alone.
3. **Idempotency.** Retries use the same event ID; replay acknowledges existing
   state and never repeats a side effect (`CLEANUP.md` "Transactional admission
   core"). Conflicting replay is an error, not an overwrite.
4. **Atomic check-and-act.** Decisions that depend on registry state commit
   with a conditional update or expected version in the same transaction
   (compare-and-swap). Evidence sampled outside the transaction (Git status,
   process state, PR lookups) is rechecked or fingerprinted at commit time.
5. **Short transactions.** No write transaction is held across Git, filesystem,
   network or process sampling.
6. **One-way transitions.** Closed admission never reopens, an ended run never
   rebinds, a retired generation never revives. A retry gets a new identity.
7. **Fail closed.** Unknown, unavailable, rate-limited or corrupt evidence
   holds or defers with a named reason. It never becomes an empty success or an
   authorization.
8. **No time-based authority.** Leases and timeouts do not fence filesystem
   writes by an old process (`DESIGN.md` "Trust and failure model"). Use
   monotonic time for deadlines and wall time only for reports.
9. **Concurrency.** State which lock serializes the change (the cleanup pass
   lock, the registry writer) and what a concurrent pass, a launching worker,
   an interactive session or a second host sees at each step.
10. **Mixed versions.** Older runtimes on the same registry must read the new
    events safely or ignore them; a new event type needs an explicit reader
    story. Schema changes follow `REGISTRY.md` migrations.
11. **Bounded and convergent.** Each pass is bounded by count and time and
    makes progress; repeated passes reach a fixed point instead of oscillating.
12. **Observable.** Every hold, refusal and remediation is counted by reason in
    the cleanup log, so a stuck class is visible without reading the database.

A change that adds a transition or deletion authority needs tests on a
disposable store that prove the answers above:

- **Interrupted run:** stop the operation after each side effect from item 1
  (the storage tests already crash their own subprocess before and after
  commit), then run the next pass and check it finishes the work or holds it.
- **Repeat:** run the same operation or event twice and check nothing changes
  the second time.
- **Overlap:** start two passes, or a pass and a launching worker, at the same
  time and check only one transition commits.

Existing tests in `worker-lifecycle/tests/` show these patterns. Tasks that
change deletion authority or registry transitions use `tier:thinking`.
