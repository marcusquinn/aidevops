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
| Safety & lifecycle hooks | `hooks.json` -> `~/.aidevops/agents/hooks/antigravity_lifecycle.py` | `SessionStart`, `PreInvocation`, `PreToolUse`, and `Stop` enforcement via shared safety guards plus cross-session `aidevops sessions` presence and inbox delivery |
| Wake relay sidecar | `sidecars/session-bus-relay/sidecar.json` -> `~/.aidevops/agents/hooks/antigravity_session_bus_relay.py` | Optional Antigravity App sidecar (user-enabled) that wakes idle App tabs via `agentapi send-message` when peer asks or replies arrive |
| Optional MCP defaults | `mcp_config.json` | Standard aidevops MCP entries shipped `disabled: true` so users enable only what they need |

## Tool mapping & safety

- `Bash` -> `run_command` | `Read`/`Glob`/`Grep` -> `read_file` | `Edit` -> `edit_file` | `Write` -> `write_file` | `Task` -> `invoke_subagent` | `TodoWrite` -> `update_steps`.
- The `PreToolUse` hook returns `{"decision": "allow"}` (required by Antigravity's `PreToolUse` schema; empty `{}` is treated as a denial) when all shared policies pass, and returns `{"decision": "deny", "reason": "..."}` when the shared command-policy, canonical-write, session-owner admission, secret-file read guard (`secret_file_read_guard.py`), unmanaged subagent clone (`Workspace: branch|share`), or marketplace-steering policy blocks an operation.
- `hooks.json` runs `exec python3 ... --event <SessionStart|PreInvocation|PreToolUse|Stop>` so `os.getppid()` remains bound to Antigravity's runtime process and desktop runtimes that omit `hookEventName` still enforce every policy.

## Cross-session messaging (`aidevops sessions`)

Antigravity sessions share the local `aidevops sessions` bus with both other Antigravity sessions and live OpenCode sessions (`reference/session-bus.md`):

- `SessionStart` and `PreInvocation` register presence as `agy_<conversationId>` (`[antigravity]`) and automatically inject pending peer messages as `[aidevops session-bus]` system messages before model turns.
- `Stop` continues once if an unread peer `ask`/`reply` arrived mid-turn (guarded by `continuationActive`), then marks the session `idle` and notifies `notify-when-idle` subscribers.
- Inside `run_command`, `ANTIGRAVITY_CONVERSATION_ID` is resolved automatically, so `aidevops sessions list|who|send|ask|reply|inbox|watch-inbox` work with no extra flags.
- **Idle wakeups:** In Antigravity App, enable the `AI DevOps Session Bus Relay` sidecar (`aidevops/session-bus-relay`) once in Sidecars/Automations or `~/.gemini/config/config.json` to wake idle tabs automatically via `agentapi send-message`. In interactive `agy` CLI sessions, run `aidevops sessions watch-inbox --once` as a background task to wake on incoming peer asks/replies. For persistent warm `agy` CLI daemons with a local HTTP wake/injection API, use `aidevops agy-serve start --daemon` (`status`, `send`, `stop`; loopback `127.0.0.1` with per-process bearer auth). Without either active, queued messages deliver on the tab's next turn.

## Feature flags & manual reconciliation

- `AIDEVOPS_FEATURE_AGENTS_ANTIGRAVITY=no` skips generating `agents/aidevops-*.md`.
- `AIDEVOPS_FEATURE_COMMANDS_ANTIGRAVITY=no` skips generating `skills/aidevops-*/SKILL.md`.
- `AIDEVOPS_ALLOW_AGY_MARKETPLACE=1` allows `search_marketplace` calls when explicitly desired.
- Manual refresh: `python3 ~/.aidevops/agents/scripts/antigravity-setup.py all`
- Status check: `python3 ~/.aidevops/agents/scripts/antigravity-setup.py status`
- Schema validation: `agy plugin validate ~/.gemini/config/plugins/aidevops --strict --json`

## OpenCode consultant subagent

OpenCode sessions can invoke `agy` as a quota-aware, read-only consultant subagent (`aidevops_agy_consult`, behind `aidevops_on_demand` in V1 and Code Mode deferred in V2) with canonical tier routing and main-agent domain seed alignment. See `reference/agy-consultant.md`.
