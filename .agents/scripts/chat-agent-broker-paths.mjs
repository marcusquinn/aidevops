// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
//
// chat-agent-broker-paths.mjs — broker errors and the pure path/scope rules shared by the
// chat-agent broker modules: relative-path normalisation and audience root intersection.

export class BrokerError extends Error {
  constructor(status, message) {
    super(message);
    this.status = status;
  }
}

/** Normalised relative path ("" = root); rejects traversal and odd segments. */
export function cleanRel(input) {
  const raw = String(input ?? "").replace(/\\/g, "/");
  if (raw.includes("\0")) throw new BrokerError(400, "invalid path");
  const parts = raw.split("/").filter((s) => s !== "" && s !== ".");
  if (parts.some((s) => s === "..")) throw new BrokerError(400, "path traversal is not allowed");
  return parts.join("/");
}

export const under = (path, root) => root === "" || path === root || path.startsWith(root + "/");

/** Roots readable by every user: the deeper of each nested pair, minimised. */
export function scopeRoots(users, access) {
  if (!users.length) return [];
  const lists = users.map((u) => (Array.isArray(access?.[u]) ? access[u].map(cleanRel) : []));
  if (lists.some((l) => !l.length)) return [];
  const candidates = [...new Set(lists.flat())];
  const ok = candidates.filter((c) => lists.every((l) => l.some((r) => under(c, r))));
  return ok.filter((c) => !ok.some((o) => o !== c && under(c, o))).sort();
}
