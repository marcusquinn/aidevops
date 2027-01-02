// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

import {
  providerHasUsableCredentials,
  routingCandidateIndex,
  routingCandidates,
  routingModelIdentity,
  routingUnavailableDetail,
  nextRoutingTier,
  selectConnectedRoutingCandidate,
} from "./model-routing.mjs";
import { activeLocalOnlyPolicy, isLocalProvider } from "./local-only-policy.mjs";
import { loadDelegatedDomainKnowledge } from "./agent-loader.mjs";
import { SPECIALIST_ADVISOR, validateSpecialistRequest } from "./specialist-advisor.mjs";
import { NAMED_MODEL_REVIEW, routeNamedModelMessage } from "./named-model-review.mjs";
import { loadChildSessionWithParent, routeCreativeMessage } from "./subagent-parent-routing.mjs";
import { BROWSER_AGENT, routeBrowserDelegate } from "./browser-delegate-routing.mjs";
import { routeChatParams } from "./subagent-effort-params.mjs";
import { subagentArm, armRouting, eligibleSubagentTrial } from "./subagent-ab.mjs";

const DOMAIN_KNOWLEDGE_MARKER = "\n\n[AIDEvOps canonical domain knowledge]";
const DOMAIN_REQUIRED_FIELDS = ["task", "objective", "scope", "source", "decisions", "evidence", "output"];

function validDomainEnvelope(envelope) {
  if (!envelope) return false;
  const hasText = (key) => typeof envelope[key] === "string" && Boolean(envelope[key].trim());
  const checks = [
    DOMAIN_REQUIRED_FIELDS.every(hasText),
    ["simple", "standard"].includes(envelope.effort),
    envelope.authority === "inference-only",
    Array.isArray(envelope.tools) && envelope.tools.length === 0,
  ];
  return checks.every(Boolean);
}

function domainEnvelope(text) {
  let envelope;
  try {
    envelope = JSON.parse(text.split(DOMAIN_KNOWLEDGE_MARKER)[0]
      .replace(/^\[effort:(simple|standard|thinking)\]\s*/i, ""));
  } catch {
    throw new Error("[aidevops] Domain delegation requires a JSON child envelope");
  }
  if (!validDomainEnvelope(envelope)) {
    throw new Error("[aidevops] Invalid domain envelope: bounded evidence, effort and inference-only authority required");
  }
  return envelope;
}

async function routeDomainMessage(context, output, registry, agentName) {
  const envelope = domainEnvelope(context.messageText(output.parts));
  const child = await loadChildSessionWithParent(context, output.message.sessionID);
  if (!child) throw new Error("[aidevops] Domain delegation requires an observed parent session");
  const parent = await context.getParentRoute(context.client, child);
  if (!parent.model || !["none", "minimal", "low", "medium", "high", "xhigh", "max"].includes(parent.variant)) {
    throw new Error("[aidevops] Parent model/effort ceiling unavailable; domain delegation refused");
  }
  const light = agentName === "domain-light";
  const delivered = loadDelegatedDomainKnowledge(registry, envelope.source, light);
  const effort = light ? "simple" : envelope.effort;
  // Keep the exact parent model: cross-model effort names are not compute ceilings.
  output.message.model = routingModelIdentity(parent.model);
  const variant = context.clampReasoningVariant("medium", parent.variant);
  context.policies.set(output.message.sessionID, {
    effort, reason: "bounded_domain", pinned: true, attempt: 1, createdAt: Date.now(),
    parentSessionID: child.parentID, routedModel: parent.model, domainVariant: variant,
  });
  const target = output.parts.find((part) => part.type === "text");
  target.text = `${JSON.stringify(envelope)}${DOMAIN_KNOWLEDGE_MARKER}\nSource: ${delivered.source}\nSHA256: ${delivered.sha256}\n${delivered.knowledge}`;
  // No second transcript or duplicated canonical payload on repeated transformation.
  output.parts = output.parts.filter((part) => part.type !== "text" || part === target);
}

async function applyConnectedRoutingModel(context, route, message, policy) {
  const providerState = await context.resolveProviderState();
  if (!providerState) {
    policy.reason = "provider_state_unavailable_inherit";
    return;
  }
  const routing = policy.armRouting || context.modelRouting;
  const availability = context.resolveAvailability?.() || {};
  const routedModel = selectConnectedRoutingCandidate(
    routing,
    route.effort,
    providerState,
    undefined,
    availability,
  );
  if (!routedModel) {
    // GH#36698/GH#37649: name same-tier models rejected for the current auth or
    // rate limited so the failure is actionable; never substitute a lower tier.
    throw new Error(`[aidevops] No connected model is available for '${route.effort}' routing${routingUnavailableDetail(routing, route.effort, availability)}`);
  }
  message.model = routingModelIdentity(routedModel);
  policy.routedModel = routedModel;
  policy.candidateIndex = routingCandidateIndex(routing, route.effort, routedModel);
}

function applySpecialistPolicy(context, agentName, text, policy) {
  if (agentName !== SPECIALIST_ADVISOR || !context.agentRoutingState?.specialistAdvisor) return;
  validateSpecialistRequest(text);
  policy.effort = "thinking";
  policy.reason = "specialist_advice";
}

const MAX_CATALOGUE_HINT_MODELS = 12;

function providerModelMap(provider) {
  const models = provider?.models;
  return models && typeof models === "object" && !Array.isArray(models) ? models : {};
}

function formatCatalogueModels(providerID, models, routing, availability) {
  const denied = providerID === "openai" && availability?.openAIAuthType === "oauth"
    ? new Set(routing?.chatgptOAuthUnsupported || [])
    : null;
  const names = [...new Set(
    Object.entries(models)
      .map(([key, value]) => (typeof value?.id === "string" && value.id ? value.id : key))
      .filter((id) => id && (!denied || !denied.has(id))),
  )].sort();
  if (names.length === 0) return "no routable models listed";
  const shown = names.slice(0, MAX_CATALOGUE_HINT_MODELS).join(", ");
  const overflow = names.length - MAX_CATALOGUE_HINT_MODELS;
  return overflow > 0 ? `available: ${shown}, +${overflow} more` : `available: ${shown}`;
}

function connectedRoutableProvider(providerState, providerID) {
  const policy = activeLocalOnlyPolicy();
  if (policy?.bound && !isLocalProvider(policy, providerID)) return null;
  const connected = Array.isArray(providerState?.connected) ? providerState.connected : [];
  if (!connected.includes(providerID) || !Array.isArray(providerState?.all)) return null;
  const provider = providerState.all.find((entry) => entry?.id === providerID);
  return provider && providerHasUsableCredentials(provider) ? provider : null;
}

function specialistCatalogueGap(providerState, model, routing, availability) {
  const { providerID, modelID } = routingModelIdentity(model);
  if (!providerID || !modelID) return "";
  const provider = connectedRoutableProvider(providerState, providerID);
  if (!provider) return "";
  const models = providerModelMap(provider);
  const catalogued = Object.entries(models).some(([key, value]) => key === modelID || value?.id === modelID);
  if (catalogued) return "";
  const detail = formatCatalogueModels(providerID, models, routing, availability);
  return `${model} is not in the '${providerID}' provider catalogue (${detail})`;
}

async function checkSpecialistAvailability(context, policy) {
  if (policy.reason !== "specialist_advice") return;
  const model = context.agentRoutingState.specialistAdvisor.model;
  const routing = { ...context.modelRouting, tiers: { thinking: { models: [model] } } };
  const providerState = await context.resolveProviderState();
  if (!providerState) {
    throw new Error(`[aidevops] Specialist advisory route unavailable: unable to read provider state for ${model}. No automatic substitute is authorized; retain the evidence and use the declared blocker or user-escalation path.`);
  }
  const availability = context.resolveAvailability?.() || {};
  const available = selectConnectedRoutingCandidate(
    routing, "thinking", providerState, undefined, availability,
  );
  if (!available) {
    const catalogueGap = specialistCatalogueGap(providerState, model, routing, availability);
    if (catalogueGap) {
      throw new Error(`[aidevops] Specialist advisory route unavailable: ${catalogueGap}. No automatic substitute is authorized; upgrade OpenCode or choose a model under specialist_advisor in ~/.aidevops/agents/custom/configs/model-routing-table.json.`);
    }
    throw new Error(`[aidevops] Specialist advisory route unavailable: ${model} is not available for the connected account or locality policy. No automatic substitute is authorized; retain the evidence and use the declared blocker or user-escalation path.`);
  }
}

async function routeChatMessage(context, output) {
  const message = output?.message || {};
  const sessionID = message.sessionID;
  if (!sessionID) return;

  const now = Date.now();
  context.prunePolicies(context.policies, now);
  const existingPolicy = context.policies.get(sessionID);
  if (existingPolicy?.reason?.startsWith("browser_") && existingPolicy.routedModel) {
    existingPolicy.createdAt = now;
    message.model = routingModelIdentity(existingPolicy.routedModel);
    return;
  }
  if (existingPolicy?.awaitingEscalationPrompt) {
    existingPolicy.awaitingEscalationPrompt = false;
    existingPolicy.createdAt = now;
    if (existingPolicy.routedModel) {
      message.model = routingModelIdentity(existingPolicy.routedModel);
    }
    return;
  }

  const text = context.messageText(output.parts);
  const agentName = String(message.agent ?? message.mode ?? "");
  if (await routeDelegatedMessage(context, output, agentName)) return;
  await routeTierMessage(context, output, { agentName, text, now });
}

/** Routes named-model, domain and parent-inheriting profiles; false means tier routing. */
async function routeDelegatedMessage(context, output, agentName) {
  const domainRegistry = context.agentRoutingState?.domainDelegation;
  let route = null;
  if (agentName === NAMED_MODEL_REVIEW) {
    // Leave genuine custom profiles alone, but never silently route a named
    // evidence envelope (or an unregistered managed profile) by workload.
    if (context.agentRoutingState?.userNamedModelReview &&
        !/^\s*(?:\[effort:\w+\]\s*)?\{/.test(context.messageText(output.parts))) return false;
    route = () => routeNamedModelMessage(context, output);
  } else if (domainRegistry?.profiles?.has(agentName)) {
    route = () => routeDomainMessage(context, output, domainRegistry, agentName);
  } else if (context.agentRoutingState?.inheritParentRoute?.has(agentName)
    && !context.agentRoutingState?.pinned?.has(agentName)) {
    route = () => routeCreativeMessage(context, output);
  }
  if (route) await route();
  return Boolean(route);
}

async function routeTierMessage(context, output, { agentName, text, now }) {
  const message = output.message;
  const sessionID = message.sessionID;
  const route = context.routedPolicy(context.agentRoutingState, agentName, text);
  const policy = {
    effort: route.effort,
    reason: route.pinned ? "explicit_model" : route.reason,
    attempt: 1,
    escalated: false,
    pinned: route.pinned,
    createdAt: now,
  };
  applySpecialistPolicy(context, agentName, text, policy);
  await checkSpecialistAvailability(context, policy);
  context.policies.set(sessionID, policy);

  if (!context.modelRouting || route.pinned) return;
  const candidates = routingCandidates(context.modelRouting, route.effort);
  if (candidates.length === 0) {
    throw new Error(`[aidevops] Model routing tier '${route.effort}' is disabled`);
  }
  const childSession = await loadChildSessionWithParent(context, sessionID);
  if (!childSession) return;
  policy.parentSessionID = childSession.parentID;
  if (agentName === BROWSER_AGENT && await routeBrowserDelegate(context, childSession, message, policy)) return;
  if (eligibleSubagentTrial(context.subagentTrial, agentName, context.agentRoutingState, now)) {
    const arm = subagentArm(context.subagentTrial, sessionID);
    policy.ab_experiment = context.subagentTrial.id;
    policy.ab_arm = arm.name;
    policy.armRouting = armRouting(context.modelRouting, arm);
    policy.armModels = arm.tiers;
  }
  if (nextRoutingTier(context.modelRouting, route.effort)) {
    context.appendCapabilityEscalationContract(output);
  }

  await applyConnectedRoutingModel(context, route, message, policy);
}

export function createSubagentEffortHandlers(context) {
  return {
    chatMessage: (_input, output) => routeChatMessage(context, output),
    chatParams: (input, output) => routeChatParams(context, input, output),
  };
}
