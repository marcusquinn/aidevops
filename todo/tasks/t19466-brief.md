## What

`interactive-start-helper.sh --issue <N>` run from a linked worktree whose branch belongs to a different issue reuses that worktree. It should create (or select) a worktree for issue `<N>`.

## Why

Observed in an interactive session: starting `--issue 40967` while the session cwd was the linked worktree for issue #40957 (`bugfix/gh40957-...`) reused the active #40957 loop instead of creating a #40967 worktree. Rerunning from the canonical checkout worked. If the operator doesn't notice, the second issue's claim records the first issue's worktree and both tasks share one branch and PR.

Root cause from reading the code:

1. `_interactive_start_resolve_work_dir()` (`.agents/scripts/interactive-start-helper.sh`, about line 318) returns `$PWD` whenever the current toplevel matches the repo slug. A sibling linked worktree also matches.
2. `pre-edit-check.sh --loop-mode --issue <N>` in a linked worktree takes the "OK - In linked worktree" path (`.agents/scripts/pre-edit-check.sh`, about lines 851-926). `EXPLICIT_ISSUE` is only checked on protected-branch auto-creation (about line 520). The script emits no `LOOP_DECISION`/`WORKTREE_PATH` and exits 0.
3. `_interactive_start_resolve_worktree()` (about line 97) falls back to `git rev-parse --show-toplevel`, which is the other issue's worktree. `main()` then refreshes the claim with `--worktree` set to that path and runs `full-loop-helper.sh start` there.

## How

- In `_interactive_start_resolve_work_dir()`, when `$PWD` is a linked worktree (git-dir differs from common-dir) and its branch contains `gh<M>` with `M != <N>`, resolve to the registered canonical path instead (`_interactive_start_target_repo_path`). Pre-edit then follows the normal protected-branch path and creates or reuses the `gh<N>` worktree.
- Keep the current behaviour when the linked worktree's branch already encodes `gh<N>` (resume) or encodes no issue number (do not guess; continue as today).
- Reference pattern: GH#40463 (`536aa00061`) fixed the cross-repo variant in the same function. Follow its structure and messages.

## Acceptance

- From a linked worktree on `bugfix/gh<A>-...`, `interactive-start-helper.sh --issue <B> --repo <slug> --task "..."` claims `<B>` with a new `gh<B>` worktree path. The `<A>` worktree is left unchanged: same branch and no new ownership claim.
- From a linked worktree on `bugfix/gh<B>-...`, the same command resumes that worktree (behaviour unchanged).
- `shellcheck .agents/scripts/interactive-start-helper.sh` is clean. Any existing interactive-start tests under `.agents/scripts/tests/` still pass.

Edit `_interactive_start_resolve_work_dir` in the helper. If a regression case is cheap, extend the existing `test-interactive-start-helper.sh`; don't add new harnesses.

### Files Scope

- `.agents/scripts/interactive-start-helper.sh`
- `.agents/scripts/tests/test-interactive-start-helper.sh`
