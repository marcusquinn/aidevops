// ---------------------------------------------------------------------------
// aidevops OpenCode Plugin — Entry Point (t1914 decomposition)
//
// This file is a thin orchestrator that wires together extracted modules:
//   - config-hook.mjs    — agent/MCP/provider registration
//   - quality-hooks.mjs  — pre/post tool execution quality gates
//   - shell-env.mjs      — shell environment variable injection
//   - compaction.mjs     — context preservation across resets
//   - intent-tracing.mjs — LLM intent extraction and storage
//   - mcp-registry.mjs   — MCP server catalog and registration
//   - version-tracking.mjs — opencode version drift detection
//
// Existing modules (unchanged):
//   - tools.mjs           — custom tool definitions
//   - observability.mjs   — LLM observability (SQLite)
//   - agent-loader.mjs    — subagent index loading
//   - validators.mjs      — shell script validators
//   - quality-pipeline.mjs — markdown quality checks
//   - ttsr.mjs            — soft TTSR rule enforcement
//   - oauth-pool.mjs      — OAuth multi-account pool
//   - provider-auth.mjs   — provider auth hook
//   - cursor-proxy.mjs    — Cursor gRPC proxy
//   - google-proxy.mjs    — Google auth-translating proxy
// ---------------------------------------------------------------------------

import { existsSync, readFileSync, realpathSync } from "fs";
import { dirname, join, resolve } from "path";
import { homedir } from "os";
import { fileURLToPath } from "url";
import { execSync } from "child_process";

// Extracted modules
import { createConfigHook, getAstraContextHealth, getGpt6ContextHealth } from "./config-hook.mjs";
import { createContextBudget } from "./context-budget.mjs";
import { adaptToolDefinition } from "./tool-definition.mjs";
import { createMcpSessionRuntime, getOnDemandMcpAgents } from "./mcp-registry.mjs";
import { getUserOnDemandMcps } from "./user-mcp-on-demand.mjs";
import { enforceManagedMcpArtifactPath } from "./mcp-activation-tool.mjs";
import { cleanupManagedWorkspacesBestEffort } from "./mcp-workspace-recovery.mjs";
import { normalizeMcpArtifactPaths } from "./mcp-artifact-paths.mjs";
import { createQualityHooks } from "./quality-hooks.mjs";
import { scrubBackgroundResults } from "./background-result-scrub.mjs";
import { releasePreEditSessionOwnership } from "./pre-edit-check-process.mjs";
import { createPlaywriterSelectionGuard } from "./playwriter-selection-guard.mjs";
import { createInstructionReminderCompactor } from "./instruction-reminders.mjs";
import { createSourceAccessRuntime } from "./source-access-runtime.mjs";
import {
  createSessionModelStore,
  createShellEnvHook,
  sessionModelIdentity,
} from "./shell-env.mjs";
import { compactingHook } from "./compaction.mjs";
import { createCompactionAutoContinueGuard } from "./compaction-lifecycle.mjs";
import { createCompactionLoopGuard } from "./compaction-loop-guard.mjs";
import { createCompactionInputReplay } from "./compaction-pinned-input.mjs";
import { applyCompactionEffort } from "./compaction-effort.mjs";
import { createCompactionResidencyWarning } from "./compaction-routing.mjs";
import { INTENT_FIELD } from "./intent-tracing.mjs";
import { createGreetingHandler } from "./greeting.mjs";
import { applyImageSizeGuard } from "./quality-hooks-image.mjs";
import { createSessionTitleFallbackHandler } from "./session-title-fallback.mjs";
import { createSessionTitleStatusHandler } from "./session-title-status.mjs";
import { createSessionTitleSuffixHandler } from "./session-title-suffix.mjs";
import { installPluginConsoleRouter } from "./plugin-console.mjs";
import {
  createSubagentEffortHooks,
  loadTierReasoningPolicies,
  resolveTierReasoning,
} from "./subagent-effort.mjs";
import { loadModelRouting } from "./model-routing.mjs";
import { createSessionContinuationGuard } from "./session-continuation-guard.mjs";
import { createSessionRecoveryMarkerHandler } from "./session-recovery-marker.mjs";
import { createSessionStallRecovery } from "./session-stall-recovery.mjs";
import { createSessionTurnDiagnostics } from "./session-turn-diagnostics.mjs";
import { createOutputLimitNotice } from "./session-turn-state.mjs";
import { createReasoningLengthContinue } from "./reasoning-length-continue.mjs";
import { createReasoningOutputBudget } from "./reasoning-output-budget.mjs";
import { stampCommandPrompt } from "./tui-prompts.mjs";
import { installDbActivityHeartbeat } from "./db-activity-heartbeat.mjs";
import { createSessionBusHooks, remoteBusContext } from "./session-bus-plugin.mjs";
import { createPermissionBroker } from "./permission-broker.mjs";
import { createSubagentCancellationReceipt } from "./subagent-cancellation-receipt.mjs";
import { createNativeDesktopFocusGuard } from "./native-desktop-focus-guard.mjs";
import {
  BoundedInteractiveOperationManager,
} from "./bounded-interactive-operation.mjs";
import { createOutputSandboxReader, createOutputSandboxRecorder } from "./bounded-operation-output.mjs";
import { createRoutingFeedbackHandler } from "./routing-feedback-handler.mjs";
import { createSessionBoundaryAdvisory } from "./session-boundary-advisory.mjs";
import { createVersionDriftNotice } from "./deployed-version.mjs";
import { createProviderErrorHandler } from "./provider-error-diagnostics.mjs";
import { createProviderOverloadRetry } from "./provider-overload-retry.mjs";
import { createObjectiveReceiptTool } from "./objective-receipt-tool.mjs";
import {
  appendConversationSystemContext,
  applyConversationRootVariant,
  CONVERSATION_ORIGIN,
  CONVERSATION_OVERLAY_ENV,
  loadTeamInterfaceConversation,
  isRestrictedConversation,
  isRemoteInteractiveConversation,
} from "./team-interface-context.mjs";
import { enforceConversationPathAccess } from "./team-interface-path-guard.mjs";
import { assertLocalOnlyEgress, formatLocalOnlyBinding, initLocalOnlyPolicy } from "./local-only-policy.mjs";

// Existing modules
import { createTools, tool } from "./tools.mjs";
import { moveToolsOnDemand } from "./on-demand-tools.mjs";
import { createSchemaGatedTools } from "./tool-schema.mjs";
import {
  initObservability,
  getRoutingFeedback,
  handleEvent,
  objectiveContextForSession,
  recordObjectiveDecision,
  recordRoutingDecision,
  recordSubagentCancellationReceipt,
  recordSubagentOutcome,
} from "./observability.mjs";
import { createTtsrHooks } from "./ttsr.mjs";
import { createRootSessionGreetingGate, openCodeV1SessionLookup } from "./root-session-greeting-gate.mjs";
import {
  createPoolAuthHook,
  createPoolTool,
  getAccounts,
  initPoolAuth,
  rotateOpenAIPoolToken,
  selectOpenAIRequestAccount,
} from "./oauth-pool.mjs";
import { DETECTED_OPENCODE_RUNTIME_VERSION } from "./oauth-pool-token-endpoint.mjs";
import { createProviderAuthHook, cacheKeepalive } from "./provider-auth.mjs";
import { installOpenAIProviderFetchRotation } from "./openai-provider-auth.mjs";
import { startCursorProxy, ensureCursorProxyServer } from "./cursor-proxy.mjs";
import { startGoogleProxy, ensureGoogleProxyServer } from "./google-proxy.mjs";
import { startClaudeProxy } from "./claude-proxy.mjs";
import { isAcpServer, isHeadless } from "./proxy-lifecycle.mjs";
import { pluginHealthProbeRequested, recordPluginHealthStage } from "./plugin-health.mjs";
import { retainPluginBundle } from "./runtime-bundle-lease.mjs";
import { annotateTurnTimesSafely } from "./turn-time-annotation.mjs";

// Preserve the runtime-native fetch before any plugin factory installs the
// OpenAI OAuth rotation wrapper. API-key image requests need an isolated route.
const IMAGE_FETCH = globalThis.fetch?.bind(globalThis);

// ---------------------------------------------------------------------------
// Directory constants
// ---------------------------------------------------------------------------

const HOME = homedir();
const PLUGIN_ENTRY_PATH = realpathSync(fileURLToPath(import.meta.url));
const MODULE_AGENTS_DIR = realpathSync(resolve(dirname(PLUGIN_ENTRY_PATH), "../.."));
const CONVERSATION_ENVIRONMENT = process.env.AIDEVOPS_SESSION_ORIGIN === CONVERSATION_ORIGIN
  || Boolean(process.env[CONVERSATION_OVERLAY_ENV]);
const ACTIVE_AGENTS_DIR = CONVERSATION_ENVIRONMENT
  ? MODULE_AGENTS_DIR
  : join(HOME, ".aidevops", "agents");
// Resolve the activation link exactly once at plugin load. Every hook and shell
// spawned by this OpenCode process remains pinned to this immutable bundle.
const AGENTS_DIR = CONVERSATION_ENVIRONMENT ? MODULE_AGENTS_DIR : (() => {
  try {
    return realpathSync(ACTIVE_AGENTS_DIR);
  } catch {
    return ACTIVE_AGENTS_DIR;
  }
})();
const SCRIPTS_DIR = join(AGENTS_DIR, "scripts");
const PLUGIN_DIR = join(AGENTS_DIR, "plugins", "opencode-aidevops");
const WORKSPACE_DIR = join(HOME, ".aidevops", ".agent-workspace");
const LOGS_DIR = join(HOME, ".aidevops", "logs");

recordPluginHealthStage("imported");

// Keep the immutable bundle backing this process until OpenCode exits. Setup
// also applies an age floor for sessions started before lease support existed.
// Conversation runtimes (Buzz remote-interactive) are long-lived too and pin
// the module's own bundle, so they need the lease most (GH#41521). A module
// directory outside the managed bundles root is ignored by the lease writer.
retainPluginBundle(AGENTS_DIR, { warn: () => {} });

// ---------------------------------------------------------------------------
// Utility helpers
// ---------------------------------------------------------------------------

/**
 * Run a shell command and return stdout, or empty string on failure.
 * @param {string} cmd
 * @param {number} [timeout=5000]
 * @returns {string}
 */
function run(cmd, timeout = 5000) {
  try {
    return execSync(cmd, {
      encoding: "utf-8",
      timeout,
      stdio: ["pipe", "pipe", "pipe"],
    }).trim();
  } catch {
    return "";
  }
}

/**
 * Run a shell command while preserving failures for user-facing tool calls.
 * @param {string} cmd
 * @param {number} [timeout=5000]
 * @returns {string}
 */
function runChecked(cmd, timeout = 5000) {
  return execSync(cmd, {
    encoding: "utf-8",
    timeout,
    stdio: ["pipe", "pipe", "pipe"],
  }).trim();
}

/**
 * Read a file if it exists, or return empty string.
 * @param {string} filepath
 * @returns {string}
 */
function readIfExists(filepath) {
  try {
    if (existsSync(filepath)) {
      return readFileSync(filepath, "utf-8").trim();
    }
  } catch {
    // ignore
  }
  return "";
}

function currentAidevopsVersion() {
  const values = [
    readIfExists(join(ACTIVE_AGENTS_DIR, "VERSION")),
    readIfExists(join(AGENTS_DIR, "VERSION")),
    readIfExists(join(AGENTS_DIR, "..", "VERSION")),
    process.env.AIDEVOPS_VERSION,
  ];
  const value = values.find(Boolean) || "";
  return value.split(/\r?\n/, 1)[0].trim();
}

// ---------------------------------------------------------------------------
// Plugin diagnostics are persisted without writing over OpenCode's TUI.
// AIDEVOPS_PLUGIN_DEBUG=1 additionally mirrors them to stderr.
// ---------------------------------------------------------------------------

installPluginConsoleRouter({
  logPath: join(LOGS_DIR, "opencode-plugin.log"),
  debug: process.env.AIDEVOPS_PLUGIN_DEBUG === "1",
});

function createConversationHooks({client, conversation, directory, localOnlyPolicy}) {
  const configHook = createConfigHook({
    agentsDir: AGENTS_DIR,
    workspaceDir: WORKSPACE_DIR,
    pluginDir: PLUGIN_DIR,
    repositoryDir: directory,
    conversation,
  });
  const tierReasoning = loadTierReasoningPolicies([
    join(AGENTS_DIR, "custom", "configs", "model-routing-table.json"),
    join(AGENTS_DIR, "configs", "model-routing-table.json"),
  ]);
  return {
    config: configHook,
    "tool.definition": adaptToolDefinition,
    "chat.message": async () => 0,
    "chat.params": async (input, output) => {
      assertLocalOnlyEgress(localOnlyPolicy, input, "chat", (line) => console.error(line));
      return applyConversationRootVariant(
        input,
        output,
        conversation,
        {client, resolveVariant: resolveTierReasoning, tierReasoning},
      );
    },
    "tool.execute.before": async (input, output) => enforceConversationPathAccess(
      input.tool,
      output.args || {},
      conversation,
    ),
    "experimental.chat.system.transform": async (_input, output) =>
      appendConversationSystemContext(output, conversation),
  };
}

const prepareOptionalProxy = (label, prepare) => {
  prepare()
    .catch((err) => {
      console.error(`[aidevops] ${label} proxy failed to register: ${err.message}`);
    });
};

function prepareLocalProviderProxies(client) {
  const cursorAccounts = getAccounts("cursor");
  if (cursorAccounts.length > 0) {
    prepareOptionalProxy("Cursor gRPC", async () => {
      const result = await startCursorProxy(client);
      if (result) {
        console.error(`[aidevops] Cursor gRPC proxy registered on port ${result.port} with ${result.models.length} models (listener lazy)`);
      }
    });
  }

  const googleAccounts = getAccounts("google");
  if (googleAccounts.length > 0) {
    if (!process.env.GOOGLE_GENERATIVE_AI_API_KEY) {
      process.env.GOOGLE_GENERATIVE_AI_API_KEY = "google-pool-proxy";
    }
    prepareOptionalProxy("Google", async () => {
      const result = await startGoogleProxy(client);
      if (result) {
        console.error(`[aidevops] Google proxy registered on port ${result.port} with ${result.models.length} models (listener lazy)`);
      }
    });
  }
}

// ---------------------------------------------------------------------------
// Main Plugin Export
// ---------------------------------------------------------------------------

function applyBoundedOperationPermission(config) {
  if (!config.permission || typeof config.permission !== "object") config.permission = {};
  if (config.permission["*"] !== "deny" && config.permission.aidevops_bounded_operation === undefined) {
    config.permission.aidevops_bounded_operation = "ask";
  }
}

/**
 * aidevops OpenCode Plugin
 *
 * Provides:
 * 1. Config hook — lightweight agent index + MCP server registration (t1040)
 * 2. Custom tools — aidevops CLI, memory, pre-edit check, OAuth pool
 * 3. Quality hooks — full pre-commit pipeline on Write/Edit operations
 * 4. Shell environment — aidevops paths and variables
 * 5. Soft TTSR — preventative rule enforcement (t1304)
 * 6. LLM observability — event-driven data collection to SQLite (t1308)
 * 7. Intent tracing — logs LLM-provided intent alongside tool calls (t1309)
 * 8. Compaction context — preserves operational state across context resets
 * 9. OAuth multi-account pool — Anthropic, OpenAI, Cursor, Google (t1543+)
 *
 * @type {import('@opencode-ai/plugin').Plugin}
 */
export async function AidevopsPlugin({ directory, client }) {
  const initializedAtMs = Date.now();
  // GH#34125 #aidevops:trust-boundary: bind local-only policy from the launch
  // environment before any hook can run; later env mutation cannot change it.
  const localOnlyPolicy = initLocalOnlyPolicy(process.env);
  // GH#38424: content-free binding state, so operators can confirm this process is bound.
  console.error(formatLocalOnlyBinding(localOnlyPolicy));
  const conversation = loadTeamInterfaceConversation(process.env, AGENTS_DIR, {
    pluginEntryPath: PLUGIN_ENTRY_PATH,
    repositoryDir: directory,
  });

  if (isRestrictedConversation(conversation)) {
    return createConversationHooks({client, conversation, directory, localOnlyPolicy});
  }

  const mcpRuntime = createMcpSessionRuntime(WORKSPACE_DIR, { repositoryDir: directory });

  if (pluginHealthProbeRequested()) {
    const modelRouting = loadModelRouting([
      process.env.AIDEVOPS_MODEL_ROUTING_TABLE,
      join(AGENTS_DIR, "custom", "configs", "model-routing-table.json"),
      join(AGENTS_DIR, "configs", "model-routing-table.json"),
    ]);
    const configHook = createConfigHook({
      agentsDir: AGENTS_DIR,
      workspaceDir: WORKSPACE_DIR,
      pluginDir: PLUGIN_DIR,
      repositoryDir: directory,
      conversation,
      mcpRuntime,
      modelRouting,
      agentRoutingState: { tiers: new Map(), pinned: new Set() },
    });
    const sessionTitleStatusHandler = createSessionTitleStatusHandler({ isHeadless });
    recordPluginHealthStage("factory_initialized", {
      config_hook: true,
      terminal_title_status: true,
    });
    return {
      config: async (config) => {
        const result = await configHook(config);
        recordPluginHealthStage("config_applied", {
          gpt56_limits: config.provider?.openai?.models?.["gpt-5.6-sol"]?.limit || null,
          astra_context: getAstraContextHealth(config),
          gpt6_context: getGpt6ContextHealth(config),
          terminal_title_status: true,
        });
        return result;
      },
      event: sessionTitleStatusHandler,
    };
  }

  // Initialise LLM observability
  initObservability({
    aidevopsVersion: currentAidevopsVersion(),
    runtimeVersion: DETECTED_OPENCODE_RUNTIME_VERSION,
    adapterId: "opencode-v1",
  });

  // Cursor gRPC proxy — prepare models/provider in the background so OpenCode
  // startup never waits on network-bound model discovery or OAuth refresh.
  // Listener bind remains LAZY (see systemTransformHook below) — deferred until
  // the first cursor/* request. See GH#21948 and GH#22157.
  // Google auth-translating proxy — same non-blocking preparation / lazy
  // listener split as Cursor. The picker uses the last persisted provider entry
  // immediately, then refreshes when the background preparation completes.
  prepareLocalProviderProxies(client);

  // Claude CLI transport proxy — lazy-started on first claudecli/* request
  // (see systemTransformHook composition below). Eagerly starting on every
  // plugin init wasted resources in headless workers (which use anthropic/*
  // via OAuth pool, never claudecli/*) and caused N-instance EADDRINUSE
  // races when N OpenCode sessions started simultaneously. See GH#21944
  // for the original Claude-only fix and GH#21948 for the consolidation
  // that brought cursor + google onto the same lazy-start pattern.

  // Create tools
  // Use the module-load capture so later plugin factories cannot inherit the
  // global OAuth fetch wrapper from an earlier OpenCode workspace.
  const boundedOperationManager = new BoundedInteractiveOperationManager({
    projectRoot: directory,
    scriptsDir: SCRIPTS_DIR,
    recordOutput: createOutputSandboxRecorder(join(SCRIPTS_DIR, "output-sandbox-helper.sh")),
    readOutput: createOutputSandboxReader(join(SCRIPTS_DIR, "output-sandbox-helper.sh")),
  });
  process.once("exit", () => {
    boundedOperationManager.dispose();
    cleanupManagedWorkspacesBestEffort(mcpRuntime.workspaces);
  });
  // t18886: presence for every root session; the tool and wakes only in
  // interactive TUI/serve/ACP processes. t18905: headless workers receive
  // messages at tool results and turns. The loggers are bound lazily.
  const sessionBus = createSessionBusHooks({
    client,
    directory,
    headless: isHeadless(),
    remote: remoteBusContext(conversation),
    onError: (label, err) => debugEventError(label, err),
    log: (level, message) => qualityLog(level, message),
  });
  const baseTools = createSchemaGatedTools(tool, () => {
    const tools = createTools(SCRIPTS_DIR, run, {
      aidevopsRun: runChecked,
      memoryRun: runChecked,
      sessionOrigin: process.env.AIDEVOPS_SESSION_ORIGIN,
      poolToolFactory: () => createPoolTool(client),
      imageFetch: IMAGE_FETCH,
      imageOAuthAccountResolver: selectOpenAIRequestAccount,
      imageOAuthAccountRotator: (skipEmail) => rotateOpenAIPoolToken(client, skipEmail),
      projectRoot: directory,
      mcpClient: client.mcp,
      mcpDirectory: directory,
      managedMcpNames: getOnDemandMcpAgents().map((mcp) => mcp.name),
      userMcps: () => getUserOnDemandMcps(directory),
      managedMcpWorkspaces: mcpRuntime.workspaces,
      boundedOperationManager,
      getSession: openCodeV1SessionLookup(client),
    });
    tools.aidevops_objective_receipt = createObjectiveReceiptTool(tool, recordObjectiveDecision);
    sessionBus.addTool(tools, tool);
    // GH#32592: V1 sends every tool schema on every request, so rarely used
    // tools sit behind one compact dispatcher. V2's Code Mode already defers them.
    moveToolsOnDemand(tools, tool);
    return tools;
  });

  // Create hooks from extracted modules
  const modelRouting = loadModelRouting([
    process.env.AIDEVOPS_MODEL_ROUTING_TABLE,
    join(AGENTS_DIR, "custom", "configs", "model-routing-table.json"),
    join(AGENTS_DIR, "configs", "model-routing-table.json"),
  ]);
  const agentRoutingState = { tiers: new Map(), pinned: new Set() };
  const contextBudget = createContextBudget();
  const configHook = createConfigHook({
    agentsDir: AGENTS_DIR,
    workspaceDir: WORKSPACE_DIR,
    pluginDir: PLUGIN_DIR,
    repositoryDir: directory,
    conversation,
    mcpRuntime,
    modelRouting,
    agentRoutingState,
  });

  const continuationGuard = createSessionContinuationGuard({
    repository: directory,
    checkpointHelper: join(SCRIPTS_DIR, "session-checkpoint-helper.sh"),
    askSteering: !isHeadless(), // GH#41122: interactive-only
  });
  const sessionModels = createSessionModelStore();
  const sourceAccessRuntime = createSourceAccessRuntime({
    client, directory, scriptsDir: SCRIPTS_DIR,
    tempDir: join(WORKSPACE_DIR, "tmp"), enabled: !isHeadless(),
  });
  const { toolExecuteBefore, toolExecuteAfter, qualityLog } = createQualityHooks({
    client,
    activeScriptsDir: join(ACTIVE_AGENTS_DIR, "scripts"),
    scriptsDir: SCRIPTS_DIR,
    logsDir: LOGS_DIR,
    repositoryDir: directory,
    continuationGuard,
    sourceAccessRuntime,
    runtimeVersion: DETECTED_OPENCODE_RUNTIME_VERSION || undefined,
    resolveSessionModel: (sessionId) => sessionModels.resolve(sessionId),
    ownedListenerRoots: (sessionId) => boundedOperationManager.ownedListenerRoots(sessionId),
  });

  const shellEnvHook = createShellEnvHook({
    activeAgentsDir: ACTIVE_AGENTS_DIR,
    agentsDir: AGENTS_DIR,
    scriptsDir: SCRIPTS_DIR,
    workspaceDir: WORKSPACE_DIR,
    sourceAccessRuntime,
    runtimeVersion: DETECTED_OPENCODE_RUNTIME_VERSION || undefined,
    onSessionIdentity: (sessionId, modelId) => sessionModels.remember(sessionId, modelId),
  });
  const tierReasoning = Object.fromEntries(
    Object.entries(modelRouting.tiers).map(([tier, route]) => [tier, route.reasoning]),
  );
  const objectiveAwareSubagentOutcome = (evidence) => recordSubagentOutcome(evidence);
  objectiveAwareSubagentOutcome.objectiveContext = objectiveContextForSession;
  const subagentEffortHooks = createSubagentEffortHooks(client, {
    tierReasoning,
    modelRouting,
    agentRoutingState,
    onRoutingDecision: recordRoutingDecision,
    onSubagentOutcome: objectiveAwareSubagentOutcome,
    isHeadless,
    qualityLog,
  });
  // Same root-session gate as OpenCode 2: an identical greeting on every root
  // request keeps the prompt-cache prefix stable (GH#32592).
  const shouldInjectGreeting = createRootSessionGreetingGate({
    getSession: openCodeV1SessionLookup(client),
    isHeadless,
    isAcpServer,
    log: qualityLog,
  });
  const remoteInteractive = isRemoteInteractiveConversation(conversation);
  const permissionBroker = createPermissionBroker({
    client,
    isHeadless,
    isRemoteInteractive: () => remoteInteractive,
    projectRoot: directory,
  });
  const playwriterSelectionGuard = createPlaywriterSelectionGuard({ client, isHeadless, log: qualityLog });
  const compactionContinuation = createCompactionAutoContinueGuard(client, { qualityLog });
  // GH#37997: stop and rerun compaction summaries that loop on repeated text;
  // a rerun continues under the same autocontinue policy as OpenCode's own.
  // Its hooks are fail-open internally.
  const compactionLoopGuard = createCompactionLoopGuard({ client, isHeadless, qualityLog, continuation: compactionContinuation });
  // GH#35186: replay verbatim user input and images hidden by compaction.
  const compactionInputReplay = createCompactionInputReplay(client, { qualityLog });
  // GH#35893: flag a local session compacted on a non-local provider.
  const compactionResidencyWarning = createCompactionResidencyWarning({ log: qualityLog });
  const cancellationReceipt = createSubagentCancellationReceipt(client, {
    qualityLog,
    recordReceipt: recordSubagentCancellationReceipt,
  });
  // GH#35528: bound focus-changing native desktop calls per session turn.
  const nativeFocusGuard = createNativeDesktopFocusGuard({ log: qualityLog });

  // Duplicate AGENTS.md Read reminders (GH#32444); OpenCode 1 only.
  const instructionReminders = createInstructionReminderCompactor();
  const outputLimitNotice = createOutputLimitNotice();
  // GH#41002: output room for adaptive thinking at high effort.
  const reasoningOutputBudget = createReasoningOutputBudget({ log: qualityLog });

  // TTSR hooks
  const {
    systemTransformHook: ttsrSystemTransformHook,
    messagesTransformHook: ttsrMessagesTransformHook,
    textCompleteHook,
  } = createTtsrHooks({
    agentsDir: AGENTS_DIR,
    scriptsDir: SCRIPTS_DIR,
    readIfExists,
    qualityLog,
    run,
    intentField: INTENT_FIELD,
    isHeadless,
    shouldInjectGreeting,
    initializedAtMs,
    // Resolved versions keep the block deterministic and independent of the
    // refreshing greeting cache.
    runtimeName: "OpenCode",
    runtimeVersion: DETECTED_OPENCODE_RUNTIME_VERSION || undefined,
  });

  // Lazy-start dispatch table for local proxies. Keys are OpenCode
  // `model.providerID` values; values are thunks that bring up the
  // proxy listener on demand via the shared lifecycle helper (which
  // handles probe-first adoption, EADDRINUSE retry, and idempotent
  // re-entry — see proxy-lifecycle.mjs). Repeat calls per request are
  // cheap because the lifecycle caches the bound port. Headless workers
  // skip dispatch entirely (they only ever target anthropic/* via the
  // OAuth pool). See GH#21944 (Claude-only original) and GH#21948
  // (consolidation across all three proxies).
  const proxyStarters = {
    claudecli: () => startClaudeProxy(client, directory),
    cursor: () => ensureCursorProxyServer(),
    google: () => ensureGoogleProxyServer(),
  };

  // Composed system.transform hook: lazy-start the appropriate local
  // proxy on the first request whose providerID matches, then delegate
  // to TTSR enforcement. Failures here are logged but never block the
  // request — the underlying provider call will surface a clearer error
  // if the proxy is genuinely unreachable.
  const systemTransformHook = async (input, output) => {
    instructionReminders.rememberSystem(input?.sessionID, output?.system);
    // GH#39151: one-shot steering after a finish=length (output-limit) response.
    outputLimitNotice.inject(input?.sessionID, output?.system);
    const providerID = input?.model?.providerID;
    if (providerID && !isHeadless()) {
      const starter = proxyStarters[providerID];
      if (starter) {
        try {
          await starter();
        } catch (err) {
          console.error(`[aidevops] ${providerID} proxy lazy-start failed: ${err.message}`);
        }
      }
    }
    await ttsrSystemTransformHook(input, output);
    if (isRemoteInteractiveConversation(conversation)) {
      appendConversationSystemContext(output, conversation);
    }
  };

  // Composed messages transform: compaction input replay (GH#35186) + TTSR
  // enforcement + image size guard (GH#21793). Replay runs first so later
  // hooks see the final head of the request. The image guard runs after TTSR
  // so corrections are applied to the final message list. Fail-open — errors
  // in any step must not block the message.
  const messagesTransformHook = async (input, output) => {
    scrubBackgroundResults(output);
    // GH#37997: first, so replay and later hooks see the repaired history.
    compactionLoopGuard.transformMessages(input, output);
    await compactionInputReplay.inject(input, output);
    await annotateTurnTimesSafely(input, output, { client, isHeadless }, qualityLog);
    // GH#35529: attach receipts to interrupted Task results (fail-open).
    await cancellationReceipt.injectReceipts(input, output);
    await ttsrMessagesTransformHook(input, output);
    continuationGuard.injectSteering(input, output);
    try {
      applyImageSizeGuard(output, qualityLog);
    } catch (err) {
      qualityLog("WARN", `[image-size-guard] Unexpected error: ${err?.message ?? err}`);
    }
  };

  // Observe completed text for TTSR violations and continuation steering.
  // GH#34123: neither hook modifies the user-visible text; model corrections
  // travel through messagesTransformHook as synthetic messages. The only
  // rewrite is GH#37997: repeated runs in a compaction summary are collapsed.
  const completionTextHook = async (input, output) => {
    compactionLoopGuard.completeText(input, output);
    await textCompleteHook(input, output);
    continuationGuard.completeText(input, output);
  };

  // Greeting handler (t2724) — emits session-start framework status as
  // TUI toasts via client.tui.showToast(). Fires once per plugin init on
  // the first session.created event. See greeting.mjs for classification
  // and variant rules.
  const greetingHandler = createGreetingHandler({
    scriptsDir: SCRIPTS_DIR,
    client,
    isHeadless,
    initializedAtMs,
  });
  const sessionTitleSuffixHandler = createSessionTitleSuffixHandler({
    activeAgentsDir: ACTIVE_AGENTS_DIR,
    agentsDir: AGENTS_DIR,
    client,
    isHeadless,
  });
  const sessionTitleStatusHandler = createSessionTitleStatusHandler({ isHeadless });
  const routingFeedbackHandler = createRoutingFeedbackHandler({ client, isHeadless, getFeedback: getRoutingFeedback });
  const sessionBoundaryAdvisory = createSessionBoundaryAdvisory({
    client,
    isHeadless,
    hasCompetingToast: (sessionID) => routingFeedbackHandler.hasPending(sessionID),
  });
  const versionDriftNotice = createVersionDriftNotice({ client, isHeadless });
  const providerErrorHandler = createProviderErrorHandler({
    client,
    isHeadless,
    resolveSessionModel: (sessionId) => sessionModels.resolve(sessionId),
  });
  const sessionTitleFallbackHandler = createSessionTitleFallbackHandler({
    agentsDir: ACTIVE_AGENTS_DIR,
    client,
  });
  const sessionRecoveryMarkerHandler = createSessionRecoveryMarkerHandler({
    directory,
    dataDir: process.env.XDG_DATA_HOME || "",
    workDir: process.env.AIDEVOPS_WORK_DIR || join(WORKSPACE_DIR, "work"),
  });
  const sessionStallRecovery = createSessionStallRecovery({
    client,
    directory,
    workDir: process.env.AIDEVOPS_WORK_DIR || join(WORKSPACE_DIR, "work"),
    log: qualityLog,
  });
  // GH#34138: diagnostics-only; never aborts, prompts or retries a session.
  const sessionTurnDiagnostics = createSessionTurnDiagnostics({
    client,
    directory,
    isHeadless,
    schedule: !isHeadless(),
    log: qualityLog,
  });
  // t19362: resume a root interactive session after a terminal provider overload.
  const providerOverloadRetry = createProviderOverloadRetry({
    client,
    directory,
    isHeadless,
    log: qualityLog,
  });
  // GH#41002: resume a root session whose step spent its output on reasoning.
  const reasoningLengthContinue = createReasoningLengthContinue({
    client,
    directory,
    isHeadless,
    log: qualityLog,
  });
  // GH#35517: busy/idle heartbeat consumed by the OpenCode DB archive idle gate.
  const dbActivityHeartbeat = installDbActivityHeartbeat();

  const debugEventError = (label, err) => {
    if (process.env.AIDEVOPS_PLUGIN_DEBUG) {
      console.error(`[aidevops] ${label} error:`, err);
    }
  };

  recordPluginHealthStage("factory_initialized", {
    config_hook: true,
    session_boundary_advisory: true,
    terminal_title_status: true,
  });

  return {
    // Config: agent index, MCP registration, OAuth pool injection
    config: async (config) => {
      contextBudget.capture(config);
      // HOTFIX: run initPoolAuth non-blocking — OpenCode 1.4.8 blocks
      // on client.auth.set() inside the config hook. Fire-and-forget so
      // the config hook can complete and the session becomes responsive.
      initPoolAuth(client).catch(() => {});
      const result = await configHook(config);
      contextBudget.restore(config);
      applyBoundedOperationPermission(config);
      recordPluginHealthStage("config_applied", {
        gpt56_limits: config.provider?.openai?.models?.["gpt-5.6-sol"]?.limit || null,
        astra_context: getAstraContextHealth(config),
        gpt6_context: getGpt6ContextHealth(config),
        terminal_title_status: true,
      });
      return result;
    },

    // Custom tools + pool management
    tool: baseTools,
    "tool.definition": adaptToolDefinition,

    // Record routed request identity and select parent-safe child effort,
    // then deliver pending session-bus messages on the user turn (t18886).
    "chat.message": async (input, output) => {
      const result = await subagentEffortHooks.chatMessage(input, output);
      await sessionBus.chatMessage(input, output);
      return result;
    },
    "chat.params": async (input, output) => {
      // GH#34125: first, so a bound session never reaches the provider stream
      // (parent turns, subagents, compaction and resumed sessions alike).
      assertLocalOnlyEgress(localOnlyPolicy, input, "chat", (line) => console.error(line));
      contextBudget.apply(input);
      // GH#39958: after the budget cap, so replay is sized to the effective window.
      compactionInputReplay.chatParams(input);
      const { sessionId, modelId } = sessionModelIdentity(input);
      // Before remember(): compare against the parent's model, not this request's.
      compactionResidencyWarning(input, sessionModels.resolve(sessionId));
      // GH#37997: remember the compaction's parent agent/model/variant for a rerun.
      compactionLoopGuard.chatParams(input);
      sessionModels.remember(sessionId, modelId);
      await subagentEffortHooks.chatParams(input, output);
      const applied = await applyConversationRootVariant(
        input,
        output,
        isRestrictedConversation(conversation) ? conversation : null,
        {
        client,
        resolveVariant: resolveTierReasoning,
        tierReasoning,
        },
      );
      // GH#32934/GH#36169: last, so no earlier hook can change compaction effort.
      applyCompactionEffort(input, output, modelRouting, { log: qualityLog });
      // GH#41002: after every effort change; skips compaction requests.
      reasoningOutputBudget.apply(input, output);
      return applied;
    },

    // Quality hooks
    "tool.execute.before": async (input, output) => {
      await versionDriftNotice();
      await playwriterSelectionGuard(input, output);
      enforceManagedMcpArtifactPath(input, output, mcpRuntime.workspaces);
      nativeFocusGuard.beforeTool(input, output);
      sessionStallRecovery.beforeTool(input, output);
      permissionBroker.recordToolCall(input, output);
      cancellationReceipt.beforeTool(input, output);
      subagentEffortHooks.beforeTool(input, output);
      const result = await toolExecuteBefore(input, output);
      // t18905: after the gates, so only tools that will run are published.
      sessionBus.toolBefore(input);
      // t19356: keep the prompt cache warm while this tool runs.
      cacheKeepalive.toolStarted(input?.sessionID, input?.callID);
      return result;
    },
    "tool.execute.after": async (input, output) => {
      cacheKeepalive.toolFinished(input?.sessionID, input?.callID);
      normalizeMcpArtifactPaths(input, output, mcpRuntime.workspaces);
      try {
        const replaced = instructionReminders.compactReadOutput(input, output);
        if (replaced > 0) qualityLog("INFO", `[instruction-reminders] replaced ${replaced} duplicate instruction reminder(s)`);
      } catch (err) {
        qualityLog("WARN", `[instruction-reminders] skipped: ${err?.message ?? err}`);
      }
      sessionStallRecovery.afterTool(input, output);
      await cancellationReceipt.afterTool(input, output);
      await subagentEffortHooks.afterTool(input, output);
      // Before quality hooks, so output scrubbing also covers peer messages.
      sessionBus.toolAfter(input, output);
      return toolExecuteAfter(input, output);
    },

    // Shell environment
    "shell.env": shellEnvHook,

    // Record the typed slash command on its template part for the TUI
    // Prompts sidebar; OpenCode persists only the expanded template.
    "command.execute.before": async (input, output) => {
      stampCommandPrompt(input, output);
    },

    // Soft TTSR — rule enforcement
    "experimental.chat.system.transform": systemTransformHook,
    "experimental.chat.messages.transform": messagesTransformHook,
    "experimental.text.complete": completionTextHook,

    // LLM observability + session-start toast greeting (t2724).
    // Both run on every event; greeting self-gates to session.created.
    event: async (input) => {
      outputLimitNotice.observeSafe(input?.event, (err) => debugEventError("output limit notice", err));
      // Fire both in parallel — neither depends on the other's result.
      await Promise.all([
        handleEvent(input, { resolveSessionModel: (sessionId) => sessionModels.resolve(sessionId) }),
        Promise.resolve(subagentEffortHooks.handleEvent(input)),
        compactionContinuation.handleEvent(input),
        Promise.resolve(compactionLoopGuard.handleEvent(input)),
        Promise.resolve(cancellationReceipt.handleEvent(input)),
        Promise.resolve(nativeFocusGuard.handleEvent(input)),
        Promise.resolve(boundedOperationManager.handleEvent(input)),
        releasePreEditSessionOwnership(input).catch((err) => debugEventError("session ownership release", err)),
        Promise.resolve(sourceAccessRuntime.handleEvent(input)),
        permissionBroker.handleEvent(input).catch((err) => debugEventError("permission broker", err)),
        sessionTitleStatusHandler(input).catch((err) => debugEventError("title status handler", err)),
        routingFeedbackHandler(input).catch((err) => debugEventError("routing feedback handler", err)),
        sessionBoundaryAdvisory(input).catch((err) => debugEventError("session boundary advisory", err)),
        providerErrorHandler(input).catch((err) => debugEventError("provider error handler", err)),
        sessionTitleSuffixHandler(input).catch((err) => debugEventError("title suffix handler", err)),
        sessionTitleFallbackHandler(input).catch((err) => debugEventError("title fallback handler", err)),
        sessionRecoveryMarkerHandler(input).catch((err) => debugEventError("session recovery marker", err)),
        Promise.resolve(sessionStallRecovery.handleEvent(input)),
        sessionTurnDiagnostics.handleEvent(input).catch((err) => debugEventError("turn diagnostics", err)),
        providerOverloadRetry.handleEvent(input).catch((err) => debugEventError("provider overload retry", err)),
        reasoningLengthContinue.handleEvent(input).catch((err) => debugEventError("length continue", err)),
        Promise.resolve().then(() => dbActivityHeartbeat.handleEvent(input)).catch((err) => debugEventError("db activity heartbeat", err)),
        sessionBus.handleEvent(input),
        greetingHandler(input).catch((err) => debugEventError("greeting handler", err)),
      ]);
    },

    // Legacy OpenCode compatibility. Current runtimes publish
    // `permission.asked` through the event hook instead.
    "permission.ask": permissionBroker.permissionAsk,

    // OAuth multi-account pool + provider auth
    auth: (() => {
      const poolHook = createPoolAuthHook(client);
      const providerHook = createProviderAuthHook(client);
      installOpenAIProviderFetchRotation(client, { version: currentAidevopsVersion() });
      return {
        provider: "anthropic",
        methods: poolHook.methods,
        loader: providerHook.loader,
      };
    })(),

    // Compaction context
    "experimental.session.compacting": async (input, output) =>
      compactingHook(
        { workspaceDir: WORKSPACE_DIR, scriptsDir: SCRIPTS_DIR },
        input,
        output,
        directory,
        { host: "opencode1" },
      ),
    "experimental.compaction.autocontinue": compactionContinuation.autoContinue,
  };
}
