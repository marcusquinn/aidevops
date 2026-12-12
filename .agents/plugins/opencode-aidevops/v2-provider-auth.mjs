// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

import {
  ensureValidToken,
  forceRefreshOpenAIToken,
  getAccounts,
  getPoolFilePath,
  markRejectedTokenFailure,
  patchAccount,
  poolAccountKey,
  selectRuntimePoolAccount,
} from "./oauth-pool.mjs";
import { assertNoSentinelWithoutPoolAccounts } from "./oauth-pool-display.mjs";
import {
  addBetaQueryParam,
  buildRequestHeaders,
  transformRequestBody,
  transformResponseStream,
} from "./provider-auth-request.mjs";
import {
  isOpenAIAuthFailureResponse,
  isOpenAIUsageLimitResponse,
  parseRetryAfterMs,
  transformOpenAIRequestBody,
} from "./openai-provider-auth.mjs";
import { isCodexBackendRequest } from "./openai-codex-request.mjs";
import { usageUpdateFromHeaders } from "./oauth-pool-ordering.mjs";
import { createCacheKeepalive } from "./cache-keepalive.mjs";

const SUPPORTED_PROVIDERS = new Set(["anthropic", "openai", "xai"]);
const DEFAULT_COOLDOWN_MS = 300_000;
const XAI_ENTITLEMENT_PATTERN = /subscription|supergrok|heavy|entitlement|plan|tier|quota|credit|billing|limit|upgrade|not available on your/i;

function affinityKey(event) {
  return [
    event.sessionID || "",
    event.kind || "primary",
    event.agent || "",
    event.model?.providerID || "",
    event.model?.id || event.model?.modelID || "",
  ].join(":");
}

function requestBodyAllowed(request) {
  return !["GET", "HEAD"].includes(request.method.toUpperCase());
}

async function transformedBody(request, provider, sessionID, rawBody) {
  if (provider === "xai" || !requestBodyAllowed(request)) return undefined;
  // The V2 HTTP hook receives already-encoded bytes; decoding them as text is lossy.
  if (request.headers.get("content-encoding")) return undefined;
  const body = rawBody ?? await request.clone().text().catch(() => null);
  if (body === null) return undefined;
  return provider === "anthropic"
    ? transformRequestBody(body, { sessionID })
    : transformOpenAIRequestBody(body);
}

function rebuildRequest(request, url, headers, body) {
  const init = {
    method: request.method,
    headers,
    redirect: request.redirect,
    signal: request.signal,
  };
  if (requestBodyAllowed(request)) init.body = body ?? request.body;
  if (typeof init.body === "string") headers.delete("content-length");
  // Node requires duplex when forwarding the original ReadableStream body.
  else if (init.body) init.duplex = "half";
  return new Request(url, init);
}

function anthropicRequest(request, accessToken, body) {
  const headers = buildRequestHeaders(request, {}, accessToken);
  const betaRequest = addBetaQueryParam(request);
  const url = betaRequest instanceof Request ? betaRequest.url : betaRequest.toString();
  return rebuildRequest(request, url, headers, body);
}

const CODEX_RESPONSES = "https://chatgpt.com/backend-api/codex/responses";
const POOL_MARKER = "aidevops-oauth-pool";

// GH#42731: without a native ChatGPT credential the host builds a Platform
// request. Only our activation marker authorizes switching that request to OAuth.
function pooledOpenAIRequest(request) {
  const url = new URL(request.url);
  if (url.origin === "https://chatgpt.com" && isCodexBackendRequest(request)) return true;
  if (request.headers.get("authorization") !== `Bearer ${POOL_MARKER}`) return false;
  if (url.origin !== "https://api.openai.com" || url.pathname !== "/v1/responses" || request.method !== "POST") {
    throw new Error("[aidevops] Unsupported OpenAI OAuth pool destination");
  }
  return true;
}

function codexBody(body) {
  const payload = JSON.parse(body);
  payload.store = false;
  payload.stream = true;
  payload.instructions ??= "You are a coding assistant.";
  delete payload.max_output_tokens;
  delete payload.temperature;
  delete payload.top_p;
  return JSON.stringify(payload);
}

function openAIRequest(request, account, body) {
  const headers = new Headers(request.headers);
  headers.set("authorization", `Bearer ${account.access}`);
  headers.delete("chatgpt-account-id");
  if (account.accountId) headers.set("chatgpt-account-id", account.accountId);
  if (isCodexBackendRequest(request)) return rebuildRequest(request, request.url, headers, body);
  headers.delete("openai-organization");
  headers.delete("openai-project");
  return rebuildRequest(request, CODEX_RESPONSES, headers, body === undefined ? body : codexBody(body));
}

function xaiRequest(request, account) {
  const headers = new Headers(request.headers);
  headers.set("authorization", `Bearer ${account.access}`);
  return rebuildRequest(request, request.url, headers, undefined);
}

function buildProviderRequest(provider, request, account, body) {
  if (provider === "anthropic") return anthropicRequest(request, account.access, body);
  if (provider === "xai") return xaiRequest(request, account);
  return openAIRequest(request, account, body);
}

const PROVIDER_ACTIVATION_ENV = {
  anthropic: ["ANTHROPIC_API_KEY", "AIDEVOPS_ANTHROPIC_API_KEY_SOURCE"],
  openai: ["OPENAI_API_KEY", "AIDEVOPS_OPENAI_API_KEY_SOURCE"],
  xai: ["XAI_API_KEY", "AIDEVOPS_XAI_API_KEY_SOURCE"],
};

function ensureProviderActivation(provider) {
  const vars = PROVIDER_ACTIVATION_ENV[provider];
  if (vars && !process.env[vars[0]]) {
    process.env[vars[0]] = POOL_MARKER;
    process.env[vars[1]] = "oauth-pool";
  }
}

async function classifyXAIResponse(response) {
  if (response.status === 429) return { usageLimited: true, authFailed: false };
  if (response.status === 403) {
    // GH#42547 / #34828: SuperGrok entitlement/quota 403s rotate seats rather than revoking.
    const body = await response.clone().text().catch(() => "");
    const usageLimited = XAI_ENTITLEMENT_PATTERN.test(body);
    return { usageLimited, authFailed: !usageLimited };
  }
  return { usageLimited: false, authFailed: response.status === 401 };
}

async function classifyProviderResponse(provider, response) {
  if (provider === "openai") {
    return {
      usageLimited: await isOpenAIUsageLimitResponse(response),
      authFailed: await isOpenAIAuthFailureResponse(response),
    };
  }
  if (provider === "xai") return classifyXAIResponse(response);
  return {
    usageLimited: response.status === 429,
    authFailed: [401, 403].includes(response.status),
  };
}

function cooldownFromResponse(response) {
  const retryAfter = response.headers.get("retry-after");
  if (!retryAfter) return DEFAULT_COOLDOWN_MS;
  const seconds = Number(retryAfter);
  if (Number.isFinite(seconds)) return Math.max(seconds * 1000, DEFAULT_COOLDOWN_MS);
  const date = Date.parse(retryAfter);
  return Number.isFinite(date) ? Math.max(date - Date.now(), DEFAULT_COOLDOWN_MS) : DEFAULT_COOLDOWN_MS;
}

function hasExplicitStaticXAIKey() {
  return Boolean(
    process.env.XAI_API_KEY &&
    process.env.XAI_API_KEY !== "aidevops-oauth-pool" &&
    process.env.AIDEVOPS_XAI_API_KEY_SOURCE !== "oauth-pool",
  );
}

async function unavailableOpenAISeat(runtime, event) {
  // V2 wraps HTTP hook exceptions in a generic stream error. Keep the
  // actionable diagnostic in the plugin log and the interactive TUI.
  const message = "No OpenAI pool account available; check account status and cooldowns";
  console.error(`[aidevops] ${message}`);
  if (!event.kind || event.kind === "primary") {
    await runtime.tui?.showToast({
      sessionID: event.sessionID,
      body: { title: "OpenAI OAuth", message, variant: "error", duration: 10000 },
    }).catch(() => {});
  }
  throw new Error(`[aidevops] ${message}`);
}

function createHttpRequestHook(runtime) {
  return async function httpRequest(event) {
    const provider = event.model?.providerID;
    const skipStaticXAI = provider === "xai" && hasExplicitStaticXAIKey();
    if (!SUPPORTED_PROVIDERS.has(provider) || skipStaticXAI) return;
    if (provider === "openai" && !pooledOpenAIRequest(event.request)) return;
    if (runtime.listAccounts(provider).length === 0) {
      assertNoSentinelWithoutPoolAccounts(provider, PROVIDER_ACTIVATION_ENV[provider], runtime.getPoolFilePath());
      if (provider === "openai" && !isCodexBackendRequest(event.request)) return unavailableOpenAISeat(runtime, event);
      return;
    }
    const key = affinityKey(event);
    // Retry state holds the seat key (email + optional orgId, GH#38959), so a
    // rate-limited Team seat does not also skip the same-email Personal seat.
    const retry = runtime.retryState.get(key);
    const refreshed = retry?.retrySeat;
    if (provider === "openai") runtime.retryState.delete(key);
    const account = refreshed
      ? runtime.listAccounts(provider).find((a) => poolAccountKey(a) === refreshed &&
          ["active", "idle"].includes(a.status) && !(a.cooldownUntil > Date.now()))
      : await runtime.selectAccount(provider, retry?.seat || "");
    if (provider === "openai" && !account?.access) return unavailableOpenAISeat(runtime, event);
    if (!account?.access) return;
    runtime.activateProvider(provider);
    const original = event.request;
    const rawBody = provider === "anthropic" && requestBodyAllowed(original)
      && !original.headers.get("content-encoding")
      ? await original.clone().text().catch(() => null) : null;
    const body = await transformedBody(original, provider, event.sessionID, rawBody);
    event.request = buildProviderRequest(provider, event.request, account, body);
    runtime.requestAccounts.set(event.request, account);
    if (refreshed) runtime.requestContexts.set(event.request, { refreshed: true });
    if (rawBody !== null) runtime.requestContexts.set(event.request, {
      rawBody, url: original.url, method: original.method,
      headers: new Headers(original.headers), seat: poolAccountKey(account),
      sessionID: event.sessionID,
    });
    if (provider !== "openai") runtime.retryState.delete(key);
    runtime.updateAccount(provider, poolAccountKey(account), {
      lastUsed: new Date().toISOString(),
      status: "active",
    });
  };
}

/**
 * Persist the Anthropic seat's usage window from response headers (t19127).
 * Best-effort: never throws, never reads the body.
 */
function recordAnthropicUsage(runtime, account, response) {
  try {
    const key = poolAccountKey(account);
    const stored = runtime.listAccounts("anthropic").find((a) => poolAccountKey(a) === key) || account;
    const patch = usageUpdateFromHeaders(stored, response?.headers);
    if (patch) runtime.updateAccount("anthropic", key, patch);
  } catch {
    /* usage capture must never block the response path */
  }
}

function createHttpResponseHook(runtime) {
  return async function httpResponse(event) {
    const provider = event.model?.providerID;
    if (!SUPPORTED_PROVIDERS.has(provider)) return;
    const key = affinityKey(event);
    const account = runtime.requestAccounts.get(event.request);
    if (!account) return;
    runtime.requestAccounts.delete(event.request);
    const context = runtime.requestContexts.get(event.request);
    runtime.requestContexts.delete(event.request);
    if (provider === "anthropic" && context) {
      runtime.cacheKeepalive.recordRequest(event.sessionID, context, context.rawBody, event.response.status);
    }
    if (provider === "anthropic") recordAnthropicUsage(runtime, account, event.response);
    if (provider === "openai" && event.request.headers.get("authorization") !== `Bearer ${account.access}`) return;
    const { usageLimited, authFailed } = await classifyProviderResponse(provider, event.response);
    if (usageLimited) {
      const cooldown = provider === "openai" ? parseRetryAfterMs(event.response) : cooldownFromResponse(event.response);
      runtime.updateAccount(provider, poolAccountKey(account), {
        status: "rate-limited",
        cooldownUntil: Date.now() + cooldown,
        lastUsed: new Date().toISOString(),
      });
      runtime.retryState.set(key, { seat: poolAccountKey(account), delay: 0 });
    } else if (authFailed) {
      if (provider === "openai" && !context?.refreshed) {
        // Let the host rebuild/recheck the request rather than replaying a
        // consumed stream outside its egress hooks. Never cache token material.
        if (await runtime.refreshOpenAI(account)) {
          runtime.retryState.set(key, { refreshSeat: poolAccountKey(account) });
          return;
        }
        // A failed refresh already applies its own backoff.
      } else if (provider !== "openai" || runtime.listAccounts(provider).some((current) =>
        poolAccountKey(current) === poolAccountKey(account) && current.access === account.access)) {
        // Do not penalize a new sign-in that replaced the rejected bearer in flight.
        runtime.rejectAccount(provider, account);
      }
      runtime.retryState.set(key, { seat: poolAccountKey(account), delay: 0 });
    }
    if (provider === "anthropic") event.response = transformResponseStream(event.response);
  };
}

function createRetryHook(runtime) {
  return function retry(event) {
    const provider = event.model?.providerID;
    const state = runtime.retryState.get(affinityKey(event));
    if (!state || !SUPPORTED_PROVIDERS.has(provider)) return;
    if (state.refreshSeat) {
      runtime.retryState.set(affinityKey(event), { retrySeat: state.refreshSeat });
      event.decision = { retry: true, delay: 0 };
      return;
    }
    const alternatives = runtime.listAccounts(provider).filter((account) => poolAccountKey(account) !== state.seat);
    if (alternatives.length === 0 || event.attempt > alternatives.length) return;
    event.decision = { retry: true, delay: state.delay };
  };
}

export function createV2ProviderAuthRuntime(dependencies = {}) {
  const runtime = {
    tui: dependencies.tui,
    listAccounts: dependencies.getAccounts || getAccounts,
    selectAccount: dependencies.selectRuntimePoolAccount || selectRuntimePoolAccount,
    refreshOpenAI: dependencies.forceRefreshOpenAIToken || forceRefreshOpenAIToken,
    updateAccount: dependencies.patchAccount || patchAccount,
    rejectAccount: dependencies.markRejectedTokenFailure || markRejectedTokenFailure,
    activateProvider: dependencies.ensureProviderActivation || ensureProviderActivation,
    getPoolFilePath: dependencies.getPoolFilePath || getPoolFilePath,
    validateToken: dependencies.ensureValidToken || ensureValidToken,
    fetch: dependencies.fetch || globalThis.fetch,
    requestAccounts: new WeakMap(),
    requestContexts: new WeakMap(),
    retryState: new Map(),
  };
  runtime.cacheKeepalive = createCacheKeepalive({
    ...dependencies.cacheKeepaliveOptions,
    send: async (context, rawBody) => {
      // Refresh the original seat, not whichever seat pool ordering picks next.
      const account = runtime.listAccounts("anthropic").find((candidate) => poolAccountKey(candidate) === context.seat);
      if (!account || !await runtime.validateToken("anthropic", account)) throw new Error("Keep-alive seat unavailable");
      const headers = new Headers(context.headers);
      headers.set("accept", "application/json");
      const request = new Request(context.url, {
        method: context.method, headers, body: rawBody,
        signal: AbortSignal.timeout(60_000),
      });
      const body = await transformedBody(request, "anthropic", context.sessionID);
      return runtime.fetch(anthropicRequest(request, account.access, body));
    },
  });

  for (const provider of SUPPORTED_PROVIDERS) {
    if (runtime.listAccounts(provider).length > 0) runtime.activateProvider(provider);
  }

  return {
    cacheKeepalive: runtime.cacheKeepalive,
    httpRequest: createHttpRequestHook(runtime),
    httpResponse: createHttpResponseHook(runtime),
    retry: createRetryHook(runtime),
  };
}
