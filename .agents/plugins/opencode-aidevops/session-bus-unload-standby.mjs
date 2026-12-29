// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

// GH#43797: Process-scoped standby presence for OpenCode V2 `serve` projects
// whose plugin instance was unloaded while at least one sibling `serve` project
// remains active in the same server process.
//
// Invariants:
// - Withdraws all standby presence when the last `serve` bus disposes
//   (preserving GH#43281 real-shutdown cleanup).
// - Reclaims parked sessions on project reload without a 60s TTL expiry.

import * as store from "./session-bus-store.mjs";
import { archivedIdle } from "./session-bus-events.mjs";

export const ACTIVE_SERVE_BUSES_SYMBOL = Symbol.for("aidevops.sessionBus.activeServeBuses.v1");
export const STANDBY_SESSIONS_SYMBOL = Symbol.for("aidevops.sessionBus.unloadStandby.v1");
const EXIT_HOOK_SYMBOL = Symbol.for("aidevops.sessionBus.standbyExitHook.v1");

const MAX_STANDBY = 256;
const VERIFIED_STATUSES = new Set(["idle", "busy", "permission"]);

function ensureGlobal(symbol, Ctor) {
  if (!(globalThis[symbol] instanceof Ctor)) globalThis[symbol] = new Ctor();
  return globalThis[symbol];
}

export const activeServeBuses = () => ensureGlobal(ACTIVE_SERVE_BUSES_SYMBOL, Set);
export const standbyStore = () => ensureGlobal(STANDBY_SESSIONS_SYMBOL, Map);
export const isStandbyEligible = (bus) => Boolean(bus && !bus.remote && bus.wakeable && bus.kind === "serve");

const standbyKey = (root, sessionID) => `${root}\0${sessionID}`;

function quietly(fn) {
  try {
    fn();
  } catch { /* best-effort cleanup */ }
}

function clearAllStandbyPresence() {
  globalThis[EXIT_HOOK_SYMBOL] = null;
  const entries = standbyStore();
  for (const entry of entries.values()) quietly(() => store.removePresence(entry.root, entry.sessionID));
  entries.clear();
  activeServeBuses().clear();
}

export function syncExitCleanup() {
  const active = standbyStore().size > 0;
  const existing = globalThis[EXIT_HOOK_SYMBOL];
  if (active && !existing) {
    globalThis[EXIT_HOOK_SYMBOL] = clearAllStandbyPresence;
    process.once("exit", clearAllStandbyPresence);
  } else if (!active && typeof existing === "function") {
    process.off("exit", existing);
    globalThis[EXIT_HOOK_SYMBOL] = null;
  }
}

/** Track a live local wakeable `serve` bus so sibling unloads know the server stays up. */
export function registerServeBus(bus) {
  if (isStandbyEligible(bus)) activeServeBuses().add(bus);
}

export function hasPeerServeBus(bus) {
  const token = isStandbyEligible(bus) ? bus.presence.processToken() : "";
  if (!token) return false;
  return [...activeServeBuses()].some(
    (other) => other !== bus && !other.disposed && other.root === bus.root && other.presence.processToken() === token,
  );
}

function flushRootStandby(root) {
  const entries = standbyStore();
  for (const [key, entry] of entries) {
    if (entry.root !== root) continue;
    entries.delete(key);
    quietly(() => store.writeRecentSession(root, { ...entry.presenceRecord, unloaded: true }));
    quietly(() => store.removePresence(root, entry.sessionID));
  }
  syncExitCleanup();
}

/** Unregister a disposing `serve` bus and withdraw standby presence when it was the last one. */
export function unregisterServeBus(bus) {
  activeServeBuses().delete(bus);
  if (isStandbyEligible(bus) && !hasPeerServeBus(bus)) flushRootStandby(bus.root);
}

function parkOneSession(bus, sessionID, state, context) {
  const { snapshotState, now, startToken } = context;
  const eligible = Boolean(state.backgroundShells?.size) || VERIFIED_STATUSES.has(state.status);
  if (!eligible || !store.isSafeId(sessionID) || !bus.tree.isKnownRoot(sessionID)) return null;
  const snapshot = snapshotState(sessionID, state, bus.directory, now);
  const presenceRecord = {
    ...bus.record(state),
    status: snapshot.status,
    unloaded: true,
    updated_epoch: Math.floor(now / 1000),
  };
  snapshot.handle = presenceRecord.handle;
  try {
    if (archivedIdle(snapshot)) store.removePresence(bus.root, sessionID);
    else {
      store.writePresence(bus.root, presenceRecord);
      store.writeRecentSession(bus.root, presenceRecord);
    }
  } catch {
    return null;
  }
  return { root: bus.root, directory: bus.directory, pid: process.pid, startToken, capturedAtMs: now, sessionID, snapshot, presenceRecord };
}

/**
 * Park verified root sessions when a project unloads while another `serve` bus
 * in the same process remains active. Returns the Set of parked session IDs.
 */
export function parkUnloadedSessions(bus, snapshotState) {
  activeServeBuses().delete(bus);
  const parked = new Set();
  const startToken = isStandbyEligible(bus) ? bus.presence.processToken() : "";
  if (!startToken || !hasPeerServeBus(bus)) {
    if (isStandbyEligible(bus)) flushRootStandby(bus.root);
    return parked;
  }
  const context = { snapshotState, now: bus.now(), startToken };
  const entries = standbyStore();
  for (const [sessionID, state] of bus.sessions) {
    const key = standbyKey(bus.root, sessionID);
    if (entries.size >= MAX_STANDBY && !entries.has(key)) continue;
    const entry = parkOneSession(bus, sessionID, state, context);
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

function matchesReloadBus(entry, bus, startToken) {
  return entry.root === bus.root
    && entry.directory === bus.directory
    && entry.pid === process.pid
    && entry.startToken === startToken;
}

/** Reclaim standby snapshots for this project when its V2 plugin reloads. */
export function claimStandbySessions(bus) {
  const claimed = new Map();
  const startToken = isStandbyEligible(bus) ? bus.presence.processToken() : "";
  if (!startToken) return claimed;
  const entries = standbyStore();
  for (const [key, entry] of entries) {
    if (!matchesReloadBus(entry, bus, startToken)) continue;
    entries.delete(key);
    claimed.set(entry.sessionID, entry.snapshot);
  }
  syncExitCleanup();
  return claimed;
}
