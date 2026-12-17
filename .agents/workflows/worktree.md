---
description: Parallel branch development with git worktrees
mode: subagent
tools:
  read: true
  write: false
  edit: false
  bash: true
  glob: true
  grep: true
  webfetch: false
  task: false
---

<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2025-2026 Marcus Quinn -->

# Git Worktree Workflow

<!-- AI-CONTEXT-START -->

## Quick Reference

- **Purpose**: Separate working directories per branch — no branch-switching conflicts
- **Core principle**: A canonical repo (`~/Git/<repo>` for a configured personal owner or `~/Git/<owner>/<repo>` otherwise) ALWAYS stays on `main`. Create durable linked worktrees under `${AIDEVOPS_WORKTREE_BASE_DIR:-~/Git/_worktrees}`, not runtime temp dirs (details: `reference/repo-organization.md`). **Never `git checkout -b` in the main repo** — the next session inherits wrong state.
- **Same-session default**: For the active objective, keep the current chat and target the linked path with file tools and Bash `workdir`; a new chat is only for explicit parallel work, unrelated context, or a verified ownership/permission block.
- **Session root stays put**: never relocate the session into a linked worktree (cleanup deletes it after merge, and later work must start from the repository root). On OpenCode 2 the plugin blocks `session.move` into linked worktrees and returns a session whose worktree was removed to the canonical checkout (GH#43224).
- **Preferred tool**: [Worktrunk](https://worktrunk.dev) (`brew install max-sixty/worktrunk/wt`) — full docs: `tools/git/worktrunk.md`
- **Fallback**: `~/.aidevops/agents/scripts/worktree-helper.sh`

<!-- AI-CONTEXT-END -->

## Commands

**Worktrunk** (preferred — shell cd, hooks, CI status, merge workflow):

```bash
wt switch -c feature/my-feature        # Create worktree + cd into it (configure path_template to ~/Git/_worktrees)
wt list                                # List worktrees with CI status
wt merge                               # Squash/rebase/merge + cleanup
wt remove                              # Remove current worktree
wt switch -c hotfix/security-patch     # Hotfix without leaving feature work
opencode ~/Git/_worktrees/owner-myrepo-feature-auth/  # Multiple AI sessions on separate worktrees
```

**worktree-helper.sh** (fallback — no cd support):

```bash
${AIDEVOPS_DIR:-$HOME/.aidevops}/agents/scripts/worktree-helper.sh add feature/my-feature          # Auto-path: ~/Git/_worktrees/[<owner>-]<repo>-feature-my-feature; cd into printed path
${AIDEVOPS_DIR:-$HOME/.aidevops}/agents/scripts/worktree-helper.sh add feature/my-feature "$HOME/Git/_worktrees/<owner>-<repo>-feature-my-feature"  # Explicit central path
${AIDEVOPS_DIR:-$HOME/.aidevops}/agents/scripts/worktree-helper.sh add feature/my-feature --sparse # Skip .aidevops/worktree-sparse.conf bulk-data dirs
${AIDEVOPS_DIR:-$HOME/.aidevops}/agents/scripts/worktree-helper.sh list                            # List worktrees
${AIDEVOPS_DIR:-$HOME/.aidevops}/agents/scripts/worktree-helper.sh status                          # Status overview
${AIDEVOPS_DIR:-$HOME/.aidevops}/agents/scripts/worktree-helper.sh remove feature/auth             # Removes directory, NOT the branch
${AIDEVOPS_DIR:-$HOME/.aidevops}/agents/scripts/worktree-helper.sh clean                           # Batch cleanup merged branches (interactive, runs git fetch --prune)
```

## Integration

`pre-edit-check.sh` works in any worktree — main or linked. After creating a
linked worktree for the active objective, run it against that path and continue
in the same session; the session root need not change.

**Localdev (t1224.8):** Worktree creation auto-sets branch-specific subdomain routing (`https://feature-auth.myapp.local`). Removal auto-cleans the route.

**Session recovery:** After creating branches, title issue/PR sessions as `Issue #123: succinct description` or `PR #456: succinct description`; otherwise run `session-rename_sync_branch`. Check `worktree-sessions.sh list` before closing PRs or deleting branches.

```bash
${AIDEVOPS_DIR:-$HOME/.aidevops}/agents/scripts/worktree-sessions.sh list   # List worktrees with matching sessions
${AIDEVOPS_DIR:-$HOME/.aidevops}/agents/scripts/worktree-sessions.sh open   # Interactive: select + open
```

**Task-scoped sparse worktrees (GH#41529):** a repository with bulk generated data lists those directories, one per line, in the tracked file `.aidevops/worktree-sparse.conf`. Pulse-created worker trees then skip them except the issue's `Files Scope` paths (globs allowed). They stay full when the issue has no Files Scope, when Git is older than 2.36, when sparse setup fails, or when `AIDEVOPS_WORKTREE_SPARSE=0` is set. Pass `add --sparse` for an interactive slim tree. In a sparse tree, read other files with `git show HEAD:<path>`, and run `git sparse-checkout add <path>` before writing elsewhere, because `git add` refuses paths outside the sparse definition. A worktree added from a sparse tree inherits its patterns. Code: `scripts/worktree-sparse-lib.sh`.

**Worker self-cleanup (GH#6740):** `full-loop-helper.sh merge` defers current linked-worktree removal to the pulse cleanup stage after parent runtime exit. A runtime can retain a logical `--dir` reference without an observable process cwd, so synchronous removal is unsafe. See `full-loop.md` Step 4.9 and `commands/worktree-cleanup.md`.

## Ownership Safety (t189)

Worktrees registered to creating session's PID in SQLite (`~/.aidevops/.agent-workspace/worktree-registry.db`) — prevents cross-session removal.

On an enrolled tree, every ownership write (`register_worktree --owner-pid`, claims, transfers, `adopt`) is also admitted into the lifecycle registry, which is the only retirement authority (GH#43068). A live registered owner keeps the tree out of `.reclaim-trash/` until it exits or its session relinquishes. Worktrees are otherwise disposable and reconstructable: after retirement, recover from the branch, `refs/aidevops/wip/<generation>`, `<base>/.reclaim-trash/` (48 h grace) or the originating issue/session. Target a linked worktree by path or `workdir` rather than moving the session's root directory. Contract: `reference/worktree-registry.md` "Shared-registry owner admission".

```bash
${AIDEVOPS_DIR:-$HOME/.aidevops}/agents/scripts/worktree-helper.sh registry list    # View ownership
${AIDEVOPS_DIR:-$HOME/.aidevops}/agents/scripts/worktree-helper.sh registry prune   # Prune stale entries (dead PIDs, missing dirs)
${AIDEVOPS_DIR:-$HOME/.aidevops}/agents/scripts/worktree-helper.sh remove feature/branch --force  # Override ownership (use with caution)
```

## Troubleshooting

| Problem | Fix |
|---------|-----|
| "Branch is already checked out" | `git worktree list \| grep feature/auth` — use or remove that worktree |
| "Worktree path already exists" | `worktree-helper.sh remove feature/auth --force` if safe, then re-add under `~/Git/_worktrees` |
| Stale worktree references | `git worktree prune` |
| Detached HEAD | `cd` into worktree, `git checkout feature/auth` |
| Worktree deleted mid-session | `git branch --list feature/my-feature` → `worktree-helper.sh add feature/my-feature` → restore the logged `dirty_backup=` ID with `dirty-worktree-backup-helper.sh restore` (`reference/dirty-worktree-preservation.md`). Never use a bare `git stash pop`: the stash list is shared by all worktrees |

## Related

| File | When to Read |
|------|--------------|
| `git-workflow.md` | Branch naming, commit conventions |
| `branch.md` | Branch type selection |
| `multi-repo-workspace.md` | Multiple repositories |
| `pr.md` | Pull request creation |
