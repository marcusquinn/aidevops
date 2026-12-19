// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

import { homedir } from "node:os";
import { join, resolve } from "node:path";

function shellQuote(value) {
  return `'${String(value).replace(/'/g, "'\\''")}'`;
}

function isV2Runtime(env = process.env, options = {}) {
  return options?.runtime === "v2" || env?.AIDEVOPS_OPENCODE_PROFILE === "v2";
}

function v2AuthCommand(name, env, options) {
  // GH#43329: OpenCode V2 uses the isolated `opencode2` shim, which owns
  // XDG_DATA_HOME and ignores caller XDG_DATA_HOME unless --standalone or
  // AIDEVOPS_OPENCODE_V2_DATA_HOME is set.
  const home = options.home || env?.HOME || homedir();
  const defaultV2DataHome = join(home, ".aidevops", "runtimes", "opencode-v2", "data");
  const configuredV2DataHome = env?.AIDEVOPS_OPENCODE_V2_ROOT
    ? join(env.AIDEVOPS_OPENCODE_V2_ROOT, "data")
    : defaultV2DataHome;
  const defaultXdgDataHome = join(home, ".local", "share");
  const explicitV2Data = env?.AIDEVOPS_OPENCODE_V2_DATA_HOME || "";
  const rawDataHome = explicitV2Data || env?.XDG_DATA_HOME || "";
  const resolvedDataHome = rawDataHome ? resolve(rawDataHome) : "";
  const isSharedUserDataHome = !explicitV2Data && resolvedDataHome === resolve(defaultXdgDataHome);
  const matchesBothDefaults = resolvedDataHome === resolve(defaultV2DataHome)
    && resolvedDataHome === resolve(configuredV2DataHome);
  if (rawDataHome && !isSharedUserDataHome && !matchesBothDefaults) {
    return `AIDEVOPS_OPENCODE_V2_DATA_HOME=${shellQuote(rawDataHome)} opencode2 mcp auth ${name}`;
  }
  return `opencode2 mcp auth ${name}`;
}

/**
 * The login command for the credential store this OpenCode process reads.
 * Built only from the registry-approved name and the process environment,
 * never from status-entry detail.
 */
export function mcpAuthCommand(name, env = process.env, options = {}) {
  if (isV2Runtime(env, options)) {
    return v2AuthCommand(name, env, options);
  }
  const dataHome = env?.XDG_DATA_HOME;
  return dataHome ? `XDG_DATA_HOME=${shellQuote(dataHome)} opencode mcp auth ${name}` : `opencode mcp auth ${name}`;
}

export class McpNeedsAuthError extends Error {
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
