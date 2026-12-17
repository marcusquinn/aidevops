## What

Stop OpenCode 2 interactive sessions from relocating their working directory into disposable linked worktrees, and return any session whose linked worktree has been removed to the project's canonical repository root.

## Why

OpenCode 2.4.6's built-in `opencode.tools` plugin appends this to the system prompt on every `context`/`compaction`/`generate` hook when Code Mode `execute` is available:

> When you create a worktree outside the current working directory and intend to use it as your primary working directory, consider using `execute` to call `tools.opencode.session.move` and make the worktree the session's working directory.

aidevops always creates worktrees outside the repository (`${AIDEVOPS_WORKTREE_BASE_DIR}/<repo>-<slug>`), so models follow the nudge. Evidence from the local V2 session DB: 36 sessions called `tools.opencode.session.move`, almost all into the worktree base directory; one interactive session hopped across six release/feature worktrees in one night, and only one ever moved back to the canonical root. After the PR merges and cleanup removes the worktree, the session points at a deleted directory and the client asks the user to pick a new working directory. New work requested in that session also starts from the previous PR's worktree instead of the repository root.

The framework already says to target linked worktrees by absolute path and `workdir` rather than moving the session (`.agents/workflows/worktree.md`, `.agents/reference/session.md`, `.agents/workflows/git-workflow.md` "Same-session recovery"), but those are on-demand docs while the runtime nudge is always loaded.

## How

- New module `.agents/plugins/opencode-aidevops/session-move-guard.mjs`:
  - Rewrite the runtime nudge in the V2 system prompt into the aidevops rule (keep session root, use absolute paths and `workdir`).
  - Block `opencode_session_move` / `opencode.session.move` in `tool.execute.before` when the destination resolves inside a linked Git worktree (git-dir differs from common-dir). Moves to canonical roots and non-Git directories stay allowed (recovery path).
  - Self-heal: when a root session's directory no longer exists, move it to the project's canonical root (`ctx.location.project.directory`, else a cached `git --git-common-dir` parent) via `ctx.session.move(..., delivery: "steer")`. Check after shell/worktree-removal tool calls and on prompt submission.
- Wire it in `.agents/plugins/opencode-aidevops/v2.mjs` (`execute.before`, `execute.after`, `prompt`, `transformContext`).
- Focused node tests in `.agents/plugins/opencode-aidevops/tests/test-session-move-guard.mjs` using temporary Git repos.
- Related defect found while implementing: on OpenCode 2 `OPENCODE_PID` is unset, so `.agents/scripts/pre-edit-check.sh` (and `_registry_release` in `.agents/scripts/worktree-helper-cmds.sh`) passed the tool call's transient shell (`$PPID`) as an explicit worktree owner. The owner died at once and lifecycle cleanup retired the fresh interactive worktree within seconds (registry row: `owner_comm=zsh`, `owner_dead_seen_at` 15 s after claim). Resolve the owner with `_resolve_worktree_owner_pid ""`, the same walk worktree creation uses, so a session that stays at the repository root keeps its worktree.

## Acceptance

- `node --test .agents/plugins/opencode-aidevops/tests/test-session-move-guard.mjs` passes.
- A Code Mode `tools.opencode.session.move({directory: "<linked worktree>"})` is rejected with an actionable message; a move to the canonical root succeeds.
- The runtime's session-move nudge no longer appears in the assembled system prompt.
- Running `pre-edit-check.sh` from an OpenCode 2 tool shell leaves the registry owner as the runtime process, not `zsh`.
- `.agents/scripts/linters-local.sh --changed` passes.

### Files Scope

- `.agents/plugins/opencode-aidevops/session-move-guard.mjs`
- `.agents/plugins/opencode-aidevops/v2.mjs`
- `.agents/plugins/opencode-aidevops/tests/test-session-move-guard.mjs`
- `.agents/workflows/worktree.md`
- `.agents/scripts/pre-edit-check.sh`
- `.agents/scripts/worktree-helper-cmds.sh`
