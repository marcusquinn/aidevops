// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

import { createHash } from "node:crypto";

// GH#43311: compare the last context we control, before transport encoding.
// This covers WebSocket deltas and zstd without reading a request/response
// stream. These are observations, not a claim about the provider's cache key.
const MAX_SESSIONS = 64;
const MAX_MESSAGES = 2048;
const MAX_BYTES = 2 * 1024 * 1024;
const enabled = () => process.env.AIDEVOPS_CACHE_STABILITY_LOG !== "0";
const hash = (text) => createHash("sha256").update(text).digest("base64");

function fingerprint({ system, messages, tools, model }) {
  if (!Array.isArray(system) || !Array.isArray(messages) || !messages.length ||
      messages.length > MAX_MESSAGES || !tools || typeof tools !== "object") return null;
  let remaining = MAX_BYTES;
  // Reject media buffers and over-budget strings during traversal, before
  // building an unbounded JSON copy of a screenshot or a nested tool result.
  let units = MAX_BYTES;
  function bounded(key, value) {
    units -= key.length + 1 + (typeof value === "string" ? value.length : 0);
    if (units < 0 || ArrayBuffer.isView(value)) throw new RangeError("Unsupported diagnostic input");
    return value;
  }
  function digest(value) {
    const text = JSON.stringify(value, bounded);
    remaining -= Buffer.byteLength(text);
    if (remaining < 0) throw new RangeError("Context exceeds diagnostic limit");
    return hash(text);
  }

  return {
    tools: digest(tools),
    system: digest(system.map((part) => typeof part === "string" ? part : part.text)),
    variant: digest(model.variant ?? null),
    // OpenCode strips top-level stored message metadata before sending.
    // Keep provider metadata, including opaque reasoning replay, in the hash.
    history: messages.map(({ role, content, providerMetadata, native }) => ({
      digest: digest([role, content, providerMetadata, native]),
      role: ["assistant", "user", "tool", "system"].includes(role) ? role : "other",
    })),
  };
}

function comparePrefix(before, after) {
  for (const segment of ["tools", "system", "variant"]) {
    if (before[segment] !== after[segment]) return { segment };
  }
  const prior = before.history;
  const next = after.history;
  for (let i = 0; i < prior.length; i++) {
    if (prior[i].digest === next[i]?.digest) continue;
    return {
      segment: next[i] ? "history" : "shrink",
      index: i, prior_messages: prior.length, role: prior[i].role,
    };
  }
  return { segment: next.length > prior.length ? "append" : "unchanged" };
}

function compareHeader(before, after) {
  if (before === undefined || after === undefined) return "unknown";
  if (!before && !after) return "absent";
  if (!before || !after) return after ? "added" : "removed";
  return before === after ? "same" : "changed";
}

function headerDigest(event, name) {
  if (event.request) {
    const value = event.request.headers.get(name);
    return value ? hash(value) : null;
  }
  // WebSocket handshake headers are a record. Read only the named value.
  const key = Object.keys(event.headers).find((k) => k.toLowerCase() === name);
  return key && event.headers[key] ? hash(event.headers[key]) : null;
}

function describe(state, current, completed) {
  const prior = state.previous;
  if (!prior) return { segment: "baseline" };
  return {
    ...comparePrefix(prior, current),
    affinity: compareHeader(prior.affinity, current.affinity),
    host_affinity: compareHeader(prior.hostAffinity, current.hostAffinity),
    account: compareHeader(prior.account, current.account),
    compacted: state.compactedAt > prior.completed && state.compactedAt <= current.captured,
    gap_ms: completed - prior.completed,
  };
}

/** One instance per location. Never expose a hash, header, ID or content in the result. */
export function createOpenAICacheMonitor() {
  const sessions = new Map();

  function capture(event) {
    const id = event?.sessionID;
    if (!id) return;
    const prior = sessions.get(id);
    sessions.delete(id);
    const model = event.model;
    if (!enabled() || model?.providerID !== "openai" || !model.id) return;
    try {
      const snapshot = fingerprint(event);
      if (!snapshot) return;
      const state = prior?.model === model.id ? prior : { model: model.id };
      state.pending = { ...snapshot, captured: Date.now() };
      sessions.set(id, state);
      if (sessions.size > MAX_SESSIONS) sessions.delete(sessions.keys().next().value);
    } catch {
      // Oversized, binary or unserializable input must not affect inference.
    }
  }

  function route(event) {
    if (event?.kind !== "primary" || event.model?.providerID !== "openai") return;
    const state = sessions.get(event.sessionID);
    if (!state?.pending || state.model !== event.model.id) return;
    try {
      state.pending.affinity = headerDigest(event, "session-id");
      state.pending.hostAffinity = headerDigest(event, "x-session-affinity");
      state.pending.account = headerDigest(event, "chatgpt-account-id");
    } catch {
      // Optional transport metadata; never read an authorization header.
    }
  }

  function lifecycle({ type, data, created }) {
    const state = sessions.get(data?.sessionID);
    if (!state) return;
    if (type === "session.deleted") sessions.delete(data.sessionID);
    if (type === "session.compaction.ended") state.compactedAt = created;
    if (type === "session.step.failed" && state.pending?.captured <= created) state.pending = null;
  }

  // V2 serializes primary steps per session. Context precedes Step.Started;
  // retries rebuild it. Consume only a normalized, matching start/end pair.
  // A late event must not steal the next request's snapshot.
  function complete(info) {
    const state = sessions.get(info.sessionID);
    const current = state?.pending;
    if (!current || info.providerID !== "openai" || info.modelID !== state.model ||
        !(current.captured <= info.time?.created && info.time.created <= info.time.completed)) return;
    state.pending = null;
    if (!enabled()) {
      sessions.delete(info.sessionID);
      return;
    }
    const observation = describe(state, current, info.time.completed);
    state.previous = { ...current, completed: info.time.completed };
    return observation;
  }

  return { capture, route, lifecycle, complete };
}
