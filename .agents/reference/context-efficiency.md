<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2026 Marcus Quinn -->

# Context efficiency without guidance loss

Optimise verified outcomes per resource budget, not cache percentage or prompt
length in isolation. Framework guidance is hard-won: preserve its meaning,
authority, safety constraints and availability. Load full domain instructions
when their trigger applies; never remove them merely to meet a token target.

## OpenCode loading contract

- `context-catalogue.mjs` lists generated aidevops command-skill wrappers
  (exact description `Run the aidevops X workflow when explicitly requested.`)
  once by name under one shared trigger; an OpenCode 2 `<id>` that differs from
  the name is kept inline. Full skill bodies, discovery and invocation permissions
  are unchanged. Specialist descriptions, custom triggers, extra metadata,
  non-standard locations and unknown formats stay verbatim. This is deterministic
  lossless factoring, not a keyword classifier deciding which guidance is shown.
- Only separately supplied `Instructions from:` system blocks with byte-identical
  bodies share an already loaded copy. Differing scoped instructions remain intact,
  including whitespace differences. Provenance and applicability remain explicit.
- OpenCode 1 Read reminders: `instruction-reminders.mjs` replaces a nearby
  instruction document in Read output only when its file bytes equal an
  instruction file already in the session system prompt (for example the repo
  `.agents/AGENTS.md` copy of the deployed guide). It runs once in
  `tool.execute.after`, before storage, so replayed history stays byte-stable;
  host `metadata.loaded` dedupe is untouched.
- OpenCode 2: project a nearby synthetic reminder to a pointer in the current
  request only when native `metadata.instruction.paths` names one matching
  AGENTS.md and the entire body is still supplied from another system source.
  Preserve stored messages, multipart content, ordinary user text and unknown
  shapes. This applies to normal requests and compaction; do not rewrite history.
- OpenCode 2 derives the Build+ guide list from the primary index, not a second
  inventory. Parse tool restrictions before omitting the coordinator's catalogue
  header. Only Build+ is visible by default among managed profiles. Hiding a
  selector entry doesn't save its full prompt: only the selected profile was
  delivered. Keep direct worker dispatch; guidance confers no tool access.
- OpenCode 1 greets by default. OpenCode 2 supplies silent version metadata and
  immediate task guidance by default (versions are shown in the TUI); setting
  `AIDEVOPS_TUI_VERSION_SLOTS=none` or `false` restores the spoken fallback.
  `AIDEVOPS_PLUGIN_SESSION_GREETING=1|0` overrides the plugin default. Versions are
  resolved by the plugin (OpenCode 1: the detected CLI version; OpenCode 2: the
  service version), so the model needs no VERSION/cache reads. The shared
  root-session gate keeps the identical block on every request of an
  interactive root session (stable prefix) and omits it for child and headless
  sessions. While enabled, the plugin removes the marker-delimited greeting
  fallback of the generated OpenCode 1 config AGENTS.md
  (`<!-- aidevops:greeting-fallback:start/end -->`, written by
  `generate-runtime-config-agents.sh`); with the plugin greeting disabled or
  absent, that fallback greets as before. The block is appended after durable
  guidance for every provider. The system
  transform mutates the host array in place so its blocks reach OpenCode 1 as
  well as OpenCode 2. Anthropic OAuth keeps the billing header and the exact
  Claude Code identity block in `system`; provider auth redistributes all other
  system text into the first user message.
- Per-tool `agent__intent` schemas carry only a pointer description; the full
  rule is the `## Intent Tracing (observability)` system instruction.
- OpenCode 1 sends every tool schema on every request, so rarely used plugin
  tools (`gpt_image_generate`, `model-accounts-pool`,
  `aidevops_objective_receipt`) sit behind `aidevops_on_demand`
  (`on-demand-tools.mjs`): one-line signatures in its description, full schema
  on omitted or invalid `args`. Per-agent gated (`aidevops_mcp`) and frequently
  used tools stay direct. OpenCode 2 already defers plugin tools into its Code
  Mode catalogue, so it registers them directly. Project-local `.opencode/tool`
  descriptions load in every session within this repository; keep them compact.
- Legacy `~/AGENTS.md` and `~/Git/AGENTS.md` templates are no longer deployed.
  Setup moves byte-identical historical copies to
  `~/.aidevops/config-backups/migrations/gh32592-agents-md/` (a home copy stays
  while a runtime memory file still points at it); edited copies are kept.
- Anthropic OAuth `cch` signing targets the billing header's own placeholder via
  a random per-request sentinel, never the first placeholder in serialized
  `messages`, so quoted history cannot change the cached prefix. System text
  redistributed into the first user message keeps its `cache_control` marker
  within the four-breakpoint limit.
- Keep stable instruction/tool ordering. Do not add timestamps, per-request
  randomness, or quota state ahead of reusable guidance. Do not force cache
  retention parameters onto an OAuth endpoint without validating support.
- The resolved greeting block is pinned per session (GH#32744): a deploy that
  changes `VERSION` no longer rewrites the cached framework prefix of every
  open session. Framework instruction files that a deploy actually changes still
  do.
- `cache-stability.mjs` fingerprints each Anthropic request per session, model,
  and `family=<agent|aux>` (tool-bearing vs no-tool) and logs
  `[aidevops] cache-stability: session=… family=… segment=<account|tools|system|thinking|prefix|history> …`
  to the plugin log when a stable segment changes. History lines identify the
  changed `block=`, `type=`, `change=`, and `chars=`; pruned tool results may add
  an 80-character `now=` snippet. Read it with
  `rg 'cache-stability' ~/.aidevops/logs/opencode-plugin.log` next to
  `llm_requests` rows where `tokens_cache_read` dropped below the previous turn's
  `tokens_cache_read + tokens_cache_write`. `tail=true` history changes are
  expected synthetic advisories. `AIDEVOPS_CACHE_STABILITY_LOG=0` disables it.
  Evaluate warm cache breaks with:

  ```sql
  with r as (
    select session_id, timestamp, aidevops_version, tokens_input, tokens_cache_read, tokens_cache_write,
           lag(timestamp) over (partition by session_id order by timestamp) as prev_ts
    from llm_requests where provider_id = 'anthropic'
  )
  select aidevops_version, count(*) as requests, count(distinct session_id) as sessions,
    sum(prev_ts is not null and (julianday(timestamp) - julianday(prev_ts)) * 86400 < 300
        and tokens_cache_read = 0 and tokens_cache_write >= 10000) as warm_breaks,
    round(100.0 * sum(tokens_cache_read) / nullif(sum(tokens_input + tokens_cache_write + tokens_cache_read), 0), 1) as hit_pct
  from r group by aidevops_version order by min(timestamp);
  ```

  `llm_requests.timestamp` records when the step finished, and that time
  includes the step's tool execution. Measure the idle gap between two requests
  as `julianday(timestamp)*86400 - duration_ms/1000.0` (the start of this
  request) minus the start of the previous request. If you measure
  finish-to-finish, cache expiry during a long tool call looks like a warm
  break.
- The Anthropic prompt cache expires 5 minutes after its last read. A tool
  call that runs longer would otherwise force a re-write of the whole context
  at 1.25x. Lock waits, dependency installs, merge waits and subagent tasks are
  typical examples. In one data-pipeline worker fleet this was 30% of all cache writes
  (GH#40251).
  - While a tool is still running, `cache-keepalive.mjs` re-sends the
    session's last agent request with `max_tokens: 1` every 4 minutes. This is
    a 0.1x cache read that resets the TTL. It runs at most
    `AIDEVOPS_CACHE_KEEPALIVE_MAX_REFRESHES` times per gap (default 5).
  - It skips requests with a fixed thinking budget. Logs:
    `rg 'cache-keepalive' ~/.aidevops/logs/opencode-plugin.log`.
  - Opt out with `AIDEVOPS_CACHE_KEEPALIVE=0`.
  - A blanket 1-hour TTL was simulated at +5.9% net cost, so it is not used.
  - Repository workflows should still avoid tool calls that are idle for
    minutes. Prefer fail-fast lock checks over long blocking waits.

- Successful verbose test/build receipts already use `output-compaction.mjs`.
  Do not discard failure diagnostics or blindly summarise source files. Read
  targeted ranges and load retained evidence when needed.

## OpenAI cache diagnostics

```bash
~/.aidevops/agents/scripts/observability-helper.sh efficiency --days 1 --cache | jq '.openai_cache'
~/.aidevops/agents/scripts/observability-helper.sh efficiency --cache-session "$OPENCODE_SESSION_ID" | jq '.openai_cache.models[] | .by.turn'
```

The [local report](observability.md#openai-prompt-cache) counts OpenCode 2
requests once per session/message pair. `hit_pct` divides cache reads by all
input tokens (reads + writes + fresh input). `any_hit` counts requests with
any reuse: even 18,304 cached tokens in a 200K prompt count as one hit.

`--cache-session` filters the cache and optional compaction sections by exact
ID without printing it. The shared service does not identify the submitting
client in a step receipt. Label only sessions used exclusively in one client:

```bash
~/.aidevops/agents/scripts/observability-helper.sh efficiency --days 7 --cache-compactions \
  --cache-client "desktop:$DESKTOP_SESSION" --cache-client "tui:$TUI_SESSION" |
  jq '{reuse: ((.openai_cache.models // {}) | map_values(.by.followup_client // {})),
       generation: .openai_compactions.models}'
```

Repeat `--cache-client` for additional sessions. Labels apply only to this
report, never propagate to children, and do not filter totals. Mixed and
unknown sessions should be left `unlabelled`. Match model, context size and
gap, not just client. `by` groups inputs as follows:

- `turn.after_stop` approximates a follow-up, `after_tool` a continuing loop.
  `first_in_window` need not be a new session. Boundaries use the preceding
  deduplicated V2 OpenAI receipt for that session in the reporting window.
- `completion_gap` measures time between completion observations, not idle
  time. Delayed handling can change the bucket. `adapter` and `model`
  compare versions and model IDs. `population` separates known children and
  headless roots; unclassified roots are not necessarily interactive.
- `checkpoint.observed_compaction` uses independent compaction-end events,
  even when the in-memory monitor was reset. `second_request` and
  `third_request` track recovery until the next observed boundary. Each
  `uncached_share_pct` is relative to that model's **total** fresh input.
  Missing events, a model switch or a reporting-window boundary can obscure
  the recovery sequence.
- `followup_gap` and `followup_adapter` include only requests after a stop.
  `client` and `followup_client` appear when explicit labels are supplied.
  An adapter change and a long pause can overlap; neither proves eviction.
- `followup_overlap_not_read` bounds possible reuse on same-model follow-ups
  without observed compaction: the smaller of the two prompt sizes less
  reads, floored at zero. This is **not** measured waste or billable savings.

`--cache-compactions` separately reads completed OpenAI compaction counters
from the active managed V2 database, by creation time and generating model.
`openai_compactions` reports input, cache, output and reasoning tokens, not
money. Only `requests` with complete counts contribute to `hit_pct`; check
`completed` and `missing_usage`. This is not a transcript export. Archived
sessions and unused background summaries not recorded by the host are absent.
Don't add these counters to ordinary request totals or assume one summary
per observed transition. Either database can be unavailable independently.

`large_by` describes requests with at least 50,000 fresh input tokens.
Each breakdown covers the same requests; don't add across breakdowns.

- `read_tokens` shows the five cache-read sizes accounting for the most
  fresh input, including zero. Look for repeated sizes, not a fixed boundary.
- `context` compares successive primary contexts for a session and model.
  `tools`, `system`, `variant`, `history` and `shrink` flag the first
  difference. `append` means existing messages were unchanged and more were
  added. `unchanged` means no difference was observed. `baseline` has no
  preceding snapshot. A large new tool result alone can cause a large input.
- `affinity`, `host_affinity` and `account` compare `session-id`,
  `x-session-affinity` and `chatgpt-account-id` headers respectively. `absent`
  means missing on both calls; `unknown` means insufficient evidence.
- `timing` separates the first request after observed compaction from other
  requests completed less than 60 seconds apart or further apart.
- `history.first_user` flags edits to message zero. `monitor.changed` means
  another monitor instance observed that session in the same process and
  directory (bounded to 512 recent pairs). This can indicate a plugin reload,
  not necessarily a provider eviction. No marker survives a service restart.

Inspect history changes before tuning compaction. If rapid misses recur
despite append-only growth, check routing. The plugin observes its transformed
context and headers on HTTP or supported WebSocket handshakes, not the
provider's final cache key, encoded bytes or eviction decisions.

The report joins `message.completed` to `llm_requests` by session and message.
`observation.cache_prefix` stores categories, timing and, for a history change,
the first differing zero-based index, previous message count and role. The
monitor persists no prompt text, digests, header values or credentials. It
keeps fingerprints in memory for up to 64 sessions per location and skips
contexts above 2,048 messages or a 2 MiB comparison budget. Older, skipped,
disabled or expired observations are unknown, not evidence of stability.

### OpenCode 2 replay and optional warming

The [summary request](https://opencode.ai/docs/compaction/) appends guidance.
Applying the summary necessarily replaces old history. Keep verbatim replay at
the checkpoint, **before** newer instructions, not at the end of each follow-up.
Visible additions leave an unchanged replay byte-stable. The existing private
session store holds a random boundary key; changing the selected input changes
the delimiter. Existing sessions can see a transition on upgrade. Failed key
migration retries on the next access and then at most once per 30 seconds;
reloads before persistence can change the delimiter again. A new checkpoint
ID alone no longer changes the delimiter. Later headings keep the nonce,
ordinal and precise UTC time, repeating the date only when needed. The full
heading still counts against the selection budget. A same-location reload
can reuse the same host version's weakly held media class, not media instances.
Unchanged setup files no longer create temporary watcher events. A real bundle
swap still updates the immutable targets; rules and tool definitions stay live.

**Native versus summary:** OpenCode 2.6.7 accepts both modes in isolated
configuration. Native OpenAI compaction replaces older conversation with an
opaque provider/model-bound item, retains recent user messages, and skips
background summaries. The plugin cannot safely insert verbatim history into
that opaque item. The summary path supports replay and switching providers.
Keep summary mode for continuity-sensitive work. To compare using only
synthetic input, run each command from a separate clean directory with no
existing inline override, use the same model, and compact a new session:

```bash
OPENCODE_CONFIG_CONTENT='{"providers":{"openai":{"models":{"gpt-6.3-astra":{"settings":{"compaction":{"type":"summary"}}}}}}}' opencode2 --standalone
OPENCODE_CONFIG_CONTENT='{"providers":{"openai":{"models":{"gpt-6.3-astra":{"settings":{"compaction":{"type":"native"}}}}}}}' opencode2 --standalone
```

Compare retained instructions and attachment access as well as total provider
usage and time. These trials consume quota. Configuration acceptance does not
establish provider support or savings. Do not switch a live shared session.

For a [native warming](https://opencode.ai/docs/warming/) trial on OpenCode
2.6.6, use a **new** private run with no existing inline config override:

```bash
OPENCODE_CONFIG_CONTENT="$(< ~/.aidevops/agents/configs/opencode-v2-warming-trial.json.txt)" opencode2 --standalone
```

This opts only OpenAI GPT-6.3 Astra into one warm request at four minutes
within a seven-minute window after normal activity. Further normal requests
reset that window. No change to the shared Desktop service. Exit the private
run to stop the trial. For Desktop, merge the template's model setting into
one local project's OpenCode config and remove that setting to roll back;
it applies to all clients of that project. Preserve unrelated settings.
Do not opt in if another warmer is active. Native warming costs quota, can
be absent from step receipts and cannot repair a rewritten prefix. Compare
follow-up reuse **and** provider usage against a similar unmodified session.

## Worker and continuation boundaries

The default worker seed keeps the full unattended contract. To trial selective
loading set `AIDEVOPS_WORKER_RECOVERY_MODE=staged` on the dispatcher. Only
OpenCode workers in their assigned linked worktree with a private seed attachment
and an exact current contract suffix qualify. Private workloads, Claude stdin,
inline prompts and mismatches retain the original. No permission grant changes.
Unset the variable or use `inline` to roll back.

`headless-runtime-contract.sh` supplies the same recovery text either way.
Staging verifies `worker-recovery.md` beside the seed before referencing it.
The worker must Read that path before a recovery decision or blocker; if the
attempt has expired, use the deployed source named in the seed. Never search
private temp storage. Worktree rules, stop conditions, completion exceptions,
watchdog, signing, CI limits, PR handoff and exit checks remain inline. Compare
matched dispatches for recovery reads, verified completion, incorrect holds,
retries and total usage before considering default enablement.

`observability-helper.sh efficiency` counts sessions with observed `inline`,
`staged` or `fallback` delivery (staging requested but the full seed retained).
`staged_with_read` requires a successful V2 Read at the exact attachment path.
Neither the path nor the seed is part of these new fields. A read is evidence
of access, not comprehension. An uneventful worker may need no recovery read.

Both compaction hosts retain their own templates and automatic recovery.
`compaction.mjs` asks for defining user words, authority, corrections, queued
input, attachments, delivery proof and next actions even when replay is partial.
Keep mutable state out of the stable prefix. Oversized supplemental registry
(2 KiB), repository checkpoint (16 KiB) and memory recall (4 KiB) become
retrieval notes, not partial records. This does not trim active loop constraints,
rewrite the transcript or reduce user replay/media limits.

## Astra compaction

`registerAstraContextLimits` defaults to 240,000 usable input tokens, matching
GPT-5.6. `aidevops astra-context enable` persists that target and enables the
managed Astra cap. `aidevops astra-context disable` selects the extended 400,000
target, preserving an existing native-metadata opt-out. `status` reports
the selection and nonce-bound fresh-process plugin/config evidence; unavailable,
old or failed probes are not reported as applied. If automatic compaction is
disabled in OpenCode, status reports that separately.

With OpenCode's default 20,000-token reserve, 240K advertises input 260,000;
400K advertises input 420,000. Managed context also accommodates output.
An explicit `compaction.reserved` (including zero) is honoured without changing
the global setting. GPT-5.6 retains its separate ~240K target. These are operational
budgets, not provider capacity claims or measured subscription savings. Earlier
compaction may add summary overhead and lose information; judge total outcomes.

Set `runtime.opencode.astra_context_cap` to `false` in aidevops settings to leave
Astra metadata untouched; `enable` explicitly clears that opt-out. The target is
stored separately as `runtime.opencode.astra_compaction_target` and survives normal
updates. Restart OpenCode after changing the selection or deploying plugin changes.
The running process retains its original loaded plugin/config. Custom upstream
output-token ceilings can affect the default reserve; an explicit reserve makes
the arithmetic unambiguous. Compaction can occur slightly beyond the target due
to a completed response/tool step; do not issue synthetic 400K-token paid requests
merely to verify this arithmetic.

## GPT-6 Sol and Luna compaction

`gpt-6.1-sol`, `gpt-6.1-sol-fast`, `gpt-6.1-terra`, `gpt-6.1-terra-fast`,
the superseded `gpt-6-sol` and
`gpt-6-sol-fast`, `gpt-6-luna`, and `gpt-6-luna-fast` default to a
240,000-token usable-input target (below the 272K short-context pricing
boundary). Explicit per-model context/input limits
take precedence unless `aidevops gpt6-context enable` forces the budget.
`disable` leaves native provider metadata untouched rather than restoring a
hard-coded snapshot. The saved `runtime.opencode.gpt6_context_cap` preference
survives normal updates; an unset preference uses the default without overriding
explicit per-model limits.

The managed input limit is the 240K target plus OpenCode's configured reserve;
managed context is input plus the model's explicit or native output limit.
Model options, reasoning variants, Fast service-tier options, and global
compaction settings are preserved. `status` validates nonce-bound fresh-process
health evidence for all four model IDs and reports disabled automatic compaction
separately. Restart OpenCode after changing the preference. Use the effective-
config probe instead of synthetic paid long-context requests.

## Default budget across resolved models

On the first request for each resolved model, the OpenCode 1 request hook applies
a 240K usable-input ceiling to models with larger native windows, including
built-in and newly discovered provider models absent from the config hook's model
list. This includes native Anthropic Opus 5.5+, Fable 5.1+, and Sonnet 5+, which
targeted 500K before GH#32807: a replay of 42 Opus 5.5 main sessions found 240K
about 14% cheaper, because every turn re-reads the cached context and every pause
over five minutes rewrites it. Haiku 4.5 is capped at its 200K physical context and targets
180K usable input. xAI Grok models (provider `xai`, or a `grok-` model ID on a
router or custom provider) target 190K usable input (GH#34538). From a 200K
prompt, xAI bills every token of the request at twice the normal rate, so 240K
would put the last part of each session in that band. The 10K headroom allows
for one turn of tool output before compaction. OpenCode 2 applies the same
xAI target.

A window is "larger" when OpenCode's own threshold exceeds the target. Without
an explicit input limit, OpenCode compacts at context minus its 32K
request-output clamp (`OPENCODE_EXPERIMENTAL_OUTPUT_TOKEN_MAX` when set), not
minus the advertised output. The plugin uses the same rule. Before GH#34538 it
subtracted the advertised output, so it skipped catalogue entries that list
output equal to or close to the window, such as Grok 4.5+ (500K/500K), Kimi K3
and GLM-5.x. Those sessions ran to about 468K or more. The OpenCode 2 adapter
applies the clamp only to entries whose output equals or exceeds the window,
until its own output clamp is qualified. When the output limit
and compaction reserve require more than 20K headroom, the effective trigger
is earlier (for a 32K output limit, no later than 168K before considering any
extra reserve). The policy does not
expand smaller windows, modify output limits or variants, or override explicit
`provider.<name>.models.<id>.limit.context/input` entries.
Existing GPT-5.6, Astra, and GPT-6 opt-outs/extended-target selections are
respected. Native Anthropic Opus 4.7 retains a 200K usable-input reliability
target (or its explicit `AIDEVOPS_OPUS_47_CONTEXT` override). An explicit global
`compaction.auto=false` is respected. The limit is applied to the resolved
model used by OpenCode's subsequent overflow check; it
does not alter its model catalogue before the first request. A resumed session
may require one request to register the budget before it can compact; restart
OpenCode to load plugin changes. A completed response can exceed the budget.
This request-time cap is implemented by the OpenCode 1 plugin; OpenCode 2
uses a separate adapter and must be qualified independently before claiming
the same compaction threshold.

## Efficiency scorecard

Run `/report-token-use efficiency --since 7d` or the helper's `efficiency`
subcommand; add `--json` for the full evidence contract. It queries SQLite in
read-only mode and never rewrites historical costs. It includes reasoning,
median/p95 prompt sizes by model/effort, current-table repricing, historical price
versions, routing observation coverage and parent-plus-child session families.
Session output uses fingerprints rather than titles, paths or raw session IDs. When runtime objective events are available, the scorecard reports only aggregate outcomes joined through explicit unique request attachments; it does not allocate shared work or infer acceptance from a finished response.

Cache hits remain billable for many APIs. A smaller useful prompt may reduce the
hit percentage while saving money. API-equivalent estimates are not subscription
allowance measurements or invoices; long-context/service-tier uplifts are outside
the flat pricing table. Unknown prices and verified completion stay unavailable
until authoritative evidence exists. Do not label host termination as success.

Compare matched task classes with parent and child work included: accepted result,
repair/escalation, human intervention, elapsed time and consistently priced tokens.
Retain the previous route if cheaper calls create extra repair or lose required
guidance. Existing lean-delegation rules remain in `reference/agent-routing.md`.
