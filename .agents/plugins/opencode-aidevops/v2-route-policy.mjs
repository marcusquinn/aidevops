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

// Mirror _opencode_v2_readiness._allowed at request time. Bind the operator's
// policy once, including for child sessions and retry/compaction model changes.
export function bindV2RoutePolicy(env, headless) {
  const providers = entries(env.AIDEVOPS_PROVIDER_ALLOWLIST);
  const models = entries(env.AIDEVOPS_MODEL_ALLOWLIST);
  const workers = entries(headless ? env.AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST : "");
  const {enabled_providers: enabled, disabled_providers: disabled = []} = providerConfig(env);
  const restricted = providers.size || models.size || workers.size || enabled != null;
  return (model) => {
    const provider = model?.providerID;
    const route = `${provider}/${model?.id || model?.modelID || ""}`;
    if ((providers.size && !providers.has(provider)) || (workers.size && !workers.has(provider)) ||
        (models.size && !models.has(route)) || !Array.isArray(disabled) || disabled.includes(provider) ||
        (enabled != null && (!Array.isArray(enabled) || !enabled.includes(provider))) ||
        (!restricted && (provider === "openrouter" || provider === "opencode"))) {
      throw new Error(`[aidevops] V2 provider/model not allowed: ${route}`);
    }
  };
}
