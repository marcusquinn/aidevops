// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

// ---------------------------------------------------------------------------
// GH#40921: tell the user when this window's compaction model is out of usage.
//
// OpenCode 1.x copies `agent.compaction.model` into its per-instance Agent
// state once (agent.ts: `item.model = Provider.parseModel(value.model)`) and
// compacts with `agent.model ?? parent model` (session/compaction.ts). When a
// provider's usage limit leaves no pooled account able to serve, the running
// window keeps compacting on that provider and every compaction fails; a
// session at the threshold then retries compaction on each turn. Config-time
// routing skips the exhausted pool (compaction-routing.mjs), so a new
// OpenCode process compacts on the next candidate. This module re-routes the
// tracked config and gives that instruction once per process and model.
// ---------------------------------------------------------------------------

import { rerouteCompactionOffModel, rerouteCompactionOffProvider } from "./compaction-reroute.mjs";

const TOAST_DURATION_MS = 30_000;
const TOAST_REQUEST_TIMEOUT_MS = 1000;
const notified = new Set();

function resetLabel(resetAt, now) {
  if (!(Number(resetAt) > now)) return "";
  const date = new Date(Number(resetAt));
  const time = date.toLocaleTimeString([], { hour: "2-digit", minute: "2-digit" });
  if (date.toDateString() === new Date(now).toDateString()) return time;
  return `${date.toLocaleDateString([], { weekday: "short", day: "numeric", month: "short" })} ${time}`;
}

/**
 * Build the user-facing notice for an exhausted compaction route.
 * @param {{ from: string, to: string, noFallback?: boolean, resetAt?: number, now?: number }} change
 * @returns {{ title: string, message: string }}
 */
export function compactionExhaustedNotice({ from, to, noFallback = false, resetAt = 0, now = Date.now() }) {
  const until = resetLabel(resetAt, now);
  const cause = `${from} hit its usage limit${until ? ` (resets ${until})` : ""} and no other account can serve it. `;
  if (noFallback) {
    return {
      title: "Compaction model out of usage",
      message: `${cause}No other configured model can compact, so compaction keeps failing until the limit resets. `
        + "Connect another provider, such as Anthropic, or wait for the reset.",
    };
  }
  return {
    title: "Compaction model out of usage",
    message: `${cause}OpenCode fixes the compaction model at startup, so compaction keeps failing in this window. `
      + `Restart OpenCode and reopen the session to compact on ${to || "the session's own model"}.`,
  };
}

/**
 * Re-route auto-selected compaction off an exhausted provider and notify once
 * per process for each window model still compacting on it.
 * @param {object} options - `client` (toast), `providerID`, `resetAt` (ms),
 *   `now`, `log(message)`, `reroute(providerID)` (test seam)
 * @returns {{ title: string, message: string } | null} the notice shown, if any
 */
export function noteCompactionProviderExhausted({
  client,
  providerID,
  resetAt = 0,
  now = Date.now(),
  log = (message) => console.error(message),
  reroute = rerouteCompactionOffProvider,
} = {}) {
  const change = reroute(providerID).find((item) => item.running && !notified.has(item.from));
  if (!change) return null;
  notified.add(change.from);
  const notice = compactionExhaustedNotice({ ...change, resetAt, now });
  log(`[aidevops] compaction: ${change.from} usage-limited with no pooled account left; `
    + (change.noFallback ? "no fallback model is available" : `restart OpenCode to compact on ${change.to || "the parent model"}`));
  if (typeof client?.tui?.showToast === "function") {
    Promise.resolve()
      .then(() => client.tui.showToast({ body: { ...notice, variant: "warning", duration: TOAST_DURATION_MS } }))
      .catch(() => {}); // Best effort: a toast failure never affects the request.
  }
  return notice;
}

// GH#40922: OpenCode copies agent.compaction.model into per-instance Agent
// state at startup, so a rejection-driven reroute only applies after restart.
// Tell the user once per rejected model and process.
const noticed = new Set();

function rejectedMessage(model, change, persisted) {
  if (!persisted) {
    return `${model} was rejected for this account, but restart recovery could not be saved. `
      + "Manually select another compaction model before restarting OpenCode.";
  }
  if (change.noFallback) {
    return `${model} was rejected for this account and no other configured model can compact. `
      + "Connect another provider or manually select an available compaction model before restarting OpenCode.";
  }
  if (!change.to) {
    return `${model} was rejected for this account and the session's fallback model is unknown. `
      + "Manually select an available compaction model before restarting OpenCode.";
  }
  return `${model} was rejected for this account. OpenCode fixes the compaction model at startup. `
    + `Restart OpenCode and reopen the session to compact on ${change.to}.`;
}

/**
 * Show a one-time restart toast when `model` was rejected for compaction.
 * @param {object} options - `client` (toast), `model` (rejected provider/model),
 *   `persisted` (restart recovery saved), `reroute(model)` (running route details)
 * @returns {Promise<boolean>} whether toast delivery was confirmed; a timeout
 *   retains the claim because the event may already have been published
 */
export async function noteCompactionModelRejected({ client, model, persisted = true, reroute = rerouteCompactionOffModel } = {}) {
  const candidate = String(model || "");
  if (!candidate) return false;
  const change = reroute(candidate).find((item) => item.running);
  if (!change || noticed.has(candidate)) return false;
  if (typeof client?.tui?.showToast !== "function") return false;
  noticed.add(candidate);
  const controller = new AbortController();
  let timedOut = false;
  let timer;
  try {
    const timeout = new Promise((_, reject) => {
      timer = setTimeout(() => {
        timedOut = true;
        controller.abort();
        reject(new Error("Compaction notice request timed out"));
      }, TOAST_REQUEST_TIMEOUT_MS);
    });
    const request = client.tui.showToast({ signal: controller.signal, body: {
      title: "Compaction model unavailable",
      message: rejectedMessage(candidate, change, persisted),
      variant: "warning",
      duration: TOAST_DURATION_MS,
    } });
    const result = await Promise.race([request, timeout]);
    if (result?.error !== undefined) throw result.error;
    return true;
  } catch {
    // Retry confirmed failures, not ambiguous timeouts: abort cannot retract an event.
    if (!timedOut) noticed.delete(candidate);
    return false;
  } finally {
    clearTimeout(timer);
  }
}
