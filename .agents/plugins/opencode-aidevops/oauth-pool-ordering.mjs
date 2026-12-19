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
 * Data sources:
 *   - Anthropic response headers: `anthropic-ratelimit-unified-{7d,5h}-*`
 *   - OpenAI Codex response headers: `x-codex-{primary,secondary}-*`
 *   - Claude CLI stream-json `rate_limit_event.rate_limit_info`
 * Only numeric/enum fields are persisted. Pure JS with zero external imports.
 *
 * Mirrored in .agents/scripts/oauth-pool-lib/pool_ops_rotate.py.
 */

/** Seats at or below this weekly remaining percentage are not preferred. */
export const USAGE_REMAINING_FLOOR_PCT = 5;

/** Seats at or below this live 5h remaining percentage are burst-guarded. */
export const USAGE_5H_GUARD_FLOOR_PCT = 15;

/** Observations older than this are unknown even if the reset is still in the future. */
export const USAGE_MAX_AGE_MS = 8 * 24 * 60 * 60 * 1000;

/** Assumed pace (%/hour) for a freshly-reset seat (equivalent to 100% over 24h). */
const FRESHLY_RESET_PACE = 100 / 24;

/** Window types, weekly first. Unknown window names rank last. */
const WINDOW_RANK = { seven_day: 0, seven_day_opus: 0, seven_day_sonnet: 0, five_hour: 1 };

function toMs(value) {
  const n = Number(value);
  if (!Number.isFinite(n) || n <= 0) return 0;
  return n < 1e12 ? n * 1000 : n; // epoch seconds -> ms
}

function finitePct(value) {
  return typeof value === "number" && Number.isFinite(value) ? value : null;
}

/**
 * Returns the seat's usable reset time (epoch ms) or null when unknown:
 * no data, reset already passed, observation too old, or quota at/below floor.
 * @param {object} account @param {number} [now]
 * @returns {number|null}
 */
export function usableResetAt(account, now = Date.now()) {
  const reset = toMs(account?.usage7dResetAt) || toMs(account?.usageResetAt);
  if (!reset || reset <= now) return null;
  const observed = toMs(account?.usageObservedAt);
  if (observed && now - observed > USAGE_MAX_AGE_MS) return null;
  const pct = finitePct(account?.usage7dRemainingPct) ?? finitePct(account?.usageRemainingPct);
  if (pct !== null && pct <= USAGE_REMAINING_FLOOR_PCT) return null;
  return reset;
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
  const reset = toMs(account?.usage7dResetAt) || toMs(account?.usageResetAt);
  const observed = toMs(account?.usageObservedAt);
  const fiveHReset = toMs(account?.usage5hResetAt);
  const fiveHPct = finitePct(account?.usage5hRemainingPct);
  const fiveHGuarded = fiveHReset > now && fiveHPct !== null && fiveHPct <= USAGE_5H_GUARD_FLOOR_PCT;

  if (!reset) {
    if (fiveHGuarded) return { group: 2, pace: 0, reset: fiveHReset };
    return { group: 1, pace: 0, reset: 0 };
  }
  if (reset <= now) {
    // Window rolled over: treat seat as freshly reset (full budget) so it
    // immediately takes a turn and refreshes live headers instead of starving.
    if (fiveHGuarded) return { group: 2, pace: 0, reset: fiveHReset };
    return { group: 0, pace: FRESHLY_RESET_PACE, reset: 0 };
  }
  if (observed && now - observed > USAGE_MAX_AGE_MS) {
    if (fiveHGuarded) return { group: 2, pace: 0, reset: fiveHReset };
    return { group: 1, pace: 0, reset: 0 };
  }
  const pct = finitePct(account?.usage7dRemainingPct) ?? finitePct(account?.usageRemainingPct);
  if (pct !== null && pct <= USAGE_REMAINING_FLOOR_PCT) {
    return { group: 3, pace: 0, reset };
  }
  const hoursLeft = Math.max(1, (reset - now) / 3_600_000);
  const effPct = pct !== null ? pct : 50;
  let pace = effPct / hoursLeft;
  if (fiveHReset > now && fiveHPct !== null) {
    if (fiveHGuarded) return { group: 2, pace, reset };
    // Lightly weight 5h headroom (0.75..1.0) so bursty seats yield cleanly.
    pace *= 0.75 + 0.25 * Math.max(0, Math.min(1, fiveHPct / 100));
  }
  return { group: 0, pace, reset };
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
  const paceDiff = Math.round((kb.pace - ka.pace) * 10000);
  if (paceDiff !== 0) return paceDiff;
  return ka.reset - kb.reset;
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
  let remaining = null;
  if (info.status === "rejected") {
    remaining = 0;
  } else if (typeof info.utilization === "number" && info.utilization >= 0) {
    // Fraction (0-1) from the CLI; tolerate percentages above 1.
    const used = info.utilization <= 1 ? info.utilization * 100 : info.utilization;
    remaining = Math.max(0, Math.min(100, Math.round(100 - used)));
  }
  const usageWindow = typeof info.rateLimitType === "string" ? info.rateLimitType : null;
  const patch = {
    usageResetAt: resetAt,
    usageRemainingPct: remaining,
    usageWindow,
    usageObservedAt: now,
  };
  if (usageWindow && usageWindow.startsWith("seven_day")) {
    patch.usage7dResetAt = resetAt;
    patch.usage7dRemainingPct = remaining;
    if (typeof info.status === "string" && info.status) patch.usage7dStatus = info.status;
  } else if (usageWindow === "five_hour") {
    patch.usage5hResetAt = resetAt;
    patch.usage5hRemainingPct = remaining;
    patch.usage5hObservedAt = now;
    if (typeof info.status === "string" && info.status) patch.usage5hStatus = info.status;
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
  const rank = (w) => WINDOW_RANK[w] ?? 2;
  const er = rank(account?.usageWindow);
  const nr = rank(patch.usageWindow);
  if (nr !== er) return nr < er;
  return toMs(patch.usageObservedAt) >= toMs(account?.usageObservedAt);
}

/** Unchanged observations newer than this are not rewritten (limits pool-lock churn). */
export const USAGE_REWRITE_INTERVAL_MS = 10 * 60 * 1000;

const UNIFIED_HEADER_PREFIX = "anthropic-ratelimit-unified-";

/** Header-name window segments, weekly first, mapped to `rateLimitType` names. */
const HEADER_WINDOWS = [["7d", "seven_day"], ["5h", "five_hour"]];

function headerNumber(headers, name, prefix = UNIFIED_HEADER_PREFIX) {
  const raw = headers.get(prefix + name);
  if (raw === null || raw === "") return undefined;
  const n = Number(raw);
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
  if (!headers || typeof headers.get !== "function") return null;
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

function pctFromUtilization(utilization, status) {
  if (status === "rejected") return 0;
  if (typeof utilization !== "number" || !Number.isFinite(utilization) || utilization < 0) return null;
  const used = utilization <= 1 ? utilization * 100 : utilization;
  return Math.max(0, Math.min(100, Math.round(100 - used)));
}

/**
 * Return the dual-window usage patch to persist for an Anthropic seat from
 * response headers, or null when nothing meaningful changed recently.
 * Captures both 7d and 5h windows simultaneously.
 * @param {object} account - stored pool entry
 * @param {Headers|undefined|null} headers
 * @param {number} [now]
 */
export function usageUpdateFromHeaders(account, headers, now = Date.now()) {
  if (!headers || typeof headers.get !== "function") return null;
  const info7d = windowFromAnthropicHeaders(headers, "7d", "seven_day");
  const info5h = windowFromAnthropicHeaders(headers, "5h", "five_hour");
  const primary = info7d || info5h || rateLimitInfoFromHeaders(headers);
  const patch = usagePatchFromRateLimitInfo(primary, now);
  if (!patch || !shouldReplaceUsage(account, patch, now)) return null;

  if (info5h) {
    const reset5h = toMs(info5h.resetsAt);
    if (reset5h > now) {
      patch.usage5hResetAt = reset5h;
      patch.usage5hRemainingPct = pctFromUtilization(info5h.utilization, info5h.status);
      patch.usage5hObservedAt = now;
      if (info5h.status) patch.usage5hStatus = info5h.status;
    }
  }
  const primaryUnchanged = toMs(account?.usageResetAt) === patch.usageResetAt &&
    account?.usageRemainingPct === patch.usageRemainingPct &&
    account?.usageWindow === patch.usageWindow;
  const fiveHUnchanged = patch.usage5hResetAt === undefined || (
    toMs(account?.usage5hResetAt) === patch.usage5hResetAt &&
    account?.usage5hRemainingPct === patch.usage5hRemainingPct
  );
  if (primaryUnchanged && fiveHUnchanged && now - toMs(account?.usageObservedAt) < USAGE_REWRITE_INTERVAL_MS) {
    return null;
  }
  return patch;
}

function codexWindowFromHeaders(headers, prefix, now) {
  const usedPct = headerNumber(headers, `${prefix}-used-percent`, "x-codex-");
  const resetAfterSec = headerNumber(headers, `${prefix}-reset-after-seconds`, "x-codex-");
  const resetAtSec = headerNumber(headers, `${prefix}-reset-at`, "x-codex-");
  let resetAt = resetAtSec !== undefined ? toMs(resetAtSec) : 0;
  if (!resetAt && resetAfterSec !== undefined && resetAfterSec > 0) {
    resetAt = now + Math.round(resetAfterSec * 1000);
  }
  if (usedPct === undefined && !resetAt) return null;
  const remaining = usedPct !== undefined
    ? Math.max(0, Math.min(100, Math.round(100 - usedPct)))
    : null;
  return { resetAt: resetAt > now ? resetAt : 0, remaining };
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

  const patch = { usageObservedAt: now };
  if (weekly) {
    if (weekly.resetAt) {
      patch.usage7dResetAt = weekly.resetAt;
      patch.usageResetAt = weekly.resetAt;
    }
    if (weekly.remaining !== null) {
      patch.usage7dRemainingPct = weekly.remaining;
      patch.usageRemainingPct = weekly.remaining;
    }
    patch.usageWindow = "seven_day";
  }
  if (fiveH) {
    if (fiveH.resetAt) patch.usage5hResetAt = fiveH.resetAt;
    if (fiveH.remaining !== null) patch.usage5hRemainingPct = fiveH.remaining;
    patch.usage5hObservedAt = now;
    if (!weekly) {
      if (fiveH.resetAt) patch.usageResetAt = fiveH.resetAt;
      if (fiveH.remaining !== null) patch.usageRemainingPct = fiveH.remaining;
      patch.usageWindow = "five_hour";
    }
  }
  const prevPct = finitePct(account?.usageRemainingPct);
  const nextPct = finitePct(patch.usageRemainingPct);
  const prev5h = finitePct(account?.usage5hRemainingPct);
  const next5h = finitePct(patch.usage5hRemainingPct);
  const pctChanged = (nextPct !== null && prevPct !== nextPct) || (next5h !== null && prev5h !== next5h);
  const resetShifted = (patch.usageResetAt && Math.abs(toMs(account?.usageResetAt) - patch.usageResetAt) > 60_000) ||
    (patch.usage5hResetAt && Math.abs(toMs(account?.usage5hResetAt) - patch.usage5hResetAt) > 60_000);
  if (!pctChanged && !resetShifted && now - toMs(account?.usageObservedAt) < USAGE_REWRITE_INTERVAL_MS) {
    return null;
  }
  return patch;
}

/** Human-readable usage summary for `model-accounts-pool list`. */
export function describeUsage(account, now = Date.now()) {
  const reset = toMs(account?.usage7dResetAt) || toMs(account?.usageResetAt);
  const fiveHReset = toMs(account?.usage5hResetAt);
  const fiveHPct = finitePct(account?.usage5hRemainingPct);
  const fiveHSuffix = fiveHReset > now && fiveHPct !== null ? ` (5h: ${fiveHPct}% left)` : "";
  if (!reset) return fiveHSuffix ? `5h: ${fiveHPct}% left` : "unknown";
  if (reset <= now) return `reset (ready to refresh)${fiveHSuffix}`;
  const hours = Math.round((reset - now) / 3600000);
  const when = hours >= 48 ? `${Math.round(hours / 24)}d` : `${hours}h`;
  const pctVal = finitePct(account?.usage7dRemainingPct) ?? finitePct(account?.usageRemainingPct);
  const pct = pctVal !== null ? `${pctVal}% left` : "remaining unknown";
  return `resets in ${when} (${new Date(reset).toISOString()}), ${pct}${fiveHSuffix}`;
}
