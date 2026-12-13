// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

import {readFileSync} from "node:fs";
import {join} from "node:path";

function entries(value) {
  return new Set((value || "").split(",").map((item) => item.trim()).filter(Boolean));
}

function providerConfig(env) {
  const path = env.OPENCODE_CONFIG || (env.XDG_CONFIG_HOME && join(env.XDG_CONFIG_HOME, "opencode", "opencode.json"));
  if (!path) return {};
  try {
    return JSON.parse(readFileSync(path, "utf8")) || {};
  } catch {
    // Unreadable config cannot opt into an aggregator.
    return {};
  }
}

function included(list, value) {
  return list.size === 0 || list.has(value);
}

function providerAllowed(policy, provider) {
  const {providers, workers, enabled, disabled, restricted} = policy;
  if (!included(providers, provider) || !included(workers, provider)) return false;
  if (!Array.isArray(disabled) || disabled.includes(provider)) return false;
  if (enabled != null) return Array.isArray(enabled) && enabled.includes(provider);
  return restricted || !["openrouter", "opencode"].includes(provider);
}

// Mirror opencode_v2_route_policy._allowed at request time. Bind the operator's
// policy once, including for child sessions and retry/compaction model changes.
export function bindV2RoutePolicy(env, headless) {
  const providers = entries(env.AIDEVOPS_PROVIDER_ALLOWLIST);
  const models = entries(env.AIDEVOPS_MODEL_ALLOWLIST);
  const workers = entries(headless ? env.AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST : "");
  const {enabled_providers: enabled, disabled_providers: disabled = []} = providerConfig(env);
  const restricted = Boolean(providers.size || models.size || workers.size);
  const policy = {providers, workers, enabled, disabled, restricted};
  return (model) => {
    const provider = model?.providerID;
    const route = `${provider}/${model?.id || model?.modelID || ""}`;
    if (!providerAllowed(policy, provider) || !included(models, route)) {
      throw new Error(`[aidevops] V2 provider/model not allowed: ${route}`);
    }
  };
}
