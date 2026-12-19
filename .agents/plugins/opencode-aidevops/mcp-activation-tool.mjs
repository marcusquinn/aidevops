// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

import { ok as assert } from "node:assert/strict";
import { chmodSync, mkdirSync } from "node:fs";
import { homedir } from "node:os";
import { join, resolve } from "node:path";
import { assertLocalOnlyMcp } from "./local-only-policy.mjs";
import {
  lstatIfExists,
  validateOwnedWorkspace,
  validateWorkspaceBoundary,
} from "./mcp-workspace-boundary.mjs";
import {
  adoptUnmarkedWorkspace,
  cleanupManagedWorkspace,
  collectStaleWorkspaces,
  ensureTmpContainerMarkers,
} from "./mcp-workspace-recovery.mjs";
import { resolveMcpActivationAgent } from "./user-mcp-on-demand.mjs";

export { enforceManagedMcpArtifactPath } from "./mcp-artifact-path.mjs";

const MCP_DIAGNOSTIC_UNAVAILABLE =
  "diagnostic unavailable; use the documented secure CLI diagnostic path";
// GH#40451: OpenCode reports OAuth remotes without a usable login as
// needs_auth / needs_client_registration. Waiting cannot fix either.
const MCP_AUTH_STATUSES = new Set(["needs_auth", "needs_client_registration"]);
const MCP_STATUS_VALUES = new Set(["connected", "connecting", "disabled", "error", "failed", ...MCP_AUTH_STATUSES]);

function safeMcpStatusDiagnostic() {
  // The OpenCode SDK currently types the /mcp response as unknown. Until it
  // exposes a finite structured error code, every status-entry detail remains
  // untrusted and must stay out of user-visible activation results.
  return MCP_DIAGNOSTIC_UNAVAILABLE;
}

class McpFailedStatusError extends Error {
  constructor(status, phase) {
    super(`MCP entered ${status} status during ${phase}; ${safeMcpStatusDiagnostic()}`);
    this.name = "McpFailedStatusError";
  }
}

function shellQuote(value) {
  return `'${String(value).replace(/'/g, "'\\''")}'`;
}

function isV2Runtime(env = process.env, options = {}) {
  return options?.runtime === "v2" || env?.AIDEVOPS_OPENCODE_PROFILE === "v2";
}

/**
 * The login command for the credential store this OpenCode process reads.
 * Built only from the registry-approved name and the process environment,
 * never from status-entry detail.
 */
export function mcpAuthCommand(name, env = process.env, options = {}) {
  if (isV2Runtime(env, options)) {
    // GH#43329: OpenCode V2 uses the isolated `opencode2` shim, which owns
    // XDG_DATA_HOME and ignores caller XDG_DATA_HOME unless --standalone or
    // AIDEVOPS_OPENCODE_V2_DATA_HOME is set.
    const home = options.home || env?.HOME || homedir();
    const defaultV2DataHome = join(home, ".aidevops", "runtimes", "opencode-v2", "data");
    const defaultXdgDataHome = join(home, ".local", "share");
    const explicitV2Data = env?.AIDEVOPS_OPENCODE_V2_DATA_HOME || "";
    const rawDataHome = explicitV2Data || env?.XDG_DATA_HOME || "";
    const resolvedDataHome = rawDataHome ? resolve(rawDataHome) : "";
    const isSharedUserDataHome = !explicitV2Data && resolvedDataHome === resolve(defaultXdgDataHome);
    if (rawDataHome && !isSharedUserDataHome && resolvedDataHome !== resolve(defaultV2DataHome)) {
      return `AIDEVOPS_OPENCODE_V2_DATA_HOME=${shellQuote(rawDataHome)} opencode2 mcp auth ${name}`;
    }
    return `opencode2 mcp auth ${name}`;
  }
  const dataHome = env?.XDG_DATA_HOME;
  return dataHome ? `XDG_DATA_HOME=${shellQuote(dataHome)} opencode mcp auth ${name}` : `opencode mcp auth ${name}`;
}

class McpNeedsAuthError extends Error {
  constructor(name, status, env, options = {}) {
    const detail = status === "needs_client_registration"
      ? "needs OAuth client registration that OpenCode could not complete automatically"
      : "needs an OAuth login for this session's credential store";
    const command = mcpAuthCommand(name, env, options);
    const guidance = isV2Runtime(env, options)
      ? `Sign in via /mcps in OpenCode (paste the callback redirect URL there if your browser is remote) or run in a terminal, then connect again: ${command}`
      : `Run in a terminal, then connect again: ${command}`;
    super(`MCP ${name} ${detail} (status ${status}). ${guidance}`);
    this.name = "McpNeedsAuthError";
  }
}

function lifecycleRequest(name, options) {
  return {
    path: { name },
    ...(options.directory ? { query: { directory: options.directory } } : {}),
  };
}

async function callLifecycle(action, name, options) {
  const method = options.client?.[action];
  assert(
    typeof method === "function",
    new Error(`OpenCode does not expose MCP ${action} in this runtime.`),
  );
  const result = await method.call(options.client, lifecycleRequest(name, options));
  assert(!result?.error, new Error(result?.error?.message || String(result?.error)));
}

async function waitForConnection(name, options, phase) {
  const statusMethod = options.client?.status;
  if (typeof statusMethod !== "function") return;

  const request = options.directory ? { query: { directory: options.directory } } : {};
  const deadline = Date.now() + (options.connectTimeoutMs || 30_000);
  const pollIntervalMs = options.pollIntervalMs || 500;
  const pause = options.pause
    || ((milliseconds) => new Promise((resolve) => setTimeout(resolve, milliseconds)));
  let status = "unknown";
  do {
    const result = await statusMethod.call(options.client, request);
    assert(!result?.error, new Error(result?.error?.message || String(result?.error)));
    const payload = result?.data ?? result;
    const statusEntry = payload?.[name];
    const rawStatus = typeof statusEntry === "string" ? statusEntry : statusEntry?.status;
    status = MCP_STATUS_VALUES.has(rawStatus) ? rawStatus : "unknown";
    if (status === "connected") return;
    assert(
      !MCP_AUTH_STATUSES.has(status),
      new McpNeedsAuthError(name, status, options.env || process.env, { runtime: options.runtime }),
    );
    assert(!["error", "failed"].includes(status), new McpFailedStatusError(status, phase));
    await pause(pollIntervalMs);
  } while (Date.now() < deadline);

  throw new Error(`MCP did not become ready (last status: ${status})`);
}

function terminalError(message, terminalNotRunning = true) {
  const error = new Error(message);
  if (terminalNotRunning) error.terminalNotRunning = true;
  return error;
}

function isTerminalNotRunningError(error) {
  return error instanceof McpFailedStatusError
    || error instanceof McpNeedsAuthError
    || error?.terminalNotRunning === true;
}

async function recoverFailedConnection(name, options, statusError) {
  assert(
    typeof options.client?.disconnect === "function",
    terminalError(
      `${statusError.message}; bounded reset unavailable because OpenCode does not expose MCP disconnect in this runtime.`,
    ),
  );

  try {
    await callLifecycle("disconnect", name, options);
  } catch (error) {
    const message = error instanceof Error ? error.message : String(error);
    throw terminalError(`${statusError.message}; bounded reset disconnect failed: ${message}`);
  }

  try {
    await callLifecycle("connect", name, options);
  } catch (error) {
    const message = error instanceof Error ? error.message : String(error);
    throw terminalError(`${statusError.message}; bounded reset reconnect failed: ${message}`);
  }

  try {
    await waitForConnection(name, options, "post-reset activation");
  } catch (error) {
    const message = error instanceof Error ? error.message : String(error);
    throw terminalError(
      `${statusError.message}; ${message} after one bounded reset`,
      isTerminalNotRunningError(error),
    );
  }
}

function managedWorkspace(name, options) {
  return options.managedWorkspaces?.[name] || null;
}

function prepareManagedWorkspace(workspace) {
  let newlyOwned = false;
  validateWorkspaceBoundary(workspace);
  collectStaleWorkspaces(workspace);
  const dirStats = lstatIfExists(workspace.directory);
  if (!dirStats) {
    mkdirSync(workspace.directory, { recursive: true, mode: 0o700 });
    newlyOwned = true;
  } else {
    assert(
      dirStats.isDirectory() && !dirStats.isSymbolicLink(),
      "managed MCP workspace is not a regular directory",
    );
  }
  validateWorkspaceBoundary(workspace);
  ensureTmpContainerMarkers(workspace);
  chmodSync(workspace.directory, 0o700);
  newlyOwned = adoptUnmarkedWorkspace(workspace) || newlyOwned;
  validateOwnedWorkspace(workspace);
  return newlyOwned;
}

function errorMessage(error) {
  return error instanceof Error ? error.message : String(error);
}

async function waitForInitialConnection(name, options) {
  try {
    await waitForConnection(name, options, "initial activation");
  } catch (error) {
    if (!(error instanceof McpFailedStatusError)) throw error;
    await recoverFailedConnection(name, options, error);
  }
}

function cleanupAfterFailedConnect(workspace, cleanupOnFailure) {
  if (!cleanupOnFailure) return "";
  try {
    cleanupManagedWorkspace(workspace);
    return "";
  } catch (error) {
    return `; workspace cleanup failed: ${errorMessage(error)}`;
  }
}

async function connectMcp(name, options, workspace) {
  const cleanupOnFailure = workspace ? prepareManagedWorkspace(workspace) : false;
  let connectAttempted = false;
  try {
    await callLifecycle("connect", name, options);
    connectAttempted = true;
    await waitForInitialConnection(name, options);
  } catch (error) {
    // GH#43192: keep the owned workspace on post-connect readiness timeouts or
    // status-API errors where the MCP server may still be running; deleting it
    // strips .aidevops-mcp-workspace while Playwright continues writing logs.
    const safeToClean = cleanupOnFailure && (!connectAttempted || isTerminalNotRunningError(error));
    const cleanupError = cleanupAfterFailedConnect(workspace, safeToClean);
    throw new Error(`${errorMessage(error)}${cleanupError}`);
  }
}

async function disconnectMcp(name, options, workspace) {
  await callLifecycle("disconnect", name, options);
  if (workspace) cleanupManagedWorkspace(workspace);
}

async function executeMcpActivation(args, context, registryAgents, options) {
  const action = String(args.action || "");
  const name = String(args.name || "");
  // GH#40958: user MCPs are read at execute time because the config hook that
  // discovers them runs after tools are created.
  const expectedAgent = resolveMcpActivationAgent(registryAgents, options.userMcps, name);
  if (!expectedAgent || !["connect", "disconnect"].includes(action)) {
    return "Error: only registry-approved or user-configured MCP activation requests are allowed.";
  }

  // OpenCode v1.18.32 supplies the executing agent in the trusted tool context.
  // A literal @mention is only text and cannot change this identity or its tools.
  if (context?.agent !== expectedAgent) {
    return `Error: MCP ${name} is scoped to the ${expectedAgent} agent; no lifecycle change was made. `
      + `Delegate the ${name} work with the Task tool using subagent_type "${expectedAgent}" when that type is listed; `
      + `otherwise ask the user to select @${expectedAgent} from OpenCode autocomplete to create a structured agent mention. `
      + `Pasting the text @${expectedAgent} into another agent does not switch agents or grant tools.`;
  }

  if (typeof options.client?.[action] !== "function") {
    return `Error: OpenCode does not expose MCP ${action} in this runtime.`;
  }

  const workspace = managedWorkspace(name, options);
  if (action === "connect") assertLocalOnlyMcp(name, undefined, options.directory);
  try {
    if (action === "connect") {
      await connectMcp(name, options, workspace);
    } else {
      await disconnectMcp(name, options, workspace);
    }
  } catch (error) {
    return `Error: MCP ${action} failed for ${name}: ${errorMessage(error)}`;
  }

  return action === "connect"
    ? `Connected MCP ${name} for the ${expectedAgent} agent. Its tools remain scoped to that agent.`
    : `Disconnected MCP ${name}.`;
}

/**
 * Create the bounded MCP activation tool.
 * @param {function} tool
 * @param {object} z
 * @param {{client: object, directory?: string, allowedNames: string[], activationAgents?: object, userMcps?: function, managedWorkspaces?: object, env?: object, connectTimeoutMs?: number, pollIntervalMs?: number, pause?: function}} options
 * @returns {object}
 */
export function createMcpActivationTool(tool, z, options) {
  const registryAgents = new Map((options.allowedNames || []).map((name) => [
    name, options.activationAgents?.[name] || name,
  ]));

  return tool({
    description:
      "Connect or disconnect an MCP server on demand from its activation agent. "
      + "Only registry-approved or user-configured servers are accepted; arbitrary commands and URLs are rejected.",
    args: {
      action: z.enum(["connect", "disconnect"]).describe("MCP lifecycle action"),
      // User-configured names are only known after the config hook, so the
      // schema is an open string; execute() validates against the allowlist.
      name: z.string().describe("Registry-approved or user-configured MCP server name"),
    },
    async execute(args, context) {
      return executeMcpActivation(args, context, registryAgents, options);
    },
  });
}
