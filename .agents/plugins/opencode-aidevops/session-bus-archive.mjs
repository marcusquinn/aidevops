// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

// GH#43831: not all V2 hosts send an event for an archive PATCH. Recheck
// idle roots on the existing inbox tick, without ever blocking inbox delivery.
import * as store from "./session-bus-store.mjs";
import { archivedIdle } from "./session-bus-events.mjs";
import { isStandbyEligible, standbyStore } from "./session-bus-unload-standby.mjs";

// Partial title updates are not unarchive evidence. Only a full host GET
// with creation metadata may omit the optional time.archived after restore.
export function archiveFlag(info, full = false) {
  const stamp = info?.time?.archived;
  if (info?.archived === true || (Number.isFinite(stamp) && stamp > 0)) return true;
  if (info?.archived === false || stamp === null || stamp === 0) return false;
  if (full && Number.isFinite(info.time?.created) && !("archived" in info.time)) return false;
  return undefined;
}

export function applyRootInfo(state, info) {
  state.archived = archiveFlag(info) ?? state.archived;
  if (typeof info.title === "string") state.title = info.title;
  if (info.directory) state.directory = info.directory;
}

function* candidates(bus) {
  for (const state of bus.sessions.values()) {
    if (bus.tree.isKnownRoot(state.sessionID)) yield { state };
  }
  if (!isStandbyEligible(bus)) return;
  for (const [key, entry] of standbyStore()) {
    if (entry.root === bus.root && entry.pid === process.pid && entry.startToken === bus.presence.processToken()) {
      yield { state: entry.snapshot, key, entry };
    }
  }
}

async function refresh(bus, ctx, { state, key, entry }) {
  const { sessionID, archiveRevision } = state;
  const info = await ctx.session.get({ sessionID });
  if (bus.disposed || info?.id !== sessionID || info.parentID) return;
  if (state.status !== "idle" || state.archiveRevision !== archiveRevision) return;
  if (entry ? standbyStore().get(key) !== entry : bus.sessions.get(sessionID) !== state) return;
  const flag = archiveFlag(info, true);
  if (flag === undefined || flag === state.archived) return;
  state.archived = flag;
  if (!entry) bus.writePresence(state);
  else if (archivedIdle(state)) store.removePresence(bus.root, sessionID);
  else store.writePresence(bus.root, { ...entry.presenceRecord, updated_epoch: Math.floor(bus.now() / 1000) });
}

export function archiveReconciler(bus, ctx) {
  let active = 0;
  return () => {
    if (bus.remote || !ctx.session?.get) return;
    const due = Array.from(candidates(bus)).sort((a, b) => (a.state.archiveNext || 0) - (b.state.archiveNext || 0));
    for (const candidate of due) {
      if (active >= 4) break;
      const { state } = candidate;
      if (state.status !== "idle" || state.archiveChecking || state.archiveNext > bus.now()) continue;
      state.archiveNext = bus.now() + 60_000;
      state.archiveChecking = true;
      active++;
      refresh(bus, ctx, candidate).catch(() => {}).finally(() => {
        state.archiveChecking = false;
        active--;
      });
    }
  };
}
