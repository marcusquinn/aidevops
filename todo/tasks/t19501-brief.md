<!-- aidevops:brief-schema=v2 -->

# Pre-push typecheck blocks instead of deferring when the JS package manager itself is absent

## Origin

- **Created:** 2026-12-03
- **Session:** opencode (interactive)
- **Created by:** ai-interactive, from evidence in PR #41257
- **Conversation context:** While reviewing PR #41257 (GH#41251), its body recorded
  "bun is unavailable on this runner so the repo-verify typecheck pre-push gate was
  bypassed for this push only". Confirmed on the host: `command -v bun` returns
  nothing, while `node`/`npm` resolve via nvm (v26.14.0). Any worker on this host
  will keep bypassing the typecheck gate the same way.

## What

When the configured JavaScript typecheck command cannot start because the
project's **package manager binary** is absent (`bun: command not found`), the
pre-push hook classifies it the same way it already classifies absent dev
dependencies: runner capability, not a source defect. When the default branch's
CI runs the identical command, the hook defers with a warning instead of
blocking, so workers no longer need `AIDEVOPS_PREPUSH_REPO_VERIFY=0`. When CI
does not run that command, the hook still blocks.

## Why

The hook already has exactly this design for a neighbouring case, with the
rationale written in it (`.agents/hooks/repo-verify-pre-push.sh:359-365`,
GH#35871): "typecheck is the only verify step that needs installed JavaScript
dev dependencies. Blocking the push when they are absent stranded committed
worker work on one runner... the tool's absence is runner capability, not a
source defect: CI enforces the check on the PR."

That rationale applies at least as strongly when the manager itself is missing —
you cannot install the dev dependencies without it. But the predicate only
recognises the dependency case, so the manager case falls through to a hard
block, and the operator or worker reaches for the documented bypass
(`:334-335`). The result is a gate that is routinely bypassed on this host, so
it stops being a gate: the next bypass that coincides with a genuine type error
will not be caught before CI, and the bypass is recorded only in prose in a PR
body.

Exact current flow:

1. `.agents/scripts/repo-verify-config-lib.sh:170-174` sets `manager="bun"`
   because a tracked `bun.lock` exists (confirmed: `git ls-files bun.lock` →
   `bun.lock`).
2. `.agents/scripts/repo-verify-config-lib.sh:253` sets
   `REPO_VERIFY_TYPECHECK="$manager run typecheck"` → `bun run typecheck`.
3. `bun` is absent, so `_run_check 'typecheck'` fails with a log containing
   `bun: command not found`.
4. `.agents/hooks/repo-verify-pre-push.sh:632` calls
   `_typecheck_missing_bun_dev_dependencies`, whose grep (`:343-344`) only
   matches `tsc ... command not found`. A `bun: command not found` log does not
   match, so it returns 1.
5. Neither the deferral (`:634`) nor the dependency-remediation (`:636`) branch
   runs; `:638` is Python-specific; so `:641` `_emit_mentor_fail` blocks the push.

## Tier

### Tier checklist

- [x] **Exact execution contract supplied?** Target function, insertion point,
      routing gate and the mirrored test fixture are all named.
- [x] **Targets and reference pattern verified?** `_typecheck_missing_bun_dev_dependencies`
      and `_lint_missing_js_tooling` are the two local precedents; test 13 is the
      fixture pattern.
- [ ] **No semantic or design decision remains?** The worker must choose the exact
      match pattern and which managers to cover, and must not widen the deferral
      beyond "CI runs the identical command".
- [ ] **Bounded, reversible, low-consequence impact?** Reversible, but this widens
      when a quality gate stops blocking — treat as gate-safety relevant.
- [x] **No stateful coordination to invent?** Single predicate plus one branch.
- [x] **Focused verification and rollback are explicit?** See Verification.
- [x] **No dispatch-path risk override?** Not in `.agents/configs/self-hosting-files.conf`.

**Selected tier:** `tier:standard`

**Tier rationale:** The contract and precedents are supplied, but the change
widens a condition under which a required gate defers rather than blocks, so the
match pattern and the `_typecheck_enforced_by_ci` coupling need deliberate care.

## PR Conventions

Leaf task — PR body uses a closing keyword for this issue.

## How (Approach)

### Worker Quick-Start

```bash
# The two local precedents to model on:
#   _typecheck_missing_bun_dev_dependencies  .agents/hooks/repo-verify-pre-push.sh:339-346
#   _lint_missing_js_tooling                 .agents/hooks/repo-verify-pre-push.sh:390-406
# The CI-coupling gate that must stay in the condition:
#   _typecheck_enforced_by_ci                .agents/hooks/repo-verify-pre-push.sh:366-377
# The dispatch block to extend:
#   .agents/hooks/repo-verify-pre-push.sh:630-645
# The install-command namer (already covers bun/pnpm/yarn/npm):
#   _js_install_command                      .agents/hooks/repo-verify-pre-push.sh:409-422
```

Critical facts:

- `_typecheck_enforced_by_ci` reads `refs/remotes/origin/HEAD|main|master`, never
  the pushed tree, "so a branch cannot opt itself out" (`:364-365`). Keep that
  property: the new predicate must be ANDed with it for the deferral branch, the
  same way `:632-633` does.
- The log file is only pattern-matched, never executed (`:388-389`). Keep that.
- Manager names that can legitimately appear: `bun`, `pnpm`, `yarn`, `npm`.
  `_js_install_command` already enumerates their lockfiles.
- `grep -Eiq` in the existing predicate is case-insensitive; shells emit
  `bun: command not found`, `sh: 1: bun: not found`, and `command not found: bun`
  in different environments, so match both orders as `:343-344` does.

### Files to Modify

- `EDIT: .agents/hooks/repo-verify-pre-push.sh:339-357` — add a sibling predicate
  (suggested name `_typecheck_missing_js_package_manager`) next to
  `_typecheck_missing_bun_dev_dependencies`, plus its emitter if the message
  differs from `_emit_typecheck_deferred_to_ci`.
- `EDIT: .agents/hooks/repo-verify-pre-push.sh:630-645` — route the new predicate
  through the same `_typecheck_enforced_by_ci` gate; keep the hard block when CI
  does not run the command.
- `EDIT: .agents/scripts/tests/test-repo-verify-pre-push-hook.sh:347-365` — add a
  case mirroring test 13 with a `bun: command not found` fixture.
- `EDIT: .agents/scripts/tests/test-repo-verify-pre-push-hook.sh:22` — extend the
  numbered test inventory comment.

### Complete Write Surface

- **Callers/readers:** the hook is invoked as `pre-push`; `VERIFY_TYPECHECK` comes
  from `repo-verify-config-lib.sh:147` (explicit `.aidevops.json`) or `:253-257`
  (derived `$manager run typecheck`). No other caller reads the new predicate.
- **Writers/mutation paths:** none — the hook only reads logs and exits 0/1.
- **Existing verification/tests:** `.agents/scripts/tests/test-repo-verify-pre-push-hook.sh`
  (test 13 for the dependency case, 13d-13g for the lint-tooling case) encodes this
  behaviour class; extend it rather than adding a new harness.
- **Schemas/config:** `.aidevops.json` `verify.typecheck` stays unchanged; no new
  config key. Do not add an opt-out flag.
- **Generated/deployed mirrors:** `~/.aidevops/agents/hooks/` is refreshed by
  `setup.sh --non-interactive`; edit the repo copy only.
- **Migrations/backfills:** evidence-backed N/A — stateless hook, no persisted state.
- **Cleanup/rollback paths:** evidence-backed N/A — revert restores the hard block.

### Implementation Steps

1. Add the predicate next to the existing one, modelled on `:339-346` and the
   manager enumeration in `_js_install_command`:

   ```bash
   # GH#35871 extended: the dependency predicate above only recognises an absent
   # `tsc`. When the project's package-manager binary itself is absent, the dev
   # dependencies cannot even be installed, so this is runner capability for the
   # same reason — and the deferral stays gated on CI running the identical
   # command. Log content is only pattern-matched, never executed.
   _typecheck_missing_js_package_manager() {
   	local log_file="$1"
   	local manager=""
   	[[ -f "$REPO_ROOT/package.json" && -f "$log_file" ]] || return 1
   	for manager in bun pnpm yarn npm; do
   		command -v "$manager" >/dev/null 2>&1 && continue
   		grep -Eiq "(^|[^[:alnum:]_])${manager}([^[:alnum:]_]|$).*(command not found|not found)|(command not found|not found).*(^|[^[:alnum:]_])${manager}([^[:alnum:]_]|$)" \
   			"$log_file" 2>/dev/null || continue
   		return 0
   	done
   	return 1
   }
   ```

   Decide whether to narrow the loop to the manager actually resolved for this
   repo instead of all four; if so, read it from the same evidence
   `repo-verify-config-lib.sh:170-179` uses rather than re-deriving it.

2. Extend the dispatch at `:630-645`, preserving the existing order so the
   dependency case keeps its specific remediation message:

   ```bash
   if _typecheck_missing_bun_dev_dependencies "${LAST_FAIL_LOG:-}" &&
   	_typecheck_enforced_by_ci "$VERIFY_TYPECHECK"; then
   	_emit_typecheck_deferred_to_ci
   elif _typecheck_missing_js_package_manager "${LAST_FAIL_LOG:-}" &&
   	_typecheck_enforced_by_ci "$VERIFY_TYPECHECK"; then
   	_emit_typecheck_deferred_to_ci
   elif _typecheck_missing_bun_dev_dependencies "${LAST_FAIL_LOG:-}"; then
   	...unchanged...
   ```

   If the deferral message should name the missing manager, add a dedicated
   emitter rather than changing `_emit_typecheck_deferred_to_ci`, whose wording
   test coverage may already assert.

3. Add the hard-block case too: when the new predicate matches but
   `_typecheck_enforced_by_ci` is false, the push must still fail with actionable
   remediation naming `_js_install_command` output and the missing manager.

4. Mirror test 13 (`:347-365`) with a manager-absent fixture. The existing fixture
   shape is a `.aidevops.json` whose `verify.typecheck` emits the diagnostic and
   returns non-zero, a `package.json`, a tracked lockfile, then `_run_hook`:

   ```bash
   { "verify": { "typecheck": "echo 'bun: command not found' >&2; false" } }
   ```

   Assert both outcomes: deferral (exit 0 + the deferral warning) when the CI
   coupling holds in the fixture, and a hard block (exit 1) when it does not.

5. Extend the inventory comment at `test-repo-verify-pre-push-hook.sh:22`.

### Hazards and Compatibility

- **Concurrency/atomicity:** evidence-backed N/A — single-process hook, reads only.
- **Migration/rollback:** no state; revert restores the hard block.
- **Mixed-version/backward compatibility:** a repo whose CI does not run the
  identical typecheck command must keep blocking. Verify both sides of
  `_typecheck_enforced_by_ci`, which already reads only remote-tracking refs.
- **Idempotency/retry:** hook is idempotent per push attempt.
- **Partial failure/recovery:** if the predicate wrongly matches a genuine source
  failure, a real type error would reach CI instead of being caught locally. This
  is the main risk: the match must require the manager to be genuinely absent
  (`command -v`), not merely a string in the log.
- **Gate safety:** this widens when a required gate defers. Mark the predicate's
  CI coupling clearly in comments; do not introduce any env or config opt-out.

### Complexity Impact

- **Target function:** new `_typecheck_missing_js_package_manager`; the edited
  existing function is `main`'s typecheck block in `repo-verify-pre-push.sh`.
- **Current line count:** file is 653 lines; the typecheck dispatch block is ~16
  lines (`:630-645`).
- **Estimated growth:** +~20 lines predicate, +~4 lines dispatch, +~20 lines test.
- **Projected post-change:** ~700 lines in the hook; dispatch block ~20 lines.
- **Action required:** None — both well under the 1500-line file and 100-line
  function gates.

### Verification Before Dispatch

```bash
# Existing suite that encodes this behaviour class (must stay green, new case added):
bash .agents/scripts/tests/test-repo-verify-pre-push-hook.sh

# Real end-to-end evidence on a host without bun: a push from a linked worktree
# with no TS changes must defer with a warning and succeed, with no
# AIDEVOPS_PREPUSH_REPO_VERIFY=0 and no --no-verify.
command -v bun || printf 'bun absent — correct host for this check\n'

# Changed-file lint:
.agents/scripts/linters-local.sh --changed
```

- **Surface mapping:** `test-repo-verify-pre-push-hook.sh` proves both acceptance
  branches (deferral when CI runs the command, hard block when it does not) and
  guards the unchanged dependency and lint-tooling paths. The real push proves the
  operator-visible outcome that motivated the task. `linters-local.sh --changed`
  covers ShellCheck on the hook and the test.
- **Broad verification trigger:** Not required — no shared config, dependency graph
  or release infrastructure change.

### Safety-Stop Recovery

- **Original objective:** stop routine pre-push typecheck bypasses on hosts whose
  JS package manager is absent, without weakening the gate where CI does not run
  the same command.
- **Preserved user directions:** do not add an opt-out flag; keep the
  branch-cannot-opt-itself-out property.
- **Trigger and evidence:** not triggered.
- **Remaining acceptance criteria:** all, until verified.
- **Unsafe route not to repeat:** none.
- **Next safe route:** n/a.
- **Resume condition:** n/a.
- **Owner and status:** filing interactive session; not-triggered.

### Scope Boundaries

**Hard boundaries:** Do not change `_typecheck_enforced_by_ci`'s ref reading or
its CI-coupling requirement. Do not change the lint paths
(`_lint_missing_js_tooling`, `_emit_missing_js_lint_tooling`). Do not change
`repo-verify-config-lib.sh` manager detection. Do not add a config key or env var
that lets a repo or branch skip typecheck. Do not install `bun` from the hook or
from any script in this task. Do not alter `.aidevops.json` in this repository.

**AI brief owner:** filing interactive session (marcusquinn/aidevops)

**Recovery:** preserve the PR and use the structured runtime request in
`reference/worker-discipline.md` if local recovery is unsafe.

### Files Scope

- `.agents/hooks/repo-verify-pre-push.sh`
- `.agents/scripts/tests/test-repo-verify-pre-push-hook.sh`

## Acceptance Criteria

- [ ] On a host where the project's package manager binary is absent and the
      default branch CI runs the identical typecheck command, the pre-push hook
      defers with a warning and allows the push, with no
      `AIDEVOPS_PREPUSH_REPO_VERIFY=0` and no `--no-verify`.

  ```yaml
  verify:
    method: bash
    run: "bash .agents/scripts/tests/test-repo-verify-pre-push-hook.sh"
  ```

- [ ] Negative: when the package manager is absent but CI does **not** run that
      command, the hook still blocks with exit 1 and actionable remediation.

  ```yaml
  verify:
    method: bash
    run: "bash .agents/scripts/tests/test-repo-verify-pre-push-hook.sh"
  ```

- [ ] Negative: a genuine typecheck source failure still blocks — the new
      predicate requires the manager to be genuinely absent via `command -v`, not
      merely a matching string in the log.

  ```yaml
  verify:
    method: codebase
    pattern: "command -v"
    path: ".agents/hooks/repo-verify-pre-push.sh"
  ```

- [ ] Negative: no new env var or config key allows skipping typecheck, and
      `_typecheck_enforced_by_ci` still reads only remote-tracking refs.

  ```yaml
  verify:
    method: codebase
    pattern: "refs/remotes/origin/HEAD"
    path: ".agents/hooks/repo-verify-pre-push.sh"
  ```

- [ ] Existing hook behaviour is unchanged: the dependency case still emits
      "missing JavaScript dev dependencies" and "Run: bun install", and the
      lint-tooling cases (13d-13g) still pass.
- [ ] Changed-file lint is clean: `.agents/scripts/linters-local.sh --changed`
      (ShellCheck zero violations on both touched files).

## Context & Decisions

- Chosen approach: extend the existing GH#35871 deferral design rather than
  invent a new mechanism, because the hook already encodes the exact rationale
  and the CI coupling that keeps the deferral honest.
- Ruled out: installing `bun` from setup or the hook as the fix. That lowers the
  symptom on one host and leaves the classification bug everywhere else. Installing
  `bun` on the affected host remains a reasonable immediate operator workaround,
  separate from this change.
- Ruled out: dropping `bun.lock` or switching the repo's declared manager to npm.
  That is a packaging decision with much wider blast radius than this bug.
- Ruled out: an env var to skip typecheck. The documented one-off bypass at
  `repo-verify-pre-push.sh:334-335` already exists; the problem is that it became
  routine, so adding another switch makes it worse.
- Observed host evidence: `command -v bun` → empty; `node`/`npm` →
  `~/.nvm/versions/node/v26.14.0/bin/`. Tracked `bun.lock` present.
- Prior art: GH#35871 (deferral design), GH#35689 and GH#35751 (stranded worker
  work that motivated it), GH#34094 (`_lint_missing_js_tooling`, the same
  "unavailable tooling is not a source defect" classification for lint).
- An idle local session titled "Использование bun и npm в aidevops" may hold
  earlier discussion of the bun/npm split in this repo; check it before widening
  scope into packaging.

## Relevant Files

- `.agents/hooks/repo-verify-pre-push.sh:339-346` — predicate to mirror.
- `.agents/hooks/repo-verify-pre-push.sh:359-384` — GH#35871 rationale, CI
  coupling, and the deferral emitter.
- `.agents/hooks/repo-verify-pre-push.sh:390-422` — `_lint_missing_js_tooling`
  second precedent and `_js_install_command` manager enumeration.
- `.agents/hooks/repo-verify-pre-push.sh:630-645` — dispatch block to extend.
- `.agents/scripts/repo-verify-config-lib.sh:170-179` — manager detection from the
  tracked lockfile.
- `.agents/scripts/repo-verify-config-lib.sh:253-257` — `$manager run typecheck`
  derivation.
- `.agents/scripts/tests/test-repo-verify-pre-push-hook.sh:347-365` — test 13
  fixture pattern to mirror.

## Dependencies

- **Blocked by:** none
- **Blocks:** reliable local typecheck enforcement on hosts without the declared
  package manager; removes the recurring need for pre-push bypasses that are
  recorded only in PR prose.
- **External:** none. Verification of the real push path needs a host without the
  declared manager, which the filing host satisfies today.

## Estimate Breakdown

| Phase | Time | Notes |
|-------|------|-------|
| Research/read | 15m | Two precedents plus the dispatch block and one test fixture, all line-referenced |
| Implementation | 40m | One predicate, one dispatch branch, one mirrored test case |
| Verification | 20m | Hook test suite, real push on a manager-absent host, changed-file lint |
| **Total** | **~1h15m** | |
