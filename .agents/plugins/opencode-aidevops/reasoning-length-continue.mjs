// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

/**
 * Resume a root interactive session whose step ran out of output budget
 * before it produced anything (GH#41002).
 *
 * OpenCode's prompt loop ends on any finish other than "tool-calls". When an
 * adaptive-thinking model spends the whole output budget on reasoning, the
 * step finishes "length" with no text and no tool call, and the session goes
 * idle with no error. reasoning-output-budget.mjs makes this rare; this module
 * recovers the cases that remain by sending one synthetic continuation.
 *
 * Rules:
 * - Root interactive sessions only; headless runs own their own retry policy.
 * - Only when the latest stored message is that assistant message, it has no
 *   visible text and no completed tool, and the live status is idle. A new
 *   user message cancels the pending continuation.
 * - At most one continuation per assistant message and
 *   AIDEVOPS_LENGTH_CONTINUE_MAX_PER_HOUR (default 3) per session per hour.
 * - Content-free: logs and toasts carry only counts and a session hash.
 *
 * Settings: AIDEVOPS_LENGTH_CONTINUE=0 disables it;
 * AIDEVOPS_LENGTH_CONTINUE_MAX_PER_HOUR (default 3, max 20).
 */

import { liveStatus, sessionParentID } from "./provider-overload-client.mjs";
import { requestIdentity, sessionHash } from "./provider-overload-policy.mjs";
import {
  LENGTH_CONTINUE_TEXT, UNRESOLVED_SKIP_REASONS, isLengthStop, latestMessageSkipReason,
  lengthContinueSettings, sessionIDFrom,
} from "./reasoning-length-policy.mjs";

export { LENGTH_CONTINUE_TEXT, isEmptyOutput, lengthContinueEnabled, lengthContinueSettings } from "./reasoning-length-policy.mjs";

const HOUR_MS = 60 * 60_000;
const DEFAULT_DELAY_MS = 2_000;
const RECENT_MESSAGE_LIMIT = 20;
const MAX_SESSIONS = 64;
const MAX_TRACKED_MESSAGES = 32;
const TOAST_DURATION_MS = 15_000;
const TOAST_TITLE = "Output budget exhausted";

function unwrap(response) {
  return response?.data ?? response;
}

function rememberCapped(set, value, limit) {
  set.add(value);
  while (set.size > limit) set.delete(set.values().next().value);
}

class ReasoningLengthContinue {
  constructor(options) {
    Object.assign(this, options);
    this.sessions = new Map();
  }

  stateFor(sessionID) {
    let state = this.sessions.get(sessionID);
    if (!state) {
      state = { parentID: null, handled: new Set(), sent: [], pending: null, ownPromptPending: false, gaveUp: false };
      this.sessions.set(sessionID, state);
      if (this.sessions.size > MAX_SESSIONS) this.forget(this.sessions.keys().next().value);
    }
    return state;
  }

  forget(sessionID) {
    this.cancel(sessionID);
    this.sessions.delete(sessionID);
  }

  cancel(sessionID) {
    const state = this.sessions.get(sessionID);
    if (!state?.pending) return;
    this.clearTimer(state.pending.handle);
    state.pending = null;
  }

  async handle(input) {
    if (this.isHeadless()) return;
    const event = input?.event || input || {};
    const sessionID = sessionIDFrom(event);
    if (!sessionID) return;
    const info = event.properties?.info || {};
    if (event.type === "session.deleted") this.forget(sessionID);
    else if (event.type === "session.created" || event.type === "session.updated") this.updateSession(sessionID, info);
    else if (event.type === "message.updated") this.updateMessage(sessionID, info);
  }

  updateSession(sessionID, info) {
    const state = this.stateFor(sessionID);
    if (Object.hasOwn(info, "parentID") || state.parentID === null) state.parentID = String(info.parentID || "");
  }

  updateMessage(sessionID, info) {
    if (info.role === "user") this.noteUserMessage(sessionID, info);
    else if (isLengthStop(info)) this.schedule(sessionID, info);
  }

  noteUserMessage(sessionID, info) {
    const state = this.sessions.get(sessionID);
    const key = `user:${info.id}`;
    if (!state || state.handled.has(key)) return;
    rememberCapped(state.handled, key, MAX_TRACKED_MESSAGES);
    // Re-published older messages (summary/diff updates) are not new input;
    // fire() also re-checks that the stopped message is still the latest.
    if (Number(info.time?.created) < Number(state.pending?.at)) return;
    if (state.ownPromptPending) state.ownPromptPending = false;
    else this.cancel(sessionID);
  }

  schedule(sessionID, info) {
    if (!lengthContinueSettings(this.env).enabled) return;
    const state = this.stateFor(sessionID);
    const messageID = String(info.id || "");
    if (!messageID || state.handled.has(messageID)) return;
    rememberCapped(state.handled, messageID, MAX_TRACKED_MESSAGES);
    this.cancel(sessionID);
    const handle = this.setTimer(() => {
      this.fire(sessionID, messageID).catch((error) => {
        this.log("WARN", `[length-continue] failed: ${error?.name || "Error"}`);
      });
    }, this.delayMs);
    handle?.unref?.();
    state.pending = { handle, messageID, at: Number(info.time.completed) };
  }

  async isRoot(sessionID, state) {
    state.parentID ??= await sessionParentID(this.client, sessionID);
    return state.parentID === "";
  }

  // Why the pending continuation must not be sent, or "" when it may.
  async skipReason(sessionID, state, messageID) {
    if (!await this.isRoot(sessionID, state)) return "not_root";
    // liveStatus returns "" when the lookup failed; that stop stays unresolved.
    const status = await liveStatus(this.client, this.directory, sessionID);
    if (status !== "idle") return status ? "not_idle" : "status_unknown";
    const messages = unwrap(await this.client.session.messages({
      path: { id: sessionID },
      query: { limit: RECENT_MESSAGE_LIMIT },
    }));
    const reason = latestMessageSkipReason(messages, messageID);
    if (reason) return reason;
    state.request = requestIdentity(messages.findLast((message) => message?.info?.role === "user")?.info);
    return state.request ? "" : "identity_unknown";
  }

  async reportSkip(reason, hash) {
    this.log("INFO", `[length-continue] skipped reason=${reason} session=${hash}`);
    // The diagnostics toast defers to this module, so a stop it cannot
    // resume must still be visible rather than silent.
    if (UNRESOLVED_SKIP_REASONS.has(reason)) {
      await this.toast({
        title: TOAST_TITLE,
        message: "The model spent its whole output budget on reasoning and stopped. Automatic continuation was not possible; send \"continue\" to resume.",
        variant: "warning",
      });
    }
    return false;
  }

  async fire(sessionID, messageID) {
    const state = this.sessions.get(sessionID);
    if (state?.pending?.messageID !== messageID) return false;
    const settings = lengthContinueSettings(this.env);
    if (!settings.enabled || this.isHeadless()) {
      state.pending = null;
      return false;
    }
    // Missing client methods throw inside the lookups and resolve to lookup_failed.
    const reason = await this.skipReason(sessionID, state, messageID).catch(() => "lookup_failed");
    // Keep the entry pending during the lookups: a user message (or a newer
    // stop) that arrived meanwhile cancelled it, and nothing may be sent.
    if (state.pending?.messageID !== messageID) return false;
    state.pending = null;
    return reason ? this.reportSkip(reason, sessionHash(sessionID)) : this.dispatch(sessionID, state, settings);
  }

  async dispatch(sessionID, state, settings) {
    const hash = sessionHash(sessionID);
    const now = this.now();
    state.sent = state.sent.filter((at) => now - at < HOUR_MS);
    if (state.sent.length >= settings.maxPerHour) return this.giveUp(state, hash, settings);
    state.gaveUp = false;
    return this.send(sessionID, state, hash, settings, now);
  }

  async send(sessionID, state, hash, settings, now) {
    const { request } = state;
    const body = {
      parts: [{ type: "text", text: LENGTH_CONTINUE_TEXT, synthetic: true }],
      model: { providerID: request.providerID, modelID: request.modelID },
    };
    if (request.agent) body.agent = request.agent;
    if (request.variant) body.variant = request.variant;
    state.ownPromptPending = true;
    try {
      const response = await this.client.session.promptAsync({ path: { id: sessionID }, body });
      if (response?.error) throw new Error("prompt rejected");
    } catch (error) {
      state.ownPromptPending = false;
      this.log("WARN", `[length-continue] prompt failed session=${hash}: ${error?.name || "Error"}`);
      return this.reportSkip("prompt_failed", hash);
    }
    state.sent.push(now);
    const count = state.sent.length;
    this.log("INFO", `[length-continue] resumed count=${count}/${settings.maxPerHour} session=${hash}`);
    await this.toast({
      title: TOAST_TITLE,
      message: `The model spent its whole output budget on reasoning and stopped silently. Continuing automatically (${count}/${settings.maxPerHour} this hour).`,
      variant: "info",
    });
    return true;
  }

  async giveUp(state, hash, settings) {
    if (state.gaveUp) return false;
    state.gaveUp = true;
    this.log("WARN", `[length-continue] limit reached max_per_hour=${settings.maxPerHour} session=${hash}`);
    await this.toast({
      title: TOAST_TITLE,
      message: `The model stopped again after spending its output budget on reasoning. Automatic continuation is paused after ${settings.maxPerHour} this hour; send "continue" or lower the reasoning effort.`,
      variant: "warning",
    });
    return false;
  }

  async toast(body) {
    if (typeof this.client?.tui?.showToast !== "function") return;
    try {
      await this.client.tui.showToast({ body: { ...body, duration: TOAST_DURATION_MS } });
    } catch (error) {
      this.log("WARN", `[length-continue] toast failed: ${error?.name || "Error"}`);
    }
  }
}

/**
 * Create the interactive output-budget continuation observer (GH#41002).
 * @returns {{ handleEvent: Function, pendingCount: Function }}
 */
export function createReasoningLengthContinue({
  client,
  directory = "",
  isHeadless = () => false,
  env = process.env,
  now = () => Date.now(),
  delayMs = DEFAULT_DELAY_MS,
  setTimer = (callback, milliseconds) => setTimeout(callback, milliseconds),
  clearTimer = (handle) => clearTimeout(handle),
  log = () => {},
} = {}) {
  const runner = new ReasoningLengthContinue({ client, directory, isHeadless, env, now, delayMs, setTimer, clearTimer, log });
  return {
    handleEvent: runner.handle.bind(runner),
    pendingCount: () => [...runner.sessions.values()].filter((state) => state.pending).length,
  };
}
