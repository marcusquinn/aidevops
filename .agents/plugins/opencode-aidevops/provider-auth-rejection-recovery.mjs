// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
/**
 * HTTP 401/403 auth-rejection recovery helpers for provider-auth.mjs.
 * Extracted to keep per-file complexity below the threshold.
 */

import {
  forceRefreshToken, getAccounts, normalizeExpiredCooldowns,
  markAuthRefreshFailure, markRejectedTokenFailure, poolAccountKey,
} from "./oauth-pool.mjs";
import {
  injectAccountToken, findSeat, getAvailableAlternates,
  rotateToAlternateAccount, isSeatUnavailable,
} from "./provider-auth-pool.mjs";

/** @param {number} status @returns {boolean} */
export function isAuthRejectionStatus(status) {
  return status === 401 || status === 403;
}

/**
 * Detect Anthropic HTTP 403 org-level OAuth blocks (oauth_not_allowed_for_organization).
 * Clones the response so callers can still read the body if all seats fail.
 * @param {Response} response @returns {Promise<boolean>}
 */
export async function isOrgOAuthNotAllowedError(response) {
  if (response.status !== 403) return false;
  try {
    const body = await response.clone().json();
    const err = body?.error;
    if (err?.details?.error_code === "oauth_not_allowed_for_organization") return true;
    const message = typeof err?.message === "string" ? err.message.toLowerCase() : "";
    return err?.type === "permission_error" && message.includes("oauth authentication is currently not allowed");
  } catch {
    return false;
  }
}

/** Force-refresh an Anthropic seat and update OpenCode's auth store. */
export async function forceRefreshCurrentAccount(client, currentAccount, currentLabel) {
  if (!currentAccount?.refresh) return null;
  const freshToken = await forceRefreshToken("anthropic", currentAccount);
  if (!freshToken || currentAccount.status === "auth-error") return null;
  try { await injectAccountToken(client, currentAccount); } catch { /* best-effort */ }
  console.error(`[aidevops] provider-auth: token refreshed for ${currentLabel} — retrying request`);
  return freshToken;
}

/** Reuse a concurrently refreshed unexpired seat token, or force-refresh once. */
export async function resolveRefreshedSeatToken(client, currentAccount, currentLabel, failedToken) {
  if (
    currentAccount?.access &&
    failedToken &&
    currentAccount.access !== failedToken &&
    currentAccount.expires > Date.now()
  ) {
    console.error(`[aidevops] provider-auth: reusing already-refreshed token for ${currentLabel} — retrying request`);
    return currentAccount.access;
  }
  return forceRefreshCurrentAccount(client, currentAccount, currentLabel);
}

/** Mark a rejected seat auth-error if not already quarantined. */
function quarantineRejectedSeat(seatKey, fallbackSeat = null) {
  const seat = (seatKey ? findSeat(getAccounts("anthropic"), seatKey) : null) || fallbackSeat;
  if (seat && seat.status !== "auth-error") markRejectedTokenFailure("anthropic", seat);
}

/** Try one recoverable refresh when an alternate fails on a cached non-org-blocked token. */
async function retryStaleAlternate(client, retried, alternate, retryFn) {
  const { rotated, cachedToken, ctx } = alternate;
  if (!isAuthRejectionStatus(retried.response.status)) return retried;
  if (rotated.token !== cachedToken || await isOrgOAuthNotAllowedError(retried.response)) return retried;
  const seat = findSeat(getAccounts("anthropic"), rotated.key);
  if (!seat || isSeatUnavailable(seat)) return retried;
  const freshToken = await resolveRefreshedSeatToken(client, seat, rotated.label, rotated.token);
  return freshToken ? retryFn(freshToken, rotated.key, ctx) : retried;
}

/** Pick the next untried alternate seat and snapshot its cached token before activation. */
async function nextAlternateSeat(client, excludeKey, tried) {
  const accounts = getAccounts("anthropic");
  normalizeExpiredCooldowns("anthropic", accounts);
  const alternates = getAvailableAlternates(accounts, excludeKey).filter((a) => !tried.has(poolAccountKey(a)));
  if (alternates.length === 0) return null;
  const cachedTokens = new Map(alternates.map((a) => [poolAccountKey(a), a.access]));
  const rotated = await rotateToAlternateAccount(client, alternates, false);
  return rotated ? { rotated, cachedToken: cachedTokens.get(rotated.key) } : null;
}

/**
 * Rotate through eligible alternate seats after an auth or permission rejection.
 * @param {any} client @param {Response} lastResponse @param {object} recovery
 */
export async function rotateAfterAuthRejection(client, lastResponse, recovery) {
  const { state, ctx, triedKeys, retryFn } = recovery;
  const tried = triedKeys ?? new Set();
  if (state.currentKey && state.currentKey !== "unknown") tried.add(state.currentKey);
  let response = lastResponse;
  let sessionAccountKey = state.currentKey !== "unknown" ? state.currentKey : null;
  while (true) {
    const next = await nextAlternateSeat(client, sessionAccountKey || state.currentKey, tried);
    if (!next) break;
    tried.add(next.rotated.key);
    console.error(`[aidevops] provider-auth: rotated to ${next.rotated.label} — retrying request`);
    const firstTry = await retryFn(next.rotated.token, next.rotated.key, ctx);
    const retried = await retryStaleAlternate(client, firstTry, { ...next, ctx }, retryFn);
    ({ response, sessionAccountKey } = retried);
    if (!isAuthRejectionStatus(response.status)) return { response, sessionAccountKey };
    quarantineRejectedSeat(next.rotated.key);
  }
  console.error(
    `[aidevops] provider-auth: ${response.status} for ${state.currentLabel} — all accounts exhausted. ` +
    `Pool has ${state.accounts.length} account(s). Use /model-accounts-pool to check status.`,
  );
  return { response, sessionAccountKey };
}

/** Handle 401/403 recovery: skip refresh on org blocks or quarantined seats, else refresh once then rotate. */
export async function recoverAuthRejection(client, response, recovery) {
  const { state, accessToken, ctx, retryFn } = recovery;
  const { currentAccount, currentKey, currentLabel } = state;
  if (await isOrgOAuthNotAllowedError(response)) {
    console.error(`[aidevops] provider-auth: 403 (oauth_not_allowed_for_organization) for ${currentLabel} — marking seat unavailable and rotating`);
    if (currentAccount) markRejectedTokenFailure("anthropic", currentAccount);
    return rotateAfterAuthRejection(client, response, recovery);
  }
  if (isSeatUnavailable(currentAccount)) {
    console.error(`[aidevops] provider-auth: ${response.status} for unavailable seat ${currentLabel} (${currentAccount.status}) — skipping refresh and rotating`);
    return rotateAfterAuthRejection(client, response, recovery);
  }
  console.error(`[aidevops] provider-auth: ${response.status} (invalid/revoked token) for ${currentLabel} — attempting refresh...`);
  const freshToken = await resolveRefreshedSeatToken(client, currentAccount, currentLabel, accessToken);
  if (freshToken) {
    const retried = await retryFn(freshToken, currentKey, ctx);
    if (!isAuthRejectionStatus(retried.response.status)) return retried;
    console.error(`[aidevops] provider-auth: ${retried.response.status} persisted after refresh for ${currentLabel} — marking seat unavailable and rotating`);
    quarantineRejectedSeat(currentKey, currentAccount);
    return rotateAfterAuthRejection(client, retried.response, recovery);
  }
  console.error(`[aidevops] provider-auth: refresh failed for ${currentLabel} — rotating to next account`);
  if (currentAccount && currentAccount.status !== "auth-error") markAuthRefreshFailure("anthropic", currentAccount);
  return rotateAfterAuthRejection(client, response, recovery);
}
