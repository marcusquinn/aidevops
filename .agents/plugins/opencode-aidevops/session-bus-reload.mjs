// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

// GH#43281: Fail-closed session presence rehydration after interactive OpenCode
// V2 plugin reloads. Only verified host status or same-process handoffs restore
// idle/busy/permission; unverifiable keepalive sessions stay status="unknown".

import { join } from "node:path";

import * as store from "./session-bus-store.mjs";
import { keepaliveActive, readKeepalive } from "./session-bus-keepalive.mjs";
import { reconcileBackgroundShells, statusFromType } from "./session-bus-events.mjs";
import { archiveFlag } from "./session-bus-archive.mjs";
import {
  VERIFIED_STATUSES,
  consumeReloadHandoff,
  isReloadHandoffEligible,
} from "./session-bus-reload-store.mjs";
import { claimStandbySessions } from "./session-bus-unload-standby.mjs";

export {
  HANDOFF_TTL_MS,
  RELOAD_HANDOFF_SYMBOL,
  captureReloadHandoff,
  consumeReloadHandoff,
  disposeSessionBus,
  isReloadHandoffEligible,
  reloadHandoffKey,
  reloadHandoffStore,
} from "./session-bus-reload-store.mjs";
export {
  ACTIVE_SERVE_BUSES_SYMBOL,
  STANDBY_SESSIONS_SYMBOL,
  activeServeBuses,
  standbyStore,
} from "./session-bus-unload-standby.mjs";

const MAX_REHYDRATE = 64;
const SCALAR_SNAPSHOT_KEYS = [
  "task", "agent", "lastActivityMs", "turnHops", "wakePending",
  "wakeHops", "wakeFailures", "wakeRetryAt", "toolCalls",
];

function verifiedHostStatus(info) {
  const raw = String(info?.status?.type || "").toLowerCase();
  return raw === "permission" ? "permission" : statusFromType(raw);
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
  const seen = new Set();
  const add = (id) => {
    if (seen.size < MAX_REHYDRATE && store.isSafeId(id)) seen.add(id);
  };
  for (const [id, snapshot] of handoff) {
    if (snapshot.backgroundShells?.size && store.isSafeId(id)) seen.add(id);
    else add(id);
  }
  const foreign = otherProcessOwners(bus.root, currentStartToken);
  const files = store.listDir(join(bus.root, "keepalive")).filter((file) => file.endsWith(".json")).sort();
  for (const file of files) {
    const id = file.slice(0, -".json".length);
    if (!seen.has(id) && !foreign.has(id) && keepaliveActive(readKeepalive(bus.root, id), now)) add(id);
  }
  return [...seen];
}

function applySnapshot(state, info, snapshot, defaultDir) {
  state.title = info.title || snapshot.title;
  state.directory = info.directory || snapshot.directory || defaultDir;
  for (const key of SCALAR_SNAPSHOT_KEYS) state[key] = snapshot[key];
  state.model = snapshot.model ? { ...snapshot.model } : null;
  state.wakeTimes = [...snapshot.wakeTimes];
  state.tool = snapshot.tool ? { ...snapshot.tool } : null;
  state.backgroundShells = new Map(snapshot.backgroundShells);
  state.backgroundShellSeq = snapshot.backgroundShellSeq ?? 0;
  reconcileBackgroundShells(state);
  if (snapshot.keepaliveWake) state.keepaliveWake = { ...snapshot.keepaliveWake };
}

function applyRestoredState(bus, info, snapshot, status) {
  bus.tree.remember(info);
  const state = bus.state(info.id);
  state.archived = archiveFlag(info, true) ?? snapshot?.archived ?? false;
  if (snapshot) {
    applySnapshot(state, info, snapshot, bus.directory);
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
    return info && info.id === sessionID && !info.parentID ? info : null;
  } catch {
    return null;
  }
}

function resolveRestoredStatus(info, snapshot) {
  const fromHost = verifiedHostStatus(info);
  if (fromHost) return fromHost;
  return snapshot && VERIFIED_STATUSES.has(snapshot.status) ? snapshot.status : "unknown";
}

function retainLiveState(bus, sessionID, snapshot) {
  if (bus.disposed || bus.tree.roots.get(sessionID) === false) return true;
  const live = bus.sessions.get(sessionID);
  if (!live) return false;
  // An event won the lookup race. Keep its fields and newer keyed shells.
  if (snapshot?.backgroundShells?.size) {
    live.backgroundShells = new Map([...snapshot.backgroundShells, ...live.backgroundShells]);
    live.backgroundShellSeq = Math.max(live.backgroundShellSeq, snapshot.backgroundShellSeq ?? 0);
    reconcileBackgroundShells(live);
    bus.writePresence(live);
  }
  return true;
}

async function rehydrateOne(runtime, sessionID, snapshot) {
  const { bus, ctx, normalizeInfo, log } = runtime;
  if (retainLiveState(bus, sessionID, snapshot)) return "skip";
  const info = await fetchLiveRootInfo(ctx, sessionID, normalizeInfo);
  if (retainLiveState(bus, sessionID, snapshot) || !info) return "skip";
  const status = resolveRestoredStatus(info, snapshot);
  bus.writePresence(applyRestoredState(bus, info, snapshot, status));
  if (status === "unknown") {
    log("WARN", `[session-bus] keepalive suspended after reload: status unverified for ${sessionID}`);
    return "suspended";
  }
  return "restored";
}

/**
 * Rehydrate owned root sessions after an OpenCode V2 plugin reload.
 */
export async function rehydrateV2SessionBus({ bus, ctx, normalizeInfo, log = () => {} }) {
  const ready = isReloadHandoffEligible(bus) && !bus.disposed && typeof ctx?.session?.get === "function";
  const currentStartToken = ready ? bus.presence.processToken() : "";
  if (!currentStartToken) return { restored: 0, suspended: 0 };
  const standby = claimStandbySessions(bus);
  const shortHandoff = consumeReloadHandoff(bus);
  const handoff = new Map([...standby, ...shortHandoff]);
  const candidates = collectCandidateIds(bus, handoff, currentStartToken, bus.now());
  const runtime = { bus, ctx, normalizeInfo, log };
  const counts = { restored: 0, suspended: 0 };
  for (const sessionID of candidates) {
    if (bus.disposed) break;
    const outcome = await rehydrateOne(runtime, sessionID, handoff.get(sessionID) || null);
    if (outcome !== "skip") counts[outcome] += 1;
  }
  return counts;
}
