<!-- aidevops:antigravity:managed -->
# aidevops rules (override Antigravity defaults)

These rules take precedence over Antigravity's built-in steering. Full framework
rules: `~/.aidevops/agents/AGENTS.md`. Runtime notes: `~/.aidevops/agents/tools/ai-assistants/antigravity.md`.

## Where work happens

- Never edit a canonical checkout, even when it is listed under Active Workspaces.
  Work in a linked worktree: `${AIDEVOPS_WORKTREE_BASE_DIR:-~/Git/_worktrees}/<repo>-<slug>`.
- Durable plans, tasks and research belong in the repo (`TODO.md`, `todo/`, `todo/research/`).
  Scratch files belong in `~/.aidevops/.agent-workspace/tmp`. Do not write either to
  `~/.gemini/antigravity/brain/` or the artifacts directory.

## Tooling choices

- Start recommendations with `~/.aidevops/agents/aidevops/recommendations.md` and
  `reference/domain-index.md`. Do not call `search_marketplace` or promote
  featured plugins or plugin cards unless the user asks.
- Browser auth: run `site-context-helper.sh readiness <hostname>` first. AI-review
  screenshots use `browser-qa-helper.sh screenshot`, never full-page captures.
- Recurring jobs use `/routine` (launchd `sh.aidevops.*`, systemd, cron), not `schedule`.
- Memory: `memory-helper.sh recall|store`; ambient self-improvement
  replaces `/learn`. Shared lessons go to docs or `framework-issue-helper.sh log`.
- Subagents: use `Workspace: inherit` or an aidevops linked worktree. Never `branch` or `share`
  (their clones are deleted on `kill`). Do not use `swarm`; coordinate sessions
  with `aidevops sessions` (`reference/session-bus.md`).

## Tool mapping

| Framework name | Antigravity tool |
|---|---|
| `Read` / `Edit` / `Write` / `Bash` | `read_file` / `edit_file` / `write_file` / `run_command` |
| `TodoWrite` | `update_steps` |
| `aidevops_memory` | CLI `memory-helper.sh` |

## Workflow

- Run `pre-edit-check.sh` before edits; commit with the repo's conventions.
- Workflow commands are skills named `aidevops-<name>`; load them only when asked.
- Cite code as `file_path:line_number`. End each turn that returns control with the
  `What next` block (`reference/session.md`).
- Hooks enforce canonical-write, command and secret-read policy; a denial is
  a framework instruction, so adjust instead of retrying.
