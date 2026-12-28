// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

// GH#43281: In-process reload handoff store and disposal lifecycle for
// interactive OpenCode V2 session-bus instances (serve/tui).

import * as store from "./session-bus-store.mjs";
import { parkUnloadedSessions, unregisterServeBus } from "./session-bus-unload-standby.mjs";

export const RELOAD_HANDOFF_SYMBOL = Symbol.for("aidevops.sessionBus.reloadHandoff.v1");
export const HANDOFF_TTL_MS = 60_000;
export const VERIFIED_STATUSES = new Set(["idle", "busy", "permission"]);

const CLOCK_SKEW_MS = 5_000;
const MAX_REHYDRATE = 64;
const RELOAD_KINDS = new Set(["serve", "tui"]);

export function reloadHandoffStore() {
  if (!(globalThis[RELOAD_HANDOFF_SYMBOL] instanceof Map)) {
    globalThis[RELOAD_HANDOFF_SYMBOL] = new Map();
  }
  return globalThis[RELOAD_HANDOFF_SYMBOL];
}

export function isReloadHandoffEligible(bus) {
  return Boolean(bus && !bus.remote && bus.wakeable && RELOAD_KINDS.has(bus.kind));
}

export function reloadHandoffKey(bus) {
  return `${bus.root}\0${bus.directory}\0${bus.kind}`;
}

function cloneOptional(value) {
  return value ? { ...value } : null;
}

export function snapshotState(sessionID, state, defaultDir, now) {
  return {
    sessionID,
    title: String(state.title ?? ""),
    directory: state.directory || defaultDir || "",
    status: state.status,
    task: String(state.task ?? ""),
    agent: String(state.agent ?? ""),
    model: cloneOptional(state.model),
    lastActivityMs: Number.isFinite(state.lastActivityMs) ? state.lastActivityMs : now,
    turnHops: Number.isSafeInteger(state.turnHops) ? state.turnHops : 0,
    wakePending: Boolean(state.wakePending),
    wakeHops: Number.isSafeInteger(state.wakeHops) ? state.wakeHops : 0,
    wakeTimes: Array.isArray(state.wakeTimes) ? state.wakeTimes.filter(Number.isFinite) : [],
    wakeFailures: Number.isSafeInteger(state.wakeFailures) ? state.wakeFailures : 0,
    wakeRetryAt: Number.isFinite(state.wakeRetryAt) ? state.wakeRetryAt : 0,
    tool: cloneOptional(state.tool),
    toolCalls: Number.isSafeInteger(state.toolCalls) ? state.toolCalls : 0,
    backgroundShells: new Map(state.backgroundShells),
    backgroundShellSeq: state.backgroundShellSeq,
    keepaliveWake: cloneOptional(state.keepaliveWake),
  };
}

function pruneExpiredHandoffs(handoffs, now) {
  for (const [key, record] of handoffs) {
    if (!Number.isFinite(record?.capturedAtMs) || now - record.capturedAtMs > HANDOFF_TTL_MS) {
      handoffs.delete(key);
    }
  }
}

/** Stash verified root-session states in process-local memory on V2 reload dispose. */
export function captureReloadHandoff(bus) {
  const startToken = isReloadHandoffEligible(bus) ? bus.presence.processToken() : "";
  if (!startToken) return 0;
  const now = bus.now();
  const entries = new Map();
  for (const [sessionID, state] of bus.sessions) {
    const ownsShells = Boolean(state.backgroundShells?.size);
    if (!ownsShells && (entries.size >= MAX_REHYDRATE || !VERIFIED_STATUSES.has(state.status))) continue;
    if (store.isSafeId(sessionID) && bus.tree.isKnownRoot(sessionID)) {
      entries.set(sessionID, snapshotState(sessionID, state, bus.directory, now));
    }
  }
  const handoffs = reloadHandoffStore();
  pruneExpiredHandoffs(handoffs, now);
  if (entries.size > 0) {
    handoffs.set(reloadHandoffKey(bus), { pid: process.pid, startToken, capturedAtMs: now, entries });
  }
  return entries.size;
}

function isTrustedHandoff(record, startToken, now) {
  if (!record || record.pid !== process.pid || !startToken || record.startToken !== startToken) return false;
  return Number.isFinite(record.capturedAtMs)
    && now - record.capturedAtMs <= HANDOFF_TTL_MS
    && now >= record.capturedAtMs - CLOCK_SKEW_MS;
}

/** Consume and validate the one-shot in-process handoff snapshot for this bus. */
export function consumeReloadHandoff(bus) {
  if (!isReloadHandoffEligible(bus)) return new Map();
  const handoffs = reloadHandoffStore();
  const key = reloadHandoffKey(bus);
  const record = handoffs.get(key);
  handoffs.delete(key);
  const valid = isTrustedHandoff(record, bus.presence.processToken(), bus.now());
  return valid && record.entries instanceof Map ? record.entries : new Map();
}

function emitExitNotices(bus, sendIdleNotices, warn) {
  for (const [sessionID, state] of bus.sessions) {
    if (!bus.tree.isKnownRoot(sessionID)) continue;
    try {
      sendIdleNotices(bus, sessionID, state, { exited: true });
    } catch (error) {
      warn("exit notice", error);
    }
  }
}

function recordRecentOnDispose(bus, unloaded) {
  if (!bus.messageable) return;
  for (const [sessionID, state] of bus.sessions) {
    if (!store.isSafeId(sessionID) || !bus.tree.isKnownRoot(sessionID)) continue;
    try {
      store.writeRecentSession(bus.root, { ...bus.record(state), unloaded });
    } catch { /* best-effort recent address capture */ }
  }
}

/** Dispose one SessionBus instance, capturing reload handoff / standby when requested. */
export function disposeSessionBus(bus, sendIdleNotices, warn, { handoff = false } = {}) {
  if (bus.disposed) return;
  if (bus._exitHandler) {
    process.off("exit", bus._exitHandler);
    bus._exitHandler = null;
  }
  recordRecentOnDispose(bus, Boolean(handoff));
  let parked = new Set();
  if (handoff && isReloadHandoffEligible(bus)) {
    captureReloadHandoff(bus);
    parked = parkUnloadedSessions(bus, snapshotState);
  } else {
    emitExitNotices(bus, sendIdleNotices, warn);
    unregisterServeBus(bus);
  }
  bus.presence.disposed = true;
  if (bus.timer) {
    bus.timers.clearInterval(bus.timer);
    bus.timer = null;
  }
  if (bus.shellTimer) {
    bus.timers.clearInterval(bus.shellTimer);
    bus.shellTimer = null;
  }
  for (const state of bus.sessions.values()) bus.presence.clearTimer(state);
  for (const sessionID of bus.sessions.keys()) {
    if (!parked.has(sessionID)) bus.presence.remove(sessionID, { quiet: true });
  }
}
