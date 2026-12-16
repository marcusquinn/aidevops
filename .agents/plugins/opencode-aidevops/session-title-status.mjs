// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

import {
  resetTerminalTitleState as defaultResetTerminalTitleState,
  setTerminalTitleStatus as defaultSetTerminalTitleStatus,
} from "./terminal-title.mjs";

function getEvent(input) {
  return input?.event || input || {};
}

function sessionIDFrom(event) {
  return event.properties?.sessionID || event.properties?.info?.sessionID || event.properties?.info?.id || "";
}

function isRootSessionInfo(info) {
  return Boolean(info) && !info.parentID;
}

const ROOT_SESSION_STATUSES = new Set(["busy", "retry", "idle"]);
const TERMINAL_ASSISTANT_FINISH_REASONS = new Set(["stop", "end_turn", "completed"]);
const MAX_TRACKED_MESSAGE_IDS = 128;
const MAX_TRACKED_SESSIONS = 128;

function rememberMessageID(ids, messageID, limit = MAX_TRACKED_MESSAGE_IDS) {
  if (!messageID || ids.has(messageID)) return false;
  ids.add(messageID);
  while (ids.size > limit) ids.delete(ids.values().next().value);
  return true;
}

function rememberPendingUserMessage(pending, sessionID, info) {
  if (!sessionID || !info?.id) return;
  if (pending.has(sessionID)) pending.delete(sessionID);
  pending.set(sessionID, info);
  while (pending.size > MAX_TRACKED_SESSIONS) pending.delete(pending.keys().next().value);
}

function classifySessionInfo(sessionID, info, state) {
  if (!sessionID || !info) return false;
  if (!isRootSessionInfo(info)) {
    state.knownRootSessionIDs.delete(sessionID);
    state.pendingUserMessages.delete(sessionID);
    rememberMessageID(state.knownChildSessionIDs, sessionID, MAX_TRACKED_SESSIONS);
    return false;
  }
  state.knownChildSessionIDs.delete(sessionID);
  rememberMessageID(state.knownRootSessionIDs, sessionID, MAX_TRACKED_SESSIONS);
  return true;
}

function isUntouchedRootSession(state) {
  return (
    !state.activeUserMessageID &&
    state.seenUserMessageIDs.size === 0 &&
    state.pendingPermissionIDs.size === 0
  );
}

function isTerminalAssistantCompletion(info) {
  if (info?.role !== "assistant" || info.summary === true || info.mode === "compaction") return false;
  if (typeof info.time?.completed !== "number") return false;
  return TERMINAL_ASSISTANT_FINISH_REASONS.has(String(info.finish || "").toLowerCase());
}

function activateRootSession({ sessionID, state, resetState, setTerminalTitleStatus }) {
  state.activeRootSessionID = sessionID;
  resetState();
  setTerminalTitleStatus("idle");
}

function retargetRootSession({ sessionID, state, resetTurnState }) {
  state.activeRootSessionID = sessionID;
  resetTurnState();
}

function handleSessionCreated(context) {
  const { info, sessionID, state } = context;
  if (!classifySessionInfo(sessionID, info, state)) return;
  state.pendingUserMessages.delete(sessionID);
  activateRootSession(context);
}

function handleSessionUpdated(context) {
  const { info, sessionID, state } = context;
  if (!classifySessionInfo(sessionID, info, state)) return;
  const pendingUser = state.pendingUserMessages.get(sessionID);
  state.pendingUserMessages.delete(sessionID);
  if (!state.activeRootSessionID) {
    activateRootSession(context);
    if (pendingUser) handleUserMessageUpdated({ ...context, info: pendingUser });
    return;
  }
  if (sessionID === state.activeRootSessionID) return;
  if (pendingUser) {
    retargetRootSession(context);
    handleUserMessageUpdated({ ...context, info: pendingUser });
    return;
  }
  if (isUntouchedRootSession(state)) {
    retargetRootSession(context);
  }
}

function handleSessionDeleted({ sessionID, state, resetState }) {
  state.knownRootSessionIDs.delete(sessionID);
  state.knownChildSessionIDs.delete(sessionID);
  state.pendingUserMessages.delete(sessionID);
  if (sessionID !== state.activeRootSessionID) return;
  state.activeRootSessionID = "";
  resetState();
}

function handleUserMessageUpdated({ info, state, setTerminalTitleStatus }) {
  const messageID = info.id || "";
  if (!rememberMessageID(state.seenUserMessageIDs, messageID)) return;
  const createdAt = Number.isFinite(info.time?.created) ? info.time.created : null;
  if (
    state.activeUserMessageID &&
    state.activeUserCreatedAt !== null &&
    (createdAt === null || createdAt < state.activeUserCreatedAt)
  ) {
    return;
  }
  state.activeUserMessageID = messageID;
  state.activeUserCreatedAt = createdAt;
  state.completedUserMessageID = "";
  if (state.pendingPermissionIDs.size === 0) setTerminalTitleStatus("busy");
}

function handleAssistantMessageUpdated({ info, state, setTerminalTitleStatus }) {
  if (
    !isTerminalAssistantCompletion(info) ||
    state.pendingPermissionIDs.size > 0 ||
    !state.activeUserMessageID ||
    info.parentID !== state.activeUserMessageID
  ) return;
  if (!rememberMessageID(state.completedAssistantMessageIDs, info.id)) return;
  state.completedUserMessageID = state.activeUserMessageID;
  setTerminalTitleStatus("idle");
}

function handleMessageUpdated(context) {
  const { info, sessionID, state } = context;
  if (sessionID !== state.activeRootSessionID) {
    if (info?.role !== "user" || state.knownChildSessionIDs.has(sessionID)) return;
    if (state.knownRootSessionIDs.has(sessionID)) {
      retargetRootSession(context);
      handleUserMessageUpdated(context);
      return;
    }
    rememberPendingUserMessage(state.pendingUserMessages, sessionID, info);
    return;
  }
  if (info?.role === "user") handleUserMessageUpdated(context);
  else handleAssistantMessageUpdated(context);
}

function handleSessionStatus({ event, sessionID, state, setTerminalTitleStatus }) {
  if (sessionID !== state.activeRootSessionID || state.pendingPermissionIDs.size > 0) return;
  const status = event.properties?.status?.type;
  if (!ROOT_SESSION_STATUSES.has(status)) return;
  if (
    status === "busy" &&
    state.completedUserMessageID &&
    state.completedUserMessageID === state.activeUserMessageID
  ) return;
  if (status !== "idle") state.completedUserMessageID = "";
  setTerminalTitleStatus(status);
}

function handleSessionIdle({ sessionID, state, setTerminalTitleStatus }) {
  if (sessionID !== state.activeRootSessionID || state.pendingPermissionIDs.size > 0) return;
  setTerminalTitleStatus("idle");
}

function handlePermissionAsked({ event, sessionID, state, setTerminalTitleStatus }) {
  if (sessionID !== state.activeRootSessionID) return;
  const requestID = event.properties?.id;
  if (!requestID) return;
  state.completedUserMessageID = "";
  state.pendingPermissionIDs.add(requestID);
  setTerminalTitleStatus("permission");
}

function handlePermissionReplied({ event, sessionID, state, setTerminalTitleStatus }) {
  if (sessionID !== state.activeRootSessionID) return;
  const requestID = event.properties?.requestID || event.properties?.permissionID;
  const wasPending = state.pendingPermissionIDs.delete(requestID);
  if (!wasPending || state.pendingPermissionIDs.size > 0) return;
  state.completedUserMessageID = "";
  setTerminalTitleStatus("busy");
}

const EVENT_HANDLERS = new Map([
  ["session.created", handleSessionCreated],
  ["session.updated", handleSessionUpdated],
  ["session.deleted", handleSessionDeleted],
  ["message.updated", handleMessageUpdated],
  ["session.status", handleSessionStatus],
  ["session.idle", handleSessionIdle],
  ["permission.asked", handlePermissionAsked],
  ["permission.updated", handlePermissionAsked],
  ["permission.replied", handlePermissionReplied],
]);

export function createSessionTitleStatusHandler({
  isHeadless = () => false,
  isEnabled = () => process.env.AIDEVOPS_TAB_STATUS_ENABLED !== "false",
  resetTerminalTitleState = defaultResetTerminalTitleState,
  setTerminalTitleStatus = defaultSetTerminalTitleStatus,
} = {}) {
  const state = {
    activeRootSessionID: "",
    activeUserMessageID: "",
    activeUserCreatedAt: null,
    completedUserMessageID: "",
    completedAssistantMessageIDs: new Set(),
    knownChildSessionIDs: new Set(),
    knownRootSessionIDs: new Set(),
    pendingPermissionIDs: new Set(),
    pendingUserMessages: new Map(),
    seenUserMessageIDs: new Set(),
  };

  const resetTurnState = () => {
    state.activeUserMessageID = "";
    state.activeUserCreatedAt = null;
    state.completedUserMessageID = "";
    state.completedAssistantMessageIDs.clear();
    state.pendingPermissionIDs.clear();
    state.seenUserMessageIDs.clear();
  };

  const resetState = () => {
    resetTurnState();
    resetTerminalTitleState();
  };

  return async function sessionTitleStatusHandler(input) {
    if (isHeadless() || !isEnabled()) return;

    const event = getEvent(input);
    const info = event.properties?.info;
    const sessionID = sessionIDFrom(event);
    if (!sessionID) return;

    EVENT_HANDLERS.get(event.type)?.({
      event,
      info,
      sessionID,
      state,
      resetState,
      resetTurnState,
      setTerminalTitleStatus,
    });
  };
}
