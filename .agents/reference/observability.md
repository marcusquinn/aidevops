<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2025-2026 Marcus Quinn -->

# Observability

## Layers

### 1. Plugin SQLite (always on)

The plugin creates `~/.aidevops/.agent-workspace/observability/llm-requests.db` automatically.

- `llm_requests` — per-message tokens, estimated cost, model, duration, finish reason, routing decision, attempt and `aidevops_version`
- `tool_calls` — session_id, tool_name, intent (`agent__intent`), duration_ms, success and metadata JSON
- `session_summaries` — aggregate totals keyed by session_id
- `runtime_events` — append-only versioned evidence with event, correlation, causation, subject, session, worker, root and parent IDs

`.agents/scripts/observability-helper.sh efficiency [--days 1..30] [--learning] [--cache]` is local, read-only and model-free (default: one day).
It counts one request per session/message pair, separates replayed rows and retains unidentified requests.
V2 ignores other locations and projects keyed lifecycle, completion and tool evidence instead of empty stream fragments.
Historical ledgers, summaries and mirrors are not rewritten.

Cache reads count toward input, reasoning toward generation, and linked children are a subset of usage.
Compare equivalent verified results over the whole family, including integration, repair, retries and elapsed time.
Active-session outcomes use the latest explicit decision per objective/run/contribution.
Missing evidence is unknown, not success or zero cost. Memory counts are a current snapshot, not windowed.

`--learning` checks up to 30 retained miner runs (64 MB total, 8 MB per chunk) for five scoped [review leads](self-improvement.md).
Evidence IDs are local `source_hash` prefixes. Check skipped records and truncation before comparing runs. No actuation or transcript scan.

Segment routing feedback by `aidevops_version`. `routing_attempt` increments on retries or capability escalation, not ordinary turns.
Requested, routing-resolved and host-observed model/effort remain distinct. Provider-confirmed effort is null unless supplied.
`pricing_quality` (`exact_model`, `fallback`, `unknown`) describes local estimates, not confirmed billing.

### OpenAI prompt cache

`--cache` reports the share of OpenCode 2 OpenAI input tokens read from cache, not just requests with a hit.
Use the [large-input breakdowns](context-efficiency.md#openai-cache-diagnostics) to check for recurring partial misses.
Set `AIDEVOPS_CACHE_STABILITY_LOG=0` in the host environment to disable prefix comparisons.

### Runtime-event contract

`.agents/scripts/runtime-events.mjs` owns the runtime-neutral envelope and uses
the same `llm-requests.db`; it does not create another database or state store.
`llm_requests`, `tool_calls`, and `session_summaries` remain compatible. Runtime
events are evidence and projections, not a task, mailbox, audit, transcript, or
worker-state authority.

Optional objective evidence is versioned and append-only: `objective.started`,
`objective.session.attached`, `objective.outcome`, and `subagent.acceptance`.
Attachments declare bounded request/message boundaries and are either uniquely
allocated or explicitly unallocated, preventing a multi-objective session from
being charged repeatedly. Outcomes remain `unknown` without evidence. `verified`
requires an independent observer plus a check/receipt kind, fingerprint, policy
version, and timestamp; host completion and a parent assertion alone never verify
an objective. Parent acceptance records contribution outcome and repair linkage,
not semantic success inferred from a child terminal state. Emit through
`runtime-events.mjs emit --session <opaque-id>` and query with `--session` or
`--objective`; malformed objective evidence fails visibly while legacy evidence
writes remain fail-open. Objective and subagent lifecycle evidence is protected by
retention; corrections supersede through new observations rather than mutation.

The OpenCode plugin owns normal request-boundary production. A user request starts
an objective boundary (or reuses the dispatch-provided issue/run identity), and
each completed assistant request is attached with a source-qualified
`opencode-message:<digest>` identity. Child routing inherits the parent's current
objective before request recording; late child identity resolution flushes a
bounded pending attachment rather than charging an entire session. The report
resolves those identities through `llm_requests.message_id`; legacy numeric IDs
remain compatible, while missing or conflicting joins remain explicitly partial.

Task results expose `aidevopsObjective` metadata with the child contribution,
objective and run IDs. The parent records its actual decision through the
`aidevops_objective_receipt` tool: acceptance is one of accepted unchanged,
accepted with repair, rejected, reused or unknown, with repair linkage where
applicable. An outcome receipt is separate. `verified` still requires an
independent observer, evidence kind and fingerprint; a child stop, command
success, PR merge or caller-only assertion is insufficient.

Envelope version 1 stores `event_id`, `event_type`, `correlation_id`,
`causation_id`, `subject_id`, `session_id`, `worker_id`, `parent_worker_id`,
`root_worker_id`, `root_event_id`, and `parent_event_id`. The supervisor emits
the root `worker.dispatched` observation before launch and passes its event IDs
to the child. Worker emissions carry `source=worker_self_reported`; supervisor
observations carry `source=supervisor_observed`. Interactive shell hooks clear
inherited worker/event lineage instead of attaching stale worker ancestry.

Update and delete triggers make rows append-only. Ordinary payloads use a
small top-level allowlist rather than persisting arbitrary hook payloads. All
payloads are canonical JSON capped at 16 KiB, with bounded depth, keys, arrays,
and strings. AWS access/secret keys, bearer/basic credentials, JWTs, PEM blocks,
credential-shaped values, absolute/file paths, configured private roots, and
repository-like identifiers are redacted before persistence. CamelCase and
snake_case path/repository keys receive the same treatment.

The plugin additionally bounds two host-runtime amplification surfaces before
they reach SQLite:

- ordinary `message.part.delta` and `message.part.updated` streams are counted
  and measured in memory, then represented by `suppressed_part_events` and
  `suppressed_part_bytes` on the terminal `message.completed` event. Part
  errors and terminal statuses bypass suppression and remain individual rows;
- raw host-tool metadata is never persisted. `tool_calls.metadata` contains a
  versioned outcome summary capped at 1 KiB (status, exit code, timeout,
  truncation, and aggregate byte/line counts). Unknown keys, paths, output
  fragments, and error text are omitted. The dedicated `success` and
  `duration_ms` columns remain the primary tool outcome evidence.

Use `appendRuntimeEvent()` for ordinary evidence. Evidence writes fail open:
validation, queue, lock, or disk failures never change the runtime action's
result. Use `appendStateSnapshot()` and `appendStateDelta()` for bounded state
evidence. They allocate each subject's `state_version` inside a
`BEGIN IMMEDIATE` transaction, so concurrent writers cannot receive the same
version. `appendProjectedState()` uses an optimistic expected-version
transaction across its read/derive/write sequence and retries stale bases.
It suppresses unchanged projections. Deltas use RFC 7396 JSON Merge Patch and
are round-trip checked; when a merge patch cannot represent the desired state
(including an object property whose desired value is `null`), the writer emits
a snapshot instead. `reconstructRuntimeState()` sorts by state version, starts
from the latest applicable snapshot, rejects version gaps, and returns
canonically ordered state.

`.agents/scripts/sqlite-process.mjs` is the shared runtime-neutral sqlite3
transport. It canonicalises absolute database overrides and invokes sqlite3
with argv (`execFileSync`/`spawn`), never shell-interpolated database paths.
`runtime-events.mjs` is the sole runtime-event schema and migration authority;
the OpenCode plugin consumes it.

Runtime-event maintenance uses an explicit archive boundary rather than
ordinary row deletion. The minimum retained envelope includes state-recovery
rows and lifecycle, terminal, error, permission, security, audit, release,
deploy, and subagent evidence. The default 30-day active window is a soft
candidate threshold; state snapshots/deltas stay active because current-state
reconstruction depends on them.

`observability-helper.sh retention` is a dry run by default. `--apply` writes a
bounded JSONL partition plus an immutable sidecar manifest under
`runtime-events-archive/`, verifies SHA-256, bytes, source/event counts, and the
protected/compacted split, and only then removes the verified source range in
one `BEGIN IMMEDIATE` transaction. Protected rows are archived verbatim;
unprotected rows become per-event-type count/byte/time summaries. The
transaction rechecks the exact source range, temporarily suspends only the
delete guard, restores it, and appends an immutable `runtime_event_archives`
manifest row. A failed/corrupt archive leaves source rows intact. Interruption
after file verification is resumable and reuses the verified partition.

Core routine `r918` runs producer-owned maintenance daily through the shared Pulse scheduler. It repeatedly applies the same verified partition primitive until the backlog is clear or the default 20-partition/120-second run bound is reached; any residual backlog is reported and left for the next run. It does not install a dedicated launchd plist or systemd unit. The one-partition `retention` command remains explicit and dry-run-first.

```bash
# Physical and classified bytes; never prints raw payloads
observability-helper.sh storage --json

# Explain one bounded candidate partition without writing
observability-helper.sh retention --dry-run

# Explicit maintenance after reviewing the dry run
observability-helper.sh retention --apply --max-rows 5000

# Bounded catch-up used by shared-Pulse routine r918
observability-helper.sh retention-maintenance --apply --max-partitions 20 --max-duration-seconds 120
```

The shared storage inventory reports active, archive, protected, reclaimable, candidate, and unknown bytes. Unattributed files and unavailable verification remain unknown; a verified archive or pinned state row is required before any byte is classified as protected, and source bytes are never called reclaimable before the archive transaction commits.

Inventory aggregates scan the whole `runtime_events` table, so they use a separate 300-second budget (`AIDEVOPS_RUNTIME_EVENT_INVENTORY_TIMEOUT_SECONDS`, 1-3600). Failures report fixed reasons: `inventory-timeout`, `schema-unavailable`, or `inventory-unavailable`. A retention command that exits 0 without a JSON result fails instead of passing silently. Node CLIs run through the symlinked deploy path use `entrypoint-guard.mjs` (`isDirectEntrypoint(import.meta.url)`), never a raw `argv[1]` comparison.

Full-loop keeps authoritative resumable state in `.agents/loop-state/full-loop.local.state` and appends local transition evidence to `full-loop-events.jsonl`. Schema v2 records the run ID, state revision, phase status/start/end/attempt, terminal evidence, next safe action, observed executor status/PID/heartbeat, manual resumes, reused subagent units, and duplicate work avoided. Status must validate executor liveness instead of trusting a stale PID. These records drive lifecycle recovery; runtime events and plugin cost/tool data remain fail-open reporting evidence. Aggregate phase wall time, active compute, CI wait/repair, release/cleanup time, calls by tier, retries/outcomes, reuse, false-positive gates, and manual resumes when producing performance reports.

### Worker progress-blocker log

Headless permission and approval stops append redacted lifecycle records to
`~/.aidevops/logs/worker-progress-blockers.jsonl`. Records use schema
`aidevops-worker-blocker/v1` and correlate `issue_number`, `repo_slug`,
`session_key`, and `request_id` with the event, reason, source, risk class, and
whether the condition is still blocking. Exact permission patterns, model
intent, credentials, and raw tool metadata are not stored in this log.

The default cap is 5 MiB. Each append acquires a short-lived local lock and,
when the incoming record would exceed the cap, atomically keeps only the newest
complete JSONL records that fit before appending. Override the path with
`AIDEVOPS_WORKER_BLOCKER_LOG_FILE` or the cap with
`AIDEVOPS_WORKER_BLOCKER_LOG_MAX_BYTES`. The writer is fail-open: logging or
trimming failures never grant a permission or change the worker action.

Writers cover permission capture/non-grantable scope, handoff persistence,
awaiting maintainer approval, approval persistence, expired or replay-rejected
grants, and successful grant application. Query through bounded diagnostics
instead of recursively searching worker logs:

```bash
worker-activity-helper.sh summary --since 24h
pulse-diagnose-helper.sh issue <N> --repo <owner/repo>
```

Inspect recent events without exposing any other store:

```bash
observability-helper.sh runtime-events 20
```

### Rule-violation counts

OpenCode TTSR emits one `rule.violation` runtime event per detected rule, with
the rule ID in `subject_id`, `observation.count=1`, and the scan hook in `source`.
Both `text.complete` and deduplicated `messages.transform` corrections emit
evidence through the existing asynchronous, fail-open SQLite queue. Counts are
scan detections, not distinct messages: the same output can be seen by both
hooks. Assistant text, descriptions and corrections are not event payloads.

```bash
observability-helper.sh rule-violations 20
```

The report ranks rules in the active runtime-event store alongside
`configs/prompt-hook-candidates.conf`. Registry sections use human-readable
names, so the report does not infer a rule-ID mapping or promote candidates
automatically. Counts cover retained events, not archived lifetime totals.
Use them as evidence when deciding which prompt rules need deterministic hooks.
Evidence-based tier step-down belongs to `model-ab-*.mjs` outcome data and
`dispatch-tier-telemetry.jq`; the retired dormant hook is not reimplemented here.

### 2. OpenTelemetry spans (opt-in, opencode v1.4.7+)

opencode emits OTLP spans for AI SDK calls, tool execution, and server
routes. Activated by pointing the runtime at a local collector:

```bash
export OTEL_EXPORTER_OTLP_ENDPOINT=http://127.0.0.1:4318
# Optional auth for hosted sinks:
export OTEL_EXPORTER_OTLP_HEADERS="x-token=..."
```

The opencode-aidevops plugin shell-env hook forwards these variables to
every subprocess opencode spawns — headless workers and helper scripts
inherit the trace endpoint without per-script plumbing.

The plugin enriches each active tool span with bounded, low-cardinality
aidevops attributes via `@opentelemetry/api` (dynamic import, no-op when
absent):

| Attribute                   | Value                                    |
|-----------------------------|------------------------------------------|
| `aidevops.tool_name`        | Tool name (Read, Edit, Bash, …)          |
| `aidevops.task_id`          | `tNNN` / `GH#NNN` detected from cwd/env  |
| `aidevops.session_origin`   | `worker` or `interactive`                |
| `aidevops.runtime`          | `opencode`                               |
| `aidevops.runtime_event.type` | Runtime-event type                     |
| `aidevops.runtime_event.envelope_version` | Envelope version             |

Namespace `aidevops.*` avoids collision with OpenTelemetry's standard
semantic conventions (which opencode already populates as `session.id`,
`message.id`, etc.). Free-form intent remains available in `tool_calls` but is
not exported. Runtime payloads, state, paths, and causal identifiers are never
projected to OTEL. SQLite remains the complete local evidence layer; OTEL is
optional.

### 3. Session introspect (offline self-diagnosis)

`session-introspect-helper.sh` reads the plugin SQLite directly — no OTEL
required — and surfaces stuck-worker anti-patterns for the current session.

## Running a local OTLP collector

Any OTLP HTTP sink works:

- **kit motel** — the dedicated opencode/aidevops OTel TUI, still maturing
  (tweeted preview 2026-04). Check the opencode repo for install docs when
  the video/release lands.
- **Jaeger all-in-one** — one-line Docker run, web UI at localhost:16686:

  ```bash
  docker run --rm --name jaeger \
    -p 4318:4318 -p 16686:16686 \
    jaegertracing/all-in-one:latest
  ```

- **OpenTelemetry Collector** — for forwarding to Grafana Tempo, Honeycomb,
  Datadog, or any OTLP-compatible destination.

Point opencode at whichever collector via the env var above and restart
the session. No further aidevops configuration is needed.

## Self-diagnosis

`session-introspect-helper.sh` diagnoses stuck workers offline — reads local
SQLite, no OTEL required:

```bash
# What have I been doing?
session-introspect-helper.sh recent 30

# Am I in a file-reread loop?
session-introspect-helper.sh patterns

# What errors have I hit?
session-introspect-helper.sh errors

# Recent sessions with cost summary
session-introspect-helper.sh sessions 5
```

The `patterns` subcommand flags files read/edited more than 3× in the
current session — a common stuck-worker signature when file comprehension
isn't landing. When this fires, break out of the loop: `git diff`,
`git status`, or step back to re-read the brief.

`patterns` also reports populated and missing `agent__intent` totals plus a
coverage percentage in text and JSON. Null, empty, and whitespace-only legacy
values count as missing. `errors` renders missing values as `<missing>` rather
than exposing commands, arguments, prompts, paths, or other transcript content;
the helper never infers intent from those private inputs.

Stuck-worker thresholds (informational):

| Signal                  | Value         | Interpretation                      |
|-------------------------|---------------|-------------------------------------|
| Calls/minute            | > 30          | Excessive tool chatter              |
| Same file read          | > 3× / session| Re-read loop                         |
| Consecutive errors      | 3+ on same tool | Not learning from feedback        |

The helper exposes data for course-correction; it does not kill the session.

### 4. Output sandbox (noisy command evidence)

`output-sandbox-helper.sh` stores noisy raw command output in `~/.aidevops/.agent-workspace/output-sandbox/` with a SQLite index and WAL mode.
Auto-compaction families return a compact receipt: output ID, outcome, exit codes, decision basis, byte/line counts, and redaction state. Other successful commands return full native output by default, even when noisy; select `--success-mode receipt` to force a receipt. Raw storage paths are never model-visible.
Failure defaults to bounded diagnostic lines; exact evidence remains retrievable deliberately with `output-sandbox-helper.sh show OUTPUT_ID --offset N --limit N`.

Use it for repeatable noisy flows such as diagnostics, CI logs, worker output, and browser/tool logs.
Do not use it for file reads, JSON assertions, security scans, exact diffs, or credential-sensitive commands where verbatim output must stay directly visible or be handled by a dedicated redaction path.
The helper also bypasses common exact-output commands and redacts simple secret patterns before storage.

Maintenance: `output-sandbox-helper.sh cleanup --max-age-days 14` removes old raw files, deletes matching SQLite rows, and runs `VACUUM` to keep the local store bounded.

### 5. Session output-efficiency evidence

`session-review-helper.sh output-efficiency --session ID --json` reads the exact local transcript through the Vault-managed history gate. Outside an active session, add `--runtime opencode` or `--runtime claude-code` to read an ID without `--input`.
It reports only aggregate, model-visible tool-output evidence: unchanged snapshots, duplicate results, repeated lines/blocks, successful oversized results, raw fallbacks, and exact-output bypasses.
Receipt-declared background evidence bytes are reported separately; background content is not scanned or copied into model context. Inputs, commands, outputs, transcript paths, and raw fragments remain omitted.

The report is a diagnostic lead, not a policy verdict. Correlate fingerprints with the conversation timeline before changing a safeguard or exact-output path.

### 6. Autonomy outcomes (GitHub)

Run `autonomy-report-helper.sh report --weeks 2` (or add `--json`) for a read-only report from GitHub and `${REPOS_FILE:-$HOME/.config/aidevops/repos.json}`.
The framework repository has its own row (`--framework-repo` overrides it); each other managed owner gets a row covering that owner's non-archived repositories (archived repositories are excluded). Weeks are completed Monday-Sunday UTC windows; queue health is current.

- **Merged throughput:** weekly worker, interactive and total merged PRs; missing origin labels contribute only to total.
- **Interactive share:** interactive / (worker + interactive), target **<15%**.
- **Worker waste:** closed-unmerged worker PRs / (merged + closed-unmerged worker PRs), target **<5%**.
- **Lead time:** latest-week issue-created → merged and PR-opened → merged p50/p90 hours per origin, using at most 100 PRs and each PR's first closing issue; worker issue→merge p90 target **<24h**.
- **Queue:** available auto-dispatch issues, idle 7+ days split by local pulse on/off/not registered, blocked issues and stale 14+ days, hold-for-review PRs, and needs-maintainer-review items; idle pulse-on and stale blocked targets are both **0**.

Targets are initial heuristics, not gates, defined at the top of `scripts/autonomy_report.py`.
Add `--attention` for a local per-week section (`attention` in JSON) from OpenCode session databases opened with `mode=ro`: **human prompts** are user messages with non-synthetic text in top-level sessions, excluding automated directories (temp, `-feature-auto-`, `-ci-repair-`, PR review worktrees, `.aidevops`); **nudges** are bare `continue`/`proceed`-style prompts; **framework share** is prompts in the framework repo or its linked worktrees divided by all prompts (target trending to **<=20%**); **merged PRs per prompt** divides the GitHub merged rows by prompts, with and without the framework repo. Counts only: no prompt text, titles or directories are printed. Claude Code sessions and other machines are not counted, so it is an approximation; skipped databases are reported.
JSON has `window`, `rows`, `lead_times`, `queue`, `targets`, and `notes`; unavailable ratios/percentiles are `null`.
Counts are point-in-time search totals (including totals above 1,000), whereas lead-time samples cap at 100. Any GitHub error fails the whole report without printing partial tables. No results are saved or posted.

## Known limitation: `run` mode does not emit per-tool OTEL spans (t2187)

**Verified against:** opencode v1.4.11 (Bun-compiled), Jaeger all-in-one,
2026-04-18. 471 spans / 108 unique operations observed; zero `Tool.execute`
spans among them.

**What works in `run` mode:** outer orchestration spans — `Config.*`,
`FileSystem.*`, `Session.*`, `ToolRegistry.*`, `Auth.*`, `SessionPrompt.*`,
`Git.*`, `Npm.*`, `Bus.*`. These confirm the `@effect/opentelemetry` bridge
and `OTLPTraceExporter` are active.

**What is missing:** per-tool-call `Tool.execute` spans. The span IS
declared in opencode source at `packages/opencode/src/tool/tool.ts` —
every tool is wrapped via
`.pipe(Effect.orDie, Effect.withSpan("Tool.execute", { attributes: attrs }))`.
It simply does not appear in the OTEL export in `run` mode.

**What is NOT the cause** (falsified against `anomalyco/opencode` source on
2026-04-18 as part of t2212):

- NOT an `AsyncLocalStorageContextManager` gap. `packages/opencode/src/effect/observability.ts`
  explicitly installs one via `context.setGlobalContextManager(mgr)` with
  an in-source comment stating the intent is "so non-Effect code (like
  the AI SDK) that calls `tracer.startActiveSpan()` relies on
  `context.active()` to find the parent span" — opencode ships with
  the fix for the exact bridging mechanism earlier drafts of this doc
  blamed. (PR #19677 had already corrected the `Effect.promise` →
  `Effect.runPromise` terminology; t2212 retires the underlying
  attribution that `runPromise` was still somehow the culprit.)
- NOT a Promise-boundary issue. The tool invocation path in
  `packages/opencode/src/session/prompt.ts::resolveTools()` uses
  `run.promise(Effect.gen(...))` where `run` comes from
  `EffectBridge.make()` in `packages/opencode/src/effect/bridge.ts`.
  The bridge's `promise` calls `Effect.runPromise(wrap(effect))` with
  `wrap = attach(effect).pipe(Effect.provide(ctx))` — the outer Effect
  context (including the tracer layer) IS provided to the inner effect.
  Empirical counter-evidence observable in the local Jaeger: `Plugin.trigger`,
  `Plugin.list`, `Plugin.init`, and `Plugin.state` spans ALL appear and
  go through the same bridge as `Tool.execute`. If the bridge were the
  root cause, they would all be missing — they are not.

**What IS the cause:** not yet identified. Candidate hypotheses for
future investigation: (a) the `Effect.withSpan("Tool.execute")`
attach point interacts specifically with `Effect.orDie` and the AI
SDK's `tool({ execute })` Promise contract in a way plugin-trigger
spans do not; (b) the Tool.execute span lifetime ends before OTEL's
`BatchSpanProcessor` flushes because the AI SDK moves on without
awaiting span completion; (c) a tracer-layer lookup difference
between how `Effect.withSpan` resolves inside the tool-level Effect
vs the plugin-level Effect. These are specific enough to be testable
by someone reading opencode internals; they are not specific enough
to edit today.

**Classification:** architectural consequence (outcome (a) from the
t2187 brief). Not a config flag to toggle, not a simple bug — it is
a structural gap in how `run` mode integrates with the AI SDK's
tool interface.

**Impact on aidevops plugin:** the plugin's `enrichActiveSpan()` in
`otel-enrichment.mjs` calls `trace.getActiveSpan()` inside
`tool.execute.before` / `tool.execute.after` hooks. When opencode
does not create a `Tool.execute` span, `getActiveSpan()` returns
`undefined` and the enrichment silently no-ops. The `aidevops.*`
attributes (`tool_name`, `task_id`, `session_origin`, `runtime`, and bounded
runtime-event type/version) are
therefore invisible in OTEL traces for headless `run` mode sessions.
Plugin-side SQLite (`tool_calls` table) is unaffected — it records
independently of OTEL.

**Decision on plugin-owned fallback spans:** creating plugin-owned
spans when opencode does not provide one would produce orphan traces
under a separate service name (`opencode-aidevops`), disconnected
from the Session/Config trace tree. The cost of implementation is low
but the value is marginal — orphan spans without parent context are
hard to correlate in Jaeger/Tempo and do not meaningfully improve the
audit trail over what plugin SQLite already provides. **Status quo
accepted**: rely on plugin SQLite for per-tool observability in `run`
mode. Re-evaluate if opencode fixes the span gap upstream or if a
future version exposes a tracer handle to plugins.

**Upstream status:** the active opencode upstream is `anomalyco/opencode`
(not archived, default branch `dev`, Bun-compiled TypeScript, public
issue tracker active, verified 2026-04-18 via `gh api`). A separate,
legacy Go codebase exists at `opencode-ai/opencode` (archived, last
push 2025-09-18) — that is NOT the same project as the v1.4.x
Bun-compiled TypeScript binary users actually run. The span gap may
be resolved in a future `anomalyco/opencode` release if a contributor lands
an explicit span-export in the tool execution path or the AI SDK
switches to a span-preserving execution model. File OTEL-related
issues at `https://github.com/anomalyco/opencode/issues`; monitor release
notes there for changes.

## Verifying the OTEL integration

After pointing opencode at a collector and restarting:

1. Run any tool call in opencode (e.g. `ls`).
2. Check the collector received spans (look for `Config.*`,
   `Session.*`, `ToolRegistry.*` — these confirm the bridge works).
3. Expand a span's attributes — verify opencode-native keys
   (`session.id`, `message.id`) are present.
4. Check for `aidevops.*` attributes. **In TUI/server mode**, these
   should appear on `Tool.execute` spans. **In `run` mode**, they
   will be absent due to the known limitation above — verify via
   plugin SQLite instead (`session-introspect-helper.sh recent 10`).

If aidevops attributes are missing in a mode where they should work:

- Verify the plugin loaded: `AIDEVOPS_PLUGIN_DEBUG=1 opencode run ...`
  should emit `[aidevops]` startup lines.
- Verify `@opentelemetry/api` is resolvable from the plugin's load path
  (opencode bundles it as a transitive dependency).
- The enrichment path fails silent by design — a plugin error never
  breaks tool execution. Check opencode's stderr for SDK warnings.

## Relationship to other observability tooling

- `observability-helper.sh cache-health` — prompt cache hit rate per model
- `observability-helper.sh rate-limits` — provider quota telemetry
- `pulse-current-state-helper.sh --window 15m [--json]` — live pulse throughput
  snapshot. It aggregates recent dispatch stages, worker outcomes, resource
  context, GraphQL-budget counters, and top recent examples so “is work
  happening now?” can be answered from current evidence.
- `worker-activity-helper.sh summary --since 1h [--json]` — historical worker
  outcome and progress-blocker summary. JSON output includes
  `metrics.result_counts`, `progress_blockers.active_blockers`,
  `metrics.timing_ms`, and `metrics.recent_examples` with load context from
  `headless-runtime-metrics.jsonl`.
- `~/.aidevops/logs/pulse-cycle-index.jsonl` (`PULSE_CYCLE_INDEX_FILE`) — historical per-cycle pulse throughput. Every admitted cycle appends exactly one record from its terminal path, including session-gate, dedup, preflight-failed, stop-flag and SIGTERM/`set -e` exits (canary, dry-run and lock-contention runs are not cycles; SIGKILL cannot be recorded). Retention archives the oldest rows as gzip before trimming to the newest 10,000 lines (`PULSE_CYCLE_INDEX_MAX_LINES`, minimum 100), only after exceeding that cap by 500 lines. Archive failures skip pruning and retry next cycle.
  Fields: `ts`; `outcome` (`progressed`/`idle`/`blocked`/`partial`); `blocker` (cycle-state blocker kind or `null`); `wall_s` (since `PULSE_START_EPOCH`, including cache prime and other pre-dispatch stages); `duration_s` (legacy, from the end of pre-dispatch stages, `0` if the cycle ended earlier); `dispatched` (registrations this cycle, including LLM-supervisor launches); `dispatch_budget_skips` (`pulse_dispatch_cycle_budget_skipped` events this cycle); `inflight`; `workers` (`active/max`); `merged`; `closed`; `killed`; `prefetch_errors`.
  `merged` and `closed` (like `prs_merged_this_cycle` in `pulse-health.json`) count only PRs the pulse merge pass (`merge_ready_prs_all_repos`) merged or closed as conflicting. Worker self-merges are excluded, so `merged: 0` on every cycle is not evidence of zero throughput (t19246: every cycle reported `merged: 0` while workers merged about 600 PRs a day in one repository). Measure forge throughput instead: `gh api -X GET search/issues -f q='repo:<owner/repo> is:pr is:merged merged:>=<YYYY-MM-DD> label:origin:worker' --jq .total_count`; use `label:origin:interactive` to compare.
  Zero-dispatch triage: `jq -c 'select(.dispatched == 0) | {ts, outcome, blocker, dispatch_budget_skips, wall_s}' ~/.aidevops/logs/pulse-cycle-index.jsonl | tail -n 20`.
- `headless-runtime-metrics.jsonl` and `resource-metrics.jsonl` have a 25 MiB hot-file cap each (`PULSE_METRICS_HOT_MAX_BYTES`). Pulse rotates them by rename, never truncation, into `~/.aidevops/logs/metrics-archive/` (`PULSE_METRICS_ARCHIVE_DIR`), shared with cycle-index archives. Compression failures preserve raw `.jsonl` segments; crash-left staged segments are retried next cycle. Recovery is at least once: interruption after archive publication but before hot swap/staged deletion can duplicate rows. The combined archive cap is 500 MiB (`PULSE_METRICS_COLD_MAX_BYTES`), pruning oldest timestamps first, so retention is not indefinite. Existing readers use only hot files; long-horizon analysis must explicitly read archives, e.g. `gzip -dc ~/.aidevops/logs/metrics-archive/headless-runtime-metrics-*.jsonl.gz | jq -c '{ts, result}'` (also include any raw `.jsonl` fallbacks).
- `claude-code-diagnose.sh agent-summary` — read-only check of whether the
  installed Claude Code CLI can spend tokens on background-agent progress
  summaries (`query_source=agent_summary`), which session transcripts do not
  show. Guidance: `tools/ai-assistants/claude-code.md` "Background agent
  summaries".
- `session-miner` routine — post-hoc mining of successful/failed sessions
  into the shared memory (SQLite FTS5). Different layer: session-miner
  extracts *lessons* across sessions; OTEL captures per-call *traces*
  within a session; session-introspect gives the *running* session a
  read-through to its own plugin SQLite data.
