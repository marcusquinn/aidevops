// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

// GH#43797: Durable recent-session address index so `@xxxxxx` handles resolve
// fail-closed to a waiting offline inbox when an idle V2 project unloads or
// exits without a live peer `serve` bus.

import { rmSync } from "node:fs";
import { join } from "node:path";

import {
  BUS_VERSION,
  LIMITS,
  isSafeId,
  listDir,
  presenceDir,
  readJson,
  writeJsonAtomic,
} from "./session-bus-files.mjs";
import { isMessageable } from "./session-bus-presence-store.mjs";

const ADDRESSABLE_ID = /^(?:ses_|agy_)/;

export const recentDir = (root) => join(root, "recent");

function validAddressableID(sessionID) {
  return isSafeId(sessionID) && ADDRESSABLE_ID.test(sessionID);
}

/** Record a recently seen messageable session for offline `@xxxxxx` resolution. */
export function writeRecentSession(root, record) {
  const sessionID = record?.session_id;
  if (!root || !validAddressableID(sessionID) || !isMessageable(record)) return false;
  const epoch = Number.isFinite(record.updated_epoch) ? record.updated_epoch : Math.floor(Date.now() / 1000);
  writeJsonAtomic(join(recentDir(root), `${sessionID}.json`), {
    v: BUS_VERSION,
    session_id: sessionID,
    handle: String(record.handle || ""),
    title: String(record.title || "").slice(0, 200),
    repo: String(record.repo || ""),
    branch: String(record.branch || ""),
    worktree: String(record.worktree || ""),
    directory: String(record.directory || ""),
    kind: String(record.kind || ""),
    messageable: true,
    pid: Number.isSafeInteger(record.pid) ? record.pid : 0,
    start_token: String(record.start_token || ""),
    unloaded: Boolean(record.unloaded),
    last_activity_epoch: Number.isFinite(record.last_activity_epoch) ? record.last_activity_epoch : epoch,
    updated_epoch: epoch,
  });
  return true;
}

export function removeRecentSession(root, sessionID) {
  if (!root || !isSafeId(sessionID)) return;
  rmSync(join(recentDir(root), `${sessionID}.json`), { force: true });
}

export function readRecentSessions(root, { now = Date.now(), maxAgeMs = LIMITS.retentionMs } = {}) {
  if (!root) return [];
  const dir = recentDir(root);
  const cutoffSec = Math.floor((now - maxAgeMs) / 1000);
  const records = [];
  for (const name of listDir(dir)) {
    if (!name.endsWith(".json")) continue;
    const record = readJson(join(dir, name));
    if (record?.v !== BUS_VERSION || !validAddressableID(record.session_id)) continue;
    if (Number.isFinite(record.updated_epoch) && record.updated_epoch < cutoffSec) continue;
    records.push(record);
  }
  return records.sort((left, right) => Number(right.updated_epoch || 0) - Number(left.updated_epoch || 0));
}

/** Remove expired recent-session records whose live presence is absent. */
export function pruneRecentSessions(root, cutoffMs) {
  const dir = recentDir(root);
  const cutoffSec = Math.floor(cutoffMs / 1000);
  let removed = 0;
  for (const name of listDir(dir)) {
    const file = join(dir, name);
    if (name.endsWith(".tmp")) {
      rmSync(file, { force: true });
      continue;
    }
    if (!name.endsWith(".json")) continue;
    const record = readJson(file);
    const stale = !Number.isFinite(record?.updated_epoch) || record.updated_epoch < cutoffSec;
    if (stale && !readJson(join(presenceDir(root), name))) {
      rmSync(file, { force: true });
      removed += 1;
    }
  }
  return removed;
}

/** Snapshot all known root sessions of a disposing bus into `recent/`. */
export function recordRecentSessions(bus, unloaded) {
  if (!bus.messageable) return;
  for (const [sessionID, state] of bus.sessions) {
    if (!isSafeId(sessionID) || !bus.tree.isKnownRoot(sessionID)) continue;
    try {
      writeRecentSession(bus.root, { ...bus.record(state), unloaded });
    } catch { /* best-effort recent address capture */ }
  }
}

export function resolvedTargetHandle(resolved) {
  return resolved.record?.handle || resolved.recent?.handle || resolved.sessionID;
}

export function offlineWaitingNote(resolved) {
  if (resolved.record) return "";
  return resolved.recent?.unloaded
    ? " Session is unloaded/offline; message is kept and waiting until it resumes."
    : " Session is not running; message is kept and waiting until it resumes.";
}
