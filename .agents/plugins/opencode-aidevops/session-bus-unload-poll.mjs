// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

// GH#43797: Peer wake polling for unloaded OpenCode V2 `serve` projects whose
// root sessions are parked in process-scoped standby.

import * as store from "./session-bus-store.mjs";
import { archivedIdle } from "./session-bus-events.mjs";
import {
  activeServeBuses,
  isStandbyEligible,
  standbyStore,
  syncExitCleanup,
} from "./session-bus-unload-standby.mjs";

function ownedByActiveBus(root, sessionID) {
  return [...activeServeBuses()].some(
    (active) => !active.disposed && active.root === root && active.sessions.has(sessionID),
  );
}

async function pollStandbyEntry(bus, entries, key, entry, deliverToIdle) {
  if (ownedByActiveBus(bus.root, entry.sessionID)) {
    entries.delete(key);
    syncExitCleanup();
    return;
  }
  if (archivedIdle(entry.snapshot)) return;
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
  for (const [key, entry] of Array.from(entries)) {
    if (bus.disposed) break;
    if (entry.root !== bus.root || entry.pid !== process.pid || entry.startToken !== startToken) continue;
    await pollStandbyEntry(bus, entries, key, entry, deliverToIdle);
  }
}
