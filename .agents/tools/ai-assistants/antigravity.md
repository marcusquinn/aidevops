---
mode: subagent
---

<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2025-2026 Marcus Quinn -->

# Antigravity / agy Integration

`setup.sh --non-interactive` and `aidevops update` install and reconcile the native
`aidevops` plugin for Google Antigravity and the `agy` CLI whenever `agy` is on `PATH`
or `~/.gemini/config` / `~/.gemini/antigravity` exists.

## Installed plugin bundle

Plugin path: `~/.gemini/config/plugins/aidevops/` (override with `ANTIGRAVITY_CONFIG_DIR`).

| Component | Installed path | Purpose |
|---|---|---|
| Manifest & logo | `plugin.json`, `assets/logo.svg` | Registers `aidevops` (enabled by default; user toggle in `config.json` is never overwritten) |
| Framework rules | `rules/AGENTS.md`, `rules/aidevops-antigravity.md` | Always-on framework rules (auto-split on H2 `##` headings if >23.5 KB to prevent 24 KB truncation) and Antigravity tool bridge |
| Contextual rules | `rules/aidevops-build-plus.md`, `rules/aidevops-recommendations.md` | `model_decision` rules for Build+ execution and experience-based tool/service recommendations |
| Main & subagents | `agents/aidevops-*.md` | `aidevops-build-plus` plus domain main/subagents (`3d-modelling`, `seo`, `video`, `audio`, `content`, `legal`, `vault`, etc.) mapped to Antigravity native tools |
| Workflow skills | `skills/aidevops-*/SKILL.md` | Workflow pointer skills generated from shared `aidevops` command definitions |
| Safety & lifecycle hooks | `hooks.json` -> `~/.aidevops/agents/hooks/antigravity_lifecycle.py` | `SessionStart` pointers and `PreToolUse` enforcement via shared `command-policy-helper.py` and `canonical-write-policy-helper.py` |
| Optional MCP defaults | `mcp_config.json` | Standard aidevops MCP entries shipped `disabled: true` so users enable only what they need |

## Tool mapping & safety

- `Bash` -> `run_command` | `Read`/`Glob`/`Grep` -> `read_file` | `Edit` -> `edit_file` | `Write` -> `write_file` | `Task` -> `invoke_subagent` | `TodoWrite` -> `update_steps`.
- The `PreToolUse` hook passes allowed calls through with `{}` (preserving Antigravity's own permission prompts) and returns `{"decision": "deny", "reason": "..."}` only when the shared command-policy or canonical-write guard blocks an operation.
- `hooks.json` runs `exec python3 ...` so `os.getppid()` remains bound to Antigravity's runtime process for worktree lifecycle admission.

## Feature flags & manual reconciliation

- `AIDEVOPS_FEATURE_AGENTS_ANTIGRAVITY=no` skips generating `agents/aidevops-*.md`.
- `AIDEVOPS_FEATURE_COMMANDS_ANTIGRAVITY=no` skips generating `skills/aidevops-*/SKILL.md`.
- Manual refresh: `python3 ~/.aidevops/agents/scripts/antigravity-setup.py all`
- Status check: `python3 ~/.aidevops/agents/scripts/antigravity-setup.py status`
- Schema validation: `agy plugin validate ~/.gemini/config/plugins/aidevops --strict --json`
