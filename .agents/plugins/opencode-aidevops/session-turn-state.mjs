// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

// GH#34138: per-session turn state for session-turn-diagnostics.mjs.
// Reducers record only metadata: status, error class, tool name, part and
// permission IDs, and whether visible text exists. Text itself is never kept.

import { classifyError } from "./session-turn-outcomes.mjs";

const MAX_TRACKED_IDS = 32;
const ACTIVE_TOOL_STATES = new Set(["pending", "running"]);
export const ACTIVE_SESSION_STATES = new Set(["busy", "retry"]);
const SAFE_SHELL_ID = /^[A-Za-z0-9_.:-]{1,128}$/;

function capMap(map, limit) {
  while (map.size > limit) map.delete(map.keys().next().value);
}

function capSet(set, limit) {
  while (set.size > limit) set.delete(set.values().next().value);
}

function safeToolName(tool) {
  const name = String(tool || "").replace(/[^\w.-]/g, "").slice(0, 64);
  return name || "unknown";
}

export function sessionIDFrom(event) {
  const properties = event.properties || {};
  const candidates = [
    properties.sessionID,
    properties.part?.sessionID,
    properties.info?.sessionID,
    properties.info?.id,
  ];
  return String(candidates.find(Boolean) || "");
}

export function shellIDFrom(event) {
  const payload = event?.properties || event?.data || {};
  const candidates = [
    payload.shellID,
    payload.shellId,
    payload.jobID,
    payload.jobId,
    payload.id,
    payload.callID,
    payload.partID,
    payload.pid !== undefined && payload.pid !== null ? `pid:${payload.pid}` : "",
  ];
  const raw = String(candidates.find((value) => value !== undefined && value !== null && String(value).trim()) || "").trim();
  return SAFE_SHELL_ID.test(raw) ? raw : "";
}

export function initialState() {
  return {
    activeShells: new Set(),
    activeTools: new Map(),
    error: null,
    lastActivityAt: 0,
    lengthEmpty: false,
    lengthFinish: false,
    notified: new Set(),
    outputMessageIDs: new Set(),
    parentID: null,
    pendingPermissionIDs: new Set(),
    status: "",
    stepSeen: false,
    // Text part ID -> assistant message ID.
    textPartIDs: new Map(),
    textSeen: false,
    toolSeen: false,
    turnActive: false,
    turnID: 0,
    turnStartedAt: 0,
    userMessageIDs: new Set(),
  };
}

function newTurn(state, now) {
  state.turnID += 1;
  state.turnActive = true;
  state.turnStartedAt = now;
  state.lastActivityAt = now;
  state.textSeen = false;
  state.stepSeen = false;
  state.toolSeen = false;
  state.lengthFinish = false;
  state.lengthEmpty = false;
  state.error = null;
  state.activeTools.clear();
  state.textPartIDs.clear();
  state.outputMessageIDs.clear();
  state.notified.clear();
}

function updateSession(state, event) {
  const info = event.properties?.info || {};
  if (Object.hasOwn(info, "parentID") || state.parentID === null) {
    state.parentID = String(info.parentID || "");
  }
  return false;
}

function updateStatus(state, event, now) {
  const status = String(event.properties?.status?.type || "").toLowerCase();
  if (!status) return false;
  if (ACTIVE_SESSION_STATES.has(status) && !state.turnActive) newTurn(state, now);
  state.status = status;
  return status === "idle";
}

function markIdle(state) {
  state.status = "idle";
  return true;
}

function recordSessionError(state, event) {
  const classified = classifyError(event.properties?.error);
  if (classified) state.error = classified;
  return false;
}

function rememberUserMessage(state, messageID, now) {
  if (!messageID || state.userMessageIDs.has(messageID)) return;
  state.userMessageIDs.add(messageID);
  capSet(state.userMessageIDs, MAX_TRACKED_IDS);
  // A queued follow-up during an active turn must not erase evidence that
  // the running turn already answered.
  if (!state.turnActive) newTurn(state, now);
}

function updateMessage(state, event, now) {
  const info = event.properties?.info || {};
  if (info.role === "user") {
    rememberUserMessage(state, String(info.id || ""), now);
  } else if (info.role === "assistant") {
    const classified = classifyError(info.error);
    if (classified) state.error = classified;
    // GH#41002: the step hit the request output cap (finish "length");
    // with no text or tool part, the whole budget went on reasoning.
    if (info.finish === "length") {
      state.lengthFinish = true;
      state.lengthEmpty = !state.outputMessageIDs.has(String(info.id || ""));
    }
  }
  return false;
}

function rememberOutput(state, messageID) {
  if (!messageID) return;
  state.outputMessageIDs.add(messageID);
  capSet(state.outputMessageIDs, MAX_TRACKED_IDS);
}

function updateToolPart(state, part) {
  state.toolSeen = true;
  const status = String(part.state?.status || "").toLowerCase();
  // Same evidence as isEmptyOutput(): only a completed tool is output, so a
  // length stop after an errored tool is still continued and its toast owned there.
  if (status === "completed") rememberOutput(state, String(part.messageID || ""));
  const callID = String(part.callID || part.id || "");
  if (!callID) return;
  if (ACTIVE_TOOL_STATES.has(status)) {
    state.activeTools.set(callID, safeToolName(part.tool));
    capMap(state.activeTools, MAX_TRACKED_IDS);
  } else {
    state.activeTools.delete(callID);
  }
}

function isAssistantText(state, part) {
  if (part.type !== "text" || part.synthetic === true || part.ignored === true) return false;
  return !state.userMessageIDs.has(String(part.messageID || ""));
}

function updateTextPart(state, part) {
  if (!isAssistantText(state, part)) return;
  const messageID = String(part.messageID || "");
  if (part.id) {
    state.textPartIDs.set(String(part.id), messageID);
    capMap(state.textPartIDs, MAX_TRACKED_IDS);
  }
  if (typeof part.text === "string" && part.text.trim()) {
    state.textSeen = true;
    rememberOutput(state, messageID);
  }
}

const PART_HANDLERS = new Map([
  ["step-start", (state) => { state.stepSeen = true; }],
  ["step-finish", (state) => { state.stepSeen = true; }],
  ["tool", updateToolPart],
  ["text", updateTextPart],
]);

function updatePart(state, event) {
  const part = event.properties?.part || {};
  PART_HANDLERS.get(part.type)?.(state, part);
  return false;
}

// Streaming runtimes may send visible text only as deltas to a text part
// announced earlier with empty text. Only known assistant text parts count.
function updateDelta(state, event) {
  const { partID, delta } = event.properties || {};
  const key = String(partID || "");
  if (!state.textPartIDs.has(key)) return false;
  if (typeof delta === "string" && delta.trim()) {
    state.textSeen = true;
    rememberOutput(state, state.textPartIDs.get(key));
  }
  return false;
}

function askPermission(state, event) {
  const requestID = String(event.properties?.id || "");
  if (requestID) state.pendingPermissionIDs.add(requestID);
  capSet(state.pendingPermissionIDs, MAX_TRACKED_IDS);
  return false;
}

function replyPermission(state, event) {
  const properties = event.properties || {};
  state.pendingPermissionIDs.delete(String(properties.requestID || properties.permissionID || ""));
  return false;
}

function startShell(state, event) {
  const key = shellIDFrom(event) || "default";
  state.activeShells.add(key);
  capSet(state.activeShells, MAX_TRACKED_IDS);
  return false;
}

function endShell(state, event) {
  const key = shellIDFrom(event);
  if (key && state.activeShells.has(key)) {
    state.activeShells.delete(key);
  } else if (state.activeShells.size > 0) {
    state.activeShells.delete(state.activeShells.values().next().value);
  }
  return false;
}

export function hasActiveWork(state) {
  return Boolean(state && (ACTIVE_SESSION_STATES.has(state.status) || (state.activeShells?.size ?? 0) > 0));
}

const EVENT_REDUCERS = new Map([
  ["session.created", updateSession],
  ["session.updated", updateSession],
  ["session.status", updateStatus],
  ["session.idle", markIdle],
  ["session.error", recordSessionError],
  ["session.shell.started", startShell],
  ["session.shell.ended", endShell],
  ["session.shell.failed", endShell],
  ["session.shell.cancelled", endShell],
  ["session.shell.exited", endShell],
  ["message.updated", updateMessage],
  ["message.part.updated", updatePart],
  ["message.part.delta", updateDelta],
  ["permission.asked", askPermission],
  ["permission.updated", askPermission],
  ["permission.replied", replyPermission],
]);

// GH#39151 / GH#39556: truncated/empty-turn notices live in their own module.
export {
  EMPTY_TOOL_ERROR_NOTE,
  EMPTY_TOOL_NOTE,
  EMPTY_TURN_NOTE,
  OUTPUT_LIMIT_NOTE,
  REASONING_LIMIT_NOTE,
  createOutputLimitNotice,
} from "./output-limit-notice.mjs";

// Session metadata changes are not model or tool activity.
const NON_ACTIVITY_EVENTS = new Set(["session.created", "session.updated", "session.idle"]);

/**
 * Apply one event to a session's state. Returns null for unhandled events,
 * otherwise whether the event marks an idle (turn-ending) boundary.
 */
export function applyEvent(state, event, now) {
  const reducer = EVENT_REDUCERS.get(event.type);
  if (!reducer) return null;
  const idle = reducer(state, event, now);
  if (!NON_ACTIVITY_EVENTS.has(event.type)) state.lastActivityAt = now;
  return idle;
}
