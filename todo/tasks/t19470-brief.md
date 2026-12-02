## What

Interactive OpenCode sessions on adaptive-thinking Anthropic models at high effort stop at random times mid-task, with no error, and need a manual "continue". This is seen with Claude Fable 5.2 at `xhigh`; Opus 5.5 never does it. The assistant step spends the whole request output budget on thinking, then ends with `finish: "length"`, no text and no tool call. OpenCode's prompt loop treats any finish other than `tool-calls` as terminal (`session/prompt.ts` `runLoop` → "exiting loop"), so the session goes idle silently. The ~32K reasoning tokens (about 5.5 minutes) are thrown away, and on "continue" the model starts reasoning from scratch.

## Evidence (one project's OpenCode DB, last 2 weeks, read-only queries on `message.data`)

| model / variant | steps | `finish=length` | max reasoning |
|---|---|---|---|
| claude-fable-5-2 xhigh | 498 | 2 (reasoning = 32000 exactly, output 0) | 32000 |
| claude-fable-5-2 high (review runs, cap 64000) | 54 | 2 (reasoning = 64000) | 64000 |
| claude-opus-5-5 xhigh | 8602 | 0 | 26048 |
| claude-opus-5-5 high | 9220 | 0 | 21989 |

- On Fable xhigh, ordinary tool-call steps regularly reason for 12K-26K tokens, so the 32K cap is hit about once an hour in a long session.
- The OpenCode log shows `exiting loop` at exactly the end of each `length` step, with no error event.
- Mechanism at OpenCode v1.19.6: `provider/transform.ts` `OUTPUT_TOKEN_MAX = 32_000` and `maxOutputTokens() = min(model.limit.output, 32000)`. Adaptive variants (`thinking:{type:"adaptive"}, effort`) add no `budgetTokens`, so `max_tokens` = 32000 even though models.dev advertises 128000 output for Fable 5.2 and Opus 5.5. Budget variants get `maxTokens + budgetTokens` from `@ai-sdk/anthropic`.
- Plugin hook: in v1.19.6, `chat.params` output includes `maxOutputTokens`, which `session/llm` passes to `streamText` (from upstream `packages/plugin/src/index.ts` and `session/llm/request.ts`). Verify against the installed runtime before relying on it.

## Existing aidevops pieces (none prevents or recovers this)

- `.agents/plugins/opencode-aidevops/output-limit-notice.mjs`: only injects a note on the next turn after the user types "continue". Its `OUTPUT_LIMIT_NOTE` ("tool call was discarded … write files in sections") is the wrong advice when the budget went on reasoning.
- `.agents/plugins/opencode-aidevops/session-turn-outcomes.mjs`: a `length` finish with no text is shown as `no_response` ("cause is unknown"), but the cause is known.
- `.agents/plugins/opencode-aidevops/session-stall-recovery*.mjs`: opt-in (`AIDEVOPS_STALLED_SESSION_RECOVERY=1`) and only covers busy sessions with no activity. A `length` stop goes idle, so it never qualifies.

## How

1. **Prevent (primary)**: in the plugin `chat.params` hook (`index.mjs`, next to `applyConversationRootVariant` / `applyCompactionEffort`; new small module, e.g. `reasoning-output-budget.mjs`), raise `output.maxOutputTokens` to `min(model.limit.output, 64000)`. Apply it only when the provider is Anthropic-native, the resolved options use adaptive thinking, and effort is `high`, `xhigh` or `max`. Leave compaction requests alone. Do not use the global `OPENCODE_EXPERIMENTAL_OUTPUT_TOKEN_MAX`, because it also moves compaction thresholds (`model-limits.mjs` `physicalInputLimit`). Log the change once per session at INFO.
2. **Recover (bounded)**: when a primary (no `parentID`), non-headless session's assistant message finishes `length` with no text and no completed tool, auto-prompt once. Use the existing `client.session.prompt` pattern from `session-stall-recovery-runner.mjs` with a synthetic part, e.g. "Your previous step used its whole output budget on reasoning and emitted nothing. Continue the task: take the next concrete step now with a tool call; keep reasoning brief." Limits: at most 1 auto-continue per assistant message and 3 per session per hour. No auto-continue if a user message arrived or a permission is pending. Enable by default, with an env opt-out.
3. **Diagnose correctly**: split `output-limit-notice.mjs` `finishNote()` so a `length` finish with only reasoning gets a reasoning-exhaustion note, and keep `OUTPUT_LIMIT_NOTE` for truncated tool calls. In `session-turn-outcomes.mjs`, classify that case as `output_limit`, not `no_response`.

### Files Scope

- .agents/plugins/opencode-aidevops/index.mjs
- .agents/plugins/opencode-aidevops/reasoning-output-budget.mjs
- .agents/plugins/opencode-aidevops/output-limit-notice.mjs
- .agents/plugins/opencode-aidevops/session-turn-outcomes.mjs
- .agents/plugins/opencode-aidevops/tests/test-output-limit-notice.mjs
- .agents/plugins/opencode-aidevops/tests/test-session-turn-diagnostics.mjs

## Verification

- Existing plugin tests: `.agents/plugins/opencode-aidevops/tests/test-output-limit-notice.mjs`, `test-session-turn-diagnostics.mjs`, `test-session-stall-recovery.mjs`. Update the expectations they already cover. Add focused cases only for the new gating (adaptive + effort → 64000; compaction untouched; per-session auto-continue cap).
- Runtime: run a Fable 5.2 `xhigh` session, query `message.data` for assistant `tokens.reasoning > 32000` with a `tool-calls` finish (proves the cap was raised), and check that `finish='length'` steps are followed by exactly one synthetic continuation.
