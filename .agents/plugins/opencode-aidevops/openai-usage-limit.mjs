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
// Plan or billing exhaustion. Error codes decide first: an explicit transient
// code stays transient even when its message mentions a "quota".
const QUOTA_CODES = ["usage_limit_reached", "usage_not_included", "insufficient_quota"];
const TRANSIENT_CODES = ["rate_limit_exceeded", "rate_limit"];
const QUOTA_MESSAGE_MARKERS = ["usage limit", "quota"];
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

function includesAny(values, markers) {
  return values.some((value) => markers.some((marker) => value.includes(marker)));
}

function isQuotaExhaustion(error) {
  const codes = [error.type, error.code].map((value) => String(value || "").toLowerCase());
  if (includesAny(codes, QUOTA_CODES)) return true;
  if (includesAny(codes, TRANSIENT_CODES)) return false;
  return includesAny([String(error.message || "").toLowerCase()], QUOTA_MESSAGE_MARKERS);
}

/**
 * Classify a usage-limit response and size its pool cooldown (capped at
 * 8 days). `quota` separates plan/billing exhaustion from transient rate
 * limits; `resetAt` is the provider-stated reset, uncapped, or 0.
 * @returns {Promise<{ quota: boolean, cooldownMs: number, resetAt: number }>}
 */
export async function openAIUsageLimitInfo(response, now = Date.now()) {
  const error = usageLimitError(await readOpenAIErrorPayload(response));
  const resetAt = statedResetAt(error, now);
  const bodyMs = resetAt ? Math.min(resetAt - now, MAX_USAGE_RESET_MS) : 0;
  const cooldownMs = Math.max(parseRetryAfterMs(response), bodyMs);
  return { quota: isQuotaExhaustion(error), cooldownMs, resetAt };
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

// `usageResetAt` keeps the provider-stated reset (0 when none was stated)
// beside the capped cooldown, so the notice never shows a guessed time.
export function markUsageLimited(account, limit) {
  patchAccount("openai", account.email, {
    status: "rate-limited",
    cooldownUntil: Date.now() + limit.cooldownMs,
    usageResetAt: limit.resetAt || 0,
    lastUsed: new Date().toISOString(),
  });
}

// The pool serves again when its earliest cooldown ends. Show that account's
// stated reset; when its cooldown was a guess, show none.
function poolStatedReset(accounts, until) {
  const first = accounts.find((account) => Number(account?.cooldownUntil) === until);
  return Number(first?.usageResetAt) || 0;
}

/**
 * After a quota exhaustion leaves no pooled OpenAI account able to serve,
 * re-route auto-selected compaction and notify once. Transient rate limits
 * never notify.
 */
export function noteUsageLimitExhaustion(client, limit) {
  if (!limit.quota) return;
  const accounts = getAccounts("openai");
  const until = poolRateLimitedUntil(accounts);
  if (!until) return;
  import("./compaction-route-notice.mjs")
    .then(({ noteCompactionProviderExhausted }) => noteCompactionProviderExhausted({
      client, providerID: "openai", resetAt: poolStatedReset(accounts, until),
    }))
    .catch(() => {}); // Best effort: never affects the returned response.
}
