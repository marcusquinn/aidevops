<!-- aidevops:brief-schema=v2 -->

# lifecycle remediation: per-defect rules that repair registry state left by known bugs

## Origin

- **Created:** 2026-12-09
- **Created by:** ai-interactive (maintainer decision)
- **Parent task:** #41982
- **Conversation context:** Broken worktrees caused by known defects (first case: never-bound worktrees after prelaunch lease renewal failure, #42301) need cleanup on every host. Adding one-off fixes to the legacy cleanup pass was rejected because that pass is scheduled for deletion in #41982 phase 4. The maintainer chose a permanent remediation mechanism with temporary per-defect rules.

## What

A `worker_lifecycle/remediation/` package that runs as a bounded step of the existing registry cleanup pass. It holds one rule per known defect. Each rule:

- names its defect (`GH#NNN`) and the version that fixes it;
- matches only on verified facts (registry events, process census, Git state, path and branch shape), never on heuristics;
- may only write registry evidence through existing primitives (for example `reclaim.unowned.authorize`, which records `reclaim-unowned-authorized` and closes the admission). It never removes files, refs or trees. Removal stays with the registry's archive-first retirement;
- reports per-rule match counts in the cleanup log and the attribution report;
- carries an expiry. After expiry it keeps counting matches and warns that the rule is due for deletion; it never silently switches off.

## Decisions (maintainer, 2026-12-09)

1. **Boundary.** A state that correct code can produce is fixed in the registry core (for example #42299). A state that only a bug can produce gets a remediation rule.
2. **Rule format.** One Python module per rule (`remediation/gh<N>_<slug>.py`) plus an explicit rule list. No declarative config file: the predicates are code.
3. **Action whitelist.** Rules only record evidence/authorization events through existing registry primitives. No deletion.
4. **Placement.** A step inside the existing cleanup pass, under the same lock, with its own time budget. No separate scheduler.
5. **Mode.** Apply by default, because rules are reviewed in PRs. A global environment switch forces report-only mode.
6. **Rule lifecycle.** Each rule records `fixed_in` and `expires`. After expiry it warns "due for deletion" and keeps counting.
7. **Relationship.** remediation sits beside `reclaim/unowned.py`. Known-defect cases now handled only by the legacy pass may move here, which eases legacy deletion in #41982 phase 4.

## Phases

- Phase 1 - remediation mechanism plus first rule GH#42301 (never-bound worktrees left by prelaunch lease renewal failure)

Later rules are filed as additional children when a defect is confirmed.

### Files Scope

- `.agents/worker-lifecycle/worker_lifecycle/remediation/__init__.py`
- `.agents/worker-lifecycle/worker_lifecycle/remediation/gh42301_prelaunch_never_bound.py`
- `.agents/worker-lifecycle/worker_lifecycle/cleanup.py`
- `.agents/worker-lifecycle/CLEANUP.md`

## PR Conventions

Parent-task: PRs reference this issue with `For #NNN`; children use their own closing keyword.
