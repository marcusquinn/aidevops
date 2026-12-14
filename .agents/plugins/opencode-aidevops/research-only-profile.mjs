// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

// Fail-closed research-only subagent profile construction.

import { existsSync, readFileSync, realpathSync } from "fs";
import { homedir } from "os";
import { isAbsolute, join, relative, resolve, sep } from "path";
import { parseAgentFrontmatter } from "./agent-frontmatter.mjs";

const RESEARCH_ONLY_AGENT_NAME = "research-only";
const AI_RESEARCH_TOOL_CEILING_ENV = "AIDEVOPS_AI_RESEARCH_TOOL_CEILING";
const RESEARCH_ONLY_ROUTING_KEYS = ["model", "variant", "aidevops_model_tier"];
const RESEARCH_STAGING_DIRECTORY = "research-staging";
const RESEARCH_STAGING_DENIED_NAMES = [
  ".env", ".env.*", ".ssh", ".gnupg", ".aws", ".azure", ".kube",
  ".netrc", ".npmrc", ".pypirc", ".git-credentials", "auth.json", "credential*",
];
const RESEARCH_ONLY_FALLBACK_PROMPT = `# Research-only subagent

Gather evidence from the assigned repository and read-only web sources. Return
findings, citations, uncertainty, and recommendations. Never modify local or
external state, invoke another agent, access credentials, or perform Git,
account, network-write, or worktree operations.`;

function readCanonicalResearchSource(agentsDir) {
  const filepath = join(agentsDir, "tools", "ai-assistants", "research-only.md");
  try {
    return existsSync(filepath) ? readFileSync(filepath, "utf-8").trim() : "";
  } catch {
    return "";
  }
}

function researchOnlyProfile(agentsDir) {
  const source = readCanonicalResearchSource(agentsDir);
  const parsed = source ? parseAgentFrontmatter(source) : null;
  if (!parsed || typeof parsed.profile.description !== "string") {
    return {
      description: "Research-only profile unavailable",
      mode: "subagent",
      disable: true,
      prompt: RESEARCH_ONLY_FALLBACK_PROMPT,
      tools: { "*": false },
      permission: { "*": "deny" },
    };
  }

  const profile = { ...parsed.profile };
  delete profile.name;
  return { ...profile, prompt: parsed.prompt || RESEARCH_ONLY_FALLBACK_PROMPT };
}

function isPathWithin(base, candidate) {
  const remainder = relative(base, candidate);
  return remainder === ""
    || (!isAbsolute(remainder) && remainder !== ".." && !remainder.startsWith(`..${sep}`));
}

function researchStagingDirectories(env) {
  const tempBase = resolve(
    env.AIDEVOPS_TEMP_DIR || join(homedir(), ".aidevops", ".agent-workspace", "tmp"),
  );
  const stagingRoot = join(tempBase, RESEARCH_STAGING_DIRECTORY);
  if (!existsSync(stagingRoot)) return [stagingRoot];

  try {
    const resolvedBase = realpathSync(tempBase);
    const resolvedRoot = realpathSync(stagingRoot);
    if (!isPathWithin(resolvedBase, resolvedRoot)) return [];
    return [...new Set([stagingRoot, resolvedRoot])];
  } catch {
    return [];
  }
}

function addResearchStagingPermissions(profile, env) {
  if (!profile.permission || typeof profile.permission !== "object") return;

  const rules = { "*": "deny" };
  researchStagingDirectories(env).forEach((directory) => {
    rules[directory] = "allow";
    rules[`${directory}/**`] = "allow";
    RESEARCH_STAGING_DENIED_NAMES.forEach((name) => {
      rules[`${directory}/**/${name}`] = "deny";
      rules[`${directory}/**/${name}/**`] = "deny";
    });
  });
  profile.permission.external_directory = rules;
}

function preserveResearchOnlyRoutingOverrides(profile, existing) {
  if (!existing || typeof existing !== "object") return;
  for (const key of RESEARCH_ONLY_ROUTING_KEYS) {
    const value = existing[key];
    if (typeof value === "string" && value.trim() && !(key in profile)) {
      profile[key] = value.trim();
    }
  }
}

export function registerResearchOnlyAgent(config, agentsDir, env = process.env) {
  if (!config.agent) config.agent = {};
  const existing = config.agent[RESEARCH_ONLY_AGENT_NAME];
  const profile = researchOnlyProfile(agentsDir);
  if (env[AI_RESEARCH_TOOL_CEILING_ENV] === "1") {
    // The native ai_research tool supplies all context up front. Its nested
    // runtime needs inference only, so fail closed even against read-only tools
    // that the general research-only profile normally permits.
    profile.tools = { "*": false };
    profile.permission = { "*": "deny" };
  } else if (!profile.disable) {
    preserveResearchOnlyRoutingOverrides(profile, existing);
    addResearchStagingPermissions(profile, env);
  }
  config.agent[RESEARCH_ONLY_AGENT_NAME] = profile;
  return 1;
}
