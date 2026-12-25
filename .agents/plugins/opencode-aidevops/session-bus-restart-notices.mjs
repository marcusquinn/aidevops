// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

// GH#43709: Root-session lookup, idle rehydration, notice text, and summary
// toast rendering for OpenCode V2 post-restart session recovery.

const TOAST_DURATION_MS = 12_000;

export function defaultNormalizeInfo(info) {
  if (!info || typeof info !== "object" || !info.id) return null;
  return { ...info, directory: info.directory || info.location?.directory || "" };
}

function isArchivedOrDeleted(info) {
  return Boolean(info?.archived === true || info?.deleted === true || info?.time?.archived || info?.time?.deleted);
}

export async function fetchActiveRootSession(ctx, sessionID, normalizeInfo) {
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

export function rehydrateIdleSession(bus, info, fallbackActivityMs) {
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

export function buildRestartText(candidate, autoResuming) {
  const shellsNote = candidate.backgroundJobs > 0
    ? " Any background shells or PTY commands from the previous service process exited."
    : " Any in-flight turn or shell commands from the previous service process exited.";
  const action = autoResuming
    ? "Review your checkpoint, workspace git status, and running processes before continuing; do not blindly replay mutating commands."
    : "Review your checkpoint and workspace state before continuing; do not blindly replay mutating commands.";
  return `OpenCode V2 service restarted (${candidate.reason}) at ${candidate.restartedAt}.${shellsNote} ${action}`;
}

export async function emitSummaryToast(tui, busClient, reportedHandles, resumedCount) {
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
