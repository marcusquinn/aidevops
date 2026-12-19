// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

/**
 * LLM Observability Module (t1308)
 *
 * Captures LLM request metadata from OpenCode plugin hooks and writes
 * to a SQLite database for cost tracking, performance analysis, and
 * debugging. Each session appends incrementally — no full reparse needed.
 *
 * Data sources:
 *   - `event` hook: message.updated (assistant messages with cost/tokens)
 *   - `tool.execute.after` hook: tool call counts per session
 *
 * Schema is forward-compatible with t1307 (observability-helper.sh CLI).
 *
 * @module observability
 */

import { mkdirSync, existsSync } from "fs";
import { join, dirname } from "path";
import { homedir } from "os";
import {
  acquireSqlite, canonicalizeSqliteDbPath, setDbPath, sqliteAvailable, sqliteExec, sqliteExecSync,
  sqlEscape, retryFailedRequest, writeRequest,
} from "./observability-sqlite.mjs";
import {
  createSchema as _createSchema,
  isSchemaInitialized as _isSchemaInitialized,
  withInitLock as _withInitLock,
} from "./observability-init.mjs";
import {
  calculateCost,
  getPricing,
  getPricingProvenance,
  PRICING_VERSION,
} from "./observability-pricing.mjs";
import { appendMetricsRecord, buildMetricsRecord } from "./observability-metrics-jsonl.mjs";
import { scheduleCostBackfill } from "./observability-cost-backfill.mjs";
import {
  appendRuntimeEvent,
  initialiseRuntimeEventStore,
} from "../../scripts/runtime-events.mjs";
import { createObjectiveEvidenceAdapter } from "./objective-evidence.mjs";
import {
  enrichActiveSpan,
  runtimeEventOtelAttributes,
} from "./otel-enrichment.mjs";
import {
  PartStreamSummaryTracker,
} from "./observability-retention.mjs";
import {
  buildToolCallInsertSql,
  classifyToolOutcome,
  toolCallSucceeded,
} from "./observability-tool-calls.mjs";
import {
  consumeRoutingDecision,
  getRoutingFeedback,
  recordRoutingDecision as queueRoutingDecision,
  rememberRoutingFeedback,
} from "./observability-routing.mjs";
import { normalizeProviderError } from "./provider-error-diagnostics.mjs";
import {
  attachRuntimeObservations, claimRuntimeEventId, errorTypeFrom,
  retryObservation, safeErrorMessage, splitRouteModel,
} from "./v2-provider-error.mjs";
import { requestProvenance, runtimeProvenance } from "./observability-provenance.mjs";

const HOME = homedir();
const DEFAULT_OBS_DIR = join(HOME, ".aidevops", ".agent-workspace", "observability");
// AIDEVOPS_OBS_DB_OVERRIDE lets tests redirect to a temp DB without touching
// the prod observability DB. Module-load semantics — set the env var BEFORE
// importing this module. See tests/test-observability-concurrent-init.sh (t2900).
const DB_PATH = canonicalizeSqliteDbPath(
  process.env.AIDEVOPS_OBS_DB_OVERRIDE || join(DEFAULT_OBS_DIR, "llm-requests.db"),
);
const OBS_DIR = dirname(DB_PATH);
const COST_BACKFILL_MARKER = `${DB_PATH}.cost-backfill-v2.done`;

export { getPricing };
export { getRoutingFeedback };
export { buildToolCallInsertSql, classifyToolOutcome, toolCallSucceeded };

/**
 * Initialise the observability database with WAL mode and schema.
 * Idempotent — safe to call on every plugin load.
 * @returns {boolean} true if initialisation succeeded
 */
function initDatabase() {
  try {
    mkdirSync(OBS_DIR, { recursive: true });
  } catch {
    console.error("[aidevops] Failed to create observability directory");
    return false;
  }

  // Check sqlite3 is available
  if (!sqliteAvailable()) {
    console.error("[aidevops] sqlite3 not found — observability disabled");
    return false;
  }

  // Set the DB path for the SQLite process manager
  setDbPath(DB_PATH);

  // FAST PATH (t2900): the schema includes `PRAGMA journal_mode=WAL` and
  // `CREATE TABLE/INDEX IF NOT EXISTS`. Even though the CREATEs are
  // idempotent, all of them require the writer lock. With 24 concurrent
  // workers (see `MAX_WORKERS` in pulse-wrapper.sh), the writer queue grew
  // beyond the 5s `.timeout` and produced `database is locked (5)` on
  // 100% of worker startups. Read-only check first — no lock contention,
  // skips the slow path entirely once the DB is ready.
  if (existsSync(DB_PATH) && _isSchemaInitialized(DB_PATH)) {
    return _runDataMigrations({ toolCallColumnsReady: true, routingColumnsReady: true, provenanceColumnsReady: true });
  }

  // SLOW PATH (t2900): serialise schema creation across concurrent workers
  // via mkdir-based advisory lock. mkdir is POSIX-atomic on every fs we
  // care about, so we don't need flock (which has FD-inheritance footguns).
  // Pattern follows oauth-pool-storage::withPoolLock.
  return _withInitLock(DB_PATH, () => {
    // DOUBLE-CHECKED LOCKING: another worker may have completed init while
    // we waited. If schema is now ready, skip the writer-lock-heavy path.
    if (existsSync(DB_PATH) && _isSchemaInitialized(DB_PATH)) {
      return _runDataMigrations({ toolCallColumnsReady: true, routingColumnsReady: true, provenanceColumnsReady: true });
    }
    if (!_createSchema()) return false;
    return _runDataMigrations();
  });
}

/**
 * Idempotent data migrations that run on every plugin init.
 *
 * Schema migrations stay synchronous because later writes depend on them.
 * Historical data backfills are scheduled after startup so large observability
 * databases do not block the OpenCode TUI on table scans or writer locks.
 *
 * @param {{ toolCallColumnsReady?: boolean, routingColumnsReady?: boolean, provenanceColumnsReady?: boolean }} [options]
 * @returns {boolean} true on success (best-effort — never returns false)
 */
function _runDataMigrations(options = {}) {
  if (!options.toolCallColumnsReady) {
    migrateColumns("tool_calls", [
      ["intent", "TEXT"],
      ["outcome_category", "TEXT"],
    ]);
  }

  if (!options.routingColumnsReady) {
    migrateColumns("llm_requests", [
      ["parent_session_id", "TEXT"],
      ["routing_tier", "TEXT"],
      ["routing_candidate_index", "INTEGER"],
      ["routing_attempt", "INTEGER"],
      ["routing_reason", "TEXT"],
      ["routing_escalated", "INTEGER DEFAULT 0"],
      ["routing_population", "TEXT"],
      ["aidevops_version", "TEXT"],
      ["pricing_version", "TEXT"],
    ]);
  }
  migrateColumns("llm_requests", [["ab_experiment", "TEXT"], ["ab_arm", "TEXT"]]);
  if (!options.provenanceColumnsReady) {
    migrateColumns("llm_requests", [
      ["requested_effort", "TEXT"], ["resolved_effort", "TEXT"], ["observed_effort", "TEXT"],
      ["effort_source", "TEXT"], ["provider_confirmed_effort", "TEXT"], ["requested_model", "TEXT"],
      ["observed_model", "TEXT"], ["runtime_name", "TEXT"], ["runtime_version", "TEXT"],
      ["adapter_version", "TEXT"], ["policy_fingerprint", "TEXT"], ["billing_mode", "TEXT"],
      ["cost_source", "TEXT"], ["pricing_quality", "TEXT"],
    ]);
  }
  // These indexes must be created after the migration above. On an existing
  // pre-routing database, createSchema() sees the old llm_requests table and
  // cannot reference columns that ALTER TABLE has not added yet.
  sqliteExecSync("CREATE INDEX IF NOT EXISTS idx_llm_requests_parent_session ON llm_requests(parent_session_id);", 5000);
  sqliteExecSync("CREATE INDEX IF NOT EXISTS idx_llm_requests_routing_tier ON llm_requests(routing_tier);", 5000);
  sqliteExecSync("CREATE INDEX IF NOT EXISTS idx_llm_requests_routing_population ON llm_requests(routing_population);", 5000);
  sqliteExecSync("CREATE INDEX IF NOT EXISTS idx_llm_requests_aidevops_version ON llm_requests(aidevops_version);", 5000);

  // runtime-events.mjs is the sole runtime-event schema/migration authority.
  if (!initialiseRuntimeEventStore(DB_PATH)) return false;

  // Migration: backfill zero-cost rows and version known stale estimates.
  // Non-critical historical cleanup; never block the TUI startup path on it.
  scheduleCostBackfill(COST_BACKFILL_MARKER);

  return true;
}

function migrateColumns(table, columns) {
  for (const [column, definition] of columns) {
    const exists = sqliteExecSync(
      `SELECT COUNT(*) FROM pragma_table_info(${sqlEscape(table)}) WHERE name=${sqlEscape(column)};`,
      5000,
    );
    if (exists === "0") {
      sqliteExecSync(`ALTER TABLE ${table} ADD COLUMN ${column} ${definition};`, 5000);
    }
  }
}

// ---------------------------------------------------------------------------
// In-memory session state (avoids DB round-trips for counting)
// ---------------------------------------------------------------------------

/**
 * Per-session tool call counter.
 * Maps sessionID → { total: number, byTool: Map<string, number> }
 * @type {Map<string, { total: number, byTool: Map<string, number> }>}
 */
const sessionToolCounts = new Map();

/**
 * Track which message IDs we've already recorded to avoid duplicates.
 * The event hook may fire multiple times for the same message as it updates.
 * We only record once — when time.completed is set.
 * @type {Set<string>}
 */
const recordedMessages = new Set();
const recordedRuntimeEvents = new Set();
const partStreamSummaries = new PartStreamSummaryTracker();

/**
 * Whether the database was successfully initialised.
 * @type {boolean}
 */
let dbReady = false;
let aidevopsVersion = "";
let runtime = {};
/** @type {Array<() => void>} */
const transportReleases = [];

// ---------------------------------------------------------------------------
// Public API
// ---------------------------------------------------------------------------

export { consumeV2Completion } from "./v2-events.mjs";

/**
 * Initialise the observability system.
 * Call once at plugin startup.
 * @param {{ aidevopsVersion?: string, runtimeVersion?: string, adapterId?: string }} [options]
 * @returns {boolean} Whether initialisation succeeded
 */
export function initObservability(options = {}) {
  runtime = runtimeProvenance(options);
  aidevopsVersion = runtime.aidevopsVersion;
  dbReady = initDatabase();
  if (dbReady) {
    console.error("[aidevops] Observability: SQLite DB ready at " + DB_PATH);
    // GH#35702: each successful init holds one shared transport ownership,
    // paired with disposeObservability(). The transport registry reaps the
    // sqlite3 child on process exit with a single listener.
    transportReleases.push(acquireSqlite());
  }
  return dbReady;
}

/**
 * Release the transport ownership taken by the matching initObservability().
 * The last release reaps the sqlite3 child after queued writes drain; other
 * owners (another V2 location, duplicate module instances) keep it alive.
 */
export function disposeObservability() {
  transportReleases.pop()?.();
}

/**
 * Handle an OpenCode event for LLM observability.
 * Filters for assistant message completions and records metadata.
 *
 * @param {{ event: import("@opencode-ai/sdk").Event }} input
 * @param {{ resolveSessionModel?: (sessionId: string) => string, observedRouting?: object }} [context]
 */
export function handleEvent(input, context = {}) {
  if (!dbReady) return;

  const event = input.event;
  if (!event || !event.type) return;

  if (event.type === "message.updated") {
    handleMessageUpdated(event, context);
    return;
  }

  // Text/reasoning part streams can emit hundreds of redundant updates for a
  // single response. Keep terminal/error parts, but summarize ordinary deltas
  // into the eventual message.completed envelope.
  if (partStreamSummaries.observe(event)) return;

  recordOpenCodeRuntimeEvent(event, event.type, {}, context);
}

function projectRuntimeEvent(envelope) {
  if (!envelope) return;
  enrichActiveSpan(runtimeEventOtelAttributes(envelope)).catch(() => {});
}

function firstTruthy(values, fallback = null) {
  return values.find(Boolean) || fallback;
}

const objectiveEvidence = createObjectiveEvidenceAdapter({
  isReady: () => dbReady,
  onEvent: projectRuntimeEvent,
});

export function objectiveContextForSession(sessionID) {
  return objectiveEvidence.contextForSession(sessionID);
}

function ensureObjective(sessionID, boundaryID) {
  return objectiveContextForSession(sessionID) ?? objectiveEvidence.begin(sessionID, boundaryID);
}

// A native V2 child launch can finish before the parent's first step ends.
// Bind it to the same context used by the eventual message attachments.
export function objectiveForLaunch(parentID, childID) {
  if (!dbReady) return;
  const context = ensureObjective(parentID, childID);
  objectiveEvidence.inherit(childID, parentID);
  return context;
}

function attachObjectiveMessage(msg) {
  objectiveEvidence.attach(msg.sessionID, msg.id, ensureObjective(msg.sessionID, msg.id));
}

export function recordRoutingDecision(sessionID, decision = {}) {
  const result = queueRoutingDecision(sessionID, decision);
  objectiveEvidence.inherit(sessionID, decision.parentSessionID);
  return result;
}

function recordOpenCodeRuntimeEvent(event, eventType = event.type, additionalPayload = {}, context = {}) {
  const properties = event.properties || {};
  const { eventId, duplicate } = claimRuntimeEventId(recordedRuntimeEvents, DB_PATH, properties);
  if (duplicate) return;
  const info = properties.info || {};
  const part = properties.part || {};
  const model = properties.model || {};
  const sessionId = firstTruthy([
    info.sessionID, part.sessionID, part.sessionId, properties.sessionID, properties.sessionId,
  ]);
  const subjectId = firstTruthy([
    info.id, part.id, part.messageID, part.messageId, properties.id, sessionId,
  ], "runtime:opencode");
  const error = info.error || properties.error || part.error || part.state?.error;
  const providerError = normalizeProviderError(error);
  const errorType = firstTruthy([
    errorTypeFrom(info.error), errorTypeFrom(properties.error),
    errorTypeFrom(part.error), errorTypeFrom(part.state?.error),
  ]);
  const retryObs = retryObservation(properties, providerError, errorType);
  const { routeProvider, routeModel } = splitRouteModel(context.resolveSessionModel?.(sessionId));
  const payload = {
    error_type: errorType,
    finish_reason: firstTruthy([info.finish, properties.finish, part.finish, part.state?.status]),
    model_id: firstTruthy([info.modelID, model.id, model.modelID, routeModel]),
    provider_id: firstTruthy([info.providerID, model.providerID, routeProvider]),
    role: info.role || null,
    source: "opencode",
    ...additionalPayload,
  };
  attachRuntimeObservations(payload, additionalPayload, providerError, retryObs);
  const envelope = appendRuntimeEvent({
    ...(eventId && { eventId }),
    eventType,
    subjectId,
    sessionId,
    correlationId: properties.correlationID || sessionId || undefined,
    causationId: properties.causationID,
    rootEventId: properties.rootEventID,
    parentEventId: properties.parentEventID,
    payload,
  }, { ignoreConflict: Boolean(eventId) });
  projectRuntimeEvent(envelope);
}

function completionDiagnostics(cachePrefix) {
  const mode = process.env.AIDEVOPS_WORKER_RECOVERY_EFFECTIVE;
  return {
    ...(cachePrefix && { observation: { cache_prefix: cachePrefix } }),
    ...(["inline", "staged", "fallback"].includes(mode) && { worker_recovery_mode: mode }),
  };
}

/**
 * Process a message.updated event.
 * Records LLM request data when an assistant message completes.
 *
 * @param {{ type: string, properties: { info: object } }} event
 */
function handleMessageUpdated(event, context = {}) {
  const msg = event.properties?.info;
  if (msg?.role === "user" && msg.sessionID && msg.id) {
    objectiveEvidence.begin(msg.sessionID, msg.id);
    return;
  }
  const isCompletedAssistant = [msg, msg?.role === "assistant", msg?.time?.completed].every(Boolean);
  if (!isCompletedAssistant) return;

  // Only retry the failed ledger transaction, not the JSONL mirror, routing
  // feedback, runtime projection or objective attachment.
  const key = `${msg.sessionID}/${msg.id}`;
  if (recordedMessages.has(key)) return retryFailedRequest(key);
  recordedMessages.add(key);

  const routing = consumeRoutingDecision(msg, context.observedRouting);
  if (context.observedRouting) objectiveEvidence.inherit(msg.sessionID, routing.parentSessionID);
  if (!context.skipRuntimeEvent) {
    recordOpenCodeRuntimeEvent(event, "message.completed", {
      ...partStreamSummaries.consume(msg),
      ...completionDiagnostics(context.cachePrefix),
      routing_tier: routing.tier || null,
      routing_candidate_index: routing.candidateIndex,
      routing_attempt: routing.attempt,
      routing_reason: routing.reason || null,
      routing_escalated: routing.escalated === 1,
      routing_population: routing.population,
      ab_experiment: routing.ab_experiment || null,
      ab_arm: routing.ab_arm || null,
      aidevops_version: aidevopsVersion || null,
      pricing_version: PRICING_VERSION,
    }, context);
  }

  // Prevent unbounded memory growth — prune old entries periodically
  if (recordedMessages.size > 10000) {
    Array.from(recordedMessages).slice(0, 5000).forEach((id) => recordedMessages.delete(id));
  }

  const toolCallCount = sessionToolCounts.get(msg.sessionID)?.total ?? 0;
  const projectPath = msg.path?.root || msg.path?.cwd || null;
  const cost = calculateCost(msg.tokens, msg.modelID);
  const errorType = errorTypeFrom(msg.error);
  rememberRoutingFeedback(msg, routing, cost, errorType, aidevopsVersion, PRICING_VERSION);

  // A deferred write must retain its observation time, not its retry time.
  const receipt = { cost, toolCallCount, projectPath, errorType, observedAt: new Date().toISOString() };
  const sql = requestInsertSql(msg, routing, receipt);
  const summary = sessionSummarySql(msg, receipt);
  writeRequest(key, `.bail on\nBEGIN IMMEDIATE;\n${sql}${summary}COMMIT;\n.bail off`);
  // GH#41457: JSONL mirror consumed by token-use, dashboard, dataset and profile helpers.
  const inCost = calculateCost({ input: msg.tokens?.input, cache: msg.tokens?.cache }, msg.modelID);
  appendMetricsRecord(
    OBS_DIR,
    buildMetricsRecord(msg, { total: cost, input: inCost, output: Math.max(0, Math.round((cost - inCost) * 1e8) / 1e8) }, projectPath),
  );
  attachObjectiveMessage(msg);
}

function tokenCount(value) {
  return Number.isFinite(value) ? value : 0;
}

// The indexed session lookup and insert are a single SQLite write, even
// across independent plugin processes. Never rewrite historical observations.
function requestInsertSql(msg, routing, { cost, toolCallCount, projectPath, errorType, observedAt }) {
  const durationMs = msg.time.created ? Math.round(msg.time.completed - msg.time.created) : "NULL";
  const provenance = requestProvenance(msg, routing, getPricingProvenance(msg.modelID), runtime);
  return `INSERT INTO llm_requests (
    timestamp, session_id, message_id, provider_id, model_id, agent,
    tokens_input, tokens_output, tokens_reasoning,
    tokens_cache_read, tokens_cache_write, tokens_total,
    cost, duration_ms, finish_reason, error_type, error_message,
    tool_call_count, project_path, variant, parent_session_id,
    routing_tier, routing_candidate_index, routing_attempt, routing_reason,
    routing_escalated, routing_population, aidevops_version, pricing_version, ab_experiment, ab_arm,
    requested_effort, resolved_effort, observed_effort, effort_source, provider_confirmed_effort,
    requested_model, observed_model, runtime_name, runtime_version, adapter_version,
    policy_fingerprint, billing_mode, cost_source, pricing_quality
  ) SELECT
    ${sqlEscape(observedAt)},
    ${sqlEscape(msg.sessionID)},
    ${sqlEscape(msg.id)},
    ${sqlEscape(msg.providerID)},
    ${sqlEscape(msg.modelID)},
    ${sqlEscape(msg.agent)},
    ${tokenCount(msg.tokens?.input)},
    ${tokenCount(msg.tokens?.output)},
    ${tokenCount(msg.tokens?.reasoning)},
    ${tokenCount(msg.tokens?.cache?.read)},
    ${tokenCount(msg.tokens?.cache?.write)},
    ${tokenCount(msg.tokens?.total)},
    ${cost},
    ${durationMs},
    ${sqlEscape(msg.finish || null)},
    ${sqlEscape(errorType)},
    ${sqlEscape(safeErrorMessage(msg.error))},
    ${toolCallCount},
    ${sqlEscape(projectPath)},
    ${sqlEscape(firstTruthy([msg.variant, routing.variant]))},
    ${sqlEscape(routing.parentSessionID || null)},
    ${sqlEscape(routing.tier || null)},
    ${Number.isInteger(routing.candidateIndex) ? routing.candidateIndex : -1},
    ${Number.isInteger(routing.attempt) ? routing.attempt : 1},
    ${sqlEscape(routing.reason || null)},
    ${routing.escalated === 1 ? 1 : 0},
    ${sqlEscape(routing.population)},
    ${sqlEscape(aidevopsVersion || null)},
    ${sqlEscape(PRICING_VERSION)},
    ${sqlEscape(routing.ab_experiment || null)},
    ${sqlEscape(routing.ab_arm || null)},
    ${sqlEscape(provenance.requested_effort)}, ${sqlEscape(provenance.resolved_effort)},
    ${sqlEscape(provenance.observed_effort)}, ${sqlEscape(provenance.effort_source)},
    ${sqlEscape(provenance.provider_confirmed_effort)}, ${sqlEscape(provenance.requested_model)},
    ${sqlEscape(provenance.observed_model)}, ${sqlEscape(provenance.runtime_name)},
    ${sqlEscape(provenance.runtime_version)}, ${sqlEscape(provenance.adapter_version)},
    ${sqlEscape(provenance.policy_fingerprint)}, ${sqlEscape(provenance.billing_mode)},
    ${sqlEscape(provenance.cost_source)}, ${sqlEscape(provenance.pricing_quality)}
  WHERE NOT EXISTS (
    SELECT 1 FROM llm_requests WHERE session_id = ${sqlEscape(msg.sessionID)}
      AND message_id = ${sqlEscape(msg.id)}
  );`;
}

/**
 * Update the session_summaries table with aggregated data.
 * Count only a new request in the immediately preceding INSERT. Redelivery
 * can arrive out of order: extend both time bounds and never lower the
 * cumulative tool count. Request quantities remain additive.
 */
function sessionSummarySql(msg, { cost, toolCallCount, projectPath, observedAt }) {
  const hasError = msg.error ? 1 : 0;

  return `
INSERT INTO session_summaries (
  session_id, first_seen, last_seen, request_count,
  total_tokens_input, total_tokens_output, total_cost,
  total_tool_calls, total_errors, project_path, models_used
) SELECT
  ${sqlEscape(msg.sessionID)},
  ${sqlEscape(observedAt)},
  ${sqlEscape(observedAt)},
  1,
  ${tokenCount(msg.tokens?.input)},
  ${tokenCount(msg.tokens?.output)},
  ${cost},
  ${toolCallCount},
  ${hasError},
  ${sqlEscape(projectPath)},
  ${sqlEscape(msg.modelID || "")}
WHERE changes() = 1
ON CONFLICT(session_id) DO UPDATE SET
  first_seen = min(first_seen, excluded.first_seen),
  last_seen = max(last_seen, excluded.last_seen),
  request_count = request_count + 1,
  total_tokens_input = total_tokens_input + excluded.total_tokens_input,
  total_tokens_output = total_tokens_output + excluded.total_tokens_output,
  total_cost = total_cost + excluded.total_cost,
  total_tool_calls = max(coalesce(total_tool_calls, 0), excluded.total_tool_calls),
  total_errors = total_errors + excluded.total_errors,
  models_used = CASE
    WHEN instr(',' || models_used || ',', ',' || excluded.models_used || ',') = 0
    THEN models_used || ',' || excluded.models_used
    ELSE models_used
  END;
`;
}

/**
 * Record a tool call from the tool.execute.after hook.
 * Increments the in-memory counter and writes to the tool_calls table.
 *
 * @param {object} input - { tool, sessionID, callID, args }
 * @param {object} output - { title, output, metadata }
 * @param {string | undefined} intent - LLM-provided intent string (from agent__intent field)
 * @param {number | null | undefined} [durationMs] - Elapsed milliseconds from tool.execute.before (t2184)
 * @param {"explicit" | "fallback" | undefined} [intentSource] - Intent provenance
 */
export function recordToolCall(input, output, intent, durationMs, intentSource) {
  if (!dbReady) return;

  const { tool: toolName, sessionID, callID = "" } = input;
  if (!sessionID || !toolName) return;

  // Update in-memory counter
  if (!sessionToolCounts.has(sessionID)) {
    sessionToolCounts.set(sessionID, { total: 0, byTool: new Map() });
  }
  const state = sessionToolCounts.get(sessionID);
  state.total++;
  state.byTool.set(toolName, (state.byTool.get(toolName) || 0) + 1);

  // Prune old sessions to prevent unbounded memory growth
  if (sessionToolCounts.size > 1000) {
    Array.from(sessionToolCounts.keys()).slice(0, 500).forEach((key) => sessionToolCounts.delete(key));
  }

  const outcomeCategory = classifyToolOutcome(output);
  const isSuccess = outcomeCategory === "success" ? 1 : 0;

  const sql = buildToolCallInsertSql({
    sessionID,
    callID,
    toolName,
    intent,
    isSuccess,
    durationMs,
    metadata: output?.metadata,
    intentSource,
    outcomeCategory,
  });

  sqliteExec(sql);

  const runtimeEnvelope = appendRuntimeEvent({
    eventType: "tool.completed",
    subjectId: callID || `${sessionID}:${toolName}`,
    sessionId: sessionID,
    correlationId: sessionID,
    payload: {
      call_id: callID || null,
      duration_ms: durationMs ?? null,
      success: isSuccess === 1,
      tool_name: toolName,
      outcome_category: outcomeCategory,
      ...(input.workerRecoveryRead && isSuccess && { worker_recovery_read: true }),
    },
  });
  projectRuntimeEvent(runtimeEnvelope);
}

/** Persist a bounded cancellation receipt without making termination depend on telemetry. */
export function recordSubagentCancellationReceipt(receipt, context = {}) {
  const envelope = appendRuntimeEvent({
    eventType: "subagent.cancellation.receipt",
    subjectId: context.childSessionID || receipt?.child || "unknown-child",
    sessionId: context.parentSessionID || null,
    correlationId: context.parentSessionID || context.childSessionID || "subagent-cancellation",
    payload: {
      classification: "subagent_cancellation",
      observation: JSON.stringify({
        complete: Boolean(receipt?.complete),
        ledger: receipt?.ledger || [],
        reaped: Boolean(receipt?.reaped),
        termination: receipt?.termination || "unconfirmed",
        truncated: Boolean(receipt?.truncated),
      }),
      reason: (receipt?.incomplete_reasons || []).join(",") || "confirmed",
      status: receipt?.termination || "unconfirmed",
      success: Boolean(receipt?.complete),
    },
  });
  if (envelope) projectRuntimeEvent(envelope);
  return envelope;
}

/** Persist host-observable subagent dispatch/outcome evidence without inferring semantic success. */
export function recordSubagentOutcome(evidence = {}) {
  if (!dbReady) return null;
  const isDispatch = evidence.stage === "dispatch_requested";
  const stageDefaults = [{
    classification: "subagent_host_outcome",
    eventType: "subagent.host.outcome",
    outcomeCategory: "host_unknown",
    reason: "unknown",
    status: "unknown",
    success: Boolean(evidence.success),
  }, {
    classification: "subagent_dispatch",
    eventType: "subagent.dispatch.requested",
    outcomeCategory: "dispatch_requested",
    reason: "task_tool_invoked",
    status: "requested",
    success: null,
  }][Number(isDispatch)];
  objectiveEvidence.inherit(evidence.childSessionID, evidence.parentSessionID);
  const envelope = appendRuntimeEvent({
    eventType: stageDefaults.eventType,
    subjectId: firstTruthy([evidence.childSessionID, evidence.callID], "unknown-child"),
    sessionId: firstTruthy([evidence.parentSessionID]),
    correlationId: firstTruthy([evidence.parentSessionID, evidence.callID], "subagent"),
    causationId: evidence.callID || undefined,
    payload: {
      call_id: firstTruthy([evidence.callID]),
      classification: stageDefaults.classification,
      observation: JSON.stringify({
        child_session_observed: Boolean(evidence.childSessionObserved),
        identity_reason: firstTruthy([evidence.identityReason], "pending"),
        semantic_acceptance: "unknown",
        terminal_evidence: firstTruthy([evidence.terminalEvidence], "unknown"),
        verification: "unknown",
        rework: "unknown",
      }),
      outcome_category: firstTruthy([evidence.outcomeCategory], stageDefaults.outcomeCategory),
      reason: firstTruthy([evidence.identityReason], stageDefaults.reason),
      source: "opencode",
      status: firstTruthy([evidence.status], stageDefaults.status),
      success: stageDefaults.success,
    },
  });
  if (envelope) projectRuntimeEvent(envelope);
  return envelope;
}

/** Persist an explicit parent decision and optional objective outcome receipt. */
export function recordObjectiveDecision(evidence = {}) {
  return objectiveEvidence.recordDecision(evidence);
}

/** Persist an explicit parent acceptance or repair assertion, never host completion. */
export function recordSubagentAcceptance(evidence = {}) {
  return objectiveEvidence.recordAcceptance(evidence);
}

/**
 * Get the database path for external tools (e.g., observability-helper.sh).
 * @returns {string}
 */
export function getDbPath() {
  return DB_PATH;
}

/**
 * Get the observability directory path.
 * @returns {string}
 */
export function getObsDir() {
  return OBS_DIR;
}
