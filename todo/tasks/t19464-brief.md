## What

Extend the "no MCP is always-on" contract from GH#40958 (OpenCode V1) to the remaining runtimes, so user-added MCP servers also start disconnected and connect on demand:

1. OpenCode V2 plugin: `v2-mcp-adapter.mjs` only adds registry definitions inside `ctx.mcp.transform`; user servers already present in the editor stay as configured. Disable every non-registry server in the transform, generate the same `<name>-mcp` activation agents in the V2 agent transform (`registerV2OnDemandMcpAgents`), and pass `userMcps` into `createTools` in `v2.mjs` so `aidevops_mcp` accepts them.
2. Codex: `codex-mcp-config.py` reconciles only framework defaults. Decide whether Codex has an on-demand path; if not, document the gap rather than silently disabling user servers it cannot reconnect.
3. Claude Code: confirm whether its native deferred MCP tool loading already avoids per-request schema cost; document the outcome.

## Why

GH#40958 fixed the reported case (user-added MCPs such as Google Stitch and a reverse-engineering MCP loading in every session) for OpenCode V1 only. The maintainer decision is that no MCP is ever always-on, in any runtime.

## How

- Reference implementation: `.agents/plugins/opencode-aidevops/user-mcp-on-demand.mjs` (`captureUserOnDemandMcps`), `config-agent-profiles.mjs` (`registerUserOnDemandMcpAgents`), and the `userMcps` option of `mcp-activation-tool.mjs`.
- V2 MCP editor API: use the `editor` methods already used in `v2-mcp-adapter.mjs`; listing existing server names in the editor is not yet used anywhere, so verify the available method before relying on it.
- Keep the activation-agent identity check as the trust boundary.

### Files Scope

- `.agents/plugins/opencode-aidevops/v2-mcp-adapter.mjs`
- `.agents/plugins/opencode-aidevops/v2.mjs`
- `.agents/plugins/opencode-aidevops/v2-on-demand-mcp-agents.mjs`
- `.agents/scripts/codex-mcp-config.py`
- `.agents/aidevops/architecture.md`

## Verification

- `npm --prefix .agents/plugins/opencode-aidevops test`
- V2: a user MCP present in the V2 MCP editor ends with `disabled: true`, a `<name>-mcp` agent exists, and `aidevops_mcp` connect succeeds only from that agent.
- Codex: `python3 .agents/scripts/tests/test-codex-mcp-config.py` passes with any new behavior covered.
