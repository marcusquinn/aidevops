## What

Every MCP server must load on demand, including servers a user adds to their own OpenCode config. Today only aidevops registry MCPs are lazy. A user-added MCP keeps whatever `enabled` value the user gave it, so its full tool schema is sent with every request in every session. A user reported two such servers (a reverse-engineering MCP and Google Stitch) loading in every session; that fixed overhead also pushes post-compaction context toward the 240K managed compaction target, a likely contributor to repeated compaction.

Maintainer decision: no MCP is ever always-on, framework or user-added, and there is no opt-out.

## Why

- `registerMcpServers` (`.agents/plugins/opencode-aidevops/mcp-registry.mjs`) only touches registry entries; `registerSingleMcp` leaves user entries alone.
- `aidevops_mcp` (`mcp-activation-tool.mjs`) accepts only registry names, through a `z.enum` fixed at plugin load, so a user MCP has no on-demand path.

## How (worker guidance)

- Treat every non-registry, non-deprecated `config.mcp` entry as on-demand: set `enabled: false` in the loaded config only (never rewrite `opencode.json`), deny its tools globally (`<sanitized name>_*` → false), and generate an activation subagent for it like registry entries with no `agentSource` (generated prompt, untrusted-output and mutation guidance, standard tier).
- Mirror OpenCode's MCP tool-name sanitizing for the tool pattern (`[^a-zA-Z0-9_-]` → `_`).
- Agent name: `<name>-mcp` (or the name itself when it already ends in `mcp`); never merge into an existing non-generated agent of the same name.
- Capture user MCPs before `registerAgents` in `config-hook.mjs` (it registers on-demand agents before `registerMcpServers` runs).
- `aidevops_mcp`: validate names at execute time against a live allowlist (registry + captured user MCPs) and keep the activation-agent identity check as the trust boundary (#aidevops:trust-boundary). Only the user's own configured servers are added; arbitrary commands and URLs stay rejected.
- Registry entries: force `enabled: false` regardless of an `eager` value.
- Log one line per config load naming the user MCPs made on-demand and their activation agents.
- Docs: `.agents/aidevops/architecture.md` MCP strategy section.

### Files Scope

- `.agents/plugins/opencode-aidevops/mcp-registry.mjs`
- `.agents/plugins/opencode-aidevops/user-mcp-on-demand.mjs`
- `.agents/plugins/opencode-aidevops/config-hook.mjs`
- `.agents/plugins/opencode-aidevops/mcp-activation-tool.mjs`
- `.agents/plugins/opencode-aidevops/tools.mjs`
- `.agents/plugins/opencode-aidevops/tests/test-mcp-activation.mjs`
- `.agents/aidevops/architecture.md`

## Out of scope

Follow-up: OpenCode V2 (`v2-mcp-adapter.mjs` only sees registry definitions), Claude Code and Codex MCP registration.

## Verification

- `npm --prefix .agents/plugins/opencode-aidevops test`
- Runtime: load the plugin through `index.mjs` with a config holding a user MCP `{ "stitch": { type: "remote", url: "https://example.invalid/mcp", enabled: true } }`. After the config hook: `config.mcp.stitch.enabled === false`, `config.tools["stitch_*"] === false`, agent `stitch-mcp` exists with `aidevops_mcp` allowed and `stitch_*` allowed, and `aidevops_mcp` connect for `stitch` from agent `stitch-mcp` reaches the client while the same call from `build` is refused.
