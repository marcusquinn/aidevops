// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

// GH#43709: Post-restart session recovery for the shared OpenCode V2 service.
// - Always reports interrupted root sessions (default ON) via one deduplicated
//   non-waking bus `info` notice + one summary V2 TUI toast + `notify-when-idle`.
// - Rehydrates interrupted and dead-prior-serve `keepalive` sessions to `idle`
//   on the new `serve` PID so process restarts never suspend keepalive forever.
// - Sends one bounded synthetic wake (`ask`) ONLY when the session has active
//   `keepalive on` OR `runtime.opencode.auto_resume_interrupted` is enabled.

import { homedir } from "node:os";

import * as store from "./session-bus-store.mjs";
import { deliverToIdle, sendIdleNotices } from "./session-bus-delivery.mjs";
import { keepaliveActive, readKeepalive } from "./session-bus-keepalive.mjs";
import {
  claimRecoveryMarker,
  isAutoResumeInterruptedEnabled,
  pruneRestartRecoveryMarkers,
} from "./session-bus-restart-markers.mjs";
import {
  buildRestartText,
  defaultNormalizeInfo,
  emitSummaryToast,
  fetchActiveRootSession,
  rehydrateIdleSession,
} from "./session-bus-restart-notices.mjs";
import { captureDeadServePresence } from "./session-bus-restart-presweep.mjs";
import {
  collectKeepaliveIds,
  markSnapshotConsumed,
  mergeCandidates,
  readPendingSnapshot,
  resolveV2StateHome,
  restartRecoverySnapshotPath,
} from "./session-bus-restart-snapshot.mjs";

export {
  captureDeadServePresence,
  isAutoResumeInterruptedEnabled,
  pruneRestartRecoveryMarkers,
  resolveV2StateHome,
  restartRecoverySnapshotPath,
};

const MAX_AUTO_RESUME_PER_RESTART = 8;

function isEligibleServeBus(bus, ctx) {
  if (!bus || bus.disposed || bus.kind !== "serve") return false;
  if (bus.remote || !bus.wakeable) return false;
  return typeof ctx?.session?.get === "function";
}

function shouldAutoResume(candidate, context) {
  if (candidate.wasPermission || context.summary.resumed >= MAX_AUTO_RESUME_PER_RESTART) return false;
  return context.autoResumeSetting || keepaliveActive(readKeepalive(context.bus.root, candidate.sessionID), context.now);
}

async function recoverSingleCandidate(candidate, context) {
  const { bus, ctx, normalizeInfo, now, summary, reportedHandles, log } = context;
  const info = await fetchActiveRootSession(ctx, candidate.sessionID, normalizeInfo);
  if (!info) {
    summary.skipped += 1;
    return;
  }
  const state = rehydrateIdleSession(bus, info, candidate.lastActivityMs);
  if (!claimRecoveryMarker(bus.root, candidate.restartId, candidate.sessionID, now)) {
    summary.skipped += 1;
    return;
  }
  sendIdleNotices(bus, candidate.sessionID, state, { exited: true });
  const wake = shouldAutoResume(candidate, context);
  const text = buildRestartText(candidate, wake);
  try {
    if (wake) {
      store.sendRestartWake(bus.root, { to: candidate.sessionID, toHandle: state.handle, text, now });
      if (await deliverToIdle(bus, candidate.sessionID, state)) summary.resumed += 1;
    } else {
      store.sendRestartNotice(bus.root, { to: candidate.sessionID, toHandle: state.handle, text, now });
    }
    summary.reported += 1;
    reportedHandles.push(state.handle || candidate.sessionID);
  } catch (error) {
    log("WARN", `[session-bus] restart recovery notice skipped for ${candidate.sessionID}: ${error?.message ?? error}`);
  }
}

async function rehydrateKeepaliveSessions(keepaliveMap, handledIds, context) {
  const { bus, ctx, normalizeInfo, now, summary } = context;
  for (const [sessionID, fallbackActivityMs] of keepaliveMap) {
    if (bus.disposed || handledIds.has(sessionID)) continue;
    if (!keepaliveActive(readKeepalive(bus.root, sessionID), now)) continue;
    const info = await fetchActiveRootSession(ctx, sessionID, normalizeInfo);
    if (!info) continue;
    rehydrateIdleSession(bus, info, fallbackActivityMs);
    summary.rehydratedKeepalive += 1;
  }
}

/**
 * Recover interrupted and keepalive OpenCode V2 sessions after a service restart
 * or crash/reboot. Runs during V2 `serve` startup before reload rehydration.
 */
export async function recoverV2RestartSessions({
  bus,
  ctx,
  normalizeInfo = defaultNormalizeInfo,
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
  if (!isEligibleServeBus(bus, ctx)) return summary;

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
  const context = { bus, ctx, normalizeInfo, now, autoResumeSetting, summary, reportedHandles, log };
  for (const candidate of interrupted) {
    if (bus.disposed) break;
    handledIds.add(candidate.sessionID);
    await recoverSingleCandidate(candidate, context);
  }
  await rehydrateKeepaliveSessions(keepaliveMap, handledIds, context);
  await emitSummaryToast(tui, bus.client, reportedHandles, summary.resumed);
  markSnapshotConsumed(snapshot, currentPid, bus.presence.processToken(), now);
  return summary;
}

/**
 * Prepare synchronous pre-sweep dead-PID capture and deferred startup recovery
 * for `createV2SessionBusHooks` without adding hook-factory branching.
 */
export function prepareV2RestartRecovery({
  root, headless = false, remote = null, now, env, stateHome, settingsFile, tui = null, ctx, normalizeInfo, log = () => {},
}) {
  const effectiveEnv = env || process.env;
  const busRootDir = root || store.busRoot(effectiveEnv);
  const preSweep = !headless && !remote
    ? captureDeadServePresence(busRootDir, { now: typeof now === "function" ? now() : Date.now() })
    : null;
  const customBusOnly = Boolean(root) && !effectiveEnv.AIDEVOPS_OPENCODE_V2_STATE_HOME && !effectiveEnv.AIDEVOPS_OPENCODE_V2_ROOT;
  const resolvedStateHome = stateHome !== undefined ? stateHome : (customBusOnly ? null : undefined);
  return {
    async recover(bus) {
      try {
        await recoverV2RestartSessions({
          bus, ctx, normalizeInfo, tui, stateHome: resolvedStateHome, preSweep, env: effectiveEnv, settingsFile, log,
        });
      } catch (error) {
        log("WARN", `[session-bus] V2 restart recovery skipped: ${error?.message ?? error}`);
      }
    },
  };
}
