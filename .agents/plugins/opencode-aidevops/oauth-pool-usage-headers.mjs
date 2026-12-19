// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

/**
 * Anthropic response-header and Claude CLI `rate_limit_info` usage parsers.
 * Captures dual-window (7d + 5h) telemetry without storing tokens or headers.
 * Pure JS with zero external imports.
 */

/** Unchanged observations newer than this are not rewritten (limits pool-lock churn). */
export const USAGE_REWRITE_INTERVAL_MS = 10 * 60 * 1000;

/** Window types, weekly first. Unknown window names rank last. */
const WINDOW_RANK = { seven_day: 0, seven_day_opus: 0, seven_day_sonnet: 0, five_hour: 1 };

const UNIFIED_HEADER_PREFIX = "anthropic-ratelimit-unified-";

/** Header-name window segments, weekly first, mapped to `rateLimitType` names. */
const HEADER_WINDOWS = [["7d", "seven_day"], ["5h", "five_hour"]];

export function toMs(value) {
  const n = Number(value);
  if (!Number.isFinite(n) || n <= 0) return 0;
  return n < 1e12 ? n * 1000 : n; // epoch seconds -> ms
}

function pctFromUtilization(utilization, status) {
  if (status === "rejected") return 0;
  if (typeof utilization !== "number" || !Number.isFinite(utilization) || utilization < 0) return null;
  const used = utilization <= 1 ? utilization * 100 : utilization;
  return Math.max(0, Math.min(100, Math.round(100 - used)));
}

/**
 * Build a patch from a Claude CLI `rate_limit_info` object. Returns null when
 * the event carries nothing usable. Never includes tokens or headers.
 * @param {object} info
 * @param {number} [now]
 */
export function usagePatchFromRateLimitInfo(info, now = Date.now()) {
  if (!info || typeof info !== "object") return null;
  const resetAt = toMs(info.resetsAt);
  if (!resetAt || resetAt <= now) return null;
  const remaining = pctFromUtilization(info.utilization, info.status);
  const usageWindow = typeof info.rateLimitType === "string" ? info.rateLimitType : null;
  const status = typeof info.status === "string" ? info.status : "";
  const patch = {
    usageResetAt: resetAt,
    usageRemainingPct: remaining,
    usageWindow,
    usageObservedAt: now,
  };
  if (usageWindow?.startsWith("seven_day")) {
    patch.usage7dResetAt = resetAt;
    patch.usage7dRemainingPct = remaining;
    if (status) patch.usage7dStatus = status;
  } else if (usageWindow === "five_hour") {
    patch.usage5hResetAt = resetAt;
    patch.usage5hRemainingPct = remaining;
    patch.usage5hObservedAt = now;
    if (status) patch.usage5hStatus = status;
  }
  return patch;
}

/**
 * Decide whether a new observation should replace the stored one. Weekly
 * windows win over shorter ones; otherwise the newer observation wins.
 * @param {object} account @param {object} patch @param {number} [now]
 */
export function shouldReplaceUsage(account, patch, now = Date.now()) {
  if (!patch) return false;
  const existingReset = toMs(account?.usageResetAt);
  if (!existingReset || existingReset <= now) return true;
  const er = WINDOW_RANK[account?.usageWindow] ?? 2;
  const nr = WINDOW_RANK[patch.usageWindow] ?? 2;
  if (nr !== er) return nr < er;
  return toMs(patch.usageObservedAt) >= toMs(account?.usageObservedAt);
}

/**
 * Merge a usage patch into an account while preserving a live weekly summary
 * when an incoming observation only carries a shorter 5h window.
 * @param {object} account @param {object|null} patch @param {number} [now]
 */
export function mergeUsagePatch(account, patch, now = Date.now()) {
  if (!patch) return null;
  if (shouldReplaceUsage(account, patch, now)) return patch;
  if (!(toMs(patch.usage5hResetAt) > now)) return null;
  const fiveHOnly = {
    usage5hResetAt: patch.usage5hResetAt,
    usage5hRemainingPct: patch.usage5hRemainingPct,
    usage5hObservedAt: patch.usage5hObservedAt || now,
  };
  if (patch.usage5hStatus) fiveHOnly.usage5hStatus = patch.usage5hStatus;
  return fiveHOnly;
}

function headerNumber(headers, name) {
  const raw = headers.get(UNIFIED_HEADER_PREFIX + name);
  const n = raw ? Number(raw) : Number.NaN;
  return Number.isFinite(n) ? n : undefined;
}

function windowFromAnthropicHeaders(headers, segment, windowName) {
  const resetsAt = headerNumber(headers, `${segment}-reset`);
  if (resetsAt === undefined) return null;
  return {
    status: headers.get(`${UNIFIED_HEADER_PREFIX}${segment}-status`) || undefined,
    resetsAt,
    rateLimitType: windowName,
    utilization: headerNumber(headers, `${segment}-utilization`),
  };
}

/**
 * Build a `rate_limit_info`-shaped object from Anthropic response headers
 * (t19127). Names verified against the installed Claude CLI and a live OAuth
 * response: `anthropic-ratelimit-unified-{7d,5h}-{reset,utilization,status}`
 * (reset in epoch seconds, utilization a 0-1 fraction), with the aggregate
 * `anthropic-ratelimit-unified-{reset,status,representative-claim}` fallback.
 * Reads only those headers. Returns null when none are present.
 * @param {Headers|undefined|null} headers
 */
export function rateLimitInfoFromHeaders(headers) {
  if (typeof headers?.get !== "function") return null;
  for (const [segment, window] of HEADER_WINDOWS) {
    const info = windowFromAnthropicHeaders(headers, segment, window);
    if (info) return info;
  }
  const resetsAt = headerNumber(headers, "reset");
  if (resetsAt === undefined) return null;
  return {
    status: headers.get(`${UNIFIED_HEADER_PREFIX}status`) || undefined,
    resetsAt,
    rateLimitType: headers.get(`${UNIFIED_HEADER_PREFIX}representative-claim`) || undefined,
  };
}

function isRedundantRewrite(account, patch, now) {
  const observedAt = patch.usageResetAt === undefined
    ? toMs(account?.usage5hObservedAt)
    : toMs(account?.usageObservedAt);
  if (now - observedAt >= USAGE_REWRITE_INTERVAL_MS) return false;
  const samePrimary = patch.usageResetAt === undefined || (
    toMs(account?.usageResetAt) === patch.usageResetAt
    && account?.usageRemainingPct === patch.usageRemainingPct
    && account?.usageWindow === patch.usageWindow
  );
  if (!samePrimary) return false;
  if (patch.usage5hResetAt === undefined) return true;
  return toMs(account?.usage5hResetAt) === patch.usage5hResetAt
    && account?.usage5hRemainingPct === patch.usage5hRemainingPct;
}

/**
 * Return the dual-window usage patch to persist for an Anthropic seat from
 * response headers, or null when nothing meaningful changed recently.
 * Captures both 7d and 5h windows simultaneously and preserves live 7d state
 * when a response only carries 5h headers.
 * @param {object} account - stored pool entry
 * @param {Headers|undefined|null} headers
 * @param {number} [now]
 */
export function usageUpdateFromHeaders(account, headers, now = Date.now()) {
  if (typeof headers?.get !== "function") return null;
  const info7d = windowFromAnthropicHeaders(headers, "7d", "seven_day");
  const info5h = windowFromAnthropicHeaders(headers, "5h", "five_hour");
  const rawPatch = usagePatchFromRateLimitInfo(info7d || info5h || rateLimitInfoFromHeaders(headers), now);
  if (!rawPatch) return null;

  const reset5h = toMs(info5h?.resetsAt);
  if (reset5h > now) {
    rawPatch.usage5hResetAt = reset5h;
    rawPatch.usage5hRemainingPct = pctFromUtilization(info5h.utilization, info5h.status);
    rawPatch.usage5hObservedAt = now;
    if (info5h.status) rawPatch.usage5hStatus = info5h.status;
  }
  const patch = mergeUsagePatch(account, rawPatch, now);
  if (!patch) return null;
  return isRedundantRewrite(account, patch, now) ? null : patch;
}
