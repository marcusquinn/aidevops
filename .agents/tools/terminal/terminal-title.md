---
description: Terminal tab/window title integration for git context
mode: subagent
tools:
  read: true
  write: false
  edit: false
  bash: true
  glob: true
  grep: true
  webfetch: false
---

<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2025-2026 Marcus Quinn -->

# Terminal Title Integration

<!-- AI-CONTEXT-START -->

## Quick Reference

- **Purpose**: Sync terminal tab titles with git repo/branch via OSC escape sequences
- **Script**: `~/.aidevops/agents/scripts/terminal-title-helper.sh`
- **Auto-sync**: Runs via `pre-edit-check.sh` on task refs in linked worktrees
- **Session sync**: For issue/PR work, OpenCode session titles should begin with `Issue #123:` or `PR #456:` plus a succinct description; branch auto-sync is only the fallback when no issue/PR context exists. Force branch sync via `session-rename_sync_branch`.
- **Session status**: Interactive OpenCode root sessions prefix the terminal-only title with ⚪ from the first submitted user message and retain it across descriptive title updates, 🔴 for `retry`, 🟡 while awaiting permission or a question answer, and 🟢 for `idle`. Stored OpenCode session titles remain unchanged.

**Commands**:

```bash
terminal-title-helper.sh sync              # Sync tab with current repo/branch
terminal-title-helper.sh rename "My Project"  # Set custom title
terminal-title-helper.sh reset             # Reset to default
terminal-title-helper.sh detect            # Check terminal compatibility
```

**Title Formats** (set via `TERMINAL_TITLE_FORMAT`):

| Format | Example |
|--------|---------|
| `repo/branch` (default) | `aidevops/feature/xyz` |
| `branch` | `feature/xyz` |
| `repo` | `aidevops` |
| `branch/repo` | `feature/xyz (aidevops)` |

**Environment Variables**:

| Variable | Default | Description |
|----------|---------|-------------|
| `TERMINAL_TITLE_FORMAT` | `repo/branch` | Title format |
| `TERMINAL_TITLE_ENABLED` | `true` | Set `false` to disable |
| `AIDEVOPS_TAB_STATUS_ENABLED` | `true` | Set `false` to retain dynamic titles without OpenCode status glyphs |
| `AIDEVOPS_TERMINAL_TITLE_OWNER` | `aidevops` | Managed OpenCode launches use one aidevops OSC writer; set `native` to delegate in-TUI OSC exclusively to OpenCode |
| `OPENCODE_DISABLE_TERMINAL_TITLE` | `1` when aidevops owns titles | Prevent OpenCode from racing the status-decorated title; an explicit value is preserved |

<!-- AI-CONTEXT-END -->

## How It Works

Uses OSC escape sequences (`printf '\033]0;%s\007' "title"`). **Full support**: Tabby, iTerm2, Windows Terminal, Kitty, Alacritty, WezTerm, Hyper, GNOME Terminal, Konsole, VS Code Terminal, xterm. **Partial**: Apple Terminal (basic), tmux/screen (requires config).

The OpenCode plugin consumes the first root-user `message.updated` event plus `session.status`, `permission.asked`, `permission.replied`, `question.asked`, `question.replied`, and `question.rejected` events only for the active interactive root session. Subagent and headless-worker events are ignored. Managed launchers disable OpenCode's competing native terminal-title writer, shell helpers yield while OpenCode is active, and native session-rename tools share the plugin controller so status remains applied across title changes.

OpenCode V2 (`opencode2`) runs server plugins in a tty-less background service, so the status title comes from the TUI entrypoint `plugins/opencode-aidevops/v2-plugin/tui.mjs` instead. It reads the TUI session store (running → ⚪, pending permission or form/question → 🟡, otherwise 🟢), writes through the TUI renderer, writes immediately on status or title changes, and re-applies an unchanged title every 2s so V2's own `OC | <title>` writer cannot persist. `OPENCODE_DISABLE_TERMINAL_TITLE` has no effect on V2; the ownership variables above still apply.

V2 session titles double as tab labels, so the `· AIDevOps <version>` suffix is not written into them. The same TUI entrypoint instead renders muted version labels into V2 UI slots: `AIDevOps <version>` in `prompt.footer.status` (home and session prompts) and `OpenCode <version> · AIDevOps <version>` in `sidebar.footer`. `sidebar.content` and `home.footer.status` are opt-in. The AIDevOps version is a live signal refreshed from the version file (cached for 60s), so `aidevops update` appears in running sessions without a restart. Choose slots with `AIDEVOPS_TUI_VERSION_SLOTS=<comma list>` or disable with `AIDEVOPS_TUI_VERSION_SLOTS=none`.

OpenCode 1.x matches this: setup registers `plugins/opencode-aidevops/v1-tui/tui.tsx` in `~/.config/opencode/tui.json` and disables the built-ins it replaces (`internal:sidebar-mcp`, `internal:sidebar-footer`). The sidebar footer reads `OpenCode <version> · AIDevOps <version>`, and the MCP section starts collapsed. The V1 session-title suffix is paused; set `AIDEVOPS_SESSION_TITLE_VERSION_SUFFIX=true` to restore it. To revert the sidebar, set `aidevops-tui` to `false` and both built-ins to `true` under `plugin_enabled` in `tui.json`.

Both runtimes add an expanded **Prompts** section immediately below the session title, ahead of context and MCP content. It lists the latest eight real user-text prompts, newest first, on truncated single lines; synthetic/ignored text and file-only or compaction messages are omitted. Click **Prompts** to collapse/expand, or a prompt row (or the collapsed count) to open the native **Jump to message** timeline dialog. Empty sessions hide the section. Set `AIDEVOPS_TUI_PROMPTS=false` (also `0` or `none`) before launch to opt out without changing other sidebar features. Restart the TUI after plugin or environment changes. To roll back only this addition in either runtime, use that opt-out or revert its implementation commit; V1's full-sidebar revert remains the `plugin_enabled` procedure above.

## Shell Integration

| Shell | Config file | Hook |
|-------|-------------|------|
| Bash | `~/.bashrc` | `PROMPT_COMMAND='terminal-title-helper.sh sync 2>/dev/null'` |
| Zsh | `~/.zshrc` | `precmd() { terminal-title-helper.sh sync 2>/dev/null }` |
| Fish | `~/.config/fish/config.fish` | `function fish_prompt; terminal-title-helper.sh sync 2>/dev/null; end` |

## Troubleshooting

- **Not updating**: Run `terminal-title-helper.sh detect`. Verify git repo (`git rev-parse --is-inside-work-tree`) and `TERMINAL_TITLE_ENABLED != false`.
- **Wrong format**: `echo $TERMINAL_TITLE_FORMAT`
- **tmux** (`~/.tmux.conf`): `set -g set-titles on` + `set -g set-titles-string "#T"`
- **screen** (`~/.screenrc`): `termcapinfo xterm* ti@:te@`
- **VS Code**: Enable "Terminal > Integrated: Allow Workspace Shell"
- **Live-verifying TUI plugin changes (OpenCode 1.x)**: run `opencode-test-helper.sh tui-capture --session <id> --out <temp text file> --expect "MCP" --expect "AIDevOps <version>"` from the session's launcher directory (or supply `--cwd <launch directory>`). The helper derives the launcher's per-project data directory, renders a temporary read-only-source SQLite snapshot in a bounded pty (20s, 200×50 by default), answers cursor queries, terminates the child, and writes ANSI-stripped render text. This is a transcript of screen updates, not a final-screen emulator. Repeat `--expect` to assert text; missing strings and `Session not found` fail with diagnostics. Use `--data-dir <XDG data directory>` for non-project sessions, `--seconds`, `--cols`/`--rows` for capture sizing, and `--tui-config <temp tui.json>` for an overlay: never edit `~/.config/opencode/tui.json` or `opencode.json` for a test. The source session DB and overlay are not edited. `--binary opencode2` is best effort until V2 is verified.
  - **Worktree plugin isolation**: OpenCode merges the overlay with global TUI config; a global plugin with the same ID (such as `aidevops-tui`) can silently shadow the worktree entry. Add `--isolated-config --tui-config <temp tui.json>` and `--expect <new visible text>` to verify the worktree copy. The helper copies the overlay to a temporary `config/opencode/tui.json` and sets `XDG_CONFIG_HOME` and `OPENCODE_TUI_CONFIG` only for the renderer child, then removes the copy after capture. Use absolute plugin paths in the overlay because its config directory changes. Isolation also excludes the usual global OpenCode config, agents and plugins; it does not disable project config or other inherited environment overrides. Without `--isolated-config`, overlay behavior is unchanged. Isolation requires `--tui-config` or an inherited `OPENCODE_TUI_CONFIG`.
  - **Snapshot budget**: prefer a small project's session data via `--cwd` or an explicit `--data-dir`. Project databases can be very large (one observed DB was 84 GB); the read-only SQLite backup can exceed a 120s command budget before rendering begins. `--seconds` bounds rendering only, not the snapshot step.

## Related

- [Remote Tabby/tmux sessions](remote-sessions.md) - Stable attachments, reviewed title forwarding, opt-in clipboard permissions
- `workflows/git-workflow.md` - Git workflow with branch naming
- `workflows/branch.md` - Branch creation and lifecycle
- `tools/opencode/opencode.md` - OpenCode session management
