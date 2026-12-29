// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

// Explicit named-model pin for one bounded, tool-free advisory child (GH#40771).
// Tier routing picks a model by workload; this lets a parent (or the user via the
// parent) say "have <provider/model> check this". It is a separate profile, never
// a rung in the automatic ladder, and it never falls back to another model.

import { readFileSync } from "node:fs";
import { join } from "node:path";
import { routingModelIdentity, routingTierForModel, routingUnavailableDetail, routingVariant, selectConnectedRoutingCandidate } from "./model-routing.mjs";

export const NAMED_MODEL_REVIEW = "named-model-review";
export const NAMED_MODEL_REASON = "named_model";

const KNOWN_VARIANTS = new Set(["none", "minimal", "low", "medium", "high", "xhigh", "max"]);
const REQUIRED_FIELDS = ["model", "objective", "scope", "evidence", "output"];

function readNamedModelPrompt(agentsDir) {
  try {
    return readFileSync(join(agentsDir, "prompts/named-model-review.md"), "utf8").trim();
  } catch {
    return "";
  }
}

// GH#43824: an upgrade can load the last generated Markdown before the
// generator cleans it. Require both the marker and the exact reader body;
// a matching name, description or tool set alone never conveys ownership.
export function generatedPromptReader(profile, name) {
  if (profile?.disable || typeof profile?.prompt !== "string") return false;
  const reader = `**MANDATORY**: Your first action MUST be to read ~/.aidevops/agents/prompts/${name}.md and follow ALL rules within it.`;
  return profile.prompt.trim().replaceAll("\r\n", "\n") === `<!-- aidevops:generated-subagent -->\n\n${reader}`;
}

// Existing user profiles (including disable:true) retain ownership of the name.
// No model is set here: the plugin applies the validated pin per request.
export function registerNamedModelReview(config, agentsDir, state) {
  const existing = config.agent?.[NAMED_MODEL_REVIEW];
  if (existing && existing === state?.namedModelReview) return 0;
  const stale = generatedPromptReader(existing, NAMED_MODEL_REVIEW);
  if (state) {
    delete state.namedModelReview;
    state.userNamedModelReview = Boolean(existing && !stale && !existing.disable);
  }
  if (existing && !stale) return 0;
  if (stale) delete config.agent[NAMED_MODEL_REVIEW];
  const prompt = readNamedModelPrompt(agentsDir);
  if (!prompt) return 0; // Missing canonical guidance must not create an unbounded reviewer.
  config.agent ||= {};
  config.agent[NAMED_MODEL_REVIEW] = {
    description: "Bounded inference-only review by an explicitly named catalogued model; requires a model field",
    mode: "subagent",
    prompt,
    tools: { "*": false },
    permission: { "*": "deny" },
  };
  if (state) state.namedModelReview = config.agent[NAMED_MODEL_REVIEW];
  state?.pinned?.add(NAMED_MODEL_REVIEW);
  return 1;
}

export function parseNamedModelRequest(text) {
  let envelope;
  try {
    envelope = JSON.parse(String(text).replace(/^\[effort:(simple|standard|thinking)\]\s*/i, ""));
  } catch {
    throw new Error("[aidevops] Named model review requires a bounded JSON evidence envelope");
  }
  if (!REQUIRED_FIELDS.every((key) => typeof envelope?.[key] === "string" && envelope[key].trim())) {
    throw new Error(`[aidevops] Named model review requires ${REQUIRED_FIELDS.join(", ")} (optional variant)`);
  }
  const model = envelope.model.trim();
  const separator = model.indexOf("/");
  if (/\s/.test(model) || separator <= 0 || separator === model.length - 1) {
    throw new Error("[aidevops] Named model review: model must be provider/model");
  }
  const variant = typeof envelope.variant === "string" ? envelope.variant.trim() : "";
  if (envelope.variant !== undefined && (!variant || !KNOWN_VARIANTS.has(variant))) {
    throw new Error(`[aidevops] Named model review: variant must be one of ${[...KNOWN_VARIANTS].join(", ")}`);
  }
  return { ...envelope, model, variant };
}

function unavailable(reason) {
  return new Error(`[aidevops] Named model route unavailable: ${reason}. No automatic substitute is authorized; report this to the user or choose a different model explicitly.`);
}

/**
 * Validate the pin against the allowlist, provider catalogue, connection and
 * credentials, OpenAI auth-type restrictions, local-only policy and live
 * entitlement/rate-limit state. Throws before any inference; never substitutes.
 * @returns {Promise<{model: string, variant: string, tier: string}>}
 */
export async function resolveNamedModelRoute(context, request) {
  const { model } = request;
  const { providerID, modelID } = routingModelIdentity(model);
  const routing = context.modelRouting;
  const allowed = routing?.namedModelPins;
  if (allowed && !allowed.includes(model)) {
    throw unavailable(`${model} is not in the routing table's named_model_pins.allowed list`);
  }
  const providerState = await context.resolveProviderState();
  if (!providerState) throw unavailable(`unable to read provider state for ${model}`);
  const provider = (Array.isArray(providerState.all) ? providerState.all : []).find((entry) => entry?.id === providerID);
  const models = provider?.models && typeof provider.models === "object" ? provider.models : {};
  const catalogued = Object.entries(models).some(([key, value]) => key === modelID || value?.id === modelID);
  if (!provider || !catalogued) throw unavailable(`${model} is not in the provider catalogue`);
  if (!(Array.isArray(providerState.connected) && providerState.connected.includes(providerID))) {
    throw unavailable(`provider '${providerID}' is not connected`);
  }
  const probe = { chatgptOAuthUnsupported: routing?.chatgptOAuthUnsupported || [], tiers: { thinking: { models: [model] } } };
  const availability = context.resolveAvailability?.() || {};
  if (!selectConnectedRoutingCandidate(probe, "thinking", providerState, undefined, availability)) {
    const detail = routingUnavailableDetail(probe, "thinking", availability).replace(/^: requested=\S+ /, "; ");
    throw unavailable(`${model} is not usable for the connected account, auth type, locality policy or rate-limit state${detail}`);
  }
  const tier = routingTierForModel(routing, model);
  const variant = request.variant || (tier ? routingVariant(routing, tier, model) : "");
  return { model, variant, tier };
}

// Apply the parent ceiling to a same-model pin here, before OpenCode merges the
// variant's provider-native options, so sent options, reasoningEffort and the
// reported variant all agree (GH#40771). Different models are not comparable.
async function parentCappedVariant(context, sessionID, model, variant) {
  if (!variant) return variant;
  try {
    const childSession = await context.getSession(context.client, sessionID);
    const parentRoute = await context.getParentRoute(context.client, childSession);
    if (!parentRoute.variant || parentRoute.model !== model) return variant;
    return context.clampReasoningVariant(variant, parentRoute.variant);
  } catch {
    return variant; // unreadable parent metadata keeps the existing fail-open behaviour
  }
}

export async function routeNamedModelMessage(context, output) {
  if (!context.agentRoutingState?.namedModelReview) throw unavailable("managed profile not registered");
  const message = output.message;
  const request = parseNamedModelRequest(context.messageText(output.parts));
  const route = await resolveNamedModelRoute(context, request);
  const variant = await parentCappedVariant(context, message.sessionID, route.model, route.variant);
  message.model = routingModelIdentity(route.model);
  // Never leak the parent's effort name onto another model (effort is not comparable).
  message.variant = variant || undefined;
  context.policies.set(message.sessionID, {
    effort: route.tier || "thinking", reason: NAMED_MODEL_REASON, pinned: true, attempt: 1,
    createdAt: Date.now(), routedModel: route.model, namedVariant: variant,
  });
}

/** Result metadata so the parent can report exactly who reviewed. */
export function namedModelMetadata(policy) {
  if (policy?.reason !== NAMED_MODEL_REASON) return null;
  return { model: policy.routedModel, variant: policy.effectiveVariant ?? policy.namedVariant ?? "" };
}
