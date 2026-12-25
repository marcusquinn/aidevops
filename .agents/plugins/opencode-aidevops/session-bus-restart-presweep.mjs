// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

// GH#43709: Synchronous pre-sweep dead-PID serve presence inspection so
// crashes and host reboots still report interrupted sessions before sweep().

import { join } from "node:path";

import * as store from "./session-bus-store.mjs";
import { keepaliveActive, readKeepalive } from "./session-bus-keepalive.mjs";
import { readRegularJson } from "./session-bus-restart-markers.mjs";

function isLivePresence(record, tokens) {
  if (!Number.isSafeInteger(record?.pid) || record.pid <= 1) return false;
  try {
    process.kill(record.pid, 0);
  } catch (error) {
    if (error?.code !== "EPERM") return false;
  }
  const token = tokens.get(record.pid);
  return !token || token === record.start_token;
}

function toInterruptedRecord(record) {
  const status = String(record.status || "").toLowerCase();
  const bgJobs = Number.isSafeInteger(record.background_jobs) ? record.background_jobs : 0;
  if (status !== "busy" && status !== "permission" && bgJobs <= 0) return null;
  return {
    session_id: record.session_id,
    handle: String(record.handle || ""),
    title: String(record.title || ""),
    directory: String(record.directory || ""),
    old_pid: record.pid,
    old_start_token: String(record.start_token || ""),
    last_activity_epoch: Number.isFinite(record.last_activity_epoch) ? record.last_activity_epoch : null,
    background_jobs: bgJobs,
    was_permission: status === "permission",
  };
}

function readValidPresenceRecords(root) {
  const dir = store.presenceDir(root);
  const files = store.listDir(dir).filter((name) => name.endsWith(".json")).sort();
  const parsed = [];
  for (const name of files) {
    const record = readRegularJson(join(dir, name));
    if (record?.v === store.BUS_VERSION && store.isSafeId(record.session_id)) parsed.push(record);
  }
  return parsed;
}

/**
 * Inspect dead-PID `kind === "serve"` presence files synchronously BEFORE
 * `SessionBus.start()` sweeps them, so crashes and reboots still recover.
 */
export function captureDeadServePresence(root, {
  currentPid = process.pid,
  tokens: tokenFn = store.startTokens,
  now = Date.now(),
} = {}) {
  const parsed = readValidPresenceRecords(root);
  const tokens = tokenFn(parsed.map((record) => record.pid));
  const interrupted = [];
  const deadServeKeepalive = [];
  for (const record of parsed) {
    if (record.kind !== "serve" || record.interface || record.pid === currentPid) continue;
    if (isLivePresence(record, tokens)) continue;
    const item = toInterruptedRecord(record);
    if (item) interrupted.push(item);
    if (keepaliveActive(readKeepalive(root, record.session_id), now)) {
      deadServeKeepalive.push({
        session_id: record.session_id,
        last_activity_epoch: Number.isFinite(record.last_activity_epoch) ? record.last_activity_epoch : null,
      });
    }
  }
  return { interrupted, deadServeKeepalive };
}
