// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

import { ok as assert } from "node:assert/strict";
import {
  chmodSync,
  existsSync,
  lstatSync,
  mkdirSync,
  readFileSync,
  readdirSync,
  realpathSync,
  renameSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { basename, dirname, isAbsolute, join, relative, resolve } from "node:path";
import { assertLocalOnlyMcp } from "./local-only-policy.mjs";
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

/**
 * The login command for the credential store this OpenCode process reads.
 * Built only from the registry-approved name and the process environment,
 * never from status-entry detail.
 */
export function mcpAuthCommand(name, env = process.env) {
  const dataHome = env.XDG_DATA_HOME;
  return dataHome ? `XDG_DATA_HOME=${shellQuote(dataHome)} opencode mcp auth ${name}` : `opencode mcp auth ${name}`;
}

class McpNeedsAuthError extends Error {
  constructor(name, status, env) {
    const detail = status === "needs_client_registration"
      ? "needs OAuth client registration that OpenCode could not complete automatically"
      : "needs an OAuth login for this session's credential store";
    super(`MCP ${name} ${detail} (status ${status}). Run in a terminal, then connect again: ${mcpAuthCommand(name, env)}`);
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
    status = MCP_STATUS_VALUES.has(statusEntry?.status) ? statusEntry.status : "unknown";
    if (status === "connected") return;
    assert(!MCP_AUTH_STATUSES.has(status), new McpNeedsAuthError(name, status, options.env || process.env));
    assert(!["error", "failed"].includes(status), new McpFailedStatusError(status, phase));
    await pause(pollIntervalMs);
  } while (Date.now() < deadline);

  throw new Error(`MCP did not become ready (last status: ${status})`);
}

async function recoverFailedConnection(name, options, statusError) {
  assert(
    typeof options.client?.disconnect === "function",
    new Error(
      `${statusError.message}; bounded reset unavailable because OpenCode does not expose MCP disconnect in this runtime.`,
    ),
  );

  try {
    await callLifecycle("disconnect", name, options);
  } catch (error) {
    const message = error instanceof Error ? error.message : String(error);
    throw new Error(`${statusError.message}; bounded reset disconnect failed: ${message}`);
  }

  try {
    await callLifecycle("connect", name, options);
  } catch (error) {
    const message = error instanceof Error ? error.message : String(error);
    throw new Error(`${statusError.message}; bounded reset reconnect failed: ${message}`);
  }

  try {
    await waitForConnection(name, options, "post-reset activation");
  } catch (error) {
    const message = error instanceof Error ? error.message : String(error);
    throw new Error(`${statusError.message}; ${message} after one bounded reset`);
  }
}

function managedWorkspace(name, options) {
  return options.managedWorkspaces?.[name] || null;
}

function projectedPhysicalPath(targetPath) {
  const missingSegments = [];
  let cursor = resolve(targetPath);
  while (!existsSync(cursor)) {
    const parent = dirname(cursor);
    if (parent === cursor) break;
    missingSegments.unshift(basename(cursor));
    cursor = parent;
  }
  return resolve(realpathSync(cursor), ...missingSegments);
}

function pathIsWithin(parentPath, candidatePath) {
  const relativePath = relative(parentPath, candidatePath);
  return relativePath === "" || (!relativePath.startsWith("..") && !isAbsolute(relativePath));
}

function validateWorkspaceBoundary(workspace) {
  const physicalTempRoot = projectedPhysicalPath(workspace.tempRoot);
  const physicalWorkspace = projectedPhysicalPath(workspace.directory);
  assert(
    pathIsWithin(physicalTempRoot, physicalWorkspace),
    "managed MCP workspace escapes its temporary root",
  );
  assert(
    !workspace.repositoryDir
      || !pathIsWithin(projectedPhysicalPath(workspace.repositoryDir), physicalWorkspace),
    "managed MCP workspace resolves inside the repository",
  );
}

function validateOwnedWorkspace(workspace) {
  const stats = lstatSync(workspace.directory);
  assert(
    stats.isDirectory() && !stats.isSymbolicLink(),
    "managed MCP workspace is not a regular directory",
  );
  const markerStats = lstatSync(workspace.markerPath);
  assert(
    markerStats.isFile() && !markerStats.isSymbolicLink(),
    "managed MCP workspace marker is not a regular file",
  );
  assert(
    readFileSync(workspace.markerPath, "utf8") === workspace.markerToken,
    "managed MCP workspace ownership marker does not match",
  );
}

const TOOL_GENERATED_ENTRY = ".playwright-mcp";
const STALE_WORKSPACE_MS = 3 * 24 * 60 * 60 * 1000;

function hasOnlyToolGeneratedEntries(directory) {
  return readdirSync(directory).every((entry) => {
    if (entry !== TOOL_GENERATED_ENTRY) return false;
    const stats = lstatSync(join(directory, entry));
    return stats.isDirectory() && !stats.isSymbolicLink();
  });
}

/** GH#43192: best-effort removal of old sibling session workspaces. */
function collectStaleWorkspaces(workspace) {
  try {
    const parent = dirname(workspace.directory);
    const self = basename(workspace.directory);
    if (basename(parent) !== "playwright") return;
    for (const entry of readdirSync(parent)) {
      if (!entry.startsWith("session-") || entry === self) continue;
      const candidate = join(parent, entry);
      try {
        const stats = lstatSync(candidate);
        if (!stats.isDirectory() || stats.isSymbolicLink()) continue;
        if (Date.now() - stats.mtimeMs < STALE_WORKSPACE_MS) continue;
        rmSync(candidate, { recursive: true, force: true });
      } catch { /* best effort */ }
    }
  } catch { /* best effort */ }
}

function prepareManagedWorkspace(workspace) {
  let newlyOwned = false;
  validateWorkspaceBoundary(workspace);
  collectStaleWorkspaces(workspace);
  if (!existsSync(workspace.directory)) {
    mkdirSync(workspace.directory, { recursive: true, mode: 0o700 });
    newlyOwned = true;
  } else {
    const stats = lstatSync(workspace.directory);
    assert(
      stats.isDirectory() && !stats.isSymbolicLink(),
      "managed MCP workspace is not a regular directory",
    );
  }
  validateWorkspaceBoundary(workspace);
  chmodSync(workspace.directory, 0o700);
  if (!existsSync(workspace.markerPath)) {
    // GH#43192: a workspace left by a failed disconnect holds only tool logs.
    // The directory name is unique to this session, so adopt it when so.
    assert(
      hasOnlyToolGeneratedEntries(workspace.directory),
      "managed MCP workspace is non-empty without an ownership marker",
    );
    writeFileSync(workspace.markerPath, workspace.markerToken, { flag: "wx", mode: 0o600 });
    newlyOwned = true;
  }
  validateOwnedWorkspace(workspace);
  return newlyOwned;
}

function cleanupManagedWorkspace(workspace) {
  if (!existsSync(workspace.directory)) return;
  validateWorkspaceBoundary(workspace);
  if (!existsSync(workspace.markerPath)) {
    // GH#43192: idempotent cleanup; only tool-generated logs may be discarded.
    const stats = lstatSync(workspace.directory);
    if (stats.isDirectory() && !stats.isSymbolicLink() && hasOnlyToolGeneratedEntries(workspace.directory)) {
      rmSync(workspace.directory, { recursive: true, force: true });
    }
    return;
  }
  validateOwnedWorkspace(workspace);
  const physicalWorkspace = realpathSync(workspace.directory);
  const physicalTempRoot = projectedPhysicalPath(workspace.tempRoot);
  assert(
    pathIsWithin(physicalTempRoot, physicalWorkspace),
    "managed MCP workspace physical path escapes its temporary root",
  );
  const cleanupSuffix = workspace.markerToken.replace(/[^a-zA-Z0-9._-]/g, "-");
  const quarantine = `${physicalWorkspace}.cleanup-${cleanupSuffix}`;
  assert(!existsSync(quarantine), "managed MCP cleanup quarantine already exists");
  renameSync(physicalWorkspace, quarantine);
  const quarantinedWorkspace = {
    ...workspace,
    directory: quarantine,
    markerPath: join(quarantine, basename(workspace.markerPath)),
  };
  validateOwnedWorkspace(quarantinedWorkspace);
  rmSync(quarantine, { recursive: true, force: true });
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
  try {
    await callLifecycle("connect", name, options);
    await waitForInitialConnection(name, options);
  } catch (error) {
    const cleanupError = cleanupAfterFailedConnect(workspace, cleanupOnFailure);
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
