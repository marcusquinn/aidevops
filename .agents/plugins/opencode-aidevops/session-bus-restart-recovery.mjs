// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

// GH#43709: Post-restart session recovery for the shared OpenCode V2 service.
// - Always reports interrupted root sessions (default ON) via one deduplicated
//   non-waking bus `info` notice + one summary V2 TUI toast + `notify-when-idle`.
// - Rehydrates interrupted and dead-prior-serve `keepalive` sessions to `idle`
//   on the new `serve` PID so process restarts never suspend keepalive forever.
// - Sends one bounded synthetic wake (`ask`) ONLY when the session has active
//   `keepalive on` OR `runtime.opencode.auto_resume_interrupted` is enabled.
// - Falls back to pre-sweep dead-PID `presence/*.json` (`kind === "serve"`)
//   for unexpected crashes or host reboots where no shell wrapper ran.

import { createHash } from "node:crypto";
import { lstatSync, readFileSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";

import * as store from "./session-bus-store.mjs";
import { deliverToIdle, sendIdleNotices } from "./session-bus-delivery.mjs";
import { keepaliveActive, readKeepalive } from "./session-bus-keepalive.mjs";

const SNAPSHOT_FILENAME = "restart-recovery.json";
const MARKER_DIRNAME = "restart-recovery";
const MAX_SNAPSHOT_AGE_MS = 24 * 60 * 60 * 1000;
const MAX_RECOVER_SESSIONS = 64;
const MAX_AUTO_RESUME_PER_RESTART = 8;
const TOAST_DURATION_MS = 12_000;

function readRegularJson(path) {
  // #aidevops:trust-boundary: never follow symlinks for state or settings files.
  try {
    if (!lstatSync(path).isFile()) return null;
    const parsed = JSON.parse(readFileSync(path, "utf8"));
    return parsed && typeof parsed === "object" ? parsed : null;
  } catch {
    return null;
  }
}

function parseBoolEnv(raw) {
  if (typeof raw !== "string") return null;
  const normalized = raw.trim().toLowerCase();
  if (normalized === "1" || normalized === "true" || normalized === "yes" || normalized === "on") return true;
  if (normalized === "0" || normalized === "false" || normalized === "no" || normalized === "off") return false;
  return null;
}

/**
 * Precedence: AIDEVOPS_OPENCODE_V2_AUTO_RESUME_INTERRUPTED > settings.json
 * `runtime.opencode.auto_resume_interrupted` > false (default).
 */
export function isAutoResumeInterruptedEnabled(env = process.env, home = homedir(), options = {}) {
  const fromEnv = parseBoolEnv(env?.AIDEVOPS_OPENCODE_V2_AUTO_RESUME_INTERRUPTED);
  if (fromEnv !== null) return fromEnv;
  const settingsFile = options.settingsFile || env?.AIDEVOPS_SETTINGS_FILE
    || join(home, ".config", "aidevops", "settings.json");
  const parsed = readRegularJson(settingsFile);
  return parsed?.runtime?.opencode?.auto_resume_interrupted === true;
}

export function resolveV2StateHome(env = process.env, home = homedir()) {
  if (env?.AIDEVOPS_OPENCODE_V2_STATE_HOME) return env.AIDEVOPS_OPENCODE_V2_STATE_HOME;
  const v2Root = env?.AIDEVOPS_OPENCODE_V2_ROOT || join(home, ".aidevops", "runtimes", "opencode-v2");
  return join(v2Root, "state");
}

export function restartRecoverySnapshotPath(stateHome) {
  return join(stateHome, "opencode", SNAPSHOT_FILENAME);
}

function markerPath(root, restartId, sessionID) {
  const digest = createHash("sha256").update(`${restartId}\0${sessionID}`).digest("hex").slice(0, 32);
  return join(root, MARKER_DIRNAME, `${digest}.json`);
}

function claimRecoveryMarker(root, restartId, sessionID, now) {
  const dir = join(root, MARKER_DIRNAME);
  try {
    if (lstatSync(dir).isSymbolicLink()) return false;
  } catch { /* directory does not exist yet */ }
  store.ensureDir(dir);
  const file = markerPath(root, restartId, sessionID);
  try {
    writeFileSync(
      file,
      `${JSON.stringify({ v: 1, restart_id: restartId, session_id: sessionID, created_ms: now })}\n`,
      { flag: "wx", mode: 0o600 },
    );
    return true;
  } catch {
    return false;
  }
}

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

/**
 * Inspect dead-PID `kind === "serve"` presence files synchronously BEFORE
 * `SessionBus.start()` sweeps them, so crashes and reboots still recover.
 */
export function captureDeadServePresence(root, {
  currentPid = process.pid,
  tokens: tokenFn = store.startTokens,
  now = Date.now(),
} = {}) {
  const dir = store.presenceDir(root);
  const files = store.listDir(dir).filter((name) => name.endsWith(".json")).sort();
  const parsed = [];
  for (const name of files) {
    const record = readRegularJson(join(dir, name));
    if (record?.v === store.BUS_VERSION && store.isSafeId(record.session_id)) parsed.push(record);
  }
  const tokens = tokenFn(parsed.map((record) => record.pid));
  const interrupted = [];
  const deadServeKeepalive = [];
  for (const record of parsed) {
    if (record.kind !== "serve" || record.interface || record.pid === currentPid) continue;
    if (isLivePresence(record, tokens)) continue;
    const status = String(record.status || "").toLowerCase();
    const bgJobs = Number.isSafeInteger(record.background_jobs) ? record.background_jobs : 0;
    if (status === "busy" || bgJobs > 0 || status === "permission") {
      interrupted.push({
        session_id: record.session_id,
        handle: String(record.handle || ""),
        title: String(record.title || ""),
        directory: String(record.directory || ""),
        old_pid: record.pid,
        old_start_token: String(record.start_token || ""),
        last_activity_epoch: Number.isFinite(record.last_activity_epoch) ? record.last_activity_epoch : null,
        background_jobs: bgJobs,
        was_permission: status === "permission",
      });
    }
    if (keepaliveActive(readKeepalive(root, record.session_id), now)) {
      deadServeKeepalive.push({
        session_id: record.session_id,
        last_activity_epoch: Number.isFinite(record.last_activity_epoch) ? record.last_activity_epoch : null,
      });
    }
  }
  return { interrupted, deadServeKeepalive };
}

function readPendingSnapshot(stateHome, currentPid, now) {
  const path = restartRecoverySnapshotPath(stateHome);
  const data = readRegularJson(path);
  if (!data || data.version !== 1 || data.consumed_by) return null;
  if (!store.isSafeId(data.restart_id) || !Number.isSafeInteger(data.old_pid) || data.old_pid === currentPid) {
    return null;
  }
  const epochMs = Number(data.restarted_epoch) * 1000;
  if (!Number.isFinite(epochMs) || now - epochMs > MAX_SNAPSHOT_AGE_MS) return null;
  return { path, data };
}

function markSnapshotConsumed(snapshot, currentPid, startToken, now) {
  if (!snapshot) return;
  try {
    if (lstatSync(snapshot.path).isSymbolicLink()) return;
    const updated = {
      ...snapshot.data,
      consumed_by: { pid: currentPid, start_token: startToken, consumed_at: new Date(now).toISOString() },
    };
    store.writeJsonAtomic(snapshot.path, updated);
  } catch { /* best-effort */ }
}

function crashRestartId(oldPid, startToken) {
  const digest = createHash("sha256").update(`${oldPid}\0${startToken || ""}`).digest("hex").slice(0, 12);
  return `crash_${oldPid}_${digest}`;
}

function mergeCandidates(snapshotData, preSweep, now) {
  const map = new Map();
  const snapshotPid = snapshotData?.old_pid ?? null;
  const snapshotRestartId = snapshotData?.restart_id || "";
  const snapshotReason = String(snapshotData?.reason || "service_restart");
  const snapshotAt = String(snapshotData?.restarted_at || new Date(now).toISOString());

  for (const item of Array.isArray(snapshotData?.interrupted_sessions) ? snapshotData.interrupted_sessions : []) {
    if (!store.isSafeId(item?.session_id) || map.size >= MAX_RECOVER_SESSIONS) continue;
    map.set(item.session_id, {
      sessionID: item.session_id,
      restartId: snapshotRestartId,
      reason: snapshotReason,
      restartedAt: snapshotAt,
      backgroundJobs: Number.isSafeInteger(item.background_jobs) ? item.background_jobs : 0,
      wasPermission: item.was_permission === true || item.status === "permission",
      lastActivityMs: null,
    });
  }

  for (const item of preSweep?.interrupted || []) {
    if (!store.isSafeId(item?.session_id)) continue;
    const existing = map.get(item.session_id);
    if (existing) {
      if (item.was_permission) existing.wasPermission = true;
      existing.backgroundJobs = Math.max(existing.backgroundJobs, item.background_jobs || 0);
      if (item.last_activity_epoch) existing.lastActivityMs = item.last_activity_epoch * 1000;
      continue;
    }
    if (map.size >= MAX_RECOVER_SESSIONS) continue;
    const sameRestart = snapshotPid !== null && item.old_pid === snapshotPid;
    map.set(item.session_id, {
      sessionID: item.session_id,
      restartId: sameRestart ? snapshotRestartId : crashRestartId(item.old_pid, item.old_start_token),
      reason: sameRestart ? snapshotReason : "unexpected_exit_or_reboot",
      restartedAt: sameRestart ? snapshotAt : new Date(now).toISOString(),
      backgroundJobs: item.background_jobs || 0,
      wasPermission: item.was_permission === true,
      lastActivityMs: item.last_activity_epoch ? item.last_activity_epoch * 1000 : null,
    });
  }
  return [...map.values()];
}

function collectKeepaliveIds(snapshotData, preSweep) {
  const result = new Map();
  for (const sid of Array.isArray(snapshotData?.keepalive_sessions) ? snapshotData.keepalive_sessions : []) {
    if (store.isSafeId(sid)) result.set(sid, null);
  }
  for (const item of preSweep?.deadServeKeepalive || []) {
    if (store.isSafeId(item?.session_id)) {
      result.set(item.session_id, item.last_activity_epoch ? item.last_activity_epoch * 1000 : null);
    }
  }
  return result;
}

function isArchivedOrDeleted(info) {
  return Boolean(
    info?.archived === true
    || info?.deleted === true
    || info?.time?.archived
    || info?.time?.deleted,
  );
}

async function fetchActiveRootSession(ctx, sessionID, normalizeInfo) {
  try {
    const raw = await ctx.session.get({ sessionID });
    const info = normalizeInfo(raw);
    if (!info || info.id !== sessionID || info.parentID || isArchivedOrDeleted(raw)) return null;
    return info;
  } catch {
    return null;
  }
}

function hostUpdatedMs(info) {
  const updated = Number(info?.time?.updated);
  if (!Number.isFinite(updated) || updated <= 0) return null;
  return updated > 1e12 ? updated : updated * 1000;
}

function rehydrateIdleSession(bus, info, fallbackActivityMs) {
  bus.tree.remember(info);
  const existing = bus.sessions.get(info.id);
  if (existing && existing.status === "busy") return existing;
  const state = bus.state(info.id);
  if (info.title) state.title = info.title;
  if (info.directory) state.directory = info.directory;
  const activityMs = fallbackActivityMs ?? hostUpdatedMs(info);
  if (activityMs !== null) state.lastActivityMs = activityMs;
  state.status = "idle";
  state.written = state.title;
  bus.writePresence(state);
  return state;
}

function buildRestartText(candidate, autoResuming) {
  const shellsNote = candidate.backgroundJobs > 0
    ? " Any background shells or PTY commands from the previous service process exited."
    : " Any in-flight turn or shell commands from the previous service process exited.";
  const action = autoResuming
    ? "Review your checkpoint, workspace git status, and running processes before continuing; do not blindly replay mutating commands."
    : "Review your checkpoint and workspace state before continuing; do not blindly replay mutating commands.";
  return `OpenCode V2 service restarted (${candidate.reason}) at ${candidate.restartedAt}.${shellsNote} ${action}`;
}

async function emitSummaryToast(tui, busClient, reportedHandles, resumedCount) {
  const target = tui || busClient?.tui;
  if (typeof target?.showToast !== "function" || reportedHandles.length === 0) return;
  const preview = reportedHandles.slice(0, 4).join(", ");
  const extra = reportedHandles.length > 4 ? ` (+${reportedHandles.length - 4} more)` : "";
  const resumeSuffix = resumedCount > 0 ? ` (${resumedCount} auto-resumed)` : "";
  try {
    await target.showToast({
      body: {
        title: "OpenCode V2 restarted",
        message: `${reportedHandles.length} interrupted session(s): ${preview}${extra}${resumeSuffix}.`,
        variant: "warning",
        duration: TOAST_DURATION_MS,
      },
    });
  } catch { /* best-effort toast */ }
}

/**
 * Recover interrupted and keepalive OpenCode V2 sessions after a service restart
 * or crash/reboot. Runs during V2 `serve` startup before reload rehydration.
 */
export async function recoverV2RestartSessions({
  bus,
  ctx,
  normalizeInfo = (info) => (info && typeof info === "object" && info.id
    ? { ...info, directory: info.directory || info.location?.directory || "" }
    : null),
  tui = null,
  stateHome,
  preSweep = null,
  env = process.env,
  home = homedir(),
  currentPid = process.pid,
  settingsFile,
  log = () => {},
} = {}) {
  const summary = { reported: 0, resumed: 0, rehydratedKeepalive: 0, skipped: 0 };
  if (!bus || bus.kind !== "serve" || bus.remote || !bus.wakeable || bus.disposed) return summary;
  if (typeof ctx?.session?.get !== "function") return summary;

  const now = bus.now();
  const effectiveStateHome = stateHome === null ? null : (stateHome || resolveV2StateHome(env, home));
  const snapshot = effectiveStateHome ? readPendingSnapshot(effectiveStateHome, currentPid, now) : null;
  const interrupted = mergeCandidates(snapshot?.data || null, preSweep, now);
  const keepaliveMap = collectKeepaliveIds(snapshot?.data || null, preSweep);
  if (interrupted.length === 0 && keepaliveMap.size === 0) {
    markSnapshotConsumed(snapshot, currentPid, bus.presence.processToken(), now);
    return summary;
  }

  const autoResumeSetting = isAutoResumeInterruptedEnabled(env, home, { settingsFile });
  const reportedHandles = [];
  const handledIds = new Set();

  for (const candidate of interrupted) {
    if (bus.disposed) break;
    handledIds.add(candidate.sessionID);
    const info = await fetchActiveRootSession(ctx, candidate.sessionID, normalizeInfo);
    if (!info) {
      summary.skipped += 1;
      continue;
    }
    const state = rehydrateIdleSession(bus, info, candidate.lastActivityMs);
    if (!claimRecoveryMarker(bus.root, candidate.restartId, candidate.sessionID, now)) {
      summary.skipped += 1;
      continue;
    }
    sendIdleNotices(bus, candidate.sessionID, state, { exited: true });
    const hasKeepalive = keepaliveActive(readKeepalive(bus.root, candidate.sessionID), now);
    const shouldWake = !candidate.wasPermission
      && summary.resumed < MAX_AUTO_RESUME_PER_RESTART
      && (hasKeepalive || autoResumeSetting);
    const text = buildRestartText(candidate, shouldWake);
    try {
      if (shouldWake) {
        store.sendRestartWake(bus.root, { to: candidate.sessionID, toHandle: state.handle, text, now });
        const woke = await deliverToIdle(bus, candidate.sessionID, state);
        if (woke) summary.resumed += 1;
      } else {
        store.sendRestartNotice(bus.root, { to: candidate.sessionID, toHandle: state.handle, text, now });
      }
      summary.reported += 1;
      reportedHandles.push(state.handle || candidate.sessionID);
    } catch (error) {
      log("WARN", `[session-bus] restart recovery notice skipped for ${candidate.sessionID}: ${error?.message ?? error}`);
    }
  }

  for (const [sessionID, fallbackActivityMs] of keepaliveMap) {
    if (bus.disposed || handledIds.has(sessionID)) continue;
    if (!keepaliveActive(readKeepalive(bus.root, sessionID), now)) continue;
    const info = await fetchActiveRootSession(ctx, sessionID, normalizeInfo);
    if (!info) continue;
    rehydrateIdleSession(bus, info, fallbackActivityMs);
    summary.rehydratedKeepalive += 1;
  }

  await emitSummaryToast(tui, bus.client, reportedHandles, summary.resumed);
  markSnapshotConsumed(snapshot, currentPid, bus.presence.processToken(), now);
  return summary;
}
