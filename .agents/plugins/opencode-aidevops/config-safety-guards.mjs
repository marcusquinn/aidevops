// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

// Managed-directory, agent-availability, and public-triage capability guards.

import { appendFileSync, readFileSync, realpathSync } from "fs";
import { homedir, tmpdir } from "os";
import { basename, dirname, join } from "path";
import { execFileSync } from "child_process";
import {
  applyRemoteInteractiveAgentSelection,
  conversationPermissions,
  conversationTools,
  isRestrictedConversation,
  restrictedConversationAgentMap,
} from "./team-interface-context.mjs";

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

function managedWorktreeBase(env) {
  const isConfigured = Object.hasOwn(env, "AIDEVOPS_WORKTREE_BASE_DIR");
  const configured = env.AIDEVOPS_WORKTREE_BASE_DIR;
  const worktreeBase = isConfigured ? configured.replace(/\/+$/, "") : "~/Git/_worktrees";
  if (isConfigured && (!worktreeBase.startsWith("/") || worktreeBase === "/")) {
    throw new TypeError("AIDEVOPS_WORKTREE_BASE_DIR must be a non-root absolute path");
  }
  return worktreeBase;
}

// GH#41159: with isolation, only this repository's `<name>-*` worktrees are
// allowed instead of the whole worktree base. Default behaviour is unchanged.
export function managedExternalDirectories(env = process.env, isolation = null) {
  const worktreeBase = managedWorktreeBase(env);
  const worktreeRules = isolation
    ? [`${worktreeBase}/${isolation.worktreeName}-*`, `${worktreeBase}/${isolation.worktreeName}-*/**`]
    : [worktreeBase, `${worktreeBase}/**`];
  return [
    ...STABLE_MANAGED_EXTERNAL_DIRECTORIES,
    ...worktreeRules,
    ...runtimeManagedExternalDirectories(env),
    ...[...tempDirectories].sort().flatMap((path) => [path, `${path}/**`]),
  ];
}

// Deny rules that close the `<name>-*` prefix collision: worktrees of another
// registered repository whose worktree name starts with `<name>-`.
export function isolatedExternalDirectoryDenies(env = process.env, isolation = null) {
  if (!isolation) return [];
  const worktreeBase = managedWorktreeBase(env);
  return isolation.collidingNames.flatMap((name) => [
    `${worktreeBase}/${name}-*`,
    `${worktreeBase}/${name}-*/**`,
  ]);
}

const SAFE_WORKTREE_NAME = /^[a-z0-9][a-z0-9._-]*$/;

function expandHome(path, home) {
  if (path === "~") return home;
  return path.startsWith("~/") ? join(home, path.slice(2)) : path;
}

function resolvedPath(path) {
  try {
    return realpathSync(path);
  } catch {
    return path.replace(/\/+$/, "");
  }
}

// Mirrors aidevops_repo_worktree_name (.agents/scripts/worktree-paths.sh):
// `<owner>-<repo>` for an owner-nested clone under a Git parent directory,
// otherwise the checkout basename; always lowercase.
export function repoWorktreeName(canonicalRoot, reposConfig, home = homedir()) {
  const parents = [
    ...(Array.isArray(reposConfig?.git_parent_dirs) ? reposConfig.git_parent_dirs : []),
    join(home, "Git"),
  ].filter((parent) => typeof parent === "string" && parent);
  let relative = "";
  for (const parent of parents) {
    const parentDir = expandHome(parent, home).replace(/\/+$/, "");
    if (canonicalRoot.startsWith(`${parentDir}/`)) {
      relative = canonicalRoot.slice(parentDir.length + 1);
      break;
    }
  }
  const segments = relative.split("/");
  const name = segments.length === 2 ? segments.join("-") : basename(canonicalRoot);
  return name.toLowerCase();
}

function canonicalRootFor(repositoryDir) {
  try {
    const commonDir = execFileSync(
      "git",
      ["-C", repositoryDir, "rev-parse", "--path-format=absolute", "--git-common-dir"],
      { encoding: "utf8", stdio: ["ignore", "pipe", "ignore"], timeout: 5000 },
    ).trim();
    return commonDir ? resolvedPath(dirname(commonDir)) : "";
  } catch {
    return "";
  }
}

// GH#41159: opt-in per repository via repos.json `initialized_repos[]`
// `isolate_external_reads: true` (a registry a worktree cannot edit). Returns
// null, keeping the default all-worktrees allow, whenever the session's
// repository, its registration or the flag cannot be resolved.
export function resolveExternalReadIsolation(repositoryDir, env = process.env, home = homedir()) {
  if (typeof repositoryDir !== "string" || !repositoryDir) return null;
  const reposFile = env.AIDEVOPS_REPOS_JSON || join(home, ".config", "aidevops", "repos.json");
  let reposConfig;
  try {
    reposConfig = JSON.parse(readFileSync(reposFile, "utf8"));
  } catch {
    return null;
  }
  const entries = Array.isArray(reposConfig?.initialized_repos)
    ? reposConfig.initialized_repos.filter((entry) => typeof entry?.path === "string" && entry.path)
    : [];
  const canonicalRoot = canonicalRootFor(repositoryDir);
  if (!canonicalRoot) return null;
  const registered = entries.map((entry) => ({ entry, root: resolvedPath(expandHome(entry.path, home)) }));
  const own = registered.find(({ root }) => root === canonicalRoot);
  if (own?.entry.isolate_external_reads !== true) return null;
  const worktreeName = repoWorktreeName(canonicalRoot, reposConfig, home);
  if (!SAFE_WORKTREE_NAME.test(worktreeName)) return null;
  const collidingNames = [...new Set(registered
    .filter(({ root }) => root !== canonicalRoot)
    .map(({ root }) => repoWorktreeName(root, reposConfig, home))
    .filter((name) => SAFE_WORKTREE_NAME.test(name) && name.startsWith(`${worktreeName}-`)))].sort();
  return { worktreeName, collidingNames };
}

function addManagedDirectoryRules(target, env, isolation = null) {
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
  const configuredWorktreeBase = managedWorktreeBase(env);
  if (configuredWorktreeBase !== "~/Git/_worktrees") {
    delete rules["~/Git/_worktrees"];
    delete rules["~/Git/_worktrees/**"];
  }
  if (isolation) {
    // An isolated repository must not keep a whole-base allow from user config.
    delete rules[configuredWorktreeBase];
    delete rules[`${configuredWorktreeBase}/**`];
  }
  let count = 0;
  const managedRules = [
    ...managedExternalDirectories(env, isolation).map((path) => [path, "allow"]),
    ...isolatedExternalDirectoryDenies(env, isolation).map((path) => [path, "deny"]),
  ];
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
  let count = addManagedDirectoryRules(config, env, isolation);
  for (const agent of Object.values(config.agent || {})) {
    count += addManagedDirectoryRules(agent, env, isolation);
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
