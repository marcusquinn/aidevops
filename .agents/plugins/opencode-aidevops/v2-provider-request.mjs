// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

import { isCodexBackendRequest, transformOpenAIRequestBody } from "./openai-codex-request.mjs";
import { addBetaQueryParam, buildRequestHeaders, transformRequestBody } from "./provider-auth-request.mjs";
import { poolAccountKey } from "./oauth-pool.mjs";
import { isPoolManagedCredential, notifyUnavailableSeat, POOL_MARKER } from "./v2-provider-cooldown.mjs";

const CODEX_RESPONSES = "https://chatgpt.com/backend-api/codex/responses";
export { POOL_MARKER };

// GH#42731: without a native ChatGPT credential the host builds a Platform
// request. Only our activation marker (or an inherited V1 oauth-pool token,
// GH#43943) authorizes switching that request to OAuth.
function pooledOpenAIRequest(request) {
  const url = new URL(request.url);
  if (url.origin === "https://chatgpt.com" && isCodexBackendRequest(request)) return true;
  const auth = request.headers.get("authorization");
  const bearer = auth?.startsWith("Bearer ") ? auth.slice(7) : null;
  if (!isPoolManagedCredential("openai", bearer)) return false;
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

async function unavailableOpenAISeat(runtime, event) {
  // V2 wraps HTTP hook exceptions in a generic stream error. Keep the
  // actionable diagnostic in the plugin log and the interactive TUI.
  const message = "No OpenAI pool account available; check account status and cooldowns";
  await notifyUnavailableSeat(runtime, event, "openai", message, "error");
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
