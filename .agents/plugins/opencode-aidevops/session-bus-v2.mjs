// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

// t18888/GH#37157: OpenCode 2 adapter for the session bus. The runtime
// (session-bus.mjs) and its store are shared with OpenCode 1.x; this module
// maps the V2 plugin surface onto the V1 shapes the runtime expects.
//
// V2 channels (verified against @opencode/cli 2.0.18):
//   busy           -> tool `execute.after` result content (as V1)
//   next user turn -> `session` hook `prompt`: appended to the prompt text
//   idle wake      -> ctx.session.synthetic({ resume: true }), a synthetic
//                     message that starts a turn (V1: session.promptAsync)
// Note: the V2 server plugin has no `session.status` (status comes from
// `session.execution.*` events only). Server-side notices route to the V2 TUI
// via `v2-tui-toast-bridge.mjs` (GH#42481); session-bus arrivals also render
// as `•` rows in the Messages sidebar.

import * as store from "./session-bus-store.mjs";
import { createSessionBusHooks } from "./session-bus-plugin.mjs";
import { rehydrateV2SessionBus } from "./session-bus-reload.mjs";
import { captureDeadServePresence, recoverV2RestartSessions } from "./session-bus-restart-recovery.mjs";
import { addressedRootTitle, isSessionTitleAddressEnabled } from "./session-title-suffix.mjs";
import { shellIDFrom } from "./session-turn-state.mjs";

const WAKE_DESCRIPTION = "aidevops session-bus";
const TITLE_EVENTS = new Set(["session.created", "session.renamed", "session.updated", "session.execution.started"]);
const IDLE_EVENTS = new Set([
  "session.execution.succeeded",
  "session.execution.failed",
  "session.execution.interrupted",
]);
const SHELL_END_EVENTS = new Set([
  "session.shell.ended",
  "session.shell.failed",
  "session.shell.cancelled",
  "session.shell.exited",
]);
// Work milestones only: per-token deltas would re-run the root check per chunk.
const ACTIVITY_EVENTS = new Set([
  "session.step.started",
  "session.step.ended",
  "session.tool.called",
  "session.tool.success",
  "session.tool.failed",
  "session.compaction.started",
  "session.compaction.ended",
]);

function shellEventProperties(event, data, sessionID) {
  const shellID = shellIDFrom(event);
  const pid = Number(data?.pid);
  return {
    sessionID,
    ...(shellID ? { shellID } : {}),
    ...(Number.isSafeInteger(pid) && pid > 1 ? { pid } : {}),
  };
}

/** V2 Session.Info -> the V1 fields the bus reads (`directory` lives in `location`). */
export function v1SessionInfo(info) {
  if (!info || typeof info !== "object" || !info.id) return null;
  return { ...info, directory: info.directory || info.location?.directory || "" };
}

/** Join the text parts of a V1 wake request, ignoring non-text parts. */
function wakeText(body) {
  const parts = Array.isArray(body?.parts) ? body.parts : [];
  return parts.map((part) => (typeof part?.text === "string" ? part.text : "")).filter(Boolean).join("\n\n");
}

/**
 * The client subset the bus uses, backed by the V2 plugin context. The wake
 * ignores the V1 agent/model: a synthetic message resumes the session with
 * its own current agent and model.
 */
export function createV2SessionBusClient(ctx, { tui = null } = {}) {
  const session = {
    async get({ path }) {
      return { data: v1SessionInfo(await ctx.session.get({ sessionID: path.id })) };
    },
  };
  if (typeof ctx?.session?.synthetic === "function") {
    session.promptAsync = async ({ path, body }) => {
      await ctx.session.synthetic({
        sessionID: path.id,
        text: wakeText(body),
        description: WAKE_DESCRIPTION,
        metadata: { source: "aidevops-session-bus" },
        resume: true,
      });
      return {};
    };
  }
  return tui ? { session, tui } : { session };
}

/** V2 `{ type, data }` event -> V1 `{ type, properties }`, or null when the bus ignores it. */
export function normalizeV2BusEvent(event) {
  const type = event?.type;
  const passthrough = Boolean(event?.properties) || !event?.data || typeof event.data !== "object";
  const data = passthrough ? {} : event.data;
  const sessionID = String(data.sessionID || data.info?.id || "");
  let result = { type, properties: data };
  if (typeof type !== "string") result = null;
  else if (passthrough) result = event;
  else if (type === "session.execution.started") result = { type: "session.status", properties: { sessionID, status: { type: "busy" } } };
  else if (IDLE_EVENTS.has(type)) result = { type: "session.idle", properties: { sessionID } };
  else if (type === "session.shell.started") result = { type: "session.shell.started", properties: shellEventProperties(event, data, sessionID) };
  else if (SHELL_END_EVENTS.has(type)) result = { type: "session.shell.ended", properties: shellEventProperties(event, data, sessionID) };
  else if (type === "session.created" || type === "session.updated") result = sessionInfoEvent(type, data, sessionID);
  else if (type === "session.renamed") result = { type: "session.updated", properties: { sessionID } };
  else if (ACTIVITY_EVENTS.has(type)) result = { type: "message.updated", properties: { sessionID } };
  return result;
}

/** Preserve normalized session information when a V2 lifecycle event includes it. */
function sessionInfoEvent(type, data, sessionID) {
  const info = v1SessionInfo(data.info);
  return { type, properties: info ? { sessionID, info } : { sessionID } };
}

// OpenCode 2.4 exposes update; early V2 hosts exposed rename instead.
export function updateV2SessionTitle(session, sessionID, title) {
  if (typeof session.update === "function") return session.update({ sessionID, title });
  return session.rename({ sessionID, title });
}

// A V2 rename carries no parentID and may already be stale by the time the
// event stream reaches it. Check the current host record, never rename from
// the event text or a cached prompt. Execution start also repairs old sessions.
async function syncRootTitle(ctx, bus, sessionID, log) {
  if (!bus.wakeable || !bus.tree.isKnownRoot(sessionID) || !isSessionTitleAddressEnabled()) return;
  if (typeof ctx.session?.update !== "function" && typeof ctx.session?.rename !== "function") return;
  const current = bus.sessions.get(sessionID)?.title;
  if (current && addressedRootTitle(current, sessionID) === current) return;
  try {
    const info = await ctx.session.get({ sessionID });
    if (info?.id !== sessionID || info.parentID || !bus.tree.isKnownRoot(sessionID)) return;
    const title = addressedRootTitle(info.title, sessionID);
    if (title && title !== info.title) await updateV2SessionTitle(ctx.session, sessionID, title);
  } catch {
    log("WARN", "[session-bus] V2 title sync skipped");
  }
}

/**
 * Session-bus hooks for the V2 server plugin. Same process kinds as V1:
 * TUI, serve and ACP processes get the tool and wakes; headless workers
 * receive at tool results and prompts without a tool or wakes (t18905); CLI
 * processes publish read-only presence.
 * @param {object} options - { ctx, directory, headless, log(level, message) }
 */
export function createV2SessionBusHooks({
  ctx, directory, headless = false, remote = null, tui = null, log = () => {},
  kind, root, now, start, git, stateHome, settingsFile, env,
}) {
  // GH#43709: capture dead-PID serve presence synchronously before SessionBus.start()
  // schedules sweep(), so crash/reboot recovery is never raced by presence pruning.
  const busRootDir = root || store.busRoot(env || process.env);
  const preSweep = !headless && !remote
    ? captureDeadServePresence(busRootDir, { now: typeof now === "function" ? now() : Date.now() })
    : null;
  const hooks = createSessionBusHooks({
    client: createV2SessionBusClient(ctx, { tui }),
    directory,
    remote,
    headless,
    onError: (label, error) => log("WARN", `[${label}] skipped: ${error?.message ?? error}`),
    log,
    kind,
    root,
    now,
    start,
    git,
  });
  const { bus } = hooks;
  return {
    bus,
    addTool: hooks.addTool,
    /** `session` hook `prompt`: deliver pending messages with the user's turn. */
    async prompt(event) {
      const prompt = event?.prompt && typeof event.prompt === "object" ? event.prompt : null;
      // Without a prompt to carry them, nothing is claimed.
      const output = { message: { id: event?.messageID }, parts: prompt ? [] : undefined };
      await hooks.chatMessage({ sessionID: event?.sessionID }, output);
      const text = (output.parts || []).map((part) => part.text).filter(Boolean).join("\n\n");
      if (text) prompt.text = prompt.text ? `${prompt.text}\n\n${text}` : text;
    },
    /** `tool` hook `execute.before`: publish the running tool (t18905). */
    toolBefore(event) {
      hooks.toolBefore({ sessionID: event?.sessionID, tool: event?.tool });
    },
    /** `tool` hook `execute.after` on the legacy output view; completed results only carry messages. */
    toolAfter(event, output) {
      const input = { sessionID: event?.sessionID, tool: event?.tool };
      if (event?.status === "completed") hooks.toolAfter(input, output);
      else hooks.toolAfter(input, null);
    },
    /** Translate V2 events and update root metadata and turn state before dispatch. */
    async handleEvent(input) {
      const event = input?.event;
      const normalized = normalizeV2BusEvent(event);
      if (!normalized) return;
      const sessionID = normalized.properties?.sessionID;
      if (event.type === "session.renamed" && bus.tree.isKnownRoot(sessionID) && typeof event.data?.title === "string") {
        bus.updateRootInfo({ id: sessionID, title: event.data.title });
      }
      if (event.type === "session.execution.started") bus.turnStarted(sessionID);
      await hooks.handleEvent({ event: normalized });
      if (TITLE_EVENTS.has(event.type)) await syncRootTitle(ctx, bus, sessionID, log);
    },
    /** Rehydrate live owned root sessions after a V2 restart (GH#43709) or plugin reload (GH#43281). */
    async rehydrate() {
      const effectiveEnv = env || process.env;
      const resolvedStateHome = stateHome !== undefined
        ? stateHome
        : (root && !effectiveEnv.AIDEVOPS_OPENCODE_V2_STATE_HOME && !effectiveEnv.AIDEVOPS_OPENCODE_V2_ROOT ? null : undefined);
      try {
        await recoverV2RestartSessions({
          bus,
          ctx,
          normalizeInfo: v1SessionInfo,
          tui,
          stateHome: resolvedStateHome,
          preSweep,
          env: effectiveEnv,
          settingsFile,
          log,
        });
      } catch (error) {
        log("WARN", `[session-bus] V2 restart recovery skipped: ${error?.message ?? error}`);
      }
      try {
        return await rehydrateV2SessionBus({ bus, ctx, normalizeInfo: v1SessionInfo, log });
      } catch (error) {
        log("WARN", `[session-bus] V2 reload rehydrate skipped: ${error?.message ?? error}`);
        return { restored: 0, suspended: 0 };
      }
    },
    /** Release bus resources without allowing cleanup errors to escape. */
    dispose(options) {
      try {
        bus.dispose(options);
      } catch { /* best-effort cleanup */ }
    },
  };
}
