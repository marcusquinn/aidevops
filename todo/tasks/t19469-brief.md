## What

Incremental and scoped agent deploys activate a new immutable runtime bundle at `~/.aidevops/agents` but never re-run the private agent-source sync. The root symlinks for primary agents (`~/.aidevops/agents/<name>.md` → `custom/<source>/<name>/<name>.md`) vanish, while the regenerated `~/.config/opencode/opencode.json` still contains `"prompt": "{file:~/.aidevops/agents/<name>.md}"`. OpenCode then refuses to start in every repo:

```text
Configuration is invalid at ~/.config/opencode/opencode.json: bad file reference: "{file:~/.aidevops/agents/<name>.md}" ~/.aidevops/agents/<name>.md does not exist
```

## Evidence (2026-12-01, v3.39.316)

- Bundle `3.39.316-3c5a3d25a6ef-…` was activated at 23:24 with no primary-agent symlink. Earlier bundles (`3.39.306…`, `3.39.308…`, `3.39.310…`, `3.39.313…`, `3.39.316-ca1bc0fbfd64…`) each have it, created minutes after bundle creation by a full setup.
- `opencode.json` was rewritten at 23:25 and still referenced the agent, so every new OpenCode launch failed.
- Running `agent-sources-helper.sh sync` recreated the symlink in the active bundle, and `opencode debug config` then exited 0.

## Root cause

`setup.sh` runs `sync_agent_sources` only in the full non-interactive path (`.agents/scripts/setup/modules/setup-execution.sh`, `_time_step "sync_agent_sources"` around line 427). Two paths call `deploy_aidevops_agents` and runtime-config reconciliation but skip the sync:

- `_setup_run_ai_session_incremental` (lines ~231-237), the AI-session incremental deploy.
- `_setup_run_scoped_stage` for the `agents` stage (lines ~286-291).

The incremental path also regenerates configs before any sync could run, so the config can reference a file that the new bundle does not contain.

## How (files)

1. `.agents/scripts/setup/modules/setup-execution.sh`: in both paths, call `_time_step "sync_agent_sources" sync_agent_sources` right after `deploy_aidevops_agents` succeeds and before `_setup_reconcile_runtime_config` / `_deploy_hotfix_config`. Follow the full path's ordering.
2. Defence in depth in `.agents/scripts/lib/agent_config.py` `get_agent_config()` / `discover_primary_agents()`: never emit a `{file:~/.aidevops/agents/<file>}` prompt when that path does not resolve at generation time. Skip the agent and warn instead, because one missing prompt file blocks OpenCode startup in every repo.
3. Optional: `verify_aidevops_runtime_bundle_convergence` could check that every registered primary agent in `~/.config/aidevops/agent-sources.json` resolves in the active bundle.

### Files Scope

- .agents/scripts/setup/modules/setup-execution.sh
- .agents/scripts/lib/agent_config.py
- .agents/scripts/tests/test-agent-sources-core-layout.sh

## Verification

- Existing tests: `.agents/scripts/tests/test-agent-sources-core-layout.sh` and `.agents/scripts/tests/test-agent-source-manifest-index.sh`. Extend the core-layout test only if it is the cheapest way to cover "incremental deploy keeps the primary symlink".
- Manual: register a private source with a `mode: primary` agent, run the AI-session incremental setup stage, then confirm `ls -la ~/.aidevops/agents/<name>.md` resolves and `opencode debug config` exits 0.
- `shellcheck` on the changed shell files.
