// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn
import { harnessFingerprint } from "./v2-harness.mjs";

const windowMs = 60_000;

function matchingStart(item, type, data, created) {
  if (!item.value || type !== "session.step.started" || !data.assistantMessageID || created - item.at > windowMs) return;
  if (data.model?.id === item.model && data.model.providerID === item.provider && data.agent === item.agent) return item.value;
}

// Per location, provider independent. Consume a snapshot at step start, not
// completion: a late completion then cannot borrow a subsequent request.
export function createHarnessMonitor() {
  const pending = new Map();
  return {
    capture(event, managed) {
      const id = event.sessionID;
      if (!id) return;
      const previous = pending.get(id);
      const at = Date.now();
      // The context hook lacks a message ID. If captures overlap, withhold
      // all ambiguous receipts until the starts drain or the window expires.
      if (previous && at - previous.at <= windowMs) {
        previous.remaining++;
        previous.value = undefined;
        return;
      }
      pending.delete(id);
      const item = { at, remaining: 1, model: event.model?.id, provider: event.model?.providerID, agent: event.agent };
      pending.set(id, item);
      if (pending.size > 128) pending.delete(pending.keys().next().value);
      try {
        if (item.model && item.provider) item.value = harnessFingerprint(event, managed);
      } catch { /* Unknown host shapes must never block a turn. */ }
    },
    observe({ type, data, created } = {}) {
      const item = pending.get(data?.sessionID);
      if (!item) return;
      if (type === "session.deleted") pending.delete(data.sessionID);
      if (!["session.step.started", "session.step.failed"].includes(type) || !(created >= item.at)) return;
      // A failed step may already have supplied its start. Never let its
      // failure drain another outstanding start from an ambiguous batch.
      if (type === "session.step.failed" && !item.value) return;
      if (--item.remaining > 0) return;
      pending.delete(data.sessionID);
      return matchingStart(item, type, data, created);
    },
  };
}
