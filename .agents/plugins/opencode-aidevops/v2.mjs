// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

import { execSync } from "node:child_process";
import { existsSync, readFileSync } from "node:fs";
import { homedir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { retainPluginBundleHandle } from "./runtime-bundle-lease.mjs";

import { BoundedInteractiveOperationManager } from "./bounded-interactive-operation.mjs";
import { createOutputSandboxReader, createOutputSandboxRecorder } from "./bounded-operation-output.mjs";
import { compactingHook } from "./compaction.mjs";
import { createCompactionAutoContinueGuard } from "./compaction-lifecycle.mjs";
import { createV2CompactionReplay } from "./compaction-replay-v2.mjs";
import { createPrimaryRefresh } from "./v2-harness.mjs";
import { createHarnessMonitor } from "./v2-harness-monitor.mjs";
import { compactV2Reminders } from "./v2-instruction-reminders.mjs";
import { INTENT_FIELD } from "./intent-tracing.mjs";
import { loadModelRouting } from "./model-routing.mjs";
import { getOnDemandMcpAgents } from "./mcp-registry.mjs";
import {
  createPoolTool,
  selectOpenAIRequestAccount,
  selectRuntimePoolAccount,
} from "./oauth-pool.mjs";
import { createV2Observer, isWorkerRecoveryRead, startEventLoop } from "./v2-events.mjs";
import { createOpenAICacheMonitor } from "./openai-cache-stability.mjs";
export { createV2CompletionNormalizer, startEventLoop } from "./v2-events.mjs";
import {
  disposeObservability,
  handleEvent,
  initObservability,
  objectiveForLaunch,
  recordObjectiveDecision,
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
import { assertSessionMoveAllowed, rewriteSessionMoveHint } from "./session-move-guard.mjs";
import { createSessionRootRecovery } from "./session-root-recovery.mjs";
import { createV2SessionBusHooks, updateV2SessionTitle } from "./session-bus-v2.mjs";
import { remoteBusContext } from "./session-bus-plugin.mjs";
import { createSubmissionNotice } from "./v2-submission-notice.mjs";
import { createSessionModelStore, createShellEnvHook } from "./shell-env.mjs";
import {
  appendConversationSystemContext,
  CONVERSATION_ORIGIN,
  CONVERSATION_OVERLAY_ENV,
  isRemoteInteractiveConversation,
  isRestrictedConversation,
  loadTeamInterfaceConversation,
  replyChannelSessionMcps,
} from "./team-interface-context.mjs";
import { enforceConversationPathAccess } from "./team-interface-path-guard.mjs";
import { assertLocalOnlyEgress, formatLocalOnlyBinding, initLocalOnlyPolicy } from "./local-only-policy.mjs";
import { createProviderErrorHandler } from "./provider-error-diagnostics.mjs";
import { createReasoningOutputBudget } from "./reasoning-output-budget.mjs";
import { adaptToolDefinition } from "./tool-definition.mjs";
import { createTools, tool } from "./tools.mjs";
import { createSchemaGatedTools } from "./tool-schema.mjs";
import { desktopProfileTool } from "./desktop-profile.mjs";
import { createTtsrHooks, isPluginGreetingEnabled } from "./ttsr.mjs";
import { createRootSessionGreetingGate, useV2VersionMetadata } from "./root-session-greeting-gate.mjs";
import { isAcpServer, isHeadless } from "./proxy-lifecycle.mjs";
import { createV2McpActivationTool, createV2McpRuntime } from "./v2-mcp-adapter.mjs";
import {
  loadV2PrimaryProfiles,
  registerV2ManagedDirectoryPermissions,
  registerV2PrimaryProfiles,
} from "./v2-agent-profiles.mjs";
import {
  loadV2CustomPrimaryProfiles,
  registerV2CustomPrimaryProfiles,
} from "./v2-custom-primary-profiles.mjs";
import { registerV2ModelBudget } from "./v2-context-budget.mjs";
import { applyV2PermissionEvaluation } from "./v2-permission-evaluation.mjs";
import { registerV2SubagentProfiles } from "./v2-subagent-profiles.mjs";
import { annotateResearchLaunch, createChildLineage, routeV2Research } from "./v2-subagent-routing.mjs";
import { registerV2OnDemandMcpAgents } from "./v2-on-demand-mcp-agents.mjs";
import { createV2ProviderAuthRuntime } from "./v2-provider-auth.mjs";
import { bindV2RoutePolicy, createV2RemoteRouteGuard } from "./v2-route-policy.mjs";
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

/**
 * Return the released V2 descriptor: Plugin.define in SDK 2.0.3 is identity.
 * The host supplies the context; importing that SDK solely for identity pulls
 * in an unnecessary npm-fetch dependency graph (GH#33467).
 */
export function defineAidevopsV2Adapter(setup) {
  if (typeof setup !== "function") throw new TypeError("OpenCode V2 adapter setup must be a function");
  return { id: "aidevops", setup };
}

async function disposeAidevopsV2({ stopEvents, boundedOperationManager, mcpRuntime, registrations, releaseObservability, dbActivityHeartbeat, sessionBus, providerAuth, releaseBundleLease, handoff = false }) {
  providerAuth?.cacheKeepalive.dispose();
  await stopEvents?.().catch(() => {});
  // GH#35898: a disposed instance must not leave a stale idle heartbeat.
  dbActivityHeartbeat?.remove();
  // t18888/GH#43281: stop polling, capture same-process reload handoff, and withdraw presence.
  sessionBus?.dispose({ handoff });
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
  releaseBundleLease?.();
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

function safeCwd() {
  try {
    return process.cwd();
  } catch {
    return HOME;
  }
}

export async function setupAidevopsV2(ctx) {
  const initializedAtMs = Date.now();
  const directory = String(ctx.location?.directory || safeCwd());
  const worktree = String(ctx.location?.project?.directory || directory);
  const registrations = [];

  // GH#43457: enforce remote-interactive directory/overlay boundaries before
  // console routing, health probes, bundle leases, observability sqlite3, or
  // MCP setup so mismatched locations fail fast without leaking handles.
  const conversation = loadTeamInterfaceConversation(process.env, AGENTS_DIR, {
    pluginEntryPath: PLUGIN_ENTRY_PATH,
    repositoryDir: directory,
  });
  const sessionMcpNames = replyChannelSessionMcps(conversation);
  let releaseBundleLease;
  let releaseObservability;
  let mcpRuntime;
  let boundedOperationManager;
  let stopEvents;
  let dbActivityHeartbeat;
  let sessionBus;
  let providerAuth;
  try {
    installPluginConsoleRouter({
      logPath: join(LOGS_DIR, "opencode-plugin.log"),
      debug: process.env.AIDEVOPS_PLUGIN_DEBUG === "1",
    });
    recordPluginHealthStage("imported", { runtime: "v2" });
    releaseBundleLease = retainPluginBundleHandle(MODULE_AGENTS_DIR);
    const runtimeVersion = hostRuntimeVersion(ctx);
    releaseObservability = observabilityRelease(initObservability({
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
    mcpRuntime = createV2McpRuntime(ctx, WORKSPACE_DIR, {
      repositoryDir: directory,
      onUserMcpsChanged: () => ctx.agent.reload?.(),
      // GH#42799: the Buzz reply-channel server is session-owned, never on demand.
      sessionMcpNames,
    });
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
      tui: client.tui,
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
      if (process.env.AIDEVOPS_SESSION_ORIGIN !== "triage") {
        tools.aidevops_desktop_profile = desktopProfileTool(tool);
      }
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
    const remoteRouteGuard = createV2RemoteRouteGuard({ assertRoute, ctx, remoteInteractive });
    const permissionBroker = createPermissionBroker({
      isHeadless,
      isRemoteInteractive: () => remoteInteractive,
      projectRoot: directory,
    });
    providerAuth = createV2ProviderAuthRuntime({ tui: client.tui });
    // Terminal title status is owned by the V2 TUI entrypoint (v2-plugin/tui.mjs):
    // this service process has no reliable terminal and must not write titles.

    const primaries = createPrimaryRefresh(() => {
      const primary = loadV2PrimaryProfiles(ACTIVE_AGENTS_DIR);
      const custom = loadV2CustomPrimaryProfiles(AGENTS_DIR, primary,
        { restricted: isRestrictedConversation(conversation) });
      return { primary, custom };
    }, ctx.agent.reload && (() => ctx.agent.reload()));
    const modelRouting = loadModelRouting([
      process.env.AIDEVOPS_MODEL_ROUTING_TABLE,
      join(AGENTS_DIR, "custom", "configs", "model-routing-table.json"),
      join(AGENTS_DIR, "configs", "model-routing-table.json"),
    ]);
    const canOfferReceipt = Boolean(baseTools.aidevops_objective_receipt) && !isHeadless();
    let managedResearch = false;
    await register(registrations, ctx.agent.transform((editor) => {
      // Re-read the deployed policy on native reload, not just at plugin setup.
      const { primary, custom } = primaries.profiles(editor);
      registerV2PrimaryProfiles(editor, primary);
      registerV2CustomPrimaryProfiles(editor, custom);
      const existing = editor.get("research-only");
      registerV2SubagentProfiles(editor, { agentsDir: AGENTS_DIR, routing: modelRouting });
      managedResearch = !existing && Boolean(editor.get("research-only")) && !isRestrictedConversation(conversation);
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
    const catalogSnapshot = createV2CatalogSnapshot();
    const reasoningOutputBudget = createReasoningOutputBudget({ log: qualityLog });
    const modelRegistration = registerV2ModelBudget(ctx, catalogSnapshot);
    if (modelRegistration) await register(registrations, modelRegistration);

    await register(registrations, ctx.tool.transform((editor) => {
      // Schema-gated baseTools is empty when schemas are unavailable.
      addV1ToolsToV2Editor(editor, baseTools, tool.schema, { directory, worktree });
      editor.update("bash", (definition) => adaptToolDefinition({ toolID: "bash" }, definition));
      editor.update("grep", (definition) => adaptToolDefinition({ toolID: "grep" }, definition));
      // Native OpenCode 2 shell: recommend the bounded path only when registered
      // and interactive (the tool is absent or restricted otherwise).
      editor.update("shell", (definition) => adaptToolDefinition({
        toolID: "shell", boundedOperation: Boolean(baseTools.aidevops_bounded_operation) && !isHeadless(),
      }, definition));
      editor.update("apply_patch", (definition) => adaptToolDefinition({ toolID: "apply_patch" }, definition));
    }));

    // GH#43224: sessions stay at their launch directory; a root session whose
    // linked worktree was removed returns to the canonical checkout.
    const getSessionInfo = (sessionID) => ctx.session.get({ sessionID });
    const sessionRootRecovery = createSessionRootRecovery({
      getSession: getSessionInfo,
      moveSession: (input) => ctx.session.move(input),
      projectDirectory: worktree,
      isHeadless,
      log: qualityLog,
    });

    await register(registrations, ctx.tool.hook("execute.before", async (event) => {
      void checkVersionDrift();
      const input = v1HookInput(event);
      const output = { args: event.input || {} };
      enforceConversationPathAccess(event.tool, output.args, conversation);
      await assertSessionMoveAllowed(event, { getSession: getSessionInfo, fallbackDirectory: directory });
      permissionBroker.recordToolCall(input, output);
      await toolExecuteBefore(input, output);
      event.input = output.args;
      if (event.tool === "subagent") {
        await routeV2Research(event, { ctx, routing: modelRouting, policy: localOnlyPolicy,
          assertRoute, managed: managedResearch, log: qualityLog });
      }
      // t18905: after the gates, so only tools that will run are published.
      sessionBus.toolBefore(event);
      providerAuth.cacheKeepalive.toolStarted(event.sessionID, event.id);
      await sessionRootRecovery.toolBefore(event);
    }));
    await register(registrations, ctx.tool.hook("execute.after", async (event) => {
      providerAuth.cacheKeepalive.toolFinished(event.sessionID, event.id);
      const output = legacyToolOutput(event.result || {});
      // t18888: before quality hooks, so output scrubbing also covers peer messages.
      sessionBus.toolAfter(event, output);
      if (canOfferReceipt && managedResearch) {
        annotateResearchLaunch(event, output, objectiveForLaunch);
      }
      const input = v1HookInput(event);
      if (isWorkerRecoveryRead(event)) input.workerRecoveryRead = true;
      await toolExecuteAfter(input, output);
      if (event.status === "completed") applyLegacyToolOutput(event.result, output);
      await sessionRootRecovery.toolAfter(event);
    }));
    await register(registrations, ctx.shell.hook("create.before", async (event) => {
      await shellEnvHook(v1HookInput(event), event);
    }));
    // GH#35189: record each user prompt verbatim; replay hidden turns, with
    // recent images, in front of the compaction checkpoint.
    const compactionReplay = createV2CompactionReplay({
      storeDir: join(WORKSPACE_DIR, "compaction-replay"),
      directory,
      hostVersion: runtimeVersion,
      qualityLog,
    });
    const notifySubmission = createSubmissionNotice(directory, isHeadless(), isRestrictedConversation(conversation));
    await register(registrations, ctx.session.hook("prompt", async (event) => {
      await sessionRootRecovery.prompt(event);
      await primaries.prompt(async () => (await getSessionInfo(event.sessionID)).agent);
      compactionReplay.recordPrompt(event);
      // t18888: after the verbatim record, deliver pending session-bus messages
      // with this turn (V2 has no synthetic user-message parts).
      await sessionBus.prompt(event);
      notifySubmission(event);
    }));
    // Released 2.0.3 dispatches these hooks separately on the base transcript.
    // Keep framework transformations identical before adding compaction's tail.
    const transformContext = async (event, { includeSteering = false, compaction = false } = {}) => {
      await remoteRouteGuard.assertEvent(event, { compaction });
      assertLocalOnlyEgress(localOnlyPolicy, event, "context", logLocalOnly);
      compactionLoopGuard.repairContext(event);
      compactionReplay.inject(event);
      const input = v1HookInput(event);
      const modelRef = input.model.providerID && input.model.modelID
        && !input.model.modelID.startsWith(`${input.model.providerID}/`)
        ? `${input.model.providerID}/${input.model.modelID}`
        : input.model.modelID;
      sessionModels.remember(event.sessionID, modelRef);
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
      rewriteSessionMoveHint(legacy.system);
      legacy.system.push("OpenCode 2: if TodoWrite is unavailable, keep a short numbered task list in your responses and update it as work progresses. The Code Mode catalogue is partial; find unlisted aidevops tools with search({ namespace: \"aidevops\" }) before concluding they are unavailable.");
      try {
        applyImageSizeGuard(legacy, qualityLog);
      } catch (error) {
        qualityLog("WARN", `V2 image guard skipped: ${error.message}`);
      }
      if (isRemoteInteractiveConversation(conversation)) {
        appendConversationSystemContext(legacy, conversation, {
          buzzToolsAvailable: sessionMcpNames.every((name) => mcpRuntime.hasSessionMcp(name)),
        });
      }
      replaceSystemParts(event, legacy.system);
      event.messages = legacy.messages;
    };
    const cacheMonitor = createOpenAICacheMonitor(directory);
    const harness = createHarnessMonitor();
    await register(registrations, ctx.session.hook("context", async (event) => {
      await transformContext(event, { includeSteering: true });
      applyV2ReasoningOutputBudget(event, reasoningOutputBudget, catalogSnapshot);
      harness.capture(event, primaries.managed(event.agent));
      cacheMonitor.capture(event);
    }));
    await register(registrations, ctx.session.hook("compaction", async (event) => {
      await transformContext(event, { includeSteering: false, compaction: true });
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
      await remoteRouteGuard.assertEvent(event);
      assertLocalOnlyEgress(localOnlyPolicy, event, "http", logLocalOnly);
      await providerAuth.httpRequest(event);
      assertLocalOnlyEgress(localOnlyPolicy, event, "http", logLocalOnly);
      cacheMonitor.route(event);
    }));
    await register(registrations, ctx.session.hook("http.response", providerAuth.httpResponse));
    // Older V2 hosts do not expose WebSocket handshakes. Context evidence
    // still works there; absent affinity is unknown rather than unchanged.
    try {
      await register(registrations, ctx.session.hook("experimental.ws.handshake", cacheMonitor.route));
    } catch { /* optional on older hosts */ }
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

    const observe = createV2Observer({
      childLineage: createChildLineage(modelRouting), handleEvent, cacheMonitor, harness,
      resolveSessionModel: (sessionID) => sessionModels.resolve(sessionID),
    });
    const providerErrorHandler = createProviderErrorHandler({ client, isHeadless,
      policy: localOnlyPolicy, resolveSessionModel: (sessionID) => sessionModels.resolve(sessionID) });
    // GH#35898: busy/idle heartbeat for the OpenCode DB archive idle gate
    // (GH#35517). Without it, V2-held DBs fail closed and are never archived.
    const heartbeat = installDbActivityHeartbeat();
    dbActivityHeartbeat = heartbeat;
    stopEvents = await startEventLoop(ctx, async (input) => {
      await Promise.all([
        observe(input.event),
        Promise.resolve(remoteRouteGuard.handleEvent(input.event)),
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
    // GH#43281: restore owned root session presence across in-process V2 reloads.
    await sessionBus.rehydrate();
    recordPluginHealthStage("factory_initialized", {
      runtime: "v2",
      remoteInteractive,
      tools: Object.keys(baseTools).length,
      capabilities: OPENCODE_V2_CAPABILITIES,
    });

    return async () => {
      recordPluginHealthStage("factory_disposed", { runtime: "v2", remoteInteractive });
      await disposeAidevopsV2({ stopEvents, boundedOperationManager, mcpRuntime, registrations, releaseObservability, dbActivityHeartbeat, sessionBus, providerAuth, releaseBundleLease, handoff: true });
    };
  } catch (error) {
    await disposeAidevopsV2({ stopEvents, boundedOperationManager, mcpRuntime, registrations, releaseObservability, dbActivityHeartbeat, sessionBus, providerAuth, releaseBundleLease });
    throw error;
  }
}

export const AidevopsV2Plugin = defineAidevopsV2Adapter(setupAidevopsV2);
export default AidevopsV2Plugin;
