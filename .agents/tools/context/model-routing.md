---
description: Quality- and security-aware model routing across canonical workload tiers
mode: subagent
tools:
  read: true
  write: false
  edit: false
  bash: false
  glob: false
  grep: false
  webfetch: false
  task: false
model: simple
---

<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2025-2026 Marcus Quinn -->

# Quality- and Security-Aware Model Routing

<!-- AI-CONTEXT-START -->

## Quick Reference

- **Assignment policy**: `reference/task-taxonomy.md` is canonical. Default to `standard`; use the lowest tier with a credible one-pass path to safe completion.
- **Spectrum**: `simple` → `standard` → `thinking`.
- **Frontmatter**: `model: simple|standard|thinking`. Do not put provider names, model families, or reasoning variants in tier fields.
- **Vault metadata**: `data_classification`, `runtime_policy`, `needs_vault`, `needs_collections`, `needs_device`, and `needs_remote_unlock` can restrict dispatch before a prompt leaves the device.

## Model Tiers

| Tier | Current ordered mapping | Use When |
|------|-------|----------|
| `simple` | openai/gpt-6-luna → anthropic/claude-haiku-5-5 | Complete low-consequence execution contracts; also the OpenCode compaction route |
| `standard` | anthropic/claude-sonnet-5-5 (medium) → openai/gpt-6.3-astra (medium) → opencode-go/deepseek-v4.1-flash (high) | Established-pattern implementation with normal judgment and recovery |
| `thinking` | anthropic/claude-opus-5-5 (high) → openai/gpt-6.3-astra (high) | Daily-driver coordination, consequential decisions and synthesis-heavy work |

**Model IDs**: Always fully-qualified (`claude-sonnet-5-5`, not `claude-sonnet-4`). Short-form → `ProviderModelNotFoundError`. CLI prefix: `anthropic/`, `google/`, `openai/`.

Only `simple`, `standard`, and `thinking` are valid authored tiers. Concrete models and provider reasoning levels are resolved from the active routing table at execution time.

OpenCode's unpinned `agent.compaction` follows the first `simple` candidate
that has credentials (stored auth, env key or provider options) and at least
the managed 240K compaction input budget. Luna compacts by default; without
OpenAI credentials it is skipped and Haiku 5.5 (1M context) compacts; with no usable candidate,
compaction stays on OpenCode's parent model. An explicit compaction model or
variant is preserved, except in headless workers: their scoped auth holds only
the selected provider, so a pin on another provider is dropped with one warning
and routed as above (GH#40693). Haiku 5.5 compactions with a prompt above 100K tokens are
billed at its higher context tier (5x: $0.50 in, $2.50 out, $0.05 cache read;
GH#39952), and observability cost estimates apply that tier.

A provider whose OAuth pool has no account left to serve it (every account
usage-limited) is skipped like an uncredentialed one. The pool cooldown
follows ChatGPT's `usage_limit_reached` `resets_at`, so Luna is used again
once that reset time passes (GH#40921). OpenCode reads the compaction model
only at startup, so a window that is already running cannot switch. When an
OpenAI usage limit exhausts the pool mid-session, the plugin shows one toast:
restart OpenCode and reopen the session to compact on the next candidate.
Until then, a session at the compaction threshold retries compaction on every
turn and makes no progress.

OpenCode builds compaction options from the parent message's variant and
ignores `agent.compaction.variant`, so the plugin `chat.params` hook applies a
fixed compaction effort, raising or lowering it via the compaction model's own
variant catalogue: `settings.compaction_reasoning` (default `high`; `medium`
to `max`), `AIDEVOPS_COMPACTION_EFFORT` overrides, `AIDEVOPS_COMPACTION_MAX_EFFORT`
caps. Opus 5.5 `max` compactions stalled for 165-196s with no output (GH#32934).

**Local execution** is a provider/runtime policy, not a workload tier. A local model may be placed in any canonical tier's ordered model list. Privacy policy still fails closed when no approved local runtime is available.

## Decision Flowchart

```text
Privacy/on-device or Vault local-only? → YES → approved local mapping available? → use mapped model | NO: FAIL
  NO → consequential unresolved decision or dispatch-path override? → YES: thinking
    NO → complete verified low-consequence execution contract? → YES: simple
      NO → standard
```

Tier selection never bypasses permission, secret, policy, billing, or destructive
operation gates. Security-sensitive implementation inside a decided boundary is
normally standard; deciding that boundary is thinking.

## Fallback Routing

| Tier | Fallback behavior | Trigger |
|------|----------|---------|
| `simple` | next configured simple-tier provider | Primary unavailable or provider-disallowed |
| `standard` | next configured standard-tier provider | Primary unavailable or provider-disallowed |
| `thinking` | next configured thinking-tier provider | Primary unavailable or provider-disallowed |

Supervisor and OpenCode subagents resolve the first connected same-tier candidate
at request time. Interactive diagnostics: `model-availability-helper.sh check`.

## Headless Dispatch

**Automatic model derivation (GH#17769):** Headless routing is derived at runtime — no model-ID env var configuration needed:

1. **Routing table** (`configs/model-routing-table.json`, or local override at `custom/configs/model-routing-table.json`) → ordered models per tier
2. **Provider filter** (`AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST`) → optional local pinning such as `openai`
3. **Auth + availability checks** (`headless-runtime-helper.sh`, `model-availability-helper.sh`) → providers/models that can actually run now
4. **Result**: dispatch selects the first healthy allowed candidate; availability failures move right within the same tier

A custom table is merged per key: omitted tiers and the `providers` section inherit from the framework table, so an override needs only the keys it changes. Do not copy the whole framework table; the copy drifts when provider endpoints change.

Optional worker-only balancing: set `"round_robin": true` on an individual tier
in `custom/configs/model-routing-table.json` to rotate independent worker
selections across distinct healthy providers. The default is `false` (priority
first). An explicit or dispatcher-provided initial model, exact-tier retry,
capability escalation and non-worker selection do not consume a rotation slot.
Reservation occurs when `select` runs, not when a worker actually launches, so
selection counts may differ from completed workers. The slot is per worker tier
and reserved atomically in the headless state DB; unavailable providers are
excluded before rotation. Disable the flag to restore priority routing.

Before the selected worker launches, `vault-data-policy-helper.sh` evaluates the
task title/prompt metadata. Remote providers are denied for `local-only` and
`local-LLM-only`; `confidential` and `client-confidential` require
`provider-allowed`, `runtime_policy: provider-ai-approved`, or the explicit
`AIDEVOPS_VAULT_PROVIDER_AI_APPROVED=1` dispatch gate. `secret` classification
is always denied because secrets must flow through secret tooling, not prompts.

- **Shared default**: The framework routing table lists Anthropic models first on every tier. OpenAI models follow as same-tier fallbacks, so workers continue during Anthropic cooldowns. Local custom routing can still reorder or replace these defaults.
- **Pulse**: Resolves `thinking` through `model-availability-helper.sh resolve thinking`, so it follows routing-table order, health checks, local routing-table overrides, and `AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST`.
- **Workers**: Follow configured candidate order within canonical `simple`, `standard`, or `thinking` routes after allowlist filtering and auth checks.
- **Local switch**: Set `AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST=openai` to force both pulse and workers onto the default OpenAI fallbacks. If you want OpenAI primary but Anthropic fallback, reorder `custom/configs/model-routing-table.json` and omit the allowlist.
- **Current default mapping**: The active routing table maps `simple` to OpenAI Luna then Anthropic Haiku 5.5. `standard` maps to Anthropic Sonnet 5.5, then OpenAI GPT-6.3 Astra at `medium`, then OpenCode Go DeepSeek V4.1 Flash. `thinking` maps to Anthropic Opus 5.5 then OpenAI GPT-6.3 Astra at `high`. Availability and provider policy decide the exact model at execution time.
- **Astra 6.3 update (2026-12-12, GH#42711)**: OpenAI's `standard` and `thinking` candidates moved from `openai/gpt-6.1-sol`/`gpt-6.1-terra` (both rejected by ChatGPT OAuth, see `chatgpt_oauth_restrictions`) to `openai/gpt-6.3-astra`, at `medium` for `standard` and `high` for `thinking` (maintainer decision). Both variants passed live ChatGPT OAuth smoke tests through OpenCode V2. OpenCode catalogue pricing is $8/$40 per 1M input/output tokens, with $0.40 cache read and $10 cache write. The specialist advisor moved from `gpt-6-astra` (also OAuth-rejected) to `gpt-6.3-astra` at `medium`.
- **Reasoning mapping**: `medium` is the minimum selected variant (including custom-table overrides and headless environment overrides). OpenCode subagent children follow the same floor, even under a `low` parent ceiling (GH#33342). Only explicit native agent pins keep their own variant. Simple-tier Luna and Haiku 5.5 use `high` (GH#36169: both cost $0.10/$0.50 per 1M input/output tokens). For Haiku 5.5 that holds only up to 100K prompt context: above 100K the whole request bills at 5x ($0.50 in, $2.50 out, $0.05 cache read, $0.625 cache write; OpenCode catalogue `cost.tiers`, GH#39952). Long worker sessions and compactions often exceed 100K, where Haiku is only about 2x cheaper than Sonnet 5.5 on cache reads ($0.05 vs $0.10), which dominate session cost, and 4x cheaper on input and output, including `high`/`xhigh` reasoning billed at $2.50 per 1M. Sol, Terra, Sonnet 5.5 and specialist Astra use `medium`. Thinking-tier Opus 5.5 uses `high`, which is the background ceiling: no shipped route uses xhigh/max for workers. Interactive effort remains the user's choice; Haiku 5.5 has adaptive effort variants (`low` to `max`, API default `medium`), while the older Haiku 4.5 has only budget variants (`high`, `max`), so a custom Haiku 4.5 route should keep `high`. Models with no known variant keep their provider default; never guess one. The same model can serve two tiers: tier lookup keeps the requested tier (headless) or the tier whose variant matches (OpenCode telemetry) rather than the first tier listing the model.
- **Haiku 5.5 update (2026-10-07, GH#33278)**: The `simple`-tier Anthropic fallback moved from Haiku 4.5 to `anthropic/claude-haiku-5-5` at `medium`. Anthropic's pricing page lists $0.10 in / $0.50 out / $0.01 cache read for prompts up to 100K tokens and 5x those rates above 100K. Cost estimates apply that tier from `configs/model-pricing.json` `context_tiers` when prompt context (uncached input + cache read + cache write) exceeds 100K: the OpenCode plugin's live estimates and zero-cost backfills, and `observability-helper.sh`. Existing nonzero estimates are not repriced, and `budget-tracker-helper.sh` (input/output only, no context) uses base rates (GH#39952). It has a 1M window, 128K output and adaptive thinking. models.dev lists it natively, so no catalog bridge entry is needed; a live OpenCode headless run succeeded. Setup migrates provider-prefixed Haiku 4.5 pins once (`migration-haiku-5-5.sh`, same files and backups as the Sonnet 5.5 migration).
- **Sonnet 5.5 update (2026-09-28, GH#32848)**: Sonnet references moved from Sonnet 4.6 / Sonnet 5 to `anthropic/claude-sonnet-5-5`. It costs the same as Sonnet 5 for input and output ($2/$10); Anthropic's pricing page lists its cache read at $0.10 (0.05x input; corrected 2026-10-07). It is 30%+ faster, and uses fewer tokens per task. A live OpenCode headless run succeeded at the default and `medium` variants. Until models.dev lists it, `anthropic-catalog-bridge.mjs` registers the ID from the Sonnet 5 catalog metadata; the native entry wins once published. Setup migrates provider-prefixed user pins once (`migration-sonnet-5-5.sh`: config.jsonc, settings.json, custom routing table, opencode.json, `*_MODEL(S)` lines in credentials.sh), with backups under `~/.aidevops/config-backups/migrations/`. Claude Code accepts the ID with an unknown-catalog warning and assumes a 200K window until it updates.
- **Anthropic generation update (2026-09-27)**: Anthropic OAuth is available again. The fallbacks moved from Sonnet 4.6 / Opus 4.6 to Sonnet 5 / Opus 5.5 after live headless smoke tests, including tool calls. OpenAI stayed primary at that point (superseded 2026-11-04); the provider-family A/B in `workflows/optimize-tiers.md` (`--preset openai-anthropic`) supplies evidence before any primary change. Plugin config load drops legacy `(via aidevops)` Anthropic model overrides left by versions before GH#32447, because they masked native tool-call, attachment and cost metadata. OpenCode uses `interactive_default` when configured, otherwise the thinking model, as its default only when no explicit user model exists; existing model/variant pins are preserved.
- **Provider A/B outcome (2026-10-01, GH#32539)**: The OpenAI-vs-Anthropic worker trial was stopped early after 4.4 days. On the standard tier, the OpenAI arm verified 97% of issues at about $1.26 per verified issue. The Anthropic arm verified 81% at about $3.81, using about 2.8× the tokens per issue. OpenAI-primary order was the shipped default until the 2026-11-04 Anthropic-primary update; `round_robin: false` remains.
- **Terra 6.1 update (2026-10-26, GH#35706)**: The second `standard` candidate moved from `openai/gpt-5.6-terra` to `openai/gpt-6.1-terra` at medium. OpenAI's Standard pricing lists it at $1/$0.05/$5 (input/cached/output per 1M, short context ≤272K) versus GPT-5.6 Terra's $2/$0.20/$12. It advertises 922K input natively, so the ~240K GPT-6 context cap covers `gpt-6.1-terra` and `gpt-6.1-terra-fast`. `gpt-5.6-terra` keeps its pricing and GPT-5.6 limits for historical requests and custom routes.
- **Sol 6.1 update (2026-09-30)**: `standard` and `thinking` primaries moved from `openai/gpt-6-sol` to `openai/gpt-6.1-sol` at medium (GH#33114). Input/output prices are unchanged; cached input halves to $0.10 per 1M. The superseded `gpt-6-sol` IDs keep their pricing for historical requests and the ~240K context cap, but no longer inherit routed reasoning.
- **Standard update (2026-09-27)**: `standard` moved from GPT-5.6 Terra to GPT-6 Sol, with Terra kept as the first same-tier fallback. OpenAI's Standard pricing lists Sol at $2/$0.20/$10 (input/cached/output per 1M) versus Terra's $2/$0.20/$12. Both now run at medium. Standard and thinking therefore share Sol medium as primary, with different fallbacks; whether thinking should move to high is a follow-up decision, not part of the minimum-effort change. Watch the 800K per-issue breaker in `configs/dispatch-cost-budgets.conf` for trips during the first week.
- **Generation update (2026-09-22)**: GPT-6 Luna and GPT-6 Sol became the simple and thinking primaries. Both now use medium. Catalog visibility is not a guarantee of headless OAuth availability: the runtime still probes and follows same-tier fallbacks.
- **Entitlement failover (GH#36698)**: Credential presence does not establish model entitlement. A definite pre-generation rejection (`model_not_found`, or Codex `is not supported when using Codex with a ChatGPT account`) marks only that model unavailable for the current auth. Interactive OpenCode re-prompts the same child on the next connected candidate of the same tier, in routing-table order, and logs `requested=… rejected=… next=…`. It never substitutes a lower tier; if no same-tier candidate remains, the Task reports the tier, requested model and rejected models. Headless workers record a model-level `model_unavailable` backoff, so other models from that provider stay usable. Records expire after 15 minutes (interactive) or, headless, 1 hour for a first rejection. Each repeated headless rejection under the same auth doubles the previous backoff, up to `AIDEVOPS_MODEL_UNAVAILABLE_BACKOFF_MAX_S` (default 24 hours), so an unentitled model costs about one burst a day instead of one an hour (GH#38713). Concurrent rejections during an active backoff do not escalate it. Records clear at once when the OpenAI auth changes. A successful run with the model resets its history, and `headless-runtime-helper.sh backoff clear <model>` resets it by hand. A restored subscription returns the model to its configured position with no config edit.
- **Capability escalation**: The exact structured marker `BLOCKED: capability limit - <evidence>` advances headless workers through an explicitly configured `reasoning_escalation` ladder before `escalation_order`. No reasoning ladder is shipped by default: thinking stops at Sol medium. Escalation never re-runs an identical model and reasoning route (GH#32929): when the next tier resolves to the current route, as standard and thinking both do at Sol medium, the runtime tries that tier's ladder, then its next healthy distinct candidate (thinking: Opus 5.5 high), then the following tier; nothing distinct is terminal. Use bounded specialist advice before abandoning a genuinely difficult task, not automatic whole-session Astra promotion. Unknown variants and models never receive guessed reasoning settings. Explicit model pins remain pinned. Interactive OpenCode escalates tiers only when child identity is known and it has attempted no side effects. Generic `BLOCKED` remains terminal. Permission, authentication, provider, rate-limit, secret, policy, trust-boundary, locality, and billing failures never escalate capability to bypass controls.
- **OpenAI tier rationale**: Luna handles bounded work; Sol medium handles both established-pattern implementation and parent coordination. Terra remains a standard fallback. The separate `specialist_advisor` route selects Astra medium by default only for explicit bounded advisory requests (custom overrides accept `medium`–`max`, with `low` floored to `medium`, and are exempt from the same-model parent effort ceiling); it is neither a tier nor an automatic fallback. Request contract and feedback policy: `reference/agent-routing.md` "Specialist advice before avoidable user decisions".
- **Named-model review (GH#40771)**: A user-named catalogued model (for example `anthropic/claude-fable-5-2`) runs a bounded, tool-free child via the OpenCode `named-model-review` profile; it is neither a tier nor a fallback. The optional `named_model_pins.allowed` array in the routing table restricts which `provider/model` ids a parent may pin (absent = catalogue-wide); the same auth, `chatgpt_oauth_restrictions`, local-only and rate-limit checks as tier routing apply, and failure is `Named model route unavailable: <reason>` with no substitute. A parent's reasoning effort (for example xhigh) never raises a child's effort on another model; only the identical model is clamped. Envelope, metadata and the headless attachment fallback: `reference/agent-routing.md` "Named-model review".
- **OpenAI pro caveat**: `openai/gpt-5.6-sol-pro` passed a live OpenCode ChatGPT OAuth smoke test on 2026-07-10, but OpenAI publishes neither an API price nor comparative Sol Pro benchmarks. It remains excluded from automatic workers pending repository-specific completion-rate evidence. Historical `gpt-5.5-pro` and older `*-pro`/`o3-pro` IDs remain excluded.
- **Anthropic-primary update (2026-11-04, maintainer decision)**: Every tier now lists Anthropic first: Haiku 5.5, Sonnet 5.5, Opus 5.5. OpenAI Luna, Sol and Terra stay as same-tier fallbacks, so a restored OpenAI subscription is used again with no config change. This reverses the GH#32539 OpenAI-primary default. That trial measured OpenAI standard workers at about a third of the Anthropic cost per verified issue, so expect higher API-equivalent cost estimates. Unpinned OpenCode sessions without `interactive_default` now start on Opus 5.5, the thinking primary.
- **Luna-first simple tier (2026-11-10, maintainer decision, t18954)**: `simple` lists Luna before Haiku 5.5 again; standard and thinking stay Anthropic-primary. A free OpenAI (ChatGPT) account still serves Luna at no cost after a paid subscription lapses, so simple subagents and OpenCode compaction (which takes the first credentialed simple-tier candidate whose input limit fits) avoid spending Anthropic quota. With no OpenAI credentials, `applyCompactionRouting` skips Luna and compaction routes to Haiku 5.5. Limits: the GH#36698 entitlement failover covers subagents and headless workers, not compaction; the compaction model is fixed at config time, so a Luna rejection during compaction is not yet retried on Haiku (t18957). Headless simple workers on a ChatGPT-OAuth-only account still resolve to Haiku, because the availability probe checks the OpenAI platform API (t18955). Ledger evidence: after the paid subscription lapsed, Luna still served interactive children on 2026-11-09 (32 requests, 0 errors), while compaction had moved to Haiku 5.5 (186 compactions on 2026-11-09, ~107K average prompt).
- **GLM-5.2 removal and DeepSeek fallback (2026-11-04)**:
  - `zai-coding-plan/glm-5.2` (added in GH#27045) left the shipped `standard` tier. The current OpenCode `zai-coding-plan` catalogue no longer lists it.
  - `opencode-go/deepseek-v4.1-flash` is the last `standard` candidate. Its catalogue entry lists $0.15/$0.003/$0.60 per 1M input/cached/output tokens, 1M context, tool calls, and only `low`/`high`/`max` variants, so it routes at `high`, the lowest variant at or above the medium floor.
  - `opencode-go` and `zai-coding-plan` are routable only with their own OpenCode `auth.json` entry (`headless-runtime-provider.sh`, `model-availability-probe-lib.sh`). An unknown provider is no longer assumed available just because it is listed.
- **Tier-aware effort**: `AIDEVOPS_HEADLESS_VARIANT_SIMPLE`, `AIDEVOPS_HEADLESS_VARIANT_STANDARD`, and `AIDEVOPS_HEADLESS_VARIANT_THINKING` can temporarily override routing-table reasoning.
- **Fallback**: If routed resolution fails entirely, the framework uses the active table's ordered candidates and then its shipped deterministic table. An explicit provider allowlist fails closed when no listed candidate is usable.
- **Deprecated**: `PULSE_MODEL` and `AIDEVOPS_HEADLESS_MODELS` env vars are respected as overrides for one release cycle with deprecation warnings. Remove from `credentials.sh`.

### Practical model and effort selection

The September 2026 defaults are an educated, reversible operating choice, not a
benchmark superiority claim. User feedback on September 6 reports Astra consuming
allowance roughly 5–10× faster than Sol over two days; workload-controlled evidence
and exact OAuth allowance conversion are unavailable. This reverses the September 5
Astra-low default trial: Luna low and Terra low under-spec bounded work; medium
now applies to all known routes, including narrow Astra specialist advice.
Use ordinary completion, verification, retries and parent repair to improve these
choices, following `reference/agent-routing.md` "Improve efficiency during ordinary
work". Historical replay remains opt-in for material unresolved comparisons, not
a prerequisite for building with the framework.

Increase reasoning when verification exposes an unresolved reasoning error or
bounded approaches stop producing new evidence, not after every failed command.
For high-risk decisions, explicitly select higher effort upfront when justified.
Compare total tokens and time per verified outcome, including retries and repair;
fewer tokens per response alone do not establish lower cost. Same-model
OpenCode children cannot exceed their parent's known reasoning setting (except
the owner-configured `specialist_advisor` route, which retains its configured
`medium`–`max` variant for explicit tool-free advisory calls); use an explicit
parent effort change when genuinely needed for other children, not a bypass of
that cap.

Pricing source: [OpenAI Standard pricing](https://developers.openai.com/api/docs/pricing?latest-pricing=standard),
checked 2026-09-05, 2026-09-27 and 2026-09-30. Per million short-context input/cached-input/output tokens:
GPT-6 Luna $0.10/$0.01/$0.50; GPT-6.1 Sol $2/$0.10/$10 (cache writes $2.50);
superseded GPT-6 Sol $2/$0.20/$10; GPT-6 Astra $10/$1/$50;
GPT-5.6 Luna $0.20/$0.02/$1.20; Terra $2/$0.20/$12; GPT-5.6 Sol $4/$0.40/$20.
GPT-5.6 Sol's promotional rates are available at least through 2026-11-21. The shared flat
pricing table provides API-equivalent estimates: it does not model long-context
rates, Fast mode or regional uplifts. With ChatGPT OAuth, use API prices only as
directional resource-cost signals, never an exact subscription allowance percentage
or cash charge. Preserve recorded pricing versions when comparing outcomes; this
refresh does not reprice already-versioned historical requests.

#### OpenAI capability review and operating roles

Official model positioning is not a task-specific benchmark or a disclosed
parameter count. The model names below describe product capabilities, not known
physical model sizes. Source review: September 6, 2026; official
[catalog](https://developers.openai.com/api/docs/models/all.md),
[comparison](https://developers.openai.com/api/docs/models/compare.md) and
[GPT-5.6 guidance](https://developers.openai.com/api/docs/guides/latest-model/gpt-5.6.md).

| Model | Documented positioning | Operating recommendation (not a guaranteed capability boundary) |
|-------|------------------------|---------------------------------------------|
| Luna | Cost-sensitive, high-volume work | Extraction, classification, single-artifact summaries, objective checks; medium effort and parent validation |
| Terra | Intelligence/cost balance (GPT-5.6 generation) | Standard-tier availability fallback; GPT-6.1 Sol is cheaper per output token |
| Sol | Complex professional work | Standard work, main session, pulse coordination, cross-file reasoning and thinking workers at medium |
| Astra | Hard end-to-end reasoning and coding | Narrow expert critique or proposal for evidenced difficult design, security/performance reasoning, domain synthesis or geometry; medium effort initially |
| Pro mode / legacy Pro IDs | GPT-5.6 guidance describes Pro as execution mode with additional work/tokens, not a separate model slug | Not an automatic route; an OAuth smoke-tested historical ID is not comparative quality or cost evidence |

All four catalog entries advertise 1.05M context and 128K maximum output. These
are provider maxima, not this runtime's configured working budget or a reason to
send full transcripts. Astra's listed API token rates are 2.5× Sol's, whereas the
reported 5–10× ratio concerns observed subscription allowance burn. Neither ratio
alone establishes per-task economics. Track verified outcomes, total parent/child
work, repair and time; use existing routing feedback rather than a new benchmark
gate. Under-spec model/effort when safe, escalate only for material evidence or an
explicit request, and keep all security and verification requirements unchanged.

The dated repository evaluation and its blocked isolated-pilot evidence live in
`reference/model-effort-evaluation.md`. Its 2026-09-10 decision retains these
routes because production objective coverage was absent and the replay could not
pass its enforcing filesystem-sandbox prerequisite; it is not a superiority
claim and defines the evidence required before reconsideration.

### Per-user override that survives auto-update

Auto-update overwrites `~/.aidevops/agents/configs/*.json` and `~/.aidevops/agents/scripts/*`, so user-specific routing must live outside those paths.

- Put persistent model-order overrides in `~/.aidevops/agents/custom/configs/model-routing-table.json`
- ChatGPT OAuth restrictions (`chatgpt_oauth_restrictions.openai_unsupported`) and `providers.openai.oauth_auth_file` resolve per field, identically for dispatch availability and worker selection: the first table defining a valid value wins (custom, then framework). A tiers-only custom table inherits all shipped denials; an explicit array (even `[]`) replaces them for that account, and a malformed value falls back to the framework list, never allow-all.
- Put the provider pin in `~/.config/aidevops/credentials.sh`
- Do not rely on `.bashrc`, `.zshrc`, or `.profile` for pulse/worker provider pins; scheduled daemons intentionally do not source interactive shell startup files.

The optional `interactive_default` is independent of the `thinking` tier. It
sets the model and effort for new unpinned OpenCode primary sessions without
changing headless worker tiers or overriding existing user model/variant pins.
For example, after validating Anthropic OAuth and both model variants locally:

```json
{
  "interactive_default": { "model": "anthropic/claude-opus-5-5", "variant": "medium" },
  "tiers": {
    "simple": { "models": ["anthropic/claude-haiku-5-5", "openai/gpt-6-luna"] },
    "standard": { "models": ["anthropic/claude-sonnet-5-5", "openai/gpt-6.1-terra"] },
    "thinking": {
      "models": ["anthropic/claude-opus-5-5", "openai/gpt-6.1-sol"],
      "reasoning": { "anthropic/claude-opus-5-5": "xhigh" }
    }
  }
}
```

The tier order matches the shipped default since 2026-11-04. `interactive_default` and the `xhigh` reasoning override remain per-user opt-ins. As with other same-model
children, ordinary interactive children and `named-model-review` cannot exceed their known parent's effort ceiling;
switch the parent to `xhigh` explicitly when deeper interactive work requires it, or configure `specialist_advisor` (`medium`–`max`, exempt from the same-model parent ceiling) for bounded tool-free advice.
Restart OpenCode after changing the override.

Example custom override for OpenAI-capable headless routing:

```json
{
  "tiers": {
    "standard": { "models": ["openai/gpt-6.1-terra", "anthropic/claude-sonnet-5-5"] },
    "thinking": { "models": ["openai/gpt-6.1-sol", "anthropic/claude-opus-5-5"] }
  }
}
```

Example hard pin:

```bash
export AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST="openai"
```

Example reasoning effort override, including an explicit opt-in above the shared
thinking default:

```bash
export AIDEVOPS_HEADLESS_VARIANT_STANDARD="high"
export AIDEVOPS_HEADLESS_VARIANT_THINKING="max"
```

Role-specific overrides still exist when needed:

```bash
export AIDEVOPS_HEADLESS_PULSE_VARIANT="high"
export AIDEVOPS_HEADLESS_WORKER_VARIANT="max"
```

### Scheduled jobs and completion feedback

`cron-helper.sh` and `runner-helper.sh` store canonical tier intent and resolve
the active candidate and variant when execution starts. This keeps scheduled
work aligned with routing-table updates instead of freezing an obsolete model.

Routing decisions are recorded with tier, candidate index, route attempt, reason,
escalation, model, variant, aidevops version, outcome, token, and cost evidence
where available. Ordinary child conversation turns retain one route-attempt
number; only a real retry or capability transition increments it. This keeps
version-segmented routing comparisons from counting conversation length as
retries.
Interactive sessions receive a duplicate-suppressed completion toast; routine
tracking bodies and deterministic PR/issue closeouts receive the same bounded
analysis. Recommendations are advisory and require repeated evidence before a
lower-tier trial is suggested.

## CLI Tools

```bash
compare-models-helper.sh list [--provider NAME]
local-model-helper.sh status|models
model-availability-helper.sh check|resolve  # Exit: 0=ok, 1=unavail, 2=rate-limited, 3=bad-key
```

Interactive: `/compare-models`, `/compare-models-free`, `/route <task>`

## Bundle Presets (t1364.6)

```json
{ "model_defaults": { "implementation": "standard", "review": "standard", "triage": "simple",
    "architecture": "thinking", "verification": "standard", "documentation": "simple" } }
```

**Precedence** (highest wins): `model:` in TODO.md → subagent frontmatter → bundle `model_defaults` → default `standard`. Multiple bundles → most-capable required tier wins. CLI: `bundle-helper.sh get|resolve`. Integration: `cron-dispatch.sh`, pulse `agent_routing`, `linters-local.sh` `skip_gates`.

## Failure-Based Escalation (t1416 + GH#14964)

Availability, authentication, rate-limit, and runtime failures retry configured
same-tier candidates. Only `BLOCKED: capability limit - <evidence>` advances to
the next entry in `escalation_order`. Interactive retries reuse the child session
and stop before another tier when any side effect was attempted; headless workers
retain their existing bounded redispatch path. Dispatch metrics include the canonical tier,
candidate index, route attempt, reason, and escalation flag for auditing.
Automatic selection stays within the requested tier; retry and escalation
selectors never silently step down. The retired pattern-backed step-down hook
has been removed. Future evidence-based cheaper-tier selection should use
`model-ab-*.mjs` outcome data and `dispatch-tier-telemetry.jq`, with task-type
success evidence and explicit routing telemetry, not a separate pattern store.

**Worker BLOCKED policy (GH#14964 — MANDATORY):** Emit `BLOCKED: capability limit - <evidence>` only when model capability is the sole remaining blocker; runtime routing then attempts the next configured tier. Use generic `BLOCKED` for evidenced terminal non-capability blockers. Review-policy metadata and nominal GitHub states are not blockers. See `prompts/worker-efficiency-protocol.md` "Model escalation before BLOCKED".

## Tier Drift Detection (t1191)

`dispatch-ledger-helper.sh tier-report [--days N] [--json]` reports worker outcomes, pass rates and first-dispatch pass rates by tier and by `model@variant` (default window 30 days; `--days 0` = all history). Use it to judge whether tier assignments are right-sized before changing `model-routing-table.json`. `/patterns report|recommend "task type"` adds memory-based success and failure patterns. No scheduled drift alert runs; review the report manually.

## Prompt Version Tracking (t1396)

`observability-helper.sh record --model <id> --input-tokens N --output-tokens N --prompt-file <path>`. Results: `compare-models-helper.sh results --prompt-version <hash>`.

<!-- AI-CONTEXT-END -->

## Related

- `tools/local-models/local-models.md` — Local model setup (llama.cpp)
- `tools/ai-assistants/compare-models.md` — Model catalog, cross-review, and model-replay/model-ab/frontier-harness-eval routing
- `scripts/compare-models-helper.sh` — Registry-backed model listing and cross-review
- `scripts/commands/route.md` — `/route` command
