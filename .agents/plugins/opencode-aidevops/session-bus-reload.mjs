// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

// GH#43281: Preserve interactive OpenCode V2 session presence across in-process
// plugin reloads so idle keepalive sessions do not vanish between dispose() and
// re-init. Fail-closed: only same-process snapshots matching PID, start token,
// and TTL restore verified status; unverifiable keepalive sessions stay
// `status: "unknown"` and emit a warning rather than synthesizing idle.

import { join } from "node:path";

import * as store from "./session-bus-store.mjs";
import { keepaliveActive, readKeepalive } from "./session-bus-keepalive.mjs";
import { statusFromType } from "./session-bus-events.mjs";

export const RELOAD_HANDOFF_SYMBOL = Symbol.for("aidevops.sessionBus.reloadHandoff.v1");
export const HANDOFF_TTL_MS = 60_000;

const CLOCK_SKEW_MS = 5_000;
const MAX_REHYDRATE = 64;
const RELOAD_KINDS = new Set(["serve", "tui"]);
const VERIFIED_STATUSES = new Set(["idle", "busy", "permission"]);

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

function pruneExpiredHandoffs(handoffs, now) {
  for (const [key, record] of handoffs) {
    if (!Number.isFinite(record?.capturedAtMs) || now - record.capturedAtMs > HANDOFF_TTL_MS) {
      handoffs.delete(key);
    }
  }
}

function snapshotState(sessionID, state, defaultDir, now) {
  return {
    sessionID,
    title: typeof state.title === "string" ? state.title : "",
    directory: state.directory || defaultDir || "",
    status: state.status,
    task: typeof state.task === "string" ? state.task : "",
    agent: typeof state.agent === "string" ? state.agent : "",
    model: state.model ? { ...state.model } : null,
    lastActivityMs: Number.isFinite(state.lastActivityMs) ? state.lastActivityMs : now,
    turnHops: Number.isSafeInteger(state.turnHops) ? state.turnHops : 0,
    wakePending: Boolean(state.wakePending),
    wakeHops: Number.isSafeInteger(state.wakeHops) ? state.wakeHops : 0,
    wakeTimes: Array.isArray(state.wakeTimes) ? state.wakeTimes.filter(Number.isFinite) : [],
    wakeFailures: Number.isSafeInteger(state.wakeFailures) ? state.wakeFailures : 0,
    wakeRetryAt: Number.isFinite(state.wakeRetryAt) ? state.wakeRetryAt : 0,
    tool: state.tool ? { name: state.tool.name, sinceMs: state.tool.sinceMs } : null,
    toolCalls: Number.isSafeInteger(state.toolCalls) ? state.toolCalls : 0,
    keepaliveWake: state.keepaliveWake ? { toolCalls: state.keepaliveWake.toolCalls } : null,
  };
}

/**
 * Stash verified root-session states in process-local memory on interactive V2
 * plugin reload disposal. Never stashes non-roots or `status: "unknown"`.
 */
export function captureReloadHandoff(bus) {
  if (!isReloadHandoffEligible(bus)) return 0;
  const startToken = bus.presence.processToken();
  if (!startToken) return 0;
  const now = bus.now();
  const entries = new Map();
  for (const [sessionID, state] of bus.sessions) {
    if (entries.size >= MAX_REHYDRATE) break;
    if (!store.isSafeId(sessionID) || !bus.tree.isKnownRoot(sessionID)) continue;
    if (!VERIFIED_STATUSES.has(state?.status)) continue;
    entries.set(sessionID, snapshotState(sessionID, state, bus.directory, now));
  }
  const handoffs = reloadHandoffStore();
  pruneExpiredHandoffs(handoffs, now);
  if (entries.size > 0) {
    handoffs.set(reloadHandoffKey(bus), {
      pid: process.pid,
      startToken,
      capturedAtMs: now,
      entries,
    });
  }
  return entries.size;
}

/**
 * Consume and validate the one-shot in-process handoff snapshot for this bus.
 * Rejects foreign PIDs, mismatched start tokens, or expired snapshots.
 */
export function consumeReloadHandoff(bus) {
  if (!isReloadHandoffEligible(bus)) return new Map();
  const handoffs = reloadHandoffStore();
  const key = reloadHandoffKey(bus);
  const record = handoffs.get(key);
  if (!record) return new Map();
  handoffs.delete(key);
  const startToken = bus.presence.processToken();
  const now = bus.now();
  const fresh = Number.isFinite(record.capturedAtMs)
    && now - record.capturedAtMs <= HANDOFF_TTL_MS
    && now >= record.capturedAtMs - CLOCK_SKEW_MS;
  if (record.pid !== process.pid || !startToken || record.startToken !== startToken || !fresh) {
    return new Map();
  }
  return record.entries instanceof Map ? record.entries : new Map();
}

function verifiedHostStatus(info) {
  const raw = String(info?.status?.type || "").toLowerCase();
  if (raw === "permission") return "permission";
  return statusFromType(raw);
}

function hostUpdatedMs(info) {
  const updated = Number(info?.time?.updated);
  if (!Number.isFinite(updated) || updated <= 0) return null;
  return updated > 1e12 ? updated : updated * 1000;
}

function otherProcessOwners(root, currentStartToken) {
  const owners = new Set();
  for (const record of store.readPresence(root)) {
    if (record.pid !== process.pid || record.start_token !== currentStartToken) {
      owners.add(record.session_id);
    }
  }
  return owners;
}

function collectCandidateIds(bus, handoff, currentStartToken, now) {
  const ids = [];
  const seen = new Set();
  const add = (id) => {
    if (ids.length >= MAX_REHYDRATE || seen.has(id) || !store.isSafeId(id)) return;
    seen.add(id);
    ids.push(id);
  };
  for (const id of handoff.keys()) add(id);
  const foreign = otherProcessOwners(bus.root, currentStartToken);
  const files = store.listDir(join(bus.root, "keepalive")).filter((file) => file.endsWith(".json")).sort();
  for (const file of files) {
    const id = file.slice(0, -".json".length);
    if (seen.has(id) || foreign.has(id) || !store.isSafeId(id)) continue;
    if (keepaliveActive(readKeepalive(bus.root, id), now)) add(id);
  }
  return ids;
}

function applyRestoredState(bus, info, snapshot, status) {
  bus.tree.remember(info);
  const state = bus.state(info.id);
  if (snapshot) {
    state.title = info.title || snapshot.title;
    state.directory = info.directory || snapshot.directory || bus.directory;
    state.task = snapshot.task;
    state.agent = snapshot.agent;
    state.model = snapshot.model ? { ...snapshot.model } : null;
    state.lastActivityMs = snapshot.lastActivityMs;
    state.turnHops = snapshot.turnHops;
    state.wakePending = snapshot.wakePending;
    state.wakeHops = snapshot.wakeHops;
    state.wakeTimes = [...snapshot.wakeTimes];
    state.wakeFailures = snapshot.wakeFailures;
    state.wakeRetryAt = snapshot.wakeRetryAt;
    state.tool = snapshot.tool ? { ...snapshot.tool } : null;
    state.toolCalls = snapshot.toolCalls;
    if (snapshot.keepaliveWake) state.keepaliveWake = { ...snapshot.keepaliveWake };
  } else {
    const updatedMs = hostUpdatedMs(info);
    if (updatedMs !== null) state.lastActivityMs = updatedMs;
  }
  state.status = status;
  state.written = state.title;
  return state;
}

async function fetchLiveRootInfo(ctx, sessionID, normalizeInfo) {
  try {
    const info = normalizeInfo(await ctx.session.get({ sessionID }));
    if (!info || info.id !== sessionID || info.parentID) return null;
    return info;
  } catch {
    return null;
  }
}

/**
 * Rehydrate owned root sessions after an OpenCode V2 plugin reload.
 * Verifies live host ownership via `ctx.session.get`, preserves verified state
 * from same-process handoffs, and leaves unverifiable keepalive sessions at
 * `status: "unknown"` with an observable warning (fail-closed).
 */
export async function rehydrateV2SessionBus({ bus, ctx, normalizeInfo, log = () => {} }) {
  if (!isReloadHandoffEligible(bus) || bus.disposed || typeof ctx?.session?.get !== "function") {
    return { restored: 0, suspended: 0 };
  }
  const currentStartToken = bus.presence.processToken();
  if (!currentStartToken) return { restored: 0, suspended: 0 };
  const handoff = consumeReloadHandoff(bus);
  const candidates = collectCandidateIds(bus, handoff, currentStartToken, bus.now());
  let restored = 0;
  let suspended = 0;
  for (const sessionID of candidates) {
    if (bus.disposed) break;
    if (bus.sessions.has(sessionID) || bus.tree.roots.get(sessionID) === false) continue;
    const info = await fetchLiveRootInfo(ctx, sessionID, normalizeInfo);
    if (bus.disposed) break;
    if (!info || bus.sessions.has(sessionID) || bus.tree.roots.get(sessionID) === false) continue;
    const snapshot = handoff.get(sessionID) || null;
    const status = verifiedHostStatus(info) || (snapshot && VERIFIED_STATUSES.has(snapshot.status) ? snapshot.status : "unknown");
    const state = applyRestoredState(bus, info, snapshot, status);
    bus.writePresence(state);
    if (status === "unknown") {
      suspended += 1;
      log("WARN", `[session-bus] keepalive suspended after reload: status unverified for ${sessionID}`);
    } else {
      restored += 1;
    }
  }
  return { restored, suspended };
}
