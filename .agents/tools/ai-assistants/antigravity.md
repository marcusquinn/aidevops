---
mode: subagent
---

<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2025-2026 Marcus Quinn -->

# Antigravity integration

`setup.sh --non-interactive` and `aidevops update` install a native **aidevops plugin**
when Antigravity (App, `agy` CLI or IDE) is present: `agy` on PATH, or any of
`~/.gemini/antigravity`, `~/.gemini/antigravity-cli`, `~/.gemini/antigravity-ide`,
`~/.gemini/config`. Without Antigravity setup does nothing. Restart Antigravity
afterwards so rules, hooks and agents load.

## Start working

```bash
agy --agent aidevops
```

Pick another aidevops agent (`build-plus`, `research`, `seo`, ...) the same way, or from
Customizations > Custom Agents. Workflow commands are skills: ask for
`aidevops-full-loop`, `aidevops-build-plus` or any other `aidevops-*` skill by name.

## Installed surfaces

All plugin files live in `~/.gemini/config/plugins/aidevops/` (override the parent with
`ANTIGRAVITY_CONFIG_DIR`). Toggle the plugin in Customizations (`customization://aidevops`).

| Capability | Antigravity integration |
|---|---|
| Rules that override built-in steering | `rules/AGENTS.md` (about 2 KB, far below the 24,000-byte per-file cap) |
| Write-time safety | root `hooks.json` runs `hooks/antigravity_lifecycle.py` for `SessionStart`, `PreToolUse`, `Stop` |
| Main agents | `agents/<name>/agent.md` for `aidevops` plus every primary agent in `~/.aidevops/agents/*.md` |
| Advisory subagents | `domain-focused` and `domain-light` (no tools), mirroring OpenCode |
| Workflow commands | pointer skills `~/.agents/skills/aidevops-*/SKILL.md` (shared with Codex; personal skills preserved) |
| MCP | missing shared defaults added to `~/.gemini/config/mcp_config.json` as `"disabled": true` |

The plugin never writes `~/.gemini/config/config.json`: Antigravity manages it
(userSettings, permission grants) and direct edits bypass live reload.

## What the plugin overrides

| Antigravity default | aidevops behaviour |
|---|---|
| Edit inside Active Workspaces | Linked worktrees only; `edit_file`/`write_file` into a canonical checkout is denied |
| Plans and scratch in `~/.gemini/antigravity/brain/` | Repo `TODO.md`, `todo/`, or `~/.aidevops/.agent-workspace/tmp`; writes to `brain/` denied |
| `search_marketplace` and plugin cards | Denied; start from `aidevops/recommendations.md` |
| `schedule` | Asks (denies for workers); use `/routine` |
| `invoke_subagent` / `swarm` with `branch` or `share` | Denied (unmanaged clones, deleted on `kill`); use `inherit` |
| Unguarded shell and secret reads | Shared command policy and secret-file read guard |

Opt-in environment variables (set in the shell that launches Antigravity):
`AIDEVOPS_ALLOW_AGY_MARKETPLACE=1`, `AIDEVOPS_ALLOW_AGY_SCHEDULE=1`,
`AIDEVOPS_ALLOW_AGY_ARTIFACTS=1`, `AIDEVOPS_STOP_HOOK_DISABLE=1`.

`SessionStart` injects a short pointer to `~/.aidevops/agents/AGENTS.md` only when no
workspace already has `.agents/AGENTS.md`, so the aidevops repo does not load it twice.
`Stop` reuses the shared continuation hook and never blocks when `continuationActive`
is set, the transcript format is unrecognised, or the session is a worker.

## Settings

| Variable | Effect |
|---|---|
| `AIDEVOPS_FEATURE_ANTIGRAVITY_PLUGIN=no` | Skip plugin, hooks and agents |
| `AIDEVOPS_FEATURE_ANTIGRAVITY_MCP=no` | Skip MCP reconciliation |
| `AIDEVOPS_FEATURE_COMMANDS_ANTIGRAVITY=no` | Skip workflow skills |

Antigravity connects every enabled MCP server at startup and cannot connect disabled
ones on demand, so shared defaults stay disabled until you enable them. Prefer
`mcporter` or the shared CLI helpers for occasional use. Heavy `swarm` can be switched
off in Customizations; the hook already blocks its unmanaged workspaces.

## Cross-session coordination

OpenCode provides live inter-session messaging. From Antigravity use the CLI:
`aidevops sessions` (`reference/session-bus.md`). Inbound push delivery is not
installed.

## Runtime differences

No per-agent permission profile beyond the `tools:` allowlist, no OpenCode MCP
connect tool, and no headless aidevops dispatch runner: headless work stays on the
OpenCode and Claude Code runners. Hooks cover Antigravity's local tool paths, not hosted
tools. Session history is not mined.

## Verification

```bash
python3 ~/.aidevops/agents/scripts/antigravity-setup.py all   # reconcile now
agy plugin validate ~/.gemini/config/plugins/aidevops          # when agy is installed
python3 .agents/scripts/tests/test-antigravity-setup.py        # repository tests
```

Remove `~/.gemini/config/plugins/aidevops/` (or disable the plugin in Customizations)
to roll back; other runtimes are unaffected.
