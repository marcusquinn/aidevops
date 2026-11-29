// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

import { routingModelIdentity } from "./model-routing.mjs";

/** Headless aidevops worker: its auth.json holds only the selected provider. */
export function isHeadlessWorkerSandbox(env = process.env) {
  return Boolean(env.AIDEVOPS_HEADLESS)
    && String(env.AIDEVOPS_SESSION_ORIGIN || "").toLowerCase() === "worker";
}

/**
 * GH#40693: a worker copies only its selected provider's credential, so a
 * global `agent.compaction.model` pin on another provider cannot work there.
 * Drop that pin (worker only; interactive pins are never changed) so
 * compaction routing picks a credentialed model, or compaction stays on the
 * worker's own model. Content-free: only the provider ID is logged.
 * @param {object} compaction - `config.agent.compaction` (mutable)
 * @param {object} opts - `workerSandbox`, `hasCredentials(providerID)`, `log(message)`
 * @returns {boolean} whether the pin was dropped
 */
export function releaseUncredentialedWorkerPin(compaction, { workerSandbox, hasCredentials, log }) {
  const pinned = String(compaction?.model || "");
  if (!workerSandbox || !pinned) return false;
  const { providerID } = routingModelIdentity(pinned);
  if (!providerID || hasCredentials(providerID)) return false;
  delete compaction.model;
  delete compaction.variant;
  log?.(`[aidevops] compaction pin provider "${providerID}" has no credentials in this worker; `
    + "routing compaction to a credentialed model");
  return true;
}
