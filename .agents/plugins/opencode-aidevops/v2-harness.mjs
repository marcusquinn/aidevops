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
