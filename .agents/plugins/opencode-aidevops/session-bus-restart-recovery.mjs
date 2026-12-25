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
import { recoverSingleCandidate, rehydrateKeepaliveSessions } from "./session-bus-restart-deliver.mjs";
import {
  isAutoResumeInterruptedEnabled,
  pruneRestartRecoveryMarkers,
} from "./session-bus-restart-markers.mjs";
import { defaultNormalizeInfo, emitSummaryToast } from "./session-bus-restart-notices.mjs";
import { captureDeadServePresence } from "./session-bus-restart-presweep.mjs";
import {
  collectKeepaliveIds,
  finalizeSnapshot,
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

function isEligibleServeBus(bus, ctx) {
  if (!bus || bus.disposed || bus.kind !== "serve") return false;
  if (bus.remote || !bus.wakeable) return false;
  return typeof ctx?.session?.get === "function";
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
  const startToken = bus.presence.processToken();
  const effectiveStateHome = stateHome === null ? null : (stateHome || resolveV2StateHome(env, home));
  const snapshot = effectiveStateHome ? readPendingSnapshot(effectiveStateHome, currentPid, now, startToken) : null;
  const interrupted = mergeCandidates(snapshot?.data || null, preSweep, now);
  const keepaliveMap = collectKeepaliveIds(snapshot?.data || null, preSweep);
  const unresolvedIds = new Set();
  if (interrupted.length === 0 && keepaliveMap.size === 0) {
    finalizeSnapshot(snapshot, { currentPid, startToken, now, unresolvedIds });
    return summary;
  }

  const autoResumeSetting = isAutoResumeInterruptedEnabled(env, home, { settingsFile });
  const reportedHandles = [];
  const handledIds = new Set();
  const context = {
    bus, ctx, normalizeInfo, now, autoResumeSetting, summary, reportedHandles, unresolvedIds, queuedWakes: 0, log,
  };
  for (const candidate of interrupted) {
    if (bus.disposed) break;
    handledIds.add(candidate.sessionID);
    await recoverSingleCandidate(candidate, context);
  }
  await rehydrateKeepaliveSessions(keepaliveMap, handledIds, context);
  await emitSummaryToast(tui, bus.client, reportedHandles, summary.resumed);
  finalizeSnapshot(snapshot, { currentPid, startToken, now, unresolvedIds });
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
