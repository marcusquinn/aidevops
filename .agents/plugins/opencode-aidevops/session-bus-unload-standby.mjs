// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

// GH#43797: Process-scoped standby presence and wake relay for OpenCode V2
// `serve` projects whose plugin instance was unloaded while the server process
// and at least one sibling project instance remain active.
//
// Invariants:
// - Never keeps presence after the last `serve` bus in this process disposes
//   (preserving GH#43281 real-shutdown cleanup).
// - Reclaims parked sessions on project reload without a 60s TTL expiry.
// - Rolls back failed peer wakes so queued inbox messages are never lost.

import * as store from "./session-bus-store.mjs";

export const ACTIVE_SERVE_BUSES_SYMBOL = Symbol.for("aidevops.sessionBus.activeServeBuses.v1");
export const STANDBY_SESSIONS_SYMBOL = Symbol.for("aidevops.sessionBus.unloadStandby.v1");
const EXIT_HOOK_SYMBOL = Symbol.for("aidevops.sessionBus.standbyExitHook.v1");

const MAX_STANDBY = 256;
const VERIFIED_STATUSES = new Set(["idle", "busy", "permission"]);

export function activeServeBuses() {
  if (!(globalThis[ACTIVE_SERVE_BUSES_SYMBOL] instanceof Set)) {
    globalThis[ACTIVE_SERVE_BUSES_SYMBOL] = new Set();
  }
  return globalThis[ACTIVE_SERVE_BUSES_SYMBOL];
}

export function standbyStore() {
  if (!(globalThis[STANDBY_SESSIONS_SYMBOL] instanceof Map)) {
    globalThis[STANDBY_SESSIONS_SYMBOL] = new Map();
  }
  return globalThis[STANDBY_SESSIONS_SYMBOL];
}

export function isStandbyEligible(bus) {
  return Boolean(bus && !bus.remote && bus.wakeable && bus.kind === "serve");
}

function standbyKey(root, sessionID) {
  return `${root}\0${sessionID}`;
}

function syncExitCleanup() {
  const active = standbyStore().size > 0;
  if (active && !globalThis[EXIT_HOOK_SYMBOL]) {
    globalThis[EXIT_HOOK_SYMBOL] = clearAllStandbyPresence;
    process.once("exit", clearAllStandbyPresence);
  } else if (!active && typeof globalThis[EXIT_HOOK_SYMBOL] === "function") {
    process.off("exit", globalThis[EXIT_HOOK_SYMBOL]);
    globalThis[EXIT_HOOK_SYMBOL] = null;
  }
}

function clearAllStandbyPresence() {
  globalThis[EXIT_HOOK_SYMBOL] = null;
  const entries = standbyStore();
  for (const entry of entries.values()) {
    try {
      store.removePresence(entry.root, entry.sessionID);
    } catch { /* best-effort exit cleanup */ }
  }
  entries.clear();
  activeServeBuses().clear();
}

/** Track a live local wakeable `serve` bus so sibling unloads know the server stays up. */
export function registerServeBus(bus) {
  if (!isStandbyEligible(bus)) return;
  activeServeBuses().add(bus);
}

export function hasPeerServeBus(bus) {
  if (!isStandbyEligible(bus)) return false;
  const token = bus.presence.processToken();
  if (!token) return false;
  for (const other of activeServeBuses()) {
    if (other !== bus && !other.disposed && other.root === bus.root && other.presence.processToken() === token) {
      return true;
    }
  }
  return false;
}

function flushRootStandby(root) {
  const entries = standbyStore();
  for (const [key, entry] of entries) {
    if (entry.root !== root) continue;
    entries.delete(key);
    try {
      store.writeRecentSession(root, { ...entry.presenceRecord, unloaded: true });
    } catch { /* best-effort recent record */ }
    try {
      store.removePresence(root, entry.sessionID);
    } catch { /* best-effort cleanup */ }
  }
  syncExitCleanup();
}

/** Unregister a disposing `serve` bus and withdraw standby presence when it was the last one. */
export function unregisterServeBus(bus) {
  activeServeBuses().delete(bus);
  if (isStandbyEligible(bus) && !hasPeerServeBus(bus)) {
    flushRootStandby(bus.root);
  }
}

function parkOneSession(bus, sessionID, state, snapshotState, now, startToken) {
  const ownsShells = Boolean(state.backgroundShells?.size);
  if (!ownsShells && !VERIFIED_STATUSES.has(state.status)) return null;
  if (!store.isSafeId(sessionID) || !bus.tree.isKnownRoot(sessionID)) return null;
  const snapshot = snapshotState(sessionID, state, bus.directory, now);
  const presenceRecord = {
    ...bus.record(state),
    status: snapshot.status,
    unloaded: true,
    updated_epoch: Math.floor(now / 1000),
  };
  snapshot.handle = presenceRecord.handle;
  try {
    store.writePresence(bus.root, presenceRecord);
    store.writeRecentSession(bus.root, presenceRecord);
  } catch {
    return null;
  }
  return {
    root: bus.root,
    directory: bus.directory,
    pid: process.pid,
    startToken,
    capturedAtMs: now,
    sessionID,
    snapshot,
    presenceRecord,
  };
}

/**
 * Park verified root sessions when a project unloads while another `serve` bus
 * in the same process remains active. Returns the Set of parked session IDs.
 */
export function parkUnloadedSessions(bus, snapshotState) {
  activeServeBuses().delete(bus);
  const parked = new Set();
  if (!isStandbyEligible(bus)) return parked;
  const startToken = bus.presence.processToken();
  if (!startToken || !hasPeerServeBus(bus)) {
    flushRootStandby(bus.root);
    return parked;
  }
  const now = bus.now();
  const entries = standbyStore();
  for (const [sessionID, state] of bus.sessions) {
    const key = standbyKey(bus.root, sessionID);
    if (entries.size >= MAX_STANDBY && !entries.has(key)) continue;
    const entry = parkOneSession(bus, sessionID, state, snapshotState, now, startToken);
    if (!entry) continue;
    entries.set(key, entry);
    parked.add(sessionID);
  }
  syncExitCleanup();
  return parked;
}

/** Drop a standby entry once an active bus observes a live event or deletion for it. */
export function releaseStandbySession(root, sessionID) {
  if (!root || !sessionID) return;
  standbyStore().delete(standbyKey(root, sessionID));
  syncExitCleanup();
}

/** Reclaim standby snapshots for this project when its V2 plugin reloads. */
export function claimStandbySessions(bus) {
  const claimed = new Map();
  if (!isStandbyEligible(bus)) return claimed;
  const startToken = bus.presence.processToken();
  if (!startToken) return claimed;
  const entries = standbyStore();
  for (const [key, entry] of entries) {
    if (entry.root !== bus.root || entry.directory !== bus.directory) continue;
    if (entry.pid !== process.pid || entry.startToken !== startToken) continue;
    entries.delete(key);
    claimed.set(entry.sessionID, entry.snapshot);
  }
  syncExitCleanup();
  return claimed;
}

function ownedByActiveBus(root, sessionID) {
  for (const active of activeServeBuses()) {
    if (!active.disposed && active.root === root && active.sessions.has(sessionID)) return true;
  }
  return false;
}

async function pollStandbyEntry(bus, entries, key, entry, deliverToIdle) {
  if (ownedByActiveBus(bus.root, entry.sessionID)) {
    entries.delete(key);
    syncExitCleanup();
    return;
  }
  const pending = bus.unreserved(store.pendingMessages(bus.root, entry.sessionID));
  if (pending.length === 0) return;
  void bus.toasts.announce(entry.presenceRecord.handle, pending);
  if (entry.snapshot.status !== "idle") return;
  const prevStatus = entry.snapshot.status;
  await deliverToIdle(bus, entry.sessionID, entry.snapshot, pending);
  if (entries.get(key) !== entry || entry.snapshot.status === prevStatus) return;
  entry.presenceRecord = {
    ...entry.presenceRecord,
    status: entry.snapshot.status,
    updated_epoch: Math.floor(bus.now() / 1000),
  };
  try {
    store.writePresence(bus.root, entry.presenceRecord);
  } catch { /* best-effort presence update */ }
}

/** Poll inboxes of parked sibling-project sessions and wake idle targets via this peer bus. */
export async function pollStandbyInboxes(bus, deliverToIdle) {
  if (!isStandbyEligible(bus) || bus.disposed) return;
  const startToken = bus.presence.processToken();
  if (!startToken) return;
  const entries = standbyStore();
  for (const [key, entry] of [...entries]) {
    if (bus.disposed) break;
    if (entry.root !== bus.root || entry.pid !== process.pid || entry.startToken !== startToken) continue;
    await pollStandbyEntry(bus, entries, key, entry, deliverToIdle);
  }
}
