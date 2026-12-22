// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

/**
 * OpenAI ChatGPT Codex dual-window response header parser (`x-codex-*`).
 * Extracted from oauth-pool-ordering.mjs so provider-auth's offline VM probe
 * stays minimal and each module remains low-complexity.
 */

import { USAGE_REWRITE_INTERVAL_MS } from "./oauth-pool-ordering.mjs";

function toMs(value) {
  const n = Number(value);
  if (!Number.isFinite(n) || n <= 0) return 0;
  return n < 1e12 ? n * 1000 : n;
}

function finitePct(value) {
  return typeof value === "number" && Number.isFinite(value) ? value : null;
}

function codexHeaderNumber(headers, suffix) {
  const raw = headers.get(`x-codex-${suffix}`);
  if (raw === null || raw === "") return undefined;
  const n = Number(raw);
  return Number.isFinite(n) ? n : undefined;
}

function codexWindowFromHeaders(headers, prefix, now) {
  const usedPct = codexHeaderNumber(headers, `${prefix}-used-percent`);
  const resetAfterSec = codexHeaderNumber(headers, `${prefix}-reset-after-seconds`);
  const resetAtSec = codexHeaderNumber(headers, `${prefix}-reset-at`);
  const fromAt = resetAtSec !== undefined ? toMs(resetAtSec) : 0;
  const fromAfter = !fromAt && resetAfterSec > 0 ? now + Math.round(resetAfterSec * 1000) : 0;
  const resetAt = fromAt || fromAfter;
  const minutes = codexHeaderNumber(headers, `${prefix}-window-minutes`);
  const remaining = usedPct !== undefined
    ? Math.max(0, Math.min(100, Math.round(100 - usedPct)))
    : null;
  return { minutes, resetAt: resetAt > now ? resetAt : 0, remaining };
}

function classifyWindows(primary, secondary) {
  const windows = [primary, secondary].filter(win => win.remaining !== null || win.resetAt);
  if (primary.minutes === undefined && secondary.minutes === undefined) {
    // Legacy slots: a reset-less secondary may just be a zero-usage placeholder.
    return [windows.includes(primary) ? primary : null, secondary.resetAt ? secondary : null];
  }

  const timed = windows.filter(win => win.minutes > 0).sort((a, b) => a.minutes - b.minutes);
  const shortest = timed[0];
  const longest = timed.at(-1);
  // Use the longest non-burst window even for plans with a nonstandard week.
  const burst = shortest?.minutes <= 300 ? shortest : null;
  const weekly = longest?.minutes > 300 ? longest : null;
  const unclassified = windows.find(win => !(win.minutes > 0) && win.resetAt);
  if (burst) return [burst, weekly ?? unclassified];
  return [weekly ? unclassified : null, weekly];
}

function applyWindowFields(patch, win, keys) {
  if (!win) return;
  if (win.resetAt) patch[keys.reset] = win.resetAt;
  if (win.remaining !== null) patch[keys.pct] = win.remaining;
}

function buildCodexPatch(fiveH, weekly, now) {
  const patch = { usageObservedAt: now };
  if (weekly) {
    applyWindowFields(patch, weekly, { reset: "usage7dResetAt", pct: "usage7dRemainingPct" });
    applyWindowFields(patch, weekly, { reset: "usageResetAt", pct: "usageRemainingPct" });
    patch.usageWindow = "seven_day";
  }
  if (fiveH) {
    applyWindowFields(patch, fiveH, { reset: "usage5hResetAt", pct: "usage5hRemainingPct" });
    patch.usage5hObservedAt = now;
  }
  return patch;
}

function codexPatchChanged(account, patch) {
  const pctChanged =
    (finitePct(patch.usage7dRemainingPct) !== null && finitePct(account?.usage7dRemainingPct) !== patch.usage7dRemainingPct) ||
    (finitePct(patch.usage5hRemainingPct) !== null && finitePct(account?.usage5hRemainingPct) !== patch.usage5hRemainingPct);
  const resetShifted =
    (Boolean(patch.usage7dResetAt) && Math.abs(toMs(account?.usage7dResetAt) - patch.usage7dResetAt) > 60_000) ||
    (Boolean(patch.usage5hResetAt) && Math.abs(toMs(account?.usage5hResetAt) - patch.usage5hResetAt) > 60_000);
  return pctChanged || resetShifted;
}

/**
 * Return the dual-window usage patch to persist for an OpenAI ChatGPT Codex
 * seat from `x-codex-*` response headers, or null when absent or unchanged
 * recently. Window lengths, not slot names, identify burst and weekly usage.
 * @param {object} account - stored pool entry
 * @param {Headers|undefined|null} headers
 * @param {number} [now]
 */
export function codexUsageUpdateFromHeaders(account, headers, now = Date.now()) {
  if (!headers || typeof headers.get !== "function") return null;
  const [fiveH, weekly] = classifyWindows(
    codexWindowFromHeaders(headers, "primary", now),
    codexWindowFromHeaders(headers, "secondary", now),
  );
  if (!fiveH && !weekly) return null;
  const patch = buildCodexPatch(fiveH, weekly, now);
  const stale = now - toMs(account?.usageObservedAt) >= USAGE_REWRITE_INTERVAL_MS;
  return (stale || codexPatchChanged(account, patch)) ? patch : null;
}
