// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

import { isCodexBackendRequest, transformOpenAIRequestBody } from "./openai-codex-request.mjs";
import { addBetaQueryParam, buildRequestHeaders, transformRequestBody } from "./provider-auth-request.mjs";
import { poolAccountKey } from "./oauth-pool.mjs";

const CODEX_RESPONSES = "https://chatgpt.com/backend-api/codex/responses";
export const POOL_MARKER = "aidevops-oauth-pool";
export const MAX_COOLDOWN_WAIT_MS = 15_000;
const PROVIDER_TITLES = { anthropic: "Anthropic", openai: "OpenAI", xai: "xAI" };

/** Abort-aware sleep used for bounded short-cooldown recovery in V2 hooks. */
export function waitWithAbort(ms, signal) {
  if (ms <= 0) return Promise.resolve();
  if (signal?.aborted) {
    return Promise.reject(signal.reason || new DOMException("Aborted", "AbortError"));
  }
  return new Promise((resolve, reject) => {
    const onAbort = () => {
      clearTimeout(timer);
      reject(signal.reason || new DOMException("Aborted", "AbortError"));
    };
    const timer = setTimeout(() => {
      signal?.removeEventListener("abort", onAbort);
      resolve();
    }, ms);
    signal?.addEventListener("abort", onAbort, { once: true });
  });
}

/** Earliest future cooldown timestamp across non-auth-error seats, or null. */
export function earliestRecoverableCooldown(accounts, now) {
  let earliest = null;
  for (const account of accounts) {
    if (account.status === "auth-error") continue;
    const until = Number(account.cooldownUntil);
    if (Number.isFinite(until) && until > now && (earliest === null || until < earliest)) {
      earliest = until;
    }
  }
  return earliest;
}

/** True when the request already carries an explicit non-sentinel API credential. */
export function isExplicitStaticRequest(provider, request, hasStaticXAI = false) {
  const auth = request.headers.get("authorization");
  if (provider === "anthropic") {
    const apiKey = request.headers.get("x-api-key");
    if (apiKey && apiKey !== POOL_MARKER) return true;
    return Boolean(auth && auth !== `Bearer ${POOL_MARKER}`);
  }
  if (provider === "xai") {
    if (hasStaticXAI) return true;
    return Boolean(auth && auth !== `Bearer ${POOL_MARKER}`);
  }
  return false;
}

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

export function requestBodyAllowed(request) {
  return !["GET", "HEAD"].includes(request.method.toUpperCase());
}

export async function transformedBody(request, provider, sessionID, rawBody) {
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

export function anthropicRequest(request, accessToken, body) {
  const headers = buildRequestHeaders(request, {}, accessToken);
  const betaRequest = addBetaQueryParam(request);
  const url = betaRequest instanceof Request ? betaRequest.url : betaRequest.toString();
  return rebuildRequest(request, url, headers, body);
}

// Pool-only logins skip OpenCode's native ChatGPT hook. Codex routes its
// prompt cache by session-id; children and forks share the host's affinity.
function setCodexSessionID(headers, sessionID) {
  if (headers.has("session-id")) return;
  const affinity = headers.get("x-session-affinity") || headers.get("x-session-id")
    || headers.get("x-opencode-session") || sessionID;
  if (affinity) headers.set("session-id", affinity);
}

export function buildProviderRequest(provider, request, account, body, sessionID) {
  if (provider === "anthropic") return anthropicRequest(request, account.access, body);
  const headers = new Headers(request.headers);
  headers.set("authorization", `Bearer ${account.access}`);
  if (provider === "xai") return rebuildRequest(request, request.url, headers, undefined);
  setCodexSessionID(headers, sessionID);
  headers.delete("chatgpt-account-id");
  if (account.accountId) headers.set("chatgpt-account-id", account.accountId);
  if (isCodexBackendRequest(request)) return rebuildRequest(request, request.url, headers, body);
  headers.delete("openai-organization");
  headers.delete("openai-project");
  return rebuildRequest(request, CODEX_RESPONSES, headers, body === undefined ? body : codexBody(body));
}

async function notifyUnavailableSeat(runtime, event, provider, message, variant = "error") {
  console.error(`[aidevops] ${message}`);
  if (!event.kind || event.kind === "primary") {
    const title = `${PROVIDER_TITLES[provider] || provider} OAuth`;
    await runtime.tui?.showToast({
      sessionID: event.sessionID,
      body: { title, message, variant, duration: 10000 },
    }).catch(() => {});
  }
}

async function unavailableOpenAISeat(runtime, event) {
  // V2 wraps HTTP hook exceptions in a generic stream error. Keep the
  // actionable diagnostic in the plugin log and the interactive TUI.
  const message = "No OpenAI pool account available; check account status and cooldowns";
  await notifyUnavailableSeat(runtime, event, "openai", message, "error");
  throw new Error(`[aidevops] ${message}`);
}

/**
 * Prevent a pool-backed request from leaking POOL_MARKER upstream when no seat
 * is eligible (GH#43347). On OpenCode 2.6+ hosts exposing `event.response` on
 * `http.request`, short-circuit recoverable rate limits with a synthetic 429
 * carrying `Retry-After`; otherwise fail closed by throwing an actionable error.
 */
export async function handleUnavailablePoolSeat(runtime, event, provider, accounts) {
  const now = runtime.now();
  const earliestUntil = earliestRecoverableCooldown(accounts, now);
  const message = earliestUntil
    ? `OAuth pool: no eligible ${provider} seat (rate-limited until ${new Date(earliestUntil).toISOString()}); run /model-accounts-pool status`
    : `OAuth pool: no eligible ${provider} seat (${accounts.length} seat(s), check auth/status); run /model-accounts-pool status`;
  await notifyUnavailableSeat(runtime, event, provider, message, earliestUntil ? "warning" : "error");
  if (earliestUntil && Object.hasOwn(event, "response")) {
    const retryAfterSec = Math.max(1, Math.ceil((earliestUntil - now) / 1000));
    event.response = new Response(
      JSON.stringify({ type: "error", error: { type: "rate_limit_error", message } }),
      {
        status: 429,
        headers: {
          "content-type": "application/json",
          "retry-after": String(retryAfterSec),
        },
      },
    );
    return null;
  }
  throw new Error(`[aidevops] ${message}`);
}

export async function selectOpenAISeat(runtime, event, retry, checkEmpty) {
  if (!pooledOpenAIRequest(event.request)) return null;
  const accounts = runtime.listAccounts("openai");
  if (!accounts.length) {
    checkEmpty();
    if (isCodexBackendRequest(event.request)) return null;
    return unavailableOpenAISeat(runtime, event);
  }
  const skipKey = retry?.seat && accounts.some((a) => poolAccountKey(a) !== retry.seat)
    ? retry.seat : "";
  const account = retry?.retrySeat
    ? accounts.find((a) => poolAccountKey(a) === retry.retrySeat &&
        ["active", "idle"].includes(a.status) && !(a.cooldownUntil > runtime.now()))
    : await runtime.selectAccount("openai", skipKey);
  return account?.access ? account : unavailableOpenAISeat(runtime, event);
}

export async function recoverOpenAISeat(runtime, account, context) {
  // Let the host rebuild/recheck the request rather than replaying a
  // consumed stream outside its egress hooks. Never cache token material.
  const seat = poolAccountKey(account);
  if (!context?.refreshed) {
    if (await runtime.refreshOpenAI(account)) return { refreshSeat: seat };
    // A failed refresh already applies its own backoff.
  } else if (runtime.listAccounts("openai").some((current) =>
    poolAccountKey(current) === seat && current.access === account.access)) {
    // Do not penalize a new sign-in that replaced the rejected bearer in flight.
    runtime.rejectAccount("openai", account);
  }
  return { seat, delay: 0 };
}
