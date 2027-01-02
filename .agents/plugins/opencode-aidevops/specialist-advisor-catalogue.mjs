// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

import {
  candidateRateLimitedUntil,
  providerHasUsableCredentials,
  routingModelIdentity,
} from "./model-routing.mjs";
import { isModelUnavailable } from "./model-unavailability.mjs";
import { activeLocalOnlyPolicy, isLocalProvider } from "./local-only-policy.mjs";

const MAX_CATALOGUE_HINT_MODELS = 12;

function providerModelMap(provider) {
  const models = provider?.models;
  return models && typeof models === "object" && !Array.isArray(models) ? models : {};
}

function isCatalogueHintEligible(providerID, modelID, denied, availability, now) {
  if (!modelID || (denied && denied.has(modelID))) return false;
  const candidate = `${providerID}/${modelID}`;
  return !isModelUnavailable(candidate, availability?.authSignature, now)
    && !candidateRateLimitedUntil(candidate, availability, now);
}

function formatCatalogueModels(providerID, models, routing, availability) {
  const now = Date.now();
  const denied = providerID === "openai" && availability?.openAIAuthType === "oauth"
    ? new Set(routing?.chatgptOAuthUnsupported || [])
    : null;
  const names = [...new Set(
    Object.entries(models)
      .map(([key, value]) => (typeof value?.id === "string" && value.id ? value.id : key))
      .filter((id) => isCatalogueHintEligible(providerID, id, denied, availability, now)),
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

export function specialistCatalogueGap(providerState, model, routing, availability) {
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
