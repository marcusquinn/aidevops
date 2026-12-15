// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

// Managed-directory, agent-availability, and public-triage capability guards.

import { appendFileSync, readFileSync, realpathSync } from "fs";
import { homedir, tmpdir } from "os";
import { join, resolve } from "path";
import { execFileSync } from "child_process";
import { resolveExternalReadIsolation } from "./external-read-isolation.mjs";
import {
  applyRemoteInteractiveAgentSelection,
  conversationPermissions,
  conversationTools,
  isRestrictedConversation,
  restrictedConversationAgentMap,
} from "./team-interface-context.mjs";

export { repoWorktreeName, resolveExternalReadIsolation } from "./external-read-isolation.mjs";

const tempDirectories = new Set();

function addTempDirectory(path) {
  const normalized = path.replace(/\/+$/, "");
  if (!normalized) return;
  tempDirectories.add(normalized);
  try {
    tempDirectories.add(realpathSync(normalized));
  } catch {
    // The unresolved path remains a valid, least-privilege fallback.
  }
}

addTempDirectory(tmpdir());
if (process.platform === "darwin") {
  try {
    const darwinTemp = execFileSync("/usr/bin/getconf", ["DARWIN_USER_TEMP_DIR"], { encoding: "utf8" }).trim();
    addTempDirectory(darwinTemp);
  } catch {
    // The configured tmpdir() remains available when getconf is unavailable.
  }
}

const STABLE_MANAGED_EXTERNAL_DIRECTORIES = [
  "~/.aidevops",
  "~/.aidevops/**",
  "~/.config/aidevops",
  "~/.config/aidevops/**",
  "~/.config/opencode/command",
  "~/.config/opencode/command/**",
  "~/.config/opencode/skills",
  "~/.config/opencode/skills/**",
];

function safeRuntimeManagedDirectory(value) {
  if (typeof value !== "string") return "";
  const normalized = value.replace(/\/+$/, "");
  if (!normalized.startsWith("/") || normalized === "/") return "";
  if (/[*?\n\r\0]/.test(normalized)) return "";
  return normalized;
}

function runtimeManagedExternalDirectories(env) {
  const promptDir = safeRuntimeManagedDirectory(env.AIDEVOPS_HEADLESS_PROMPT_DIR);
  return promptDir ? [promptDir, `${promptDir}/**`] : [];
}

const DEFAULT_WORKTREE_BASE = join("~", "Git", "_worktrees");

function physicalPath(path) {
  try {
    return realpathSync(path);
  } catch {
    return path;
  }
}

function registryBases(env, home) {
  const file = env.AIDEVOPS_REPOS_JSON || join(home, ".config", "aidevops", "repos.json");
  try {
    const config = JSON.parse(readFileSync(file, "utf8"));
    return [config?.worktree_base_dir, config?.worktrees_dir];
  } catch {
    return [];
  }
}

function worktreeAliases(value, homes, useDefault = false) {
  if (typeof value !== "string" || !value.startsWith("/") || value.split("/").includes("..")) return [];
  const expanded = resolve(value);
  const physical = physicalPath(expanded);
  // Reject the spelling too when it links to an unsafe directory.
  for (const path of [expanded, physical]) {
    if (!safeRuntimeManagedDirectory(path) || homes.some((home) => home === path || home.startsWith(`${path}/`))) {
      return [];
    }
  }
  const spelling = useDefault ? DEFAULT_WORKTREE_BASE : expanded;
  return physical === expanded ? [spelling] : [spelling, physical];
}

function managedWorktreeBases(env, home = homedir()) {
  const homes = [resolve(home), physicalPath(home)];
  for (const key of ["AIDEVOPS_WORKTREE_BASE_DIR", "AIDEVOPS_WORKTREES_DIR"]) {
    if (!Object.hasOwn(env, key) || (key === "AIDEVOPS_WORKTREES_DIR" && !env[key])) continue;
    const bases = worktreeAliases(env[key], homes);
    if (!bases.length) throw new TypeError(`${key} must be a non-root absolute path`);
    return bases;
  }
  for (const value of registryBases(env, home)) {
    const path = typeof value === "string" && value.startsWith("~/") ? home + value.slice(1) : value;
    const bases = worktreeAliases(path, homes);
    if (bases.length) return bases;
  }
  return worktreeAliases(join(home, DEFAULT_WORKTREE_BASE.slice(2)), homes, true);
}

// GH#41159: with isolation, only this repository's `<name>-*` worktrees are
// allowed instead of the whole worktree base. Default behaviour is unchanged.
export function managedExternalDirectories(env = process.env, isolation = null, home = homedir()) {
  return directoryAllows(env, isolation, managedWorktreeBases(env, home));
}

function directoryAllows(env, isolation, bases) {
  const worktreeRules = bases.flatMap((base) => {
    const path = isolation ? `${base}/${isolation.worktreeName}-*` : base;
    return [path, `${path}/**`];
  });
  return [
    ...STABLE_MANAGED_EXTERNAL_DIRECTORIES,
    ...worktreeRules,
    ...runtimeManagedExternalDirectories(env),
    ...[...tempDirectories].sort().flatMap((path) => [path, `${path}/**`]),
  ];
}

// Deny rules that close the `<name>-*` prefix collision: worktrees of another
// registered repository whose worktree name starts with `<name>-`.
export function isolatedExternalDirectoryDenies(env = process.env, isolation = null, home = homedir()) {
  if (!isolation) return [];
  return directoryDenies(isolation, managedWorktreeBases(env, home));
}

function directoryDenies(isolation, bases) {
  return bases.flatMap((base) => isolation.collidingNames.flatMap((name) => [
    `${base}/${name}-*`,
    `${base}/${name}-*/**`,
  ]));
}

function addManagedDirectoryRules(target, managedRules, staleBases) {
  if (typeof target.permission === "string") {
    const defaultPermission = target.permission;
    target.permission = {
      "*": defaultPermission,
      external_directory: { "*": defaultPermission },
    };
  } else if (!target.permission) {
    target.permission = {};
  }

  const existing = target.permission.external_directory;
  if (existing === "allow") return 0;

  const rules = typeof existing === "string"
    ? { "*": existing }
    : { ...existing };
  for (const base of staleBases) {
    delete rules[base];
    delete rules[`${base}/**`];
  }
  let count = 0;
  for (const [path, action] of managedRules) {
    if (rules[path] !== action) count++;
    // OpenCode uses the last matching rule, so managed exceptions must follow
    // broad user defaults such as `"*": "ask"`, and collision denies must
    // follow the `<name>-*` allow.
    delete rules[path];
    rules[path] = action;
  }
  target.permission.external_directory = rules;
  return count;
}

export function registerManagedDirectoryPermissions(config, env = process.env, options = {}) {
  const isolation = options.isolation !== undefined
    ? options.isolation
    : resolveExternalReadIsolation(options.repositoryDir, env, options.home);
  // Snapshot aliases once so every agent gets matching allows and denies.
  const bases = managedWorktreeBases(env, options.home);
  const staleBases = bases.includes(DEFAULT_WORKTREE_BASE) ? [] : [DEFAULT_WORKTREE_BASE];
  if (isolation) staleBases.push(...bases);
  const managedRules = [
    ...directoryAllows(env, isolation, bases).map((path) => [path, "allow"]),
    ...(isolation ? directoryDenies(isolation, bases) : []).map((path) => [path, "deny"]),
  ];
  let count = addManagedDirectoryRules(config, managedRules, staleBases);
  for (const agent of Object.values(config.agent || {})) {
    count += addManagedDirectoryRules(agent, managedRules, staleBases);
  }
  return count;
}

const PUBLIC_TRIAGE_AGENT_NAME = "triage-review";
const PUBLIC_TRIAGE_SESSION_ORIGIN = "triage";
const FOCUSED_RESEARCH_AGENT_NAME = "research-only";
const FOCUSED_RESEARCH_SESSION_ORIGIN = "ai-research";
const PUBLIC_TRIAGE_BUILTIN_AGENTS = ["build", "plan", "general", "explore"];

// Both origins arrive through the triage-grade headless boundary. The origin
// selects the prompt persona only; each resulting profile is inference-only.
export function enforcePublicTriageIsolation(
  config,
  sessionOrigin = process.env.AIDEVOPS_SESSION_ORIGIN,
) {
  const isolatedAgentName = sessionOrigin === PUBLIC_TRIAGE_SESSION_ORIGIN
    ? PUBLIC_TRIAGE_AGENT_NAME
    : sessionOrigin === FOCUSED_RESEARCH_SESSION_ORIGIN
      ? FOCUSED_RESEARCH_AGENT_NAME
      : "";
  if (!isolatedAgentName) return 0;
  if (!config.agent?.[isolatedAgentName] || config.agent[isolatedAgentName].disable) {
    const boundary = sessionOrigin === PUBLIC_TRIAGE_SESSION_ORIGIN
      ? "Public triage"
      : "Focused research";
    throw new Error(`${boundary} agent profile is unavailable`);
  }

  config.tools = { "*": false };
  config.permission = { "*": "deny" };
  config.mcp = {};
  config.formatter = false;
  config.lsp = false;
  config.share = "disabled";
  config.subagent_depth = 0;
  config.default_agent = isolatedAgentName;

  const isolatedProfile = config.agent[isolatedAgentName];
  config.agent[isolatedAgentName] = {
    ...isolatedProfile,
    mode: "primary",
    tools: { "*": false },
    permission: { "*": "deny" },
  };
  const disabledAgentNames = new Set([
    ...Object.keys(config.agent),
    ...PUBLIC_TRIAGE_BUILTIN_AGENTS,
  ]);
  disabledAgentNames.delete(isolatedAgentName);
  for (const agentName of disabledAgentNames) {
    config.agent[agentName] = { disable: true };
  }
  return 1;
}

export function enforceTeamInterfaceConversationIsolation(config, conversation) {
  if (!isRestrictedConversation(conversation)) return 0;

  config.command = {};
  config.tools = conversationTools();
  config.permission = conversationPermissions();
  config.plugin = [conversation.pluginUrl];
  config.instructions = [];
  config.mcp = {};
  config.formatter = false;
  config.lsp = false;
  config.share = "disabled";
  config.snapshot = false;
  config.subagent_depth = 0;
  config.default_agent = conversation.overlay.agent.display_name;
  config.agent = restrictedConversationAgentMap(conversation);
  return 1;
}

export function enforceTeamInterfaceRemoteInteractiveSelection(config, conversation) {
  return applyRemoteInteractiveAgentSelection(config, conversation);
}

export function ensureAgentGuard(config, workspaceDir) {
  const enabledAgents = Object.entries(config.agent).filter(
    ([, value]) => !value.disable,
  );
  if (enabledAgents.length > 0) return;

  if (config.agent.build) {
    delete config.agent.build.disable;
  } else {
    config.agent.build = { description: "Default coding agent" };
  }
  const logPath = join(workspaceDir, "tmp", "plugin-warnings.log");
  try {
    appendFileSync(
      logPath,
      `[${new Date().toISOString()}] WARN: All agents disabled — re-enabled 'build' as fallback to prevent crash\n`,
    );
  } catch {
    // best-effort logging
  }
}
