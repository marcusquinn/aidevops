// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

// Agent index registration and routing profiles.

import { existsSync, readFileSync } from "fs";
import { join } from "path";
import { parseAgentFrontmatter } from "./agent-frontmatter.mjs";
import { loadAgentIndex, registerDelegatedDomainProfiles } from "./agent-loader.mjs";
import { getOnDemandMcpAgents } from "./mcp-registry.mjs";
import { DEFAULT_ESCALATION_ORDER, normalizeRoutingTier } from "./model-routing.mjs";
import { applyOnDemandMcpToolPolicy } from "./on-demand-mcp-tool-policy.mjs";
import { recordPluginHealthStage } from "./plugin-health.mjs";
import { primaryDeliveryEvidence } from "./primary-delivery-evidence.mjs";
import { registerSpecialistAdvisor, applyDailyDriverDefaults } from "./specialist-advisor.mjs";
import { registerNamedModelReview } from "./named-model-review.mjs";
import { resetCreativeRouting, recordCreativeRouting } from "./subagent-parent-routing.mjs";

export { primaryDeliveryEvidence } from "./primary-delivery-evidence.mjs";
export { registerDelegatedDomainProfiles } from "./agent-loader.mjs";
export { registerResearchOnlyAgent } from "./research-only-profile.mjs";

const ROUTING_TIER_METADATA = "aidevops_model_tier";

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

export function applyAgentRoutingProfile(profile, tier, routing) {
  if (!profile || !routing) return false;
  const explicitModel = String(profile.model || "");
  if (explicitModel.includes("/")) return false;

  const authoredTier = [profile[ROUTING_TIER_METADATA], explicitModel, tier]
    .find((value) => DEFAULT_ESCALATION_ORDER.includes(String(value || "").trim().toLowerCase()));
  const routeTier = normalizeRoutingTier(authoredTier);
  if (!routing.tiers?.[routeTier]) return false;
  if (explicitModel) delete profile.model;
  delete profile[ROUTING_TIER_METADATA];
  return true;
}

export function registerAgentRoutingIntent(state, name, profile, tier, routing) {
  if (!state || !name || !profile) return false;
  const explicitModel = String(profile.model || "");
  if (explicitModel.includes("/")) {
    state.tiers.delete(name);
    state.pinned.add(name);
    delete profile[ROUTING_TIER_METADATA];
    return false;
  }

  const existingTier = state.tiers.get(name);
  const authoredTier = [profile[ROUTING_TIER_METADATA], explicitModel, existingTier, tier]
    .find((value) => DEFAULT_ESCALATION_ORDER.includes(String(value || "").trim().toLowerCase()));
  state.pinned.delete(name);
  state.tiers.set(name, normalizeRoutingTier(authoredTier));
  return applyAgentRoutingProfile(profile, authoredTier, routing);
}

function registerConfiguredRoutingIntents(config, routing, state) {
  Object.entries(config.agent || {}).forEach(([name, profile]) => {
    const model = String(profile?.model || "");
    const metadata = String(profile?.[ROUTING_TIER_METADATA] || "");
    if (
      model.includes("/")
      || DEFAULT_ESCALATION_ORDER.includes(model.toLowerCase())
      || DEFAULT_ESCALATION_ORDER.includes(metadata.toLowerCase())
    ) {
      registerAgentRoutingIntent(state, name, profile, metadata || model, routing);
    }
  });
}

function registerBuiltInRoutedAgents(config, routing, state) {
  const builtIns = [
    ["explore", "simple", "Fast repository exploration"],
    ["general", "standard", "General-purpose delegated work"],
  ];
  let injected = 0;
  builtIns.forEach(([name, tier, description]) => {
    if (!config.agent[name]) {
      config.agent[name] = { description, mode: "subagent" };
      injected++;
    }
    registerAgentRoutingIntent(state, name, config.agent[name], tier, routing);
  });
  return injected;
}

export const MCP_ACTIVATION_TOOL = "aidevops_mcp";

function agentPromptFromSource(source) {
  const match = source.match(/^---\n[\s\S]*?\n---\n?([\s\S]*)$/);
  return match?.[1]?.trim() || "";
}

/**
 * Source-derived parts of an on-demand MCP activation agent, shared by the V1
 * config hook and the V2 agent transform (GH#34219). `unparsed` is true when an
 * authored source exists but its frontmatter cannot be read, so callers can
 * fail closed instead of silently dropping restrictive tool rules.
 * @param {object} mcp - Entry from getOnDemandMcpAgents()
 * @param {string} agentsDir
 * @returns {{description: string, prompt: string, tools: unknown, permission: unknown, unparsed: boolean}}
 */
export function onDemandMcpSourceProfile(mcp, agentsDir) {
  const source = mcp.agentSource?.length ? readIfExists(join(agentsDir, ...mcp.agentSource)) : "";
  const parsed = source ? parseAgentFrontmatter(source) : null;
  const body = parsed?.prompt
    || agentPromptFromSource(source)
    || `Use the ${mcp.name} MCP for ${mcp.description}.`;
  return {
    description: parsed?.profile.description || mcp.description,
    prompt: [
      `Before the first ${mcp.name} operation, call ${MCP_ACTIVATION_TOOL} with action \"connect\" and name \"${mcp.name}\".`,
      `After it succeeds, continue on the next step with ${mcp.allowedTools?.join(", ") || mcp.toolPattern} tools.`,
      `When the requested ${mcp.name} work is complete, call ${MCP_ACTIVATION_TOOL} with action \"disconnect\".`,
      ...(mcp.activationGuidance || []),
      "",
      body,
    ].join("\n"),
    tools: parsed?.profile.tools,
    permission: parsed?.profile.permission,
    unparsed: Boolean(source) && !parsed,
  };
}

function createOnDemandMcpProfile(mcp, agentsDir) {
  const source = onDemandMcpSourceProfile(mcp, agentsDir);
  const profile = {
    description: source.description,
    mode: "subagent",
    prompt: source.prompt,
    tools: {
      ...(source.tools || {}),
      [MCP_ACTIVATION_TOOL]: true,
    },
    permission: {
      ...source.permission,
      [MCP_ACTIVATION_TOOL]: "allow",
    },
  };
  applyOnDemandMcpToolPolicy(profile, mcp);
  return profile;
}

function ensureOnDemandMcpAgent(config, mcp, agentsDir) {
  if (!config.agent[mcp.agentName]) {
    config.agent[mcp.agentName] = createOnDemandMcpProfile(mcp, agentsDir);
    return true;
  }

  if (!config.agent[mcp.agentName].tools) config.agent[mcp.agentName].tools = {};
  if (!(MCP_ACTIVATION_TOOL in config.agent[mcp.agentName].tools)) {
    config.agent[mcp.agentName].tools[MCP_ACTIVATION_TOOL] = true;
  }
  if (!config.agent[mcp.agentName].permission) config.agent[mcp.agentName].permission = {};
  if (!(MCP_ACTIVATION_TOOL in config.agent[mcp.agentName].permission)) {
    config.agent[mcp.agentName].permission[MCP_ACTIVATION_TOOL] = "allow";
  }
  applyOnDemandMcpToolPolicy(config.agent[mcp.agentName], mcp);
  return false;
}

/**
 * Register the small, explicit set of leaf agents that activate MCPs at
 * runtime. Never replace this allowlist with recursive leaf discovery.
 * @param {object} config
 * @param {string} agentsDir
 * @param {object} [routing]
 * @param {object} [state]
 * @returns {number}
 */
export function registerOnDemandMcpAgents(config, agentsDir, routing, state) {
  if (!config.agent) config.agent = {};
  if (!config.tools) config.tools = {};
  config.tools[MCP_ACTIVATION_TOOL] = false;

  let injected = 0;
  resetCreativeRouting(state);
  getOnDemandMcpAgents().forEach((mcp) => {
    if (ensureOnDemandMcpAgent(config, mcp, agentsDir)) injected++;
    if (routing && state) {
      registerAgentRoutingIntent(
        state,
        mcp.agentName,
        config.agent[mcp.agentName],
        mcp.modelTier,
        routing,
      );
      recordCreativeRouting(state, mcp);
    }
  });
  return injected;
}

/**
 * GH#40958: give each user-configured MCP the same scoped activation agent as
 * registry MCPs. Run after captureUserOnDemandMcps() has disabled them.
 * @param {object} config
 * @param {string} agentsDir
 * @param {Array<object>} userMcps - entries from captureUserOnDemandMcps()
 * @param {object} [routing]
 * @param {object} [state]
 * @returns {number}
 */
export function registerUserOnDemandMcpAgents(config, agentsDir, userMcps, routing, state) {
  if (!config.agent) config.agent = {};
  if (!config.tools) config.tools = {};
  config.tools[MCP_ACTIVATION_TOOL] = false;

  let injected = 0;
  for (const mcp of userMcps) {
    if (ensureOnDemandMcpAgent(config, mcp, agentsDir)) injected++;
    if (routing && state) {
      registerAgentRoutingIntent(state, mcp.agentName, config.agent[mcp.agentName], mcp.modelTier, routing);
    }
  }
  return injected;
}

export function registerAgents(config, agentsDir, routing, state) {
  if (process.env.AIDEVOPS_PLUGIN_HEALTH_PROBE_FILE) {
    recordPluginHealthStage("primary_delivery", primaryDeliveryEvidence(config, agentsDir));
  }
  registerConfiguredRoutingIntents(config, routing, state);
  const indexAgents = loadAgentIndex(agentsDir, readIfExists);
  let injected = 0;

  indexAgents.forEach((agent) => {
    if (!config.agent[agent.name]) {
      config.agent[agent.name] = {
        description: agent.description,
        mode: "subagent",
      };
      injected++;
    }
    registerAgentRoutingIntent(state, agent.name, config.agent[agent.name], agent.modelTier, routing);
  });
  applyDailyDriverDefaults(config, routing);
  return injected
    + registerSpecialistAdvisor(config, agentsDir, routing, state)
    + registerNamedModelReview(config, agentsDir, state)
    + registerDelegatedDomainProfiles(config, agentsDir, state)
    + registerOnDemandMcpAgents(config, agentsDir, routing, state)
    + registerBuiltInRoutedAgents(config, routing, state);
}
