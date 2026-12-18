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
| Contextual rules | `rules/aidevops-build-plus.md`, `rules/aidevops-recommendations.md`, `rules/aidevops-antigravity-extras.md` | `model_decision` rules for Build+ execution, tool/service recommendations, and Antigravity-native capabilities (Nano Banana, built-in browser, lean `aidevops-build-plus` bridging) |
| Main & subagents | `agents/aidevops-*.md` | `aidevops-build-plus` coordinates (`mainAgent: true`, includes `update_steps`, `manage_subagents`, `ask_question`, `schedule`); indexed specialists are subagents without `invoke_subagent`. Generate with `AIDEVOPS_SPECIALIST_VISIBILITY=show` to restore only the previous main-capable profiles. |
| Workflow skills | `skills/aidevops-*/SKILL.md` | Explicit-only (`disable-model-invocation: true`) slash-command skills generated from shared `aidevops` command definitions so `/aidevops:aidevops-*` works without consuming `<skills>` model context budget |
| Codex skill dedupe | `~/.gemini/config/skills.json` | When Codex-managed `~/.agents/skills/aidevops-*` skills exist, excludes those duplicates from Antigravity while preserving user manifest entries and personal skills (not created when Codex skills are absent) |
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
- Copy `@<last six>` from `aidevops sessions list` or the session-start label. The App's `agentapi` cannot rename existing conversations; `send-message --title` labels a message, not the conversation.
- Default `all` setup adds a window `title` command to `~/.gemini/antigravity-cli/settings.json` when the CLI directory exists and the key is absent. The command follows `conversation_title` and uses `conversation_id`, not the CLI process's `session_id`. Custom title settings are preserved. Set `AIDEVOPS_SESSION_TITLE_ID=false` to omit the address.
- `Stop` continues once if an unread peer `ask`/`reply` arrived mid-turn (guarded by `continuationActive`), then marks the session `idle` and notifies `notify-when-idle` subscribers.
- Inside `run_command`, `ANTIGRAVITY_CONVERSATION_ID` is resolved automatically, so `aidevops sessions list|who|send|ask|reply|inbox|read|watch-inbox` work with no extra flags.
- **Idle wakeups:** In Antigravity App, enable the `AI DevOps Session Bus Relay` sidecar (`aidevops/session-bus-relay`) once in Sidecars/Automations or `~/.gemini/config/config.json` to wake idle tabs automatically via `agentapi send-message`. In interactive `agy` CLI sessions, run `aidevops sessions watch-inbox --once` as a background task to wake on incoming peer asks/replies. For persistent warm `agy` CLI daemons with a local HTTP wake/injection API, use `aidevops agy-serve start --daemon` (`status`, `send`, `stop`; loopback `127.0.0.1` with per-process bearer auth). Without either active, queued messages deliver on the tab's next turn.

## Feature flags & manual reconciliation

- `AIDEVOPS_FEATURE_AGENTS_ANTIGRAVITY=no` skips generating `agents/aidevops-*.md`.
- `AIDEVOPS_FEATURE_COMMANDS_ANTIGRAVITY=no` skips generating `skills/aidevops-*/SKILL.md`.
- `AIDEVOPS_ALLOW_AGY_MARKETPLACE=1` allows `search_marketplace` calls when explicitly desired.
- Manual refresh: `python3 ~/.aidevops/agents/scripts/antigravity-setup.py all`
- Status check: `python3 ~/.aidevops/agents/scripts/antigravity-setup.py status`
- Schema validation: `agy plugin validate ~/.gemini/config/plugins/aidevops --strict --json`

## Troubleshooting: Linux / Ubuntu terminal sandbox

On Ubuntu 24.04+ (including 26.04 LTS), `kernel.apparmor_restrict_unprivileged_userns = 1`
is enabled by default. Because `agy` creates its Linux terminal sandbox using unprivileged
kernel namespaces (`unshare`), sandbox initialization fails, `auto` mode is hidden from
the TUI and `/config`, and **every** agent shell command prompts for approval. This is an
Ubuntu AppArmor restriction, not an aidevops plugin or hook failure.

Confirm the symptom in the CLI log:

```bash
rg "Terminal sandbox unavailable" ~/.gemini/antigravity-cli/log/
```

### Narrow per-binary AppArmor profile (recommended)

Prefer a per-binary AppArmor profile over disabling `kernel.apparmor_restrict_unprivileged_userns`
system-wide. Resolve the actual `agy` binary path first (`readlink -f "$(command -v agy)"`,
typically `<HOME>/.local/bin/agy`, which stays stable across self-updates), then create
`/etc/apparmor.d/agy` following Ubuntu's `/etc/apparmor.d/code` pattern:

```apparmor
abi <abi/4.0>,
include <tunables/global>

profile agy <resolved-agy-path> flags=(unconfined) {
  userns,
  include if exists <local/agy>
}
```

- Use `abi <abi/4.0>,` for compatibility across Ubuntu 24.04 LTS (AppArmor 4.0) and
  Ubuntu 26.04 LTS (AppArmor 5.0 supports 4.0 profiles; 26.04 hosts may optionally use `abi <abi/5.0>,`).
- Replace `<resolved-agy-path>` with the exact output of `readlink -f "$(command -v agy)"`
  (or `@{HOME}/.local/bin/agy` on multi-user hosts).
- aidevops never invokes `sudo` or modifies `/etc/apparmor.d/` automatically; run the load
  and undo commands manually:

```bash
# Load the profile
sudo apparmor_parser -r /etc/apparmor.d/agy

# Verify after starting a fresh agy session (newest log should have no match and TUI shows auto)
latest_log=$(find ~/.gemini/antigravity-cli/log -maxdepth 1 -type f -printf '%T@ %p\n' | sort -rn | head -n 1 | cut -d' ' -f2-)
rg "Terminal sandbox unavailable" "$latest_log"
python3 ~/.aidevops/agents/scripts/antigravity-setup.py status

# Undo / remove the profile
sudo apparmor_parser -R /etc/apparmor.d/agy && sudo rm /etc/apparmor.d/agy
```

**Antigravity desktop App (snap / tarball):** The desktop App hits the same Ubuntu `userns`
restriction and needs a separate AppArmor profile pointing at its own resolved binary path.

## OpenCode consultant subagent and headless runtime

- **Interactive OpenCode subagent:** OpenCode sessions can invoke `agy` as a quota-aware consultant or Nano Banana image subagent (`aidevops_agy_consult`, behind `aidevops_on_demand` in V1 and Code Mode deferred in V2) with dual-pool (`gemini` / `third_party` / `auto`) routing and main-agent domain seed alignment.
- **Headless runtime (`--runtime agy`):** `headless-runtime-helper.sh run --runtime agy` (alias `antigravity`) runs quota-checked headless `agy` workers (`--output-format stream-json`), and `AIDEVOPS_HEADLESS_AGY_FALLBACK=1` enables opt-in fallback when all OpenCode providers are exhausted (exit `75`). OpenCode stays the default runtime, and `local-only`, `--private-workload`, `triage`, and `model-replay` remain blocked from `agy`. See `reference/agy-consultant.md`.
