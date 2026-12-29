// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn
import { createHash } from "node:crypto";

const digest = value => createHash("sha256").update(value).digest("hex");
export const instructionDigest = (initial, updates) => digest(JSON.stringify([initial, updates]));
export const primaryDigest = source => digest(source);

// Consult the same validated profile loaders as the agent transform, only on
// user prompts. Never replace the instructions or permissions in a model call.
export function createPrimaryRefresh(load, reload) {
  const registered = new Map();
  let inFlight;
  return {
    profiles(editor) {
      const profiles = load();
      registered.clear();
      for (const { name, system } of [...profiles.primary, ...profiles.custom]) {
        if (!editor.get(name)) registered.set(name, primaryDigest(system));
      }
      return profiles;
    },
    managed: name => registered.has(name),
    async prompt(getAgent) {
      if (!registered.size || !reload) return;
      try {
        if (inFlight) return await inFlight;
        const name = await getAgent();
        if (!registered.has(name)) return;
        const { primary, custom } = load();
        const next = [...primary, ...custom].find(p => p.name === name);
        if (!next || primaryDigest(next.system) === registered.get(name)) return;
        inFlight ??= Promise.resolve().then(reload).finally(() => { inFlight = undefined; });
        await inFlight;
      } catch { /* Host unavailable: keep the last good registration; retry next prompt. */ }
    },
  };
}

// OpenCode keeps the initial guide in the cached prefix and appends changes
// (including diffs) as system messages. Never scan user or tool text for them.
// The diagnostic independently checks these against native instructionDelta.
function updatesIn(messages) {
  const changes = [];
  for (const message of messages) {
    if (message?.role !== "system") continue;
    const parts = Array.isArray(message.content) ? message.content : [{ text: message.content }];
    for (const { text } of parts) {
      // The host can combine guide, Code Mode and MCP updates in one notice.
      // Include the complete native notice once, not just the changed lines.
      if (typeof text === "string" && /^(?:The instructions (?:from |changed|were removed)|New instructions )/m.test(text)) {
        changes.push(text);
      }
    }
  }
  return changes;
}

export function harnessFingerprint(event, managed) {
  const entries = [];
  for (const part of event.system) {
    for (const entry of part?.metadata?.experimental?.instructions || []) {
      if (entry?.key !== "core/instructions") continue;
      if (typeof entry.text !== "string" || !entry.text || !part.text?.includes(entry.text)) return;
      entries.push(entry.text);
    }
  }
  if (entries.length !== 1) return;
  const initial = entries[0];
  const primary = event.system[0]?.text;
  const agent = managed && primary && !primary.includes(initial) ? primaryDigest(primary) : "-";
  return `v2i1:${instructionDigest(initial, updatesIn(event.messages))}:${agent}`;
}

// Per location, provider independent. Consume a snapshot at step start, not
// completion: a late completion then cannot borrow a subsequent request.
export function createHarnessMonitor() {
  const pending = new Map();
  return {
    capture(event, managed) {
      const id = event.sessionID;
      const previous = pending.get(id);
      const at = Date.now();
      // The context hook lacks a message ID. If captures overlap, withhold
      // all ambiguous receipts until the starts drain or the window expires.
      if (previous && at - previous.at <= 60000) {
        previous.remaining++;
        previous.value = undefined;
        return;
      }
      pending.delete(id);
      if (!id) return;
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
      if (!item.value || type !== "session.step.started" || !data.assistantMessageID || created - item.at > 60000) return;
      if (data.model?.id === item.model && data.model.providerID === item.provider && data.agent === item.agent) return item.value;
    },
  };
}
