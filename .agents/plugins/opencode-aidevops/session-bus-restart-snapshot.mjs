// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

// GH#43709: Snapshot loading, consumption, and candidate merging for
// OpenCode V2 post-restart session recovery.

import { createHash } from "node:crypto";
import { lstatSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";

import * as store from "./session-bus-store.mjs";
import { readRegularJson } from "./session-bus-restart-markers.mjs";

const SNAPSHOT_FILENAME = "restart-recovery.json";
const MAX_SNAPSHOT_AGE_MS = 24 * 60 * 60 * 1000;
const MAX_RECOVER_SESSIONS = 64;

export function resolveV2StateHome(env = process.env, home = homedir()) {
  if (env?.AIDEVOPS_OPENCODE_V2_STATE_HOME) return env.AIDEVOPS_OPENCODE_V2_STATE_HOME;
  const v2Root = env?.AIDEVOPS_OPENCODE_V2_ROOT || join(home, ".aidevops", "runtimes", "opencode-v2");
  return join(v2Root, "state");
}

export function restartRecoverySnapshotPath(stateHome) {
  return join(stateHome, "opencode", SNAPSHOT_FILENAME);
}

function isSameIncarnation(data, currentPid, currentStartToken) {
  if (data.old_pid !== currentPid) return false;
  if (!currentStartToken || !data.old_start_token) return true;
  return data.old_start_token === currentStartToken;
}

export function readPendingSnapshot(stateHome, currentPid, now, currentStartToken = "") {
  const path = restartRecoverySnapshotPath(stateHome);
  const data = readRegularJson(path);
  if (!data || data.version !== 1 || data.consumed_by) return null;
  if (!store.isSafeId(data.restart_id) || !Number.isSafeInteger(data.old_pid)) return null;
  if (isSameIncarnation(data, currentPid, currentStartToken)) return null;
  const epochMs = Number(data.restarted_epoch) * 1000;
  if (!Number.isFinite(epochMs) || now - epochMs > MAX_SNAPSHOT_AGE_MS) return null;
  return { path, data };
}

export function finalizeSnapshot(snapshot, { currentPid, startToken, now, unresolvedIds }) {
  if (!snapshot) return;
  try {
    if (lstatSync(snapshot.path).isSymbolicLink()) return;
    if (unresolvedIds?.size > 0) {
      const remaining = (Array.isArray(snapshot.data.interrupted_sessions) ? snapshot.data.interrupted_sessions : [])
        .filter((item) => unresolvedIds.has(item?.session_id));
      const keepalive = (Array.isArray(snapshot.data.keepalive_sessions) ? snapshot.data.keepalive_sessions : [])
        .filter((sid) => unresolvedIds.has(sid));
      if (remaining.length > 0 || keepalive.length > 0) {
        store.writeJsonAtomic(snapshot.path, {
          ...snapshot.data,
          interrupted_sessions: remaining,
          keepalive_sessions: keepalive,
          consumed_by: null,
        });
        return;
      }
    }
    store.writeJsonAtomic(snapshot.path, {
      ...snapshot.data,
      consumed_by: { pid: currentPid, start_token: startToken, consumed_at: new Date(now).toISOString() },
    });
  } catch { /* best-effort */ }
}

function crashRestartId(oldPid, startToken) {
  const digest = createHash("sha256").update(`${oldPid}\0${startToken || ""}`).digest("hex").slice(0, 12);
  return `crash_${oldPid}_${digest}`;
}

function addSnapshotCandidates(map, snapshotData, meta) {
  const items = Array.isArray(snapshotData?.interrupted_sessions) ? snapshotData.interrupted_sessions : [];
  for (const item of items) {
    if (!store.isSafeId(item?.session_id) || map.size >= MAX_RECOVER_SESSIONS) continue;
    map.set(item.session_id, {
      sessionID: item.session_id,
      restartId: meta.restartId,
      reason: meta.reason,
      restartedAt: meta.restartedAt,
      backgroundJobs: Number.isSafeInteger(item.background_jobs) ? item.background_jobs : 0,
      wasPermission: item.was_permission === true || item.status === "permission",
      lastActivityMs: null,
    });
  }
}

function mergePreSweepCandidate(map, item, meta, nowIso) {
  if (!store.isSafeId(item?.session_id)) return;
  const existing = map.get(item.session_id);
  if (existing) {
    if (item.was_permission) existing.wasPermission = true;
    existing.backgroundJobs = Math.max(existing.backgroundJobs, item.background_jobs || 0);
    if (item.last_activity_epoch) existing.lastActivityMs = item.last_activity_epoch * 1000;
    return;
  }
  if (map.size >= MAX_RECOVER_SESSIONS) return;
  const sameRestart = meta.oldPid !== null && item.old_pid === meta.oldPid;
  map.set(item.session_id, {
    sessionID: item.session_id,
    restartId: sameRestart ? meta.restartId : crashRestartId(item.old_pid, item.old_start_token),
    reason: sameRestart ? meta.reason : "unexpected_exit_or_reboot",
    restartedAt: sameRestart ? meta.restartedAt : nowIso,
    backgroundJobs: item.background_jobs || 0,
    wasPermission: item.was_permission === true,
    lastActivityMs: item.last_activity_epoch ? item.last_activity_epoch * 1000 : null,
  });
}

export function mergeCandidates(snapshotData, preSweep, now) {
  const nowIso = new Date(now).toISOString();
  const meta = {
    oldPid: snapshotData?.old_pid ?? null,
    restartId: snapshotData?.restart_id || "",
    reason: String(snapshotData?.reason || "service_restart"),
    restartedAt: String(snapshotData?.restarted_at || nowIso),
  };
  const map = new Map();
  addSnapshotCandidates(map, snapshotData, meta);
  for (const item of preSweep?.interrupted || []) mergePreSweepCandidate(map, item, meta, nowIso);
  return [...map.values()];
}

export function collectKeepaliveIds(snapshotData, preSweep) {
  const result = new Map();
  const fromSnap = Array.isArray(snapshotData?.keepalive_sessions) ? snapshotData.keepalive_sessions : [];
  for (const sid of fromSnap) {
    if (store.isSafeId(sid)) result.set(sid, null);
  }
  for (const item of preSweep?.deadServeKeepalive || []) {
    if (store.isSafeId(item?.session_id)) {
      result.set(item.session_id, item.last_activity_epoch ? item.last_activity_epoch * 1000 : null);
    }
  }
  return result;
}
