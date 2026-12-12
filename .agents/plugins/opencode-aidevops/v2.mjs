// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

import { execSync } from "node:child_process";
import { existsSync, readFileSync } from "node:fs";
import { homedir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { retainPluginBundle } from "./runtime-bundle-lease.mjs";

import { BoundedInteractiveOperationManager } from "./bounded-interactive-operation.mjs";
import { createOutputSandboxReader, createOutputSandboxRecorder } from "./bounded-operation-output.mjs";
import { compactingHook } from "./compaction.mjs";
import { createCompactionAutoContinueGuard } from "./compaction-lifecycle.mjs";
import { createV2CompactionReplay } from "./compaction-replay-v2.mjs";
import { compactV2Reminders } from "./v2-instruction-reminders.mjs";
import { INTENT_FIELD } from "./intent-tracing.mjs";
import { loadModelRouting } from "./model-routing.mjs";
import { getOnDemandMcpAgents } from "./mcp-registry.mjs";
import {
  createPoolTool,
  selectOpenAIRequestAccount,
  selectRuntimePoolAccount,
} from "./oauth-pool.mjs";
import {
  consumeV2Completion,
  disposeObservability,
  handleEvent,
  initObservability,
  objectiveForLaunch,
  recordObjectiveDecision,
  recordRoutingDecision,
  v2LifecycleReceipt,
} from "./observability.mjs";
import { createObjectiveReceiptTool } from "./objective-receipt-tool.mjs";
import { createVersionDriftNotice } from "./deployed-version.mjs";
import { installDbActivityHeartbeat } from "./db-activity-heartbeat.mjs";
import { createPermissionBroker } from "./permission-broker.mjs";
import { installPluginConsoleRouter } from "./plugin-console.mjs";
import { recordPluginHealthStage } from "./plugin-health.mjs";
import { applyImageSizeGuard } from "./quality-hooks-image.mjs";
import { createQualityHooks } from "./quality-hooks.mjs";
import { releasePreEditSessionOwnership } from "./pre-edit-check-process.mjs";
import { createSessionContinuationGuard } from "./session-continuation-guard.mjs";
import { createV2SessionBusHooks, updateV2SessionTitle } from "./session-bus-v2.mjs";
import { remoteBusContext } from "./session-bus-plugin.mjs";
import { createSessionModelStore, createShellEnvHook } from "./shell-env.mjs";
import {
  appendConversationSystemContext,
  CONVERSATION_ORIGIN,
  CONVERSATION_OVERLAY_ENV,
  isRemoteInteractiveConversation,
  isRestrictedConversation,
  loadTeamInterfaceConversation,
} from "./team-interface-context.mjs";
import { enforceConversationPathAccess } from "./team-interface-path-guard.mjs";
import { assertLocalOnlyEgress, formatLocalOnlyBinding, initLocalOnlyPolicy } from "./local-only-policy.mjs";
import { createProviderErrorHandler } from "./provider-error-diagnostics.mjs";
import { createReasoningOutputBudget } from "./reasoning-output-budget.mjs";
import { adaptToolDefinition } from "./tool-definition.mjs";
import { createTools, tool } from "./tools.mjs";
import { createSchemaGatedTools } from "./tool-schema.mjs";
import { createTtsrHooks, isPluginGreetingEnabled } from "./ttsr.mjs";
import { createRootSessionGreetingGate, useV2VersionMetadata } from "./root-session-greeting-gate.mjs";
import { isAcpServer, isHeadless } from "./proxy-lifecycle.mjs";
import { createV2McpActivationTool, createV2McpRuntime } from "./v2-mcp-adapter.mjs";
import {
  loadV2PrimaryProfiles,
  registerV2ManagedDirectoryPermissions,
  registerV2PrimaryProfiles,
} from "./v2-agent-profiles.mjs";
import { applyV2ContextBudget, readV2ContextBudget } from "./v2-context-budget.mjs";
import { applyV2PermissionEvaluation } from "./v2-permission-evaluation.mjs";
import { registerV2SubagentProfiles } from "./v2-subagent-profiles.mjs";
import { annotateResearchLaunch, createChildLineage, routeV2Research } from "./v2-subagent-routing.mjs";
import { registerV2OnDemandMcpAgents } from "./v2-on-demand-mcp-agents.mjs";
import { createV2ProviderAuthRuntime } from "./v2-provider-auth.mjs";
import { bindV2RoutePolicy } from "./v2-route-policy.mjs";
import {
  applyV2CompactionEffort,
  applyV2OverloadRetry,
  applyV2ReasoningOutputBudget,
  createV2CatalogSnapshot,
} from "./v2-resilience.mjs";
import {
  createV2CompactionLoopGuard,
  createV2TextCompletionHandler,
} from "./v2-compaction-loop-guard.mjs";
import { applyV2ContextSteering, attachV2ContextMessages } from "./v2-text-completion.mjs";
import { createV2SubagentFailover } from "./v2-subagent-failover.mjs";
import { createV2TuiToastClient } from "./v2-tui-toast-bridge.mjs";
import {
  addV1ToolsToV2Editor,
  applyLegacyToolOutput,
  legacyToolOutput,
} from "./v2-tool-adapter.mjs";

export { applyV2PermissionEvaluation };

const HOME = homedir();
const PLUGIN_ENTRY_PATH = fileURLToPath(import.meta.url);
const MODULE_AGENTS_DIR = resolve(dirname(PLUGIN_ENTRY_PATH), "../..");
const CONVERSATION_ENVIRONMENT = process.env.AIDEVOPS_SESSION_ORIGIN === CONVERSATION_ORIGIN
  || Boolean(process.env[CONVERSATION_OVERLAY_ENV]);
const ACTIVE_AGENTS_DIR = CONVERSATION_ENVIRONMENT
  ? MODULE_AGENTS_DIR
  : join(HOME, ".aidevops", "agents");
const AGENTS_DIR = CONVERSATION_ENVIRONMENT ? MODULE_AGENTS_DIR : ACTIVE_AGENTS_DIR;
const SCRIPTS_DIR = join(AGENTS_DIR, "scripts");
const WORKSPACE_DIR = join(HOME, ".aidevops", ".agent-workspace");
const LOGS_DIR = join(HOME, ".aidevops", "logs");
// Preserve the runtime-native fetch for image requests, matching index.mjs, so
// a later global fetch wrapper cannot reroute isolated image traffic.
const IMAGE_FETCH = globalThis.fetch?.bind(globalThis);

/**
 * GH#35160: image OAuth options for OpenCode 2. Rotation selects the next pool
 * account without applyOpenAIPoolAccount(), which would mutate provider env
 * state that v2-provider-auth.mjs owns.
 */
export function v2ImageToolOptions() {
  return {
    imageFetch: IMAGE_FETCH,
    imageOAuthAccountResolver: selectOpenAIRequestAccount,
    imageOAuthAccountRotator: (skipEmail) => selectRuntimePoolAccount("openai", skipEmail),
  };
}

export const OPENCODE_V2_CAPABILITIES = Object.freeze({
  tools: true,
  qualityHooks: true,
  shellEnvironment: true,
  contextTransforms: true,
  compactionContext: true,
  permissions: true,
  events: true,
  mcpLifecycle: true,
  oauthRequestRotation: true,
  primaryAgents: true,
  optInCatalogCompactionBudget: true,
  compactionEffort: true,
  reasoningOutputBudget: true,
  providerOverloadRetry: true,
  // GH#35902: V2 bridges completed text via session.text.ended + session.hook("context")
  // (TTSR observation, continuation steering, and compaction-loop guard).
  textCompletionHook: true,
  // GH#35902: V2 SessionRunner runs auto-compaction strictly pre-step with no
  // synthetic post-compaction resume; compaction-lifecycle.mjs guards plugin reruns.
  compactionAutocontinue: true,
  tuiToast: true,
});

function run(command, timeout = 5000) {
  try {
    return execSync(command, {
      encoding: "utf8",
      timeout,
      stdio: ["pipe", "pipe", "pipe"],
    }).trim();
  } catch {
    return "";
  }
}

function runChecked(command, timeout = 5000) {
  return execSync(command, {
    encoding: "utf8",
    timeout,
    stdio: ["pipe", "pipe", "pipe"],
  }).trim();
}

function readIfExists(path) {
  try {
    return existsSync(path) ? readFileSync(path, "utf8").trim() : "";
  } catch {
    return "";
  }
}

function currentAidevopsVersion() {
  return [
    readIfExists(join(ACTIVE_AGENTS_DIR, "VERSION")),
    readIfExists(join(AGENTS_DIR, "VERSION")),
    process.env.AIDEVOPS_VERSION,
  ].find(Boolean)?.split(/\r?\n/, 1)[0].trim() || "";
}

const OPENCODE_V2_PACKAGE_NAMES = new Set(["@opencode/cli", "opencode-ai"]);

function packageVersion(path) {
  try {
    const manifest = JSON.parse(readFileSync(path, "utf8"));
    const version = manifest?.version;
    if (!OPENCODE_V2_PACKAGE_NAMES.has(manifest?.name)) return "";
    return typeof version === "string" && /^\d+\.\d+\.\d+/.test(version) ? version : "";
  } catch {
    return "";
  }
}

/**
 * Resolve the OpenCode V2 runtime version from the running binary's package,
 * falling back to the isolated aidevops V2 runtime. The greeting uses this
 * instead of the shared V1 greeting cache, which reports the V1 version.
 */
export function detectOpenCodeV2RuntimeVersion({ execPath = process.execPath, env = process.env, home = HOME } = {}) {
  const v2Root = env.AIDEVOPS_OPENCODE_V2_ROOT || join(home, ".aidevops", "runtimes", "opencode-v2");
  const candidates = [
    execPath ? resolve(dirname(execPath), "..", "package.json") : "",
    join(v2Root, "runtime", "node_modules", "@opencode", "cli", "package.json"),
  ].filter(Boolean);
  for (const candidate of candidates) {
    const version = packageVersion(candidate);
    if (version) return version;
  }
  return "";
}

function hostRuntimeVersion(ctx) {
  const reported = ctx.app?.version;
  return typeof reported === "string" && reported ? reported : detectOpenCodeV2RuntimeVersion();
}

function v1Model(model) {
  return {
    providerID: model?.providerID || "",
    modelID: model?.id || model?.modelID || "",
  };
}

function v1HookInput(event) {
  return {
    sessionID: event.sessionID,
    sessionId: event.sessionID,
    messageID: event.messageID,
    callID: event.id,
    tool: event.tool,
    agent: event.agent,
    model: v1Model(event.model),
  };
}

function systemStrings(parts) {
  return (parts || []).map((part) => typeof part === "string" ? part : part?.text || "").filter(Boolean);
}

function replaceSystemParts(event, strings) {
  event.system.splice(0, event.system.length, ...strings.map((text, index) => ({
    ...event.system[index],
    type: "text",
    text,
  })));
}

export function createCompatibilityClient(ctx, mcpClient, { isHeadless: headless = () => false, toastDir } = {}) {
  const session = attachV2ContextMessages({
    async get(input) {
      return { data: await ctx.session.get({ sessionID: input.path.id }) };
    },
    async update(input) {
      await updateV2SessionTitle(ctx.session, input.path.id, input.body.title);
      return {};
    },
  }, ctx);
  return {
    auth: { set: async () => ({}) },
    mcp: mcpClient,
    tui: createV2TuiToastClient({ isHeadless: headless, dir: toastDir }),
    session,
  };
}

async function register(registrations, promise) {
  const registration = await promise;
  registrations.push(registration);
  return registration;
}

// OpenCode 2.0.3 public SessionEvent.Step uses data + envelope.created, not
// message.updated (or the unreleased session.next.* shape in PR #33024).
export function createV2CompletionNormalizer() {
  const started = new Map();
  return (event) => {
    const data = event?.data;
    const key = `${data?.sessionID}/${data?.assistantMessageID}`;
    if (started.size > 1000) started.delete(started.keys().next().value);
    if (event?.type === "session.step.started") {
      started.set(key, event);
      return null;
    }
    return consumeV2Completion(event, started, key);
  };
}

// ctx.event.subscribe is server-wide, but setup and all its consumers
// (including accounting, recovery and the bus) are location-scoped. Keep
// global and legacy events with no location, not other projects' sessions.
function ownsV2Event(location, event) {
  const source = event?.location;
  if (!location || !source) return true;
  if ((location.workspaceID ?? "") !== (source.workspaceID ?? "")) return false;
  return !source.directory || !location.directory || source.directory === location.directory;
}

export async function startEventLoop(ctx, handler) {
  let iterator;
  let stopped = false;
  const subscription = await ctx.event.subscribe();
  const iterable = subscription?.stream || subscription;
  if (!iterable?.[Symbol.asyncIterator]) return async () => {};
  iterator = iterable[Symbol.asyncIterator]();
  const loop = (async () => {
    while (!stopped) {
      const next = await iterator.next();
      if (next.done) break;
      try {
        const event = next.value?.event || next.value;
        if (ownsV2Event(ctx.location, event)) await handler({ event });
      } catch (error) {
        if (process.env.AIDEVOPS_PLUGIN_DEBUG === "1") {
          console.error(`[aidevops] V2 event handler failed: ${error.message}`);
        }
      }
    }
  })().catch((error) => {
    if (!stopped && process.env.AIDEVOPS_PLUGIN_DEBUG === "1") {
      console.error(`[aidevops] V2 event subscription failed: ${error.message}`);
    }
  });
  return async () => {
    stopped = true;
    await iterator?.return?.().catch(() => {});
    await loop;
  };
}

/**
 * Return the released V2 descriptor: Plugin.define in SDK 2.0.3 is identity.
 * The host supplies the context; importing that SDK solely for identity pulls
 * in an unnecessary npm-fetch dependency graph (GH#33467).
 */
export function defineAidevopsV2Adapter(setup) {
  if (typeof setup !== "function") throw new TypeError("OpenCode V2 adapter setup must be a function");
  return { id: "aidevops", setup };
}

async function disposeAidevopsV2({ stopEvents, boundedOperationManager, mcpRuntime, registrations, releaseObservability, dbActivityHeartbeat, sessionBus, providerAuth }) {
  providerAuth?.cacheKeepalive.dispose();
  await stopEvents?.().catch(() => {});
  // GH#35898: a disposed instance must not leave a stale idle heartbeat.
  dbActivityHeartbeat?.remove();
  // t18888: stop polling and withdraw this instance's presence records.
  sessionBus?.dispose();
  try {
    boundedOperationManager?.dispose();
  } catch { /* best-effort cleanup */ }
  await mcpRuntime?.dispose().catch(() => {});
  for (const registration of registrations.reverse()) {
    await registration.dispose().catch(() => {});
  }
  // GH#35702: release the SQLite transport ownership taken by this setup's
  // initObservability(); the final owner reaps the sqlite3 child.
  try {
    releaseObservability?.();
  } catch { /* best-effort cleanup */ }
}

/** One idempotent release per successful initObservability() (GH#35702). */
function observabilityRelease(owned) {
  let released = !owned;
  return () => {
    if (released) return;
    released = true;
    disposeObservability();
  };
}

export async function setupAidevopsV2(ctx) {
  const initializedAtMs = Date.now();
  const directory = String(ctx.location?.directory || process.cwd());
  const worktree = String(ctx.location?.project?.directory || directory);
  const registrations = [];

  installPluginConsoleRouter({
    logPath: join(LOGS_DIR, "opencode-plugin.log"),
    debug: process.env.AIDEVOPS_PLUGIN_DEBUG === "1",
  });
  recordPluginHealthStage("imported", { runtime: "v2" });
  retainPluginBundle(MODULE_AGENTS_DIR);
  const runtimeVersion = hostRuntimeVersion(ctx);
  const releaseObservability = observabilityRelease(initObservability({
    aidevopsVersion: currentAidevopsVersion(),
    runtimeVersion,
    adapterId: "opencode-v2",
  }));

  // GH#34125 #aidevops:trust-boundary: bind before any hook registers.
  const localOnlyPolicy = initLocalOnlyPolicy(process.env);
  const assertRoute = bindV2RoutePolicy(process.env, isHeadless());
  const logLocalOnly = (line) => console.error(line);
  // GH#38424: content-free binding state, so operators can confirm this process is bound.
  logLocalOnly(formatLocalOnlyBinding(localOnlyPolicy));
  const conversation = loadTeamInterfaceConversation(process.env, AGENTS_DIR, {
    pluginEntryPath: PLUGIN_ENTRY_PATH,
    repositoryDir: directory,
  });
  const mcpRuntime = createV2McpRuntime(ctx, WORKSPACE_DIR, {
    repositoryDir: directory,
    onUserMcpsChanged: () => ctx.agent.reload?.(),
  });
  let boundedOperationManager;
  let stopEvents;
  let dbActivityHeartbeat;
  let sessionBus;
  let providerAuth;
  try {
    await mcpRuntime.initialize();
    await mcpRuntime.client.status();
    const client = createCompatibilityClient(ctx, mcpRuntime.client, { isHeadless });
    const checkVersionDrift = createVersionDriftNotice({ client, isHeadless });
    boundedOperationManager = new BoundedInteractiveOperationManager({
      projectRoot: directory,
      scriptsDir: SCRIPTS_DIR,
      recordOutput: createOutputSandboxRecorder(join(SCRIPTS_DIR, "output-sandbox-helper.sh")),
      readOutput: createOutputSandboxReader(join(SCRIPTS_DIR, "output-sandbox-helper.sh")),
    });
    // t18888: same session bus as V1 (presence, delivery, wakes); messaging
    // only in TUI/serve/ACP processes. qualityLog is defined below, so bind lazily.
    sessionBus = createV2SessionBusHooks({
      ctx,
      directory,
      headless: isHeadless(),
      remote: remoteBusContext(conversation),
      log: (level, message) => qualityLog(level, message),
    });
    const baseTools = createSchemaGatedTools(tool, () => {
      const tools = createTools(SCRIPTS_DIR, run, {
        aidevopsRun: runChecked,
        memoryRun: runChecked,
        sessionOrigin: process.env.AIDEVOPS_SESSION_ORIGIN,
        poolToolFactory: () => createPoolTool(client),
        ...v2ImageToolOptions(),
        projectRoot: directory,
        mcpClient: mcpRuntime.client,
        mcpDirectory: directory,
        managedMcpNames: getOnDemandMcpAgents().map((mcp) => mcp.name),
        managedMcpWorkspaces: mcpRuntime.workspaces,
        userMcps: mcpRuntime.userMcps,
        boundedOperationManager,
        getSession: (sessionID) => ctx.session.get({ sessionID }),
      });
      // V2 needs a live allowlist as MCP transforms rerun on reload. This uses
      // the shared factory without depending on the concurrent V1 migration.
      tools.aidevops_mcp = createV2McpActivationTool(tool, mcpRuntime, directory);
      tools.aidevops_objective_receipt = createObjectiveReceiptTool(tool, recordObjectiveDecision);
      sessionBus.addTool(tools, tool);
      return tools;
    });

    const continuationGuard = createSessionContinuationGuard({
      repository: directory,
      checkpointHelper: join(SCRIPTS_DIR, "session-checkpoint-helper.sh"),
    });
    const sessionModels = createSessionModelStore();
    const { toolExecuteBefore, toolExecuteAfter, qualityLog } = createQualityHooks({
      client,
      activeScriptsDir: join(ACTIVE_AGENTS_DIR, "scripts"),
      scriptsDir: SCRIPTS_DIR,
      logsDir: LOGS_DIR,
      repositoryDir: directory,
      continuationGuard,
      runtimeVersion,
      runtimeProfile: "v2",
      resolveSessionModel: (sessionID) => sessionModels.resolve(sessionID),
      ownedListenerRoots: (sessionID) => boundedOperationManager.ownedListenerRoots(sessionID),
    });
    const shellEnvHook = createShellEnvHook({
      activeAgentsDir: ACTIVE_AGENTS_DIR,
      agentsDir: AGENTS_DIR,
      scriptsDir: SCRIPTS_DIR,
      workspaceDir: WORKSPACE_DIR,
      runtimeVersion,
      runtimeProfile: "v2",
      onSessionIdentity: (sessionID, modelID) => sessionModels.remember(sessionID, modelID),
    });
    const shouldInjectGreeting = createRootSessionGreetingGate({
      getSession: (sessionID) => ctx.session.get({ sessionID }),
      isHeadless,
      // V2 ACP runs a private `serve` process (no `acp` argv) that inherits OPENCODE_CLIENT=acp.
      isAcpServer: () => process.env.OPENCODE_CLIENT === "acp" || isAcpServer(),
      log: qualityLog,
    });
    const greetingEnabled = () => isPluginGreetingEnabled(process.env, true);
    if (!greetingEnabled()) qualityLog("INFO", "Session greeting disabled by AIDEVOPS_PLUGIN_SESSION_GREETING");
    const { systemTransformHook, messagesTransformHook, textCompleteHook } = createTtsrHooks({
      agentsDir: AGENTS_DIR,
      scriptsDir: SCRIPTS_DIR,
      readIfExists,
      qualityLog,
      run,
      intentField: INTENT_FIELD,
      isHeadless,
      shouldInjectGreeting,
      initializedAtMs,
      runtimeName: "OpenCode",
      runtimeVersion,
      versionOnly: useV2VersionMetadata(),
      greetingEnabled,
    });
    const compactionContinuation = createCompactionAutoContinueGuard(client, { qualityLog });
    const compactionLoopGuard = createV2CompactionLoopGuard({
      ctx,
      client,
      isHeadless,
      qualityLog,
      continuation: compactionContinuation,
    });
    const handleV2TextCompletion = createV2TextCompletionHandler({
      textCompleteHook,
      continuationGuard,
      qualityLog,
    });
    const remoteInteractive = isRemoteInteractiveConversation(conversation);
    const permissionBroker = createPermissionBroker({
      isHeadless,
      isRemoteInteractive: () => remoteInteractive,
      projectRoot: directory,
    });
    providerAuth = createV2ProviderAuthRuntime({ tui: client.tui });
    // Terminal title status is owned by the V2 TUI entrypoint (v2-plugin/tui.mjs):
    // this service process has no reliable terminal and must not write titles.

    const primaryProfiles = loadV2PrimaryProfiles(ACTIVE_AGENTS_DIR);
    const modelRouting = loadModelRouting([
      process.env.AIDEVOPS_MODEL_ROUTING_TABLE,
      join(AGENTS_DIR, "custom", "configs", "model-routing-table.json"),
      join(AGENTS_DIR, "configs", "model-routing-table.json"),
    ]);
    const childLineage = createChildLineage(modelRouting);
    let managedResearch = false;
    await register(registrations, ctx.agent.transform((editor) => {
      registerV2PrimaryProfiles(editor, primaryProfiles);
      const existing = editor.get("research-only");
      registerV2SubagentProfiles(editor, { agentsDir: AGENTS_DIR, routing: modelRouting });
      managedResearch = !existing && Boolean(editor.get("research-only"));
      // V1 managed-directory parity, including its read-only conversation exclusion;
      // before MCP agents so they inherit it from `general` (GH#35170).
      if (!isRestrictedConversation(conversation)) {
        registerV2ManagedDirectoryPermissions(editor, process.env, undefined, { repositoryDir: directory });
      }
      // After primaries so every registered agent receives the MCP denies (GH#34219).
      registerV2OnDemandMcpAgents(editor, {
        agentsDir: AGENTS_DIR, toolPolicy: mcpRuntime.toolPolicy(), userMcps: mcpRuntime.userMcps,
      });
    }));
    const budget = readV2ContextBudget();
    const catalogSnapshot = createV2CatalogSnapshot();
    const reasoningOutputBudget = createReasoningOutputBudget({ log: qualityLog });
    if (typeof ctx.catalog?.transform === "function") await register(registrations, ctx.catalog.transform((editor) => {
      if (budget) applyV2ContextBudget(editor, budget);
      catalogSnapshot.capture(editor);
    }));

    await register(registrations, ctx.tool.transform((editor) => {
      // Schema-gated baseTools is empty when schemas are unavailable.
      addV1ToolsToV2Editor(editor, baseTools, tool.schema, { directory, worktree });
      editor.update("bash", (definition) => adaptToolDefinition({ toolID: "bash" }, definition));
      editor.update("grep", (definition) => adaptToolDefinition({ toolID: "grep" }, definition));
      editor.update("apply_patch", (definition) => adaptToolDefinition({ toolID: "apply_patch" }, definition));
    }));

    await register(registrations, ctx.tool.hook("execute.before", async (event) => {
      void checkVersionDrift();
      const input = v1HookInput(event);
      const output = { args: event.input || {} };
      enforceConversationPathAccess(event.tool, output.args, conversation);
      permissionBroker.recordToolCall(input, output);
      await toolExecuteBefore(input, output);
      event.input = output.args;
      if (event.tool === "subagent" && !isRestrictedConversation(conversation)) {
        await routeV2Research(event, { ctx, routing: modelRouting, policy: localOnlyPolicy,
          assertRoute, managed: managedResearch, log: qualityLog });
      }
      // t18905: after the gates, so only tools that will run are published.
      sessionBus.toolBefore(event);
      providerAuth.cacheKeepalive.toolStarted(event.sessionID, event.id);
    }));
    await register(registrations, ctx.tool.hook("execute.after", async (event) => {
      providerAuth.cacheKeepalive.toolFinished(event.sessionID, event.id);
      const output = legacyToolOutput(event.result || {});
      // t18888: before quality hooks, so output scrubbing also covers peer messages.
      sessionBus.toolAfter(event, output);
      if (event.tool === "subagent" && managedResearch && baseTools.aidevops_objective_receipt
          && !isHeadless() && !isRestrictedConversation(conversation)) {
        annotateResearchLaunch(event, output, objectiveForLaunch);
      }
      const input = v1HookInput(event);
      const dir = process.env.AIDEVOPS_HEADLESS_PROMPT_DIR;
      if (dir && process.env.AIDEVOPS_WORKER_RECOVERY_EFFECTIVE === "staged"
          && event.tool === "read" && event.status === "completed"
          && (event.input?.path ?? event.input?.filePath) === join(dir, "worker-recovery.md")) {
        input.workerRecoveryRead = true;
      }
      await toolExecuteAfter(input, output);
      if (event.status === "completed") applyLegacyToolOutput(event.result, output);
    }));
    await register(registrations, ctx.shell.hook("create.before", async (event) => {
      await shellEnvHook(v1HookInput(event), event);
    }));
    // GH#35189: record each user prompt verbatim; replay hidden turns, with
    // recent images, in front of the compaction checkpoint.
    const compactionReplay = createV2CompactionReplay({
      storeDir: join(WORKSPACE_DIR, "compaction-replay"),
      hostVersion: runtimeVersion,
      qualityLog,
    });
    await register(registrations, ctx.session.hook("prompt", async (event) => {
      compactionReplay.recordPrompt(event);
      // t18888: after the verbatim record, deliver pending session-bus messages
      // with this turn (V2 has no synthetic user-message parts).
      await sessionBus.prompt(event);
    }));
    // Released 2.0.3 dispatches these hooks separately on the base transcript.
    // Keep framework transformations identical before adding compaction's tail.
    const transformContext = async (event, { includeSteering = false } = {}) => {
      assertRoute(event.model);
      assertLocalOnlyEgress(localOnlyPolicy, event, "context", logLocalOnly);
      compactionLoopGuard.repairContext(event);
      compactionReplay.inject(event);
      const input = v1HookInput(event);
      sessionModels.remember(event.sessionID, input.model.modelID);
      const legacy = {
        system: systemStrings(event.system),
        messages: compactV2Reminders(event.system, event.messages),
        messageFormat: "v2",
      };
      await systemTransformHook(input, legacy);
      await applyV2ContextSteering({
        includeSteering,
        input,
        legacy,
        messagesTransformHook,
        continuationGuard,
        qualityLog,
      });
      legacy.system.push("OpenCode 2: if TodoWrite is unavailable, keep a short numbered task list in your responses and update it as work progresses. The Code Mode catalogue is partial; find unlisted aidevops tools with search({ namespace: \"aidevops\" }) before concluding they are unavailable.");
      try {
        applyImageSizeGuard(legacy, qualityLog);
      } catch (error) {
        qualityLog("WARN", `V2 image guard skipped: ${error.message}`);
      }
      if (isRemoteInteractiveConversation(conversation)) appendConversationSystemContext(legacy, conversation);
      replaceSystemParts(event, legacy.system);
      event.messages = legacy.messages;
    };
    await register(registrations, ctx.session.hook("context", async (event) => {
      await transformContext(event, { includeSteering: true });
      applyV2ReasoningOutputBudget(event, reasoningOutputBudget, catalogSnapshot);
    }));
    await register(registrations, ctx.session.hook("compaction", async (event) => {
      await transformContext(event, { includeSteering: false });
      applyV2CompactionEffort(event, modelRouting, catalogSnapshot, { log: qualityLog });
      const output = { context: [] };
      await compactingHook({ workspaceDir: WORKSPACE_DIR, scriptsDir: SCRIPTS_DIR }, event, output, directory, { host: "opencode2" });
      // Native Message.user shape; the host appends buildPrompt() after this
      // hook (core/session/compaction.ts). Never put mutable operational data
      // into the cached system prefix or replace the host's summary template.
      event.messages.push(...output.context.map((text) => ({
        role: "user",
        content: [{ type: "text", text }],
      })));
    }));
    await register(registrations, ctx.session.hook("http.request", async (event) => {
      // GH#34125: check the outgoing Request, and again after our own
      // provider-auth rewrite so no aidevops mutation can change the endpoint.
      // Other installed plugins are trusted in-process code (reference/vault.md).
      assertRoute(event.model);
      assertLocalOnlyEgress(localOnlyPolicy, event, "http", logLocalOnly);
      await providerAuth.httpRequest(event);
      assertLocalOnlyEgress(localOnlyPolicy, event, "http", logLocalOnly);
    }));
    await register(registrations, ctx.session.hook("http.response", providerAuth.httpResponse));
    // GH#37667: after account rotation, move a child whose provider OAuth pool
    // is exhausted to the next same-tier model; the switch applies to the next
    // retry attempt of the same Task run.
    const subagentFailover = createV2SubagentFailover(ctx, modelRouting, qualityLog, { client, isHeadless });
    await register(registrations, ctx.session.hook("retry", async (event) => {
      providerAuth.retry(event);
      await subagentFailover(event);
      applyV2OverloadRetry(event, { isHeadless, log: qualityLog, client });
    }));
    await register(registrations, ctx.permission.hook("evaluate", async (event) => {
      applyV2PermissionEvaluation(permissionBroker, event);
    }));

    const normalizeCompletion = createV2CompletionNormalizer();
    const providerErrorHandler = createProviderErrorHandler({ client, isHeadless,
      policy: localOnlyPolicy, resolveSessionModel: (sessionID) => sessionModels.resolve(sessionID) });
    // GH#35898: busy/idle heartbeat for the OpenCode DB archive idle gate
    // (GH#35517). Without it, V2-held DBs fail closed and are never archived.
    const heartbeat = installDbActivityHeartbeat();
    dbActivityHeartbeat = heartbeat;
    stopEvents = await startEventLoop(ctx, async (input) => {
      const decision = childLineage(input.event);
      if (decision) recordRoutingDecision(input.event.data.sessionID, decision);
      const completed = normalizeCompletion(input.event);
      const lifecycle = v2LifecycleReceipt(input.event);
      const observeContext = { resolveSessionModel: (sessionID) => sessionModels.resolve(sessionID) };
      await Promise.all([
        lifecycle ? handleEvent(lifecycle, observeContext) : undefined,
        completed ? handleEvent({ event: completed }, observeContext) : undefined,
        Promise.resolve(compactionContinuation.handleEvent(input)),
        compactionLoopGuard.handleEvent(input),
        handleV2TextCompletion(input),
        Promise.resolve(boundedOperationManager.handleEvent(input)),
        releasePreEditSessionOwnership(input).catch(() => qualityLog("WARN", "Session ownership release unavailable")),
        permissionBroker.handleEvent(input),
        providerErrorHandler(input),
        Promise.resolve().then(() => heartbeat.handleEvent(input)),
        sessionBus.handleEvent(input),
      ]);
    });
    recordPluginHealthStage("factory_initialized", {
      runtime: "v2",
      remoteInteractive,
      tools: Object.keys(baseTools).length,
      capabilities: OPENCODE_V2_CAPABILITIES,
    });

    return async () => {
      recordPluginHealthStage("factory_disposed", { runtime: "v2", remoteInteractive });
      await disposeAidevopsV2({ stopEvents, boundedOperationManager, mcpRuntime, registrations, releaseObservability, dbActivityHeartbeat, sessionBus, providerAuth });
    };
  } catch (error) {
    await disposeAidevopsV2({ stopEvents, boundedOperationManager, mcpRuntime, registrations, releaseObservability, dbActivityHeartbeat, sessionBus, providerAuth });
    throw error;
  }
}

export const AidevopsV2Plugin = defineAidevopsV2Adapter(setupAidevopsV2);
export default AidevopsV2Plugin;
