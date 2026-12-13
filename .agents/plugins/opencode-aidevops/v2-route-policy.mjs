// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

import {readFileSync} from "node:fs";
import {join} from "node:path";
import {readPluginHealthSibling} from "./plugin-health.mjs";

const NON_PRIMARY_AGENTS = new Set(["compaction", "title", "summary"]);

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

// GH#42863 #aidevops:trust-boundary: read the proxy-written route binding
// verified by the health-probe nonce so root remote ACP turns fail closed
// if a resumed session drifts back to a persisted prior model or agent.
function remoteBoundRoute(env) {
  if (env.AIDEVOPS_REMOTE_INTERFACE !== "1") return null;
  const binding = readPluginHealthSibling("route.json", env);
  const agent = typeof binding?.agent === "string" ? binding.agent.trim() : "";
  const model = typeof binding?.model === "string" ? binding.model.trim() : "";
  return agent && model ? {agent, model} : null;
}

export function isV2PrimaryTurn(event, {compaction = false} = {}) {
  if (compaction) return false;
  if (event?.kind && event.kind !== "primary") return false;
  return !NON_PRIMARY_AGENTS.has(event?.agent || "");
}

function rememberRootSession(roots, sessionID, isRoot) {
  if (!sessionID) return;
  roots.delete(sessionID);
  roots.set(sessionID, isRoot);
  if (roots.size > 512) roots.delete(roots.keys().next().value);
}

async function resolveRootSession(ctx, roots, sessionID) {
  if (!sessionID) return true;
  if (roots.has(sessionID)) return roots.get(sessionID);
  try {
    const result = await ctx?.session?.get?.({sessionID});
    const session = result && typeof result === "object" && "data" in result ? result.data : result;
    if (session && typeof session === "object" && !session.error) {
      const isRoot = !session.parentID;
      rememberRootSession(roots, sessionID, isRoot);
      return isRoot;
    }
  } catch {
    // Fail closed on lookup error so a root session cannot bypass the bound route.
  }
  return true;
}

export function createV2RemoteRouteGuard({assertRoute, ctx, remoteInteractive}) {
  const roots = new Map();
  return {
    handleEvent(event) {
      const id = event?.data?.sessionID;
      if (id && event.type === "session.created") rememberRootSession(roots, id, !event.data.parentID);
      else if (id && event.type === "session.deleted") roots.delete(id);
    },
    async assertEvent(event, options = {}) {
      const enforceRemoteRoot = Boolean(
        assertRoute.remoteRoute && remoteInteractive && isV2PrimaryTurn(event, options)
        && await resolveRootSession(ctx, roots, event?.sessionID),
      );
      assertRoute(event?.model, {enforceRemoteRoot, agent: event?.agent});
    },
  };
}

// Mirror opencode_v2_route_policy._allowed at request time. Bind the operator's
// policy once, including for child sessions and retry/compaction model changes.
export function bindV2RoutePolicy(env, headless) {
  const providers = entries(env.AIDEVOPS_PROVIDER_ALLOWLIST);
  const models = entries(env.AIDEVOPS_MODEL_ALLOWLIST);
  const workers = entries(headless ? env.AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST : "");
  const {enabled_providers: enabled, disabled_providers: disabled = []} = providerConfig(env);
  const restricted = Boolean(providers.size || models.size || workers.size);
  const remoteRoute = remoteBoundRoute(env);
  const policy = {providers, workers, enabled, disabled, restricted};
  const assertRoute = (model, context = null) => {
    const provider = model?.providerID;
    const route = `${provider}/${model?.id || model?.modelID || ""}`;
    if (!providerAllowed(policy, provider) || !included(models, route)) {
      throw new Error(`[aidevops] V2 provider/model not allowed: ${route}`);
    }
    if (remoteRoute && context?.enforceRemoteRoot) {
      if (route !== remoteRoute.model) {
        throw new Error(`[aidevops] V2 remote ACP route mismatch: ${route} (expected ${remoteRoute.model})`);
      }
      if (context.agent && context.agent !== remoteRoute.agent) {
        throw new Error(`[aidevops] V2 remote ACP agent mismatch: ${context.agent} (expected ${remoteRoute.agent})`);
      }
    }
  };
  assertRoute.remoteRoute = remoteRoute;
  return assertRoute;
}
