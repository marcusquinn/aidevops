// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

import { comparePrefix, fingerprint, headerDigest } from "./openai-cache-prefix.mjs";

// GH#43311: compare the last context we control, before transport encoding.
// This covers WebSocket deltas and zstd without reading a request/response
// stream. These are observations, not a claim about the provider's cache key.
const MAX_SESSIONS = 64;
const enabled = () => process.env.AIDEVOPS_CACHE_STABILITY_LOG !== "0";

function compareHeader(before, after) {
  if (before === undefined || after === undefined) return "unknown";
  if (!before && !after) return "absent";
  if (!before || !after) return after ? "added" : "removed";
  return before === after ? "same" : "changed";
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

class OpenAICacheMonitor {
  #sessions = new Map();

  capture(event) {
    const id = event?.sessionID;
    if (!id) return;
    const sessions = this.#sessions;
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

  // Registered directly as a handshake callback, so retain this instance.
  route = (event) => {
    if (event?.kind !== "primary" || event.model?.providerID !== "openai") return;
    const state = this.#sessions.get(event.sessionID);
    if (!state?.pending || state.model !== event.model.id) return;
    try {
      state.pending.affinity = headerDigest(event, "session-id");
      state.pending.hostAffinity = headerDigest(event, "x-session-affinity");
      state.pending.account = headerDigest(event, "chatgpt-account-id");
    } catch {
      // Optional transport metadata; never read an authorization header.
    }
  };

  lifecycle({ type, data, created }) {
    const state = this.#sessions.get(data?.sessionID);
    if (!state) return;
    if (type === "session.deleted") this.#sessions.delete(data.sessionID);
    if (type === "session.compaction.ended") state.compactedAt = created;
    if (type === "session.step.failed" && state.pending?.captured <= created) state.pending = null;
  }

  // V2 serializes primary steps per session. Context precedes Step.Started;
  // retries rebuild it. Consume only a normalized, matching start/end pair.
  // A late event must not steal the next request's snapshot.
  complete(info) {
    const state = this.#sessions.get(info.sessionID);
    const current = state?.pending;
    if (!current || info.providerID !== "openai" || info.modelID !== state.model) return;
    if (!(current.captured <= info.time?.created && info.time.created <= info.time.completed)) return;
    state.pending = null;
    if (!enabled()) {
      this.#sessions.delete(info.sessionID);
      return;
    }
    const observation = describe(state, current, info.time.completed);
    state.previous = { ...current, completed: info.time.completed };
    return observation;
  }
}

/** One instance per location. Never expose a hash, header, ID or content in the result. */
export function createOpenAICacheMonitor() {
  return new OpenAICacheMonitor();
}
