// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

// GH#43709: Candidate notice/wake delivery and keepalive rehydration helpers
// for OpenCode V2 post-restart session recovery.

import * as store from "./session-bus-store.mjs";
import { deliverToIdle, sendIdleNotices } from "./session-bus-delivery.mjs";
import { keepaliveActive, readKeepalive } from "./session-bus-keepalive.mjs";
import { claimRecoveryMarker, releaseRecoveryMarker } from "./session-bus-restart-markers.mjs";
import {
  buildRestartText,
  fetchActiveRootSession,
  rehydrateRecoveredSession,
} from "./session-bus-restart-notices.mjs";

const MAX_AUTO_RESUME_PER_RESTART = 8;

function shouldAutoResume(candidate, state, context) {
  if (candidate.wasPermission || state.status === "permission") return false;
  if (context.queuedWakes >= MAX_AUTO_RESUME_PER_RESTART) return false;
  return context.autoResumeSetting || keepaliveActive(readKeepalive(context.bus.root, candidate.sessionID), context.now);
}

async function deliverCandidateMessage(candidate, state, wake, context) {
  const { bus, now, summary, reportedHandles, unresolvedIds, log } = context;
  const text = buildRestartText(candidate, wake);
  let committed = false;
  try {
    if (wake) {
      store.sendRestartWake(bus.root, { to: candidate.sessionID, toHandle: state.handle, text, now });
      committed = true;
      context.queuedWakes += 1;
      if (await deliverToIdle(bus, candidate.sessionID, state)) summary.resumed += 1;
    } else {
      store.sendRestartNotice(bus.root, { to: candidate.sessionID, toHandle: state.handle, text, now });
      committed = true;
    }
    summary.reported += 1;
    reportedHandles.push(state.handle || candidate.sessionID);
  } catch (error) {
    if (!committed) {
      releaseRecoveryMarker(bus.root, candidate.restartId, candidate.sessionID);
      unresolvedIds.add(candidate.sessionID);
    }
    log("WARN", `[session-bus] restart recovery notice skipped for ${candidate.sessionID}: ${error?.message ?? error}`);
  }
}

export async function recoverSingleCandidate(candidate, context) {
  const { bus, ctx, normalizeInfo, now, summary, unresolvedIds } = context;
  if (bus.tree.roots.get(candidate.sessionID) === false) {
    summary.skipped += 1;
    return;
  }
  const lookup = await fetchActiveRootSession(ctx, candidate.sessionID, normalizeInfo);
  if (bus.disposed || bus.tree.roots.get(candidate.sessionID) === false || lookup.status === "excluded") {
    summary.skipped += 1;
    return;
  }
  if (lookup.status === "transient") {
    unresolvedIds.add(candidate.sessionID);
    summary.skipped += 1;
    return;
  }
  const state = rehydrateRecoveredSession(bus, lookup.info, candidate.lastActivityMs, {
    wasPermission: candidate.wasPermission,
  });
  if (!claimRecoveryMarker(bus.root, candidate.restartId, candidate.sessionID, now)) {
    summary.skipped += 1;
    return;
  }
  sendIdleNotices(bus, candidate.sessionID, state, { exited: true });
  await deliverCandidateMessage(candidate, state, shouldAutoResume(candidate, state, context), context);
}

async function rehydrateOneKeepalive(sessionID, fallbackActivityMs, context) {
  const { bus, ctx, normalizeInfo, now, summary, unresolvedIds } = context;
  if (!keepaliveActive(readKeepalive(bus.root, sessionID), now)) return;
  const lookup = await fetchActiveRootSession(ctx, sessionID, normalizeInfo);
  if (bus.disposed || bus.tree.roots.get(sessionID) === false) return;
  if (lookup.status === "transient") {
    unresolvedIds.add(sessionID);
    return;
  }
  if (lookup.status !== "ok") return;
  rehydrateRecoveredSession(bus, lookup.info, fallbackActivityMs);
  summary.rehydratedKeepalive += 1;
}

export async function rehydrateKeepaliveSessions(keepaliveMap, handledIds, context) {
  const { bus } = context;
  for (const [sessionID, fallbackActivityMs] of keepaliveMap) {
    if (bus.disposed || handledIds.has(sessionID) || bus.tree.roots.get(sessionID) === false) continue;
    await rehydrateOneKeepalive(sessionID, fallbackActivityMs, context);
  }
}
