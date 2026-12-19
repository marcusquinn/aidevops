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
  if (usedPct === undefined && !resetAt) return null;
  const remaining = usedPct !== undefined
    ? Math.max(0, Math.min(100, Math.round(100 - usedPct)))
    : null;
  return { resetAt: resetAt > now ? resetAt : 0, remaining };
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
    if (!weekly) {
      applyWindowFields(patch, fiveH, { reset: "usageResetAt", pct: "usageRemainingPct" });
      patch.usageWindow = "five_hour";
    }
  }
  return patch;
}

function codexPatchChanged(account, patch) {
  const pctChanged =
    (finitePct(patch.usageRemainingPct) !== null && finitePct(account?.usageRemainingPct) !== patch.usageRemainingPct) ||
    (finitePct(patch.usage5hRemainingPct) !== null && finitePct(account?.usage5hRemainingPct) !== patch.usage5hRemainingPct);
  const resetShifted =
    (Boolean(patch.usageResetAt) && Math.abs(toMs(account?.usageResetAt) - patch.usageResetAt) > 60_000) ||
    (Boolean(patch.usage5hResetAt) && Math.abs(toMs(account?.usage5hResetAt) - patch.usage5hResetAt) > 60_000);
  return pctChanged || resetShifted;
}

/**
 * Return the dual-window usage patch to persist for an OpenAI ChatGPT Codex
 * seat from `x-codex-{primary,secondary}-{used-percent,reset-after-seconds}`
 * response headers, or null when absent or unchanged recently.
 * Primary = 5h burst window; secondary = 7d weekly window.
 * @param {object} account - stored pool entry
 * @param {Headers|undefined|null} headers
 * @param {number} [now]
 */
export function codexUsageUpdateFromHeaders(account, headers, now = Date.now()) {
  if (!headers || typeof headers.get !== "function") return null;
  const fiveH = codexWindowFromHeaders(headers, "primary", now);
  const weekly = codexWindowFromHeaders(headers, "secondary", now);
  if (!fiveH && !weekly) return null;
  const patch = buildCodexPatch(fiveH, weekly, now);
  const stale = now - toMs(account?.usageObservedAt) >= USAGE_REWRITE_INTERVAL_MS;
  return (stale || codexPatchChanged(account, patch)) ? patch : null;
}
