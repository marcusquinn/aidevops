// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

import { poolAccountKey, poolAccountLabel } from "./oauth-pool.mjs";

export const POOL_MARKER = "aidevops-oauth-pool";
export const MAX_COOLDOWN_WAIT_MS = 15_000;
export const PROVIDER_ACTIVATION_ENV = {
  anthropic: ["ANTHROPIC_API_KEY", "AIDEVOPS_ANTHROPIC_API_KEY_SOURCE"],
  openai: ["OPENAI_API_KEY", "AIDEVOPS_OPENAI_API_KEY_SOURCE"],
  xai: ["XAI_API_KEY", "AIDEVOPS_XAI_API_KEY_SOURCE"],
};
const PROVIDER_TITLES = { anthropic: "Anthropic", openai: "OpenAI", xai: "xAI" };
const inheritedPoolTokens = new Map();

/** Remember a V1 oauth-pool token overwritten during V2 activation (GH#43943). */
export function recordInheritedPoolToken(provider, token) {
  if (!token || token === POOL_MARKER) return;
  let tokens = inheritedPoolTokens.get(provider);
  if (!tokens) {
    tokens = new Set();
    inheritedPoolTokens.set(provider, tokens);
  }
  tokens.add(token);
}

/** True when credential is our pool sentinel or an inherited V1 oauth-pool token. */
export function isPoolManagedCredential(provider, credential) {
  if (!credential) return false;
  if (credential === POOL_MARKER) return true;
  const vars = PROVIDER_ACTIVATION_ENV[provider];
  if (vars && process.env[vars[1]] === "oauth-pool" && process.env[vars[0]] === credential) {
    return true;
  }
  return Boolean(inheritedPoolTokens.get(provider)?.has(credential));
}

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
  const bearer = auth?.startsWith("Bearer ") ? auth.slice(7) : null;
  if (provider === "anthropic") {
    const apiKey = request.headers.get("x-api-key");
    if (apiKey && !isPoolManagedCredential("anthropic", apiKey)) return true;
    return Boolean(auth && !isPoolManagedCredential("anthropic", bearer));
  }
  if (provider === "xai") {
    return hasStaticXAI || Boolean(auth && !isPoolManagedCredential("xai", bearer));
  }
  return false;
}

export function logRateLimitCooldown({ provider, account, status, retryAfter, cooldownMs, cooldownUntil }) {
  console.error(
    `[aidevops] OAuth pool: ${provider} ${status} rate-limited for ${poolAccountLabel(account)} ` +
    `(retry-after=${retryAfter || "none"}, cooldown=${Math.ceil(cooldownMs / 1000)}s, until=${new Date(cooldownUntil).toISOString()})`,
  );
}

export function alignSingleSeatCooldownDelay(event, state, now) {
  if (event.decision?.retry !== true || !Number.isFinite(state.cooldownUntil)) return;
  const remaining = state.cooldownUntil - now;
  if (remaining > (Number(event.decision.delay) || 0)) {
    event.decision = { ...event.decision, delay: remaining };
  }
}

export async function notifyUnavailableSeat(runtime, event, provider, message, variant = "error") {
  console.error(`[aidevops] ${message}`);
  if (!event.kind || event.kind === "primary") {
    const title = `${PROVIDER_TITLES[provider] || provider} OAuth`;
    await runtime.tui?.showToast({
      sessionID: event.sessionID,
      body: { title, message, variant, duration: 10000 },
    }).catch(() => {});
  }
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

export async function selectPooledProviderSeat(runtime, event, provider, retry, { checkEmpty, hasStaticXAI }) {
  const accounts = runtime.listAccounts(provider);
  if (accounts.length === 0) {
    checkEmpty();
    return null;
  }
  if (isExplicitStaticRequest(provider, event.request, hasStaticXAI)) return null;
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
