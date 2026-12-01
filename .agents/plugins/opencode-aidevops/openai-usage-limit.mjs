// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

// ---------------------------------------------------------------------------
// OpenAI usage-limit classification for the provider fetch guard
// (openai-provider-auth.mjs).
//
// GH#40921: ChatGPT `usage_limit_reached` bodies carry the real reset
// (`resets_at` epoch seconds, or `resets_in_seconds`). The pool cooldown
// follows it, so an account exhausted for hours stays unroutable until then
// instead of looking usable again after the 5-minute floor. When the limit
// leaves no pooled account able to serve, an auto-routed compaction model on
// OpenAI is re-routed for the next instance and the user is told once
// (compaction-route-notice.mjs).
// ---------------------------------------------------------------------------

import { getAccounts, patchAccount } from "./oauth-pool.mjs";
import { parseRetryAfterValue } from "./provider-auth-pool-recovery.mjs";
import { poolRateLimitedUntil } from "./provider-rate-limits.mjs";

const DEFAULT_OPENAI_COOLDOWN_MS = 300_000;
const MAX_USAGE_RESET_MS = 8 * 24 * 60 * 60 * 1000;
// Plan or billing exhaustion; plain rate-limit wording is transient.
const QUOTA_MARKERS = ["usage_limit_reached", "usage limit", "usage_not_included", "insufficient_quota", "quota"];
const USAGE_LIMIT_MARKERS = [
  "usage limit",
  "rate limit",
  "too many requests",
  "quota",
  "insufficient_quota",
  "rate_limit_exceeded",
];

export function parseRetryAfterMs(response) {
  const raw = response.headers?.get?.("retry-after");
  const parsed = raw ? parseRetryAfterValue(raw) : null;
  return Math.max(parsed ?? DEFAULT_OPENAI_COOLDOWN_MS, DEFAULT_OPENAI_COOLDOWN_MS);
}

export async function readOpenAIErrorPayload(response) {
  try {
    const cloned = response.clone();
    const contentType = cloned.headers?.get?.("content-type") || "";
    if (contentType.includes("application/json")) return await cloned.json();
    return { error: { message: await cloned.text() } };
  } catch { return null; }
}

function parseJsonError(text) {
  try {
    const parsed = JSON.parse(text);
    const inner = parsed?.error ?? parsed;
    return inner && typeof inner === "object" ? inner : null;
  } catch {
    return null; // Plain-text body.
  }
}

// A JSON body sent without a JSON content type arrives as message text.
function usageLimitError(payload) {
  const error = payload?.error ?? payload ?? {};
  if (typeof error === "string") return { message: error };
  if (error.type || error.code) return error;
  if (typeof error.message !== "string") return error;
  const inner = parseJsonError(error.message);
  return inner ? { ...inner, message: inner.message ?? error.message } : error;
}

function statedResetAt(error, now) {
  const resetsAt = Number(error.resets_at) * 1000;
  if (resetsAt > now) return resetsAt;
  const resetsIn = Number(error.resets_in_seconds) * 1000;
  return resetsIn > 0 ? now + resetsIn : 0;
}

/**
 * Classify a usage-limit response and size its pool cooldown. Capped at
 * 8 days. `quota` separates plan/billing exhaustion from transient rate
 * limits; `resetAt` is 0 unless the provider stated a reset.
 * @returns {Promise<{ quota: boolean, cooldownMs: number, resetAt: number }>}
 */
export async function openAIUsageLimitInfo(response, now = Date.now()) {
  const error = usageLimitError(await readOpenAIErrorPayload(response));
  const text = [error.type, error.code, error.message].map((value) => String(value || "").toLowerCase());
  const quota = text.some((value) => QUOTA_MARKERS.some((marker) => value.includes(marker)));
  const reset = statedResetAt(error, now);
  const bodyMs = reset ? Math.min(reset - now, MAX_USAGE_RESET_MS) : 0;
  const cooldownMs = Math.max(parseRetryAfterMs(response), bodyMs);
  return { quota, cooldownMs, resetAt: bodyMs ? now + bodyMs : 0 };
}

export async function isOpenAIUsageLimitResponse(response) {
  if (response.status === 429) return true;
  if (![400, 403].includes(response.status)) return false;
  const payload = await readOpenAIErrorPayload(response);
  const error = payload?.error || payload;
  const code = String(error?.code || error?.type || "").toLowerCase();
  const message = String(error?.message || "").toLowerCase();
  return [code, message].some((text) => USAGE_LIMIT_MARKERS.some((marker) => text.includes(marker)));
}

export function markUsageLimited(account, limit) {
  patchAccount("openai", account.email, {
    status: "rate-limited",
    cooldownUntil: Date.now() + limit.cooldownMs,
    lastUsed: new Date().toISOString(),
  });
}

/**
 * After a quota exhaustion leaves no pooled OpenAI account able to serve,
 * re-route auto-selected compaction and notify once. Transient rate limits
 * never notify; only a reset the provider stated is shown.
 */
export function noteUsageLimitExhaustion(client, limit) {
  if (!limit.quota) return;
  if (!poolRateLimitedUntil(getAccounts("openai"))) return;
  import("./compaction-route-notice.mjs")
    .then(({ noteCompactionProviderExhausted }) => noteCompactionProviderExhausted({
      client, providerID: "openai", resetAt: limit.resetAt,
    }))
    .catch(() => {}); // Best effort: never affects the returned response.
}
