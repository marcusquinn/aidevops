// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

import { createHash } from "node:crypto";

// In-memory only. Never log a digest or the value it represents.
const MAX_MESSAGES = 2048;
const MAX_BYTES = 2 * 1024 * 1024;
const hash = (text) => createHash("sha256").update(text).digest("base64");

function contextDigest() {
  let remaining = MAX_BYTES;
  // Reject media buffers and over-budget strings during traversal, before
  // building an unbounded JSON copy of a screenshot or a nested tool result.
  let units = MAX_BYTES;
  // JSON.stringify calls toJSON() (e.g. Buffer) before the replacer, so test
  // the original holder value, not the already-converted one.
  function bounded(key, value) {
    units -= key.length + 1 + (typeof value === "string" ? value.length : 0);
    if (units < 0 || ArrayBuffer.isView(value) || ArrayBuffer.isView(this?.[key])) {
      throw new RangeError("Unsupported diagnostic input");
    }
    return value;
  }
  return (value) => {
    const text = JSON.stringify(value, bounded);
    remaining -= Buffer.byteLength(text);
    if (remaining < 0) throw new RangeError("Context exceeds diagnostic limit");
    return hash(text);
  };
}

export function fingerprint({ system, messages, tools, model }) {
  if (!Array.isArray(system) || !tools || typeof tools !== "object") return null;
  if (!Array.isArray(messages) || !messages.length || messages.length > MAX_MESSAGES) return null;
  const digest = contextDigest();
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

export function comparePrefix(before, after) {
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

export function headerDigest(event, name) {
  if (event.request) {
    const value = event.request.headers.get(name);
    return value ? hash(value) : null;
  }
  // WebSocket handshake headers are a record. Read only the named value.
  const key = Object.keys(event.headers).find((k) => k.toLowerCase() === name);
  return key && event.headers[key] ? hash(event.headers[key]) : null;
}
