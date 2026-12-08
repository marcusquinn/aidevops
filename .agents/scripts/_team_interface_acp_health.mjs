// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn
// Argument parsing and pre-turn cwd/bundle health checks for team-interface-acp-cwd-proxy.mjs (GH#42087).

import {constants, accessSync, lstatSync, realpathSync} from "node:fs";
import path from "node:path";

export const DEFAULT_BUZZ_CLI = "/Applications/Buzz.app/Contents/MacOS/buzz";
export const RESTART_REQUIRED_CODE = -32001;

const USAGE =
  "usage: team-interface-acp-cwd-proxy.mjs --cwd ABSOLUTE_PATH " +
  "[--agents-link ABSOLUTE_PATH] [--buzz-cli ABSOLUTE_PATH | --no-publish] -- COMMAND [ARGS...]";
const UNSUPPORTED_OPTION = "ACP proxy received an unsupported option";

function validateExecutable(configuredPath, label) {
  if (!path.isAbsolute(configuredPath)) {
    throw new Error(`${label} must be absolute`);
  }
  const metadata = lstatSync(configuredPath);
  if (!metadata.isFile() || metadata.isSymbolicLink()) {
    throw new Error(`${label} must be a non-symlink regular file`);
  }
  const executable = realpathSync(configuredPath);
  if (executable !== path.resolve(configuredPath)) {
    throw new Error(`${label} must already be canonical`);
  }
  accessSync(executable, constants.X_OK);
  return executable;
}

function validateCanonicalDirectory(configuredCwd) {
  if (!configuredCwd) throw new Error(USAGE);
  if (!path.isAbsolute(configuredCwd)) throw new Error("ACP proxy cwd must be absolute");
  const metadata = lstatSync(configuredCwd);
  if (!metadata.isDirectory() || metadata.isSymbolicLink()) {
    throw new Error("ACP proxy cwd must be a non-symlink directory");
  }
  const cwd = realpathSync(configuredCwd);
  if (cwd !== path.resolve(configuredCwd)) {
    throw new Error("ACP proxy cwd must already be canonical");
  }
  return cwd;
}

function safeRealpath(targetPath) {
  try {
    return realpathSync(targetPath);
  } catch {
    return null;
  }
}

function consumeOption(argumentsList, index, separator, state) {
  const flag = argumentsList[index];
  if (flag === "--no-publish") {
    if (state.noPublish || state.buzzCliArg !== null) throw new Error(UNSUPPORTED_OPTION);
    state.noPublish = true;
    return index;
  }
  const hasValue = index + 1 < separator;
  const value = hasValue ? argumentsList[index + 1] : null;
  if (flag === "--cwd") {
    if (state.configuredCwd !== null || !hasValue) throw new Error(USAGE);
    state.configuredCwd = value;
    return index + 1;
  }
  if (flag === "--agents-link") {
    if (state.agentsLink !== null || !hasValue) throw new Error(USAGE);
    state.agentsLink = value;
    return index + 1;
  }
  if (flag === "--buzz-cli") {
    if (state.buzzCliArg !== null || state.noPublish || !hasValue) {
      throw new Error(UNSUPPORTED_OPTION);
    }
    state.buzzCliArg = value;
    return index + 1;
  }
  throw new Error(UNSUPPORTED_OPTION);
}

export function parseArguments(argumentsList) {
  const separator = argumentsList.indexOf("--");
  if (separator < 2 || argumentsList.length < separator + 2) {
    throw new Error(USAGE);
  }
  const state = {configuredCwd: null, agentsLink: null, buzzCliArg: null, noPublish: false};
  for (let i = 0; i < separator; i += 1) {
    i = consumeOption(argumentsList, i, separator, state);
  }
  const cwd = validateCanonicalDirectory(state.configuredCwd);
  if (state.agentsLink !== null && !path.isAbsolute(state.agentsLink)) {
    throw new Error("ACP proxy agents-link must be absolute");
  }
  return {
    agentsLink: state.agentsLink,
    buzzCli: state.noPublish
      ? null
      : validateExecutable(state.buzzCliArg ?? DEFAULT_BUZZ_CLI, "Buzz CLI"),
    command: argumentsList[separator + 1],
    commandArguments: argumentsList.slice(separator + 2),
    cwd,
    initialAgentsRealpath: state.agentsLink ? safeRealpath(state.agentsLink) : null,
  };
}

export function detectRestartReason(runtime) {
  try {
    const metadata = lstatSync(runtime.cwd);
    if (!metadata.isDirectory() || metadata.isSymbolicLink() || realpathSync(runtime.cwd) !== runtime.cwd) {
      return {reason: "cwd_missing", message: "ACP worktree directory is no longer valid; restart required"};
    }
  } catch {
    return {reason: "cwd_missing", message: "ACP worktree directory disappeared; restart required"};
  }
  if (runtime.agentsLink && runtime.initialAgentsRealpath) {
    const currentAgents = safeRealpath(runtime.agentsLink);
    if (!currentAgents || currentAgents !== runtime.initialAgentsRealpath) {
      return {reason: "runtime_updated", message: "aidevops runtime bundle updated; restart required"};
    }
  }
  return null;
}

export function formatRestartError(message, stale) {
  return JSON.stringify({
    jsonrpc: message.jsonrpc || "2.0",
    id: message.id,
    error: {
      code: RESTART_REQUIRED_CODE,
      message: stale.message,
      data: {restartRequired: true, reason: stale.reason},
    },
  });
}
