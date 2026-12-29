// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

// t18886/GH#37149: per-session state for the session-bus runtime and the
// OpenCode events and turns that change it. Pure functions: callers decide
// when to publish presence.

import { processStartToken } from "./process-liveness.mjs";

const MAX_TRACKED_SHELLS = 32;
const SAFE_SHELL_ID = /^[A-Za-z0-9_.:-]{1,128}$/;

function isPidGone(pid) {
  try {
    process.kill(pid, 0);
    return false;
  } catch (error) {
    return error?.code === "ESRCH";
  }
}

function positivePid(value) {
  const num = Number(value);
  return Number.isSafeInteger(num) && num > 1 ? num : 0;
}

function safeShellKey(props) {
  const candidates = [
    props?.shellID,
    props?.shellId,
    props?.jobID,
    props?.jobId,
    props?.id,
    props?.callID,
    props?.partID,
    props?.pid !== undefined && props?.pid !== null ? `pid:${props.pid}` : "",
  ];
  const raw = String(candidates.find((value) => value !== undefined && value !== null && String(value).trim()) || "").trim();
  return SAFE_SHELL_ID.test(raw) ? raw : "";
}

/**
 * OpenCode session status type -> bus status. `retry` is a turn still in
 * progress, so it counts as busy; unknown types return "" (no change).
 */
export function statusFromType(type) {
  const value = String(type || "").toLowerCase();
  if (value === "busy" || value === "retry") return "busy";
  return value === "idle" ? "idle" : "";
}

const STATUS_FROM_EVENT = {
  "session.idle": () => "idle",
  "permission.asked": () => "permission",
  "permission.updated": () => "permission",
  "permission.replied": () => "busy",
  "session.status": (props) => statusFromType(props.status?.type),
};

const SESSION_INFO_EVENTS = new Set(["session.created", "session.updated"]);
const SHELL_EVENTS = new Set(["session.shell.started", "session.shell.ended"]);
const ACTIVITY_EVENTS = new Set(["message.updated", "message.part.updated", "todo.updated"]);

export const isSessionInfoEvent = (type) => SESSION_INFO_EVENTS.has(type);
export const isStatusEvent = (type) => Object.hasOwn(STATUS_FROM_EVENT, type);
export const isShellEvent = (type) => SHELL_EVENTS.has(type);
export const isTrackedEvent = (type) =>
  isStatusEvent(type) || isSessionInfoEvent(type) || isShellEvent(type) || ACTIVITY_EVENTS.has(type);

export function newSessionState(sessionID, directory, now) {
  return {
    sessionID,
    title: "",
    directory,
    status: "unknown",
    archived: false,
    archiveRevision: 0,
    backgroundShells: new Map(),
    backgroundShellSeq: 0,
    task: "",
    agent: "",
    model: null,
    lastActivityMs: now,
    turnHops: 0,
    wakePending: false,
    wakeHops: 0,
    wakeTimes: [],
    wakeFailures: 0,
    wakeRetryAt: 0,
    lastWriteMs: 0,
    writeTimer: null,
    written: "",
  };
}

/** True when the status changed. */
export function setStatus(state, status) {
  if (!status || state.status === status) return false;
  state.status = status;
  return true;
}

function firstInProgressTodo(todos) {
  if (!Array.isArray(todos)) return "";
  const todo = todos.find((item) => item?.status === "in_progress");
  return String(todo?.content || "").replace(/\s+/g, " ").trim().slice(0, 160);
}

function updateTask(state, todos) {
  const task = firstInProgressTodo(todos);
  const changed = task !== state.task;
  state.task = task;
  return changed;
}

function updateWrittenTitle(state) {
  if (state.written === state.title) return false;
  state.written = state.title;
  return true;
}

/** Drop tracked background shells whose recorded PID exited or was reused. */
export function reconcileBackgroundShells(
  state,
  { isGone = isPidGone, startTokenFn = processStartToken } = {},
) {
  if (!(state?.backgroundShells instanceof Map) || state.backgroundShells.size === 0) return false;
  let changed = false;
  for (const [key, meta] of state.backgroundShells.entries()) {
    if (!meta?.pid) continue;
    const gone = isGone(meta.pid);
    const current = !gone && meta.startToken ? startTokenFn(meta.pid) : null;
    const reused = Boolean(meta.startToken && current && current !== meta.startToken);
    if (gone || reused) {
      state.backgroundShells.delete(key);
      changed = true;
    }
  }
  return changed;
}

// Record-only readers must not consume the next tick's presence update.
export function backgroundJobCount(state) {
  return state?.backgroundShells instanceof Map ? state.backgroundShells.size : 0;
}

export function archivedIdle(state) {
  if (!state.archived || state.status !== "idle") return false;
  return !state.wakePending && !state.tool && !backgroundJobCount(state);
}

function updateBackgroundShell(state, type, props, now, startTokenFn = processStartToken) {
  if (!(state.backgroundShells instanceof Map)) state.backgroundShells = new Map();
  const before = state.backgroundShells.size;
  if (type === "session.shell.started") {
    const pid = positivePid(props?.pid);
    const key = safeShellKey(props) || `shell:${++state.backgroundShellSeq}`;
    state.backgroundShells.set(key, {
      pid,
      startToken: pid ? startTokenFn(pid) : null,
      startedAt: now,
    });
    while (state.backgroundShells.size > MAX_TRACKED_SHELLS) {
      state.backgroundShells.delete(state.backgroundShells.keys().next().value);
    }
  } else if (type === "session.shell.ended") {
    const key = safeShellKey(props);
    if (key && state.backgroundShells.has(key)) {
      state.backgroundShells.delete(key);
    } else if (state.backgroundShells.size > 0) {
      state.backgroundShells.delete(state.backgroundShells.keys().next().value);
    }
  }
  return state.backgroundShells.size !== before;
}

/**
 * Apply one tracked event to a root session's state. Returns true when
 * presence should be written now rather than throttled.
 */
export function applyEvent(state, type, props, now) {
  const isSessionInfo = isSessionInfoEvent(type);
  let urgent = isSessionInfo && updateWrittenTitle(state);
  state.archiveRevision++;
  if (isStatusEvent(type)) urgent = setStatus(state, STATUS_FROM_EVENT[type](props)) || urgent;
  if (isShellEvent(type)) urgent = updateBackgroundShell(state, type, props, now) || urgent;
  // A new session is idle until a status event says otherwise.
  if (type === "session.created" && state.status === "unknown") urgent = setStatus(state, "idle") || urgent;
  if (type === "todo.updated") urgent = updateTask(state, props.todos) || urgent;
  if (!isSessionInfo) state.lastActivityMs = now;
  return urgent;
}

/** Record a user turn's agent and model, so a wake can reuse them. */
export function rememberTurn(state, input, now) {
  state.archived = false;
  state.archiveRevision++;
  if (typeof input.agent === "string" && input.agent) state.agent = input.agent;
  if (input.model?.providerID && input.model?.modelID) {
    state.model = { providerID: input.model.providerID, modelID: input.model.modelID };
  }
  // A turn started by a wake inherits the woken message's hop count.
  state.turnHops = state.wakePending ? state.wakeHops + 1 : 0;
  state.wakePending = false;
  state.lastActivityMs = now;
}
