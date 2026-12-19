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
  poolAccountLabel,
  selectRuntimePoolAccount,
} from "./oauth-pool.mjs";
import { assertNoSentinelWithoutPoolAccounts } from "./oauth-pool-display.mjs";
import { transformResponseStream } from "./provider-auth-request.mjs";
import {
  isOpenAIAuthFailureResponse,
  isOpenAIUsageLimitResponse,
  parseRetryAfterMs,
} from "./openai-provider-auth.mjs";
import {
  anthropicRequest, buildProviderRequest, earliestRecoverableCooldown,
  handleUnavailablePoolSeat, isExplicitStaticRequest, MAX_COOLDOWN_WAIT_MS,
  POOL_MARKER, recoverOpenAISeat, requestBodyAllowed, selectOpenAISeat,
  transformedBody, waitWithAbort,
} from "./v2-provider-request.mjs";
import { usageUpdateFromHeaders } from "./oauth-pool-ordering.mjs";
import { codexUsageUpdateFromHeaders } from "./openai-codex-usage.mjs";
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

function cooldownFromResponse(response, now = Date.now()) {
  const retryAfter = response.headers.get("retry-after");
  if (!retryAfter) return DEFAULT_COOLDOWN_MS;
  const seconds = Number(retryAfter);
  if (Number.isFinite(seconds)) return Math.max(seconds * 1000, DEFAULT_COOLDOWN_MS);
  const date = Date.parse(retryAfter);
  return Number.isFinite(date) ? Math.max(date - now, DEFAULT_COOLDOWN_MS) : DEFAULT_COOLDOWN_MS;
}

function logRateLimitCooldown(provider, account, status, retryAfter, cooldownMs, cooldownUntil) {
  console.error(
    `[aidevops] OAuth pool: ${provider} ${status} rate-limited for ${poolAccountLabel(account)} ` +
    `(retry-after=${retryAfter || "none"}, cooldown=${Math.ceil(cooldownMs / 1000)}s, until=${new Date(cooldownUntil).toISOString()})`,
  );
}

function hasExplicitStaticXAIKey() {
  return Boolean(
    process.env.XAI_API_KEY &&
    process.env.XAI_API_KEY !== "aidevops-oauth-pool" &&
    process.env.AIDEVOPS_XAI_API_KEY_SOURCE !== "oauth-pool",
  );
}

async function selectPooledProviderSeat(runtime, event, provider, retry, checkEmpty) {
  const accounts = runtime.listAccounts(provider);
  if (accounts.length === 0) {
    checkEmpty();
    return null;
  }
  if (isExplicitStaticRequest(provider, event.request, hasExplicitStaticXAIKey())) return null;
  const skipKey = retry?.seat && accounts.some((a) => poolAccountKey(a) !== retry.seat)
    ? retry.seat : "";
  let account = await runtime.selectAccount(provider, skipKey);
  if (!account?.access && skipKey) account = await runtime.selectAccount(provider, "");
  if (account?.access) return account;
  const now = runtime.now();
  const earliestUntil = earliestRecoverableCooldown(accounts, now);
  const remaining = earliestUntil ? earliestUntil - now : 0;
  if (remaining > 0 && remaining <= runtime.maxCooldownWaitMs) {
    console.error(
      `[aidevops] OAuth pool: all ${provider} seats cooling down; waiting ${Math.ceil(remaining / 1000)}s until ${new Date(earliestUntil).toISOString()}`,
    );
    await runtime.sleep(remaining, event.request?.signal);
    account = await runtime.selectAccount(provider, "");
    if (account?.access) return account;
  }
  return handleUnavailablePoolSeat(runtime, event, provider, runtime.listAccounts(provider));
}

async function selectRequestAccount(runtime, event, provider, retry) {
  const checkEmpty = () => assertNoSentinelWithoutPoolAccounts(
    provider, PROVIDER_ACTIVATION_ENV[provider], runtime.getPoolFilePath(),
  );
  if (provider === "openai") return selectOpenAISeat(runtime, event, retry, checkEmpty);
  return selectPooledProviderSeat(runtime, event, provider, retry, checkEmpty);
}

function createHttpRequestHook(runtime) {
  return async function httpRequest(event) {
    const provider = event.model?.providerID;
    const skipStaticXAI = provider === "xai" && hasExplicitStaticXAIKey();
    if (!SUPPORTED_PROVIDERS.has(provider) || skipStaticXAI) return;
    const key = affinityKey(event);
    // Retry state holds the seat key (email + optional orgId, GH#38959), so a
    // rate-limited Team seat does not also skip the same-email Personal seat.
    // Consume immediately so an unavailable attempt never leaves stale skipKey.
    const retry = runtime.retryState.get(key);
    runtime.retryState.delete(key);
    const account = await selectRequestAccount(runtime, event, provider, retry);
    if (!account?.access) return;
    runtime.activateProvider(provider);
    const original = event.request;
    const rawBody = provider === "anthropic" && requestBodyAllowed(original)
      && !original.headers.get("content-encoding")
      ? await original.clone().text().catch(() => null) : null;
    const body = await transformedBody(original, provider, event.sessionID, rawBody);
    event.request = buildProviderRequest(provider, original, account, body, event.sessionID);
    runtime.requestAccounts.set(event.request, account);
    if (retry?.retrySeat) runtime.requestContexts.set(event.request, { refreshed: true });
    if (rawBody !== null) runtime.requestContexts.set(event.request, {
      rawBody, url: original.url, method: original.method,
      headers: new Headers(original.headers), seat: poolAccountKey(account),
      sessionID: event.sessionID,
    });
    const nowIso = new Date(runtime.now()).toISOString();
    const isInteractive = process.env.AIDEVOPS_HEADLESS !== "1" && process.env.AIDEVOPS_HEADLESS !== "true";
    runtime.updateAccount(provider, poolAccountKey(account), {
      lastUsed: nowIso,
      ...(isInteractive ? { interactiveLastUsed: nowIso } : {}),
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

/**
 * Persist the OpenAI seat's dual-window Codex usage headers (`x-codex-*`).
 * Best-effort: never throws, never reads the body.
 */
function recordOpenAIUsage(runtime, account, response) {
  try {
    const key = poolAccountKey(account);
    const stored = runtime.listAccounts("openai").find((a) => poolAccountKey(a) === key) || account;
    const patch = codexUsageUpdateFromHeaders(stored, response?.headers);
    if (patch) runtime.updateAccount("openai", key, patch);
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
    if (provider === "openai") recordOpenAIUsage(runtime, account, event.response);
    const { usageLimited, authFailed } = await classifyProviderResponse(provider, event.response);
    if (usageLimited) {
      const now = runtime.now();
      const retryAfter = event.response.headers.get("retry-after");
      const cooldown = provider === "openai"
        ? parseRetryAfterMs(event.response)
        : cooldownFromResponse(event.response, now);
      const cooldownUntil = now + cooldown;
      runtime.updateAccount(provider, poolAccountKey(account), {
        status: "rate-limited",
        cooldownUntil,
        lastUsed: new Date(now).toISOString(),
      });
      logRateLimitCooldown(provider, account, event.response.status, retryAfter, cooldown, cooldownUntil);
      runtime.retryState.set(key, { seat: poolAccountKey(account), delay: 0, cooldownUntil });
    } else if (authFailed && provider === "openai") {
      runtime.retryState.set(key, await recoverOpenAISeat(runtime, account, context));
    } else if (authFailed) {
      runtime.rejectAccount(provider, account);
      runtime.retryState.set(key, { seat: poolAccountKey(account), delay: 0 });
    }
    if (provider === "anthropic") event.response = transformResponseStream(event.response);
  };
}

function alignSingleSeatCooldownDelay(event, state, now) {
  if (event.decision?.retry !== true || !Number.isFinite(state.cooldownUntil)) return;
  const remaining = state.cooldownUntil - now;
  if (remaining > (Number(event.decision.delay) || 0)) {
    event.decision = { ...event.decision, delay: remaining };
  }
}

function createRetryHook(runtime) {
  return function retry(event) {
    const provider = event.model?.providerID;
    const key = affinityKey(event);
    const state = runtime.retryState.get(key);
    if (!state || !SUPPORTED_PROVIDERS.has(provider)) return;
    if (state.refreshSeat) {
      runtime.retryState.set(key, { retrySeat: state.refreshSeat });
      event.decision = { retry: true, delay: 0 };
      return;
    }
    const alternatives = runtime.listAccounts(provider).filter((account) => poolAccountKey(account) !== state.seat);
    if (alternatives.length === 0) {
      runtime.retryState.delete(key);
      alignSingleSeatCooldownDelay(event, state, runtime.now());
      return;
    }
    if (event.attempt > alternatives.length) return;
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
    now: dependencies.now || Date.now,
    sleep: dependencies.sleep || waitWithAbort,
    maxCooldownWaitMs: dependencies.maxCooldownWaitMs ?? MAX_COOLDOWN_WAIT_MS,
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
