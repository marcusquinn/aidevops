// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

/**
 * Dual-window, budget-paced seat ordering (t19125 / budget-paced rotation).
 *
 * Usage windows are use-it-or-lose-it, so within one `priority` tier healthy
 * seats are ordered by burnable surplus pace (`remaining_pct / hours_to_reset`,
 * highest first): a seat expiring soon with ample headroom wins over one with
 * days left, while a nearly-spent seat yields to a fresher seat instead of
 * draining to 429. Seats whose recorded reset has already passed are treated
 * as freshly reset (100% headroom, ready to refresh) so they never starve
 * behind seats with future resets. Seats with <= 15% left in a live 5h burst
 * window are deprioritized ahead of 429 cascades. Seats with no usable data
 * compare equal to each other so callers' own tiebreak (LRU or seat key)
 * preserves existing behaviour.
 *
 * Mirrored in .agents/scripts/oauth-pool-lib/_seat_ordering.py.
 */

import { toMs } from "./oauth-pool-usage-headers.mjs";

export {
  USAGE_REWRITE_INTERVAL_MS,
  mergeUsagePatch,
  rateLimitInfoFromHeaders,
  shouldReplaceUsage,
  usagePatchFromRateLimitInfo,
  usageUpdateFromHeaders,
} from "./oauth-pool-usage-headers.mjs";

/** Seats at or below this weekly remaining percentage are not preferred. */
export const USAGE_REMAINING_FLOOR_PCT = 5;

/** Seats at or below this live 5h remaining percentage are burst-guarded. */
export const USAGE_5H_GUARD_FLOOR_PCT = 15;

/** Observations older than this are unknown even if the reset is still in the future. */
export const USAGE_MAX_AGE_MS = 8 * 24 * 60 * 60 * 1000;

/** Assumed pace (%/hour) for a freshly-reset seat (equivalent to 100% over 24h). */
const FRESHLY_RESET_PACE = 100 / 24;

function finitePct(value) {
  return typeof value === "number" && Number.isFinite(value) ? value : null;
}

function weeklyReset(account) {
  const direct = toMs(account?.usage7dResetAt);
  if (direct) return direct;
  return account?.usageWindow === "five_hour" ? 0 : toMs(account?.usageResetAt);
}

function weeklyPct(account) {
  const direct = finitePct(account?.usage7dRemainingPct);
  if (direct !== null) return direct;
  return account?.usageWindow === "five_hour" ? null : finitePct(account?.usageRemainingPct);
}

/**
 * Returns the seat's usable reset time (epoch ms) or null when unknown:
 * no data, reset already passed, observation too old, or quota at/below floor.
 * @param {object} account @param {number} [now]
 * @returns {number|null}
 */
export function usableResetAt(account, now = Date.now()) {
  const reset = weeklyReset(account);
  const observed = toMs(account?.usageObservedAt);
  const pct = weeklyPct(account);
  if (reset <= now) return null;
  if (observed && now - observed > USAGE_MAX_AGE_MS) return null;
  return pct !== null && pct <= USAGE_REMAINING_FLOOR_PCT ? null : reset;
}

function fiveHourState(account, now) {
  const reset = toMs(account?.usage5hResetAt);
  const pct = finitePct(account?.usage5hRemainingPct);
  const active = reset > now && pct !== null;
  return { reset, pct, active, guarded: active && pct <= USAGE_5H_GUARD_FLOOR_PCT };
}

function activeSeatPaceKey(account, reset, fiveH, now) {
  const pct = weeklyPct(account);
  if (pct !== null && pct <= USAGE_REMAINING_FLOOR_PCT) {
    return { group: 3, pace: 0, reset };
  }
  const basePace = (pct ?? 50) / Math.max(1, (reset - now) / 3_600_000);
  if (fiveH.guarded) return { group: 2, pace: basePace, reset };
  const weight = fiveH.active ? (0.75 + 0.25 * Math.max(0, Math.min(1, fiveH.pct / 100))) : 1;
  return { group: 0, pace: basePace * weight, reset };
}

/**
 * Classify a seat for budget-paced rotation ordering.
 * Group 0: healthy known seat or freshly-reset seat (ordered by pace desc, reset asc).
 * Group 1: unknown seat (no usage telemetry; caller LRU tiebreak applies).
 * Group 2: 5h burst-guarded seat (live 5h remaining <= USAGE_5H_GUARD_FLOOR_PCT).
 * Group 3: weekly exhausted seat (live weekly remaining <= USAGE_REMAINING_FLOOR_PCT).
 * @param {object} account @param {number} [now]
 * @returns {{ group: number, pace: number, reset: number }}
 */
export function seatOrderingKey(account, now = Date.now()) {
  const reset = weeklyReset(account);
  const observed = toMs(account?.usageObservedAt);
  const fiveH = fiveHourState(account, now);
  const stale = observed > 0 && now - observed > USAGE_MAX_AGE_MS;

  if (!reset || stale || reset <= now) {
    if (fiveH.guarded) return { group: 2, pace: 0, reset: fiveH.reset };
    const freshlyReset = reset > 0 && !stale;
    return { group: freshlyReset ? 0 : 1, pace: freshlyReset ? FRESHLY_RESET_PACE : 0, reset: 0 };
  }
  return activeSeatPaceKey(account, reset, fiveH, now);
}

/**
 * Compare two seats of equal priority by dual-window budget pace and reset.
 * Returns 0 when neither has distinguishing data, so the caller's tiebreak applies.
 * @param {object} a @param {object} b @param {number} [now]
 */
export function compareByReset(a, b, now = Date.now()) {
  const ka = seatOrderingKey(a, now);
  const kb = seatOrderingKey(b, now);
  if (ka.group !== kb.group) return ka.group - kb.group;
  if (ka.group === 1) return 0;
  const paceDiff = Math.round(kb.pace * 10000) - Math.round(ka.pace * 10000);
  return paceDiff !== 0 ? paceDiff : ka.reset - kb.reset;
}

/** Human-readable usage summary for `model-accounts-pool list`. */
export function describeUsage(account, now = Date.now()) {
  const reset = weeklyReset(account);
  const observed = toMs(account?.usageObservedAt);
  const stale = observed > 0 && now - observed > USAGE_MAX_AGE_MS;
  const fiveH = fiveHourState(account, now);
  const fiveHSuffix = fiveH.active ? ` (5h: ${fiveH.pct}% left)` : "";
  if (!reset || stale) return fiveH.active ? `5h: ${fiveH.pct}% left` : "unknown";
  if (reset <= now) return `reset (ready to refresh)${fiveHSuffix}`;
  const hours = Math.round((reset - now) / 3600000);
  const when = hours >= 48 ? `${Math.round(hours / 24)}d` : `${hours}h`;
  const pctVal = weeklyPct(account);
  const pct = pctVal !== null ? `${pctVal}% left` : "remaining unknown";
  return `resets in ${when} (${new Date(reset).toISOString()}), ${pct}${fiveHSuffix}`;
}
