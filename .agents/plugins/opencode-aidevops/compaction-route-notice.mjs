// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

// GH#40922: OpenCode copies agent.compaction.model into per-instance Agent
// state at startup, so a rejection-driven reroute only applies after restart.
// Tell the user once per rejected model and process.
const noticed = new Set();

/**
 * Show a one-time restart toast when `model` was rejected for compaction.
 * @param {object} client - OpenCode client (best effort; absent client is ignored)
 * @param {string} model - rejected `provider/model`
 * @param {(model: string) => boolean} [affected] - whether compaction was routed to it
 * @returns {Promise<boolean>} whether a toast was shown
 */
export async function noteCompactionModelRejected(client, model, affected = () => true) {
  const candidate = String(model || "");
  if (!candidate || noticed.has(candidate) || !affected(candidate)) return false;
  if (typeof client?.tui?.showToast !== "function") return false;
  noticed.add(candidate);
  try {
    await client.tui.showToast({ body: {
      title: "Compaction model unavailable",
      message: `${candidate} was rejected for this account. Restart OpenCode to route compaction to the next model.`,
      variant: "warning",
    } });
    return true;
  } catch {
    return false;
  }
}
