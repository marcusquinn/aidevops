# t19573: quality: fix ShellCheck 0.12 SC2337 pipefail grep -q races blocking the v3.39.339 release preflight

Issue: GH#41625.

## What

Remove the 15 ShellCheck SC2337 findings (`grep -q`/`-Fqx` fed by a pipe under `pipefail`) in the 7 shell files changed since v3.39.338. They block the authorized patch release: `version-manager.sh release` preflight runs local ShellCheck on every shell file changed since the previous tag.

## Why (evidence, 2026-12-06)

- `aidevops release patch 41618` failed in the preflight before tagging: `ShellCheck failed on 7 file(s) changed since v3.39.338`. The lane is now `reconcile-required` with planned tag v3.39.339 and no tag.
- The maintainer host has ShellCheck 0.12.0, which added SC2337. CI's ShellCheck job passed the same files, so CI and the release preflight disagree.
- SC2337 is a real defect class: with `pipefail`, `grep -q` can exit on first match and SIGPIPE the producer, making a matched pipeline report failure.

## How

Feed `grep` from a here-string or process substitution instead of a pipe, mirroring `.agents/scripts/planning-commit-helper.sh:51` (`grep -qE "$PLANNING_PATTERNS" <<<"$changed_paths"`). Keep each condition's meaning unchanged.

Sites (from `shellcheck -f gcc`):

- `.agents/scripts/planning-commit-helper.sh:59,216,222,230`
- `.agents/scripts/planning-publisher.sh:649`
- `.agents/scripts/tests/test-pulse-cleanup-preserves-dirty.sh:209`
- `.agents/scripts/tests/test-pulse-cleanup-unregister.sh:188,189`
- `.agents/scripts/tests/test-routines-health-helper.sh:117-119,130,131`
- `.agents/scripts/tests/test-worktree-cleanup-branch-merged-owned-skip.sh:989`
- `.agents/scripts/tests/test-worktree-metadata-prune.sh:492`

### Files Scope

- `.agents/scripts/planning-commit-helper.sh`
- `.agents/scripts/planning-publisher.sh`
- `.agents/scripts/tests/test-pulse-cleanup-preserves-dirty.sh`
- `.agents/scripts/tests/test-pulse-cleanup-unregister.sh`
- `.agents/scripts/tests/test-routines-health-helper.sh`
- `.agents/scripts/tests/test-worktree-cleanup-branch-merged-owned-skip.sh`
- `.agents/scripts/tests/test-worktree-metadata-prune.sh`

## Verification

- `shellcheck` 0.12.0 reports zero findings on all 7 files.
- The 5 touched test suites still pass: `bash .agents/scripts/tests/<name>.sh`.
- After merge, `aidevops release patch 41618 incremental` passes preflight and tags.

## Acceptance

- Positive: zero SC2337 (and no other ShellCheck findings) in the 7 files; touched tests pass.
- Negative/regression: each rewritten condition still returns false on a non-matching input (the tests exercise these branches).
