## What

The t18957 compaction recovery for a Luna *entitlement* rejection (HTTP 400/404 `model_not_found` / "not supported when using Codex with a ChatGPT account") has two gaps:

1. It does not take effect in the running window. `rerouteCompactionAfterRejection` (`.agents/plugins/opencode-aidevops/compaction-routing.mjs`) mutates `config.agent.compaction.model`. OpenCode 1.19 has already copied that value into its per-instance Agent state (`packages/opencode/src/agent/agent.ts`: `item.model = Provider.parseModel(value.model)`, InstanceState cache), so the running window keeps compacting on the rejected model.
2. A restart does not fix it. Rejection records live in process memory (`model-unavailability.mjs`, a 15-minute TTL Map). A new OpenCode process routes compaction to Luna again and is rejected again.

GH#40921 solved the usage-limit variant with persisted pool state plus a one-time restart toast (`compaction-route-notice.mjs`). The entitlement variant needs the same.

## How (worker guidance)

- Persist definite entitlement rejections across processes. Key each one by `provider/model` plus the opaque auth signature and keep the existing TTL. Use a small JSON state file under `~/.aidevops/.agent-workspace/` written atomically, or an existing plugin state store if one fits. Store no tokens: the signature is already a SHA-256 hash.
- Read that store in `currentAuthModelUnavailable` (`compaction-routing.mjs`) at config time.
- Call a generalized `compaction-route-notice.mjs` from `recordCodexModelRejection` (`openai-codex-model-fallback.mjs`) so the user gets the same one-time restart toast. Add an `affected` predicate or a model-scope variant beside `noteCompactionProviderExhausted`.

### Files Scope

- `.agents/plugins/opencode-aidevops/model-unavailability.mjs`
- `.agents/plugins/opencode-aidevops/compaction-routing.mjs`
- `.agents/plugins/opencode-aidevops/compaction-route-notice.mjs`
- `.agents/plugins/opencode-aidevops/openai-codex-model-fallback.mjs`
- `.agents/plugins/opencode-aidevops/tests/test-model-routing.mjs`

## Verification

- `node --test .agents/plugins/opencode-aidevops/tests/test-model-routing.mjs .agents/plugins/opencode-aidevops/tests/test-openai-provider-auth.mjs`
- Runtime: with a synthetic 404 `model_not_found` for `openai/gpt-6-luna`, a second process (fresh module load) running `applyCompactionRouting` should choose `anthropic/claude-haiku-5-5`, and the first process should show exactly one toast.
