// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

// t18886/GH#37149: OpenCode session bus runtime, one per plugin instance.
// - Presence: one record per root session this process owns. It is written
//   when the session's state changes, throttled for activity, and removed on
//   exit (session-bus-presence.mjs).
// - Delivery uses only channels that persist in the session: the next tool
//   result, the next user turn, or a promptAsync wake for an idle session
//   (session-bus-delivery.mjs). A toast announces each arrival. A 5s poll
//   drives toasts and wakes. Nothing runs while the inboxes are empty, apart
//   from one readdir per owned session.
// - t18905: a headless worker receives at tool results and turns only. It has
//   no poll, no wakes (an idle worker has ended its run) and no tool; its ask
//   guidance names the `aidevops sessions reply` CLI instead.
// Store, limits and framing: session-bus-store.mjs; docs: reference/session-bus.md.

import * as store from "./session-bus-store.mjs";
import { sessionIDFrom } from "./session-turn-state.mjs";
import { ArrivalToasts, warn } from "./session-bus-client.mjs";
import { SessionTree } from "./session-bus-identity.mjs";
import { GitInfoCache, PresencePublisher, workerContext } from "./session-bus-presence.mjs";
import { OverlapNotifier } from "./session-bus-overlap.mjs";
import { assertReplySlot, reserveReplySlot, withoutReserved } from "./session-bus-replies.mjs";
import { resolveSender, senderIdentity } from "./session-bus-sender.mjs";
import {
  applyEvent,
  isSessionInfoEvent,
  isStatusEvent,
  isTrackedEvent,
  newSessionState,
  reconcileBackgroundShells,
  rememberTurn,
  setStatus,
} from "./session-bus-events.mjs";
import {
  appendToolMessages,
  appendTurnMessages,
  deliverToIdle,
  pollInboxes,
  sendIdleNotices,
  settleKeepaliveTurn,
} from "./session-bus-delivery.mjs";

export { processKind, parseRepoSlug, workerContext } from "./session-bus-presence.mjs";
export { isWakeEligible } from "./session-bus-delivery.mjs";
export { remoteEndpoint } from "./session-bus-remote.mjs";
import { remoteEndpoint } from "./session-bus-remote.mjs";
import { disposeSessionBus } from "./session-bus-reload-store.mjs";

const POLL_MS = 5000;
const SWEEP_DELAY_MS = 3000;
const MAX_TRACKED = 64;
const BUS_TOOL = "aidevops_sessions";

class SessionBus {
  constructor({ client, directory = "", root = store.busRoot(), kind = "tui", now = () => Date.now(), timers = globalThis, git, remote = null, env = process.env } = {}) {
    Object.assign(this, { client, directory, root, kind, now, timers });
    // #aidevops:trust-boundary t18898: set only by the plugin from the launch overlay, never from tool arguments.
    this.remote = remote ? remoteEndpoint(remote) : null;
    this.messageable = store.MESSAGEABLE_KINDS.includes(kind);
    // t18905: interactive kinds only; workers are messageable but never woken and get no tool.
    this.wakeable = store.WAKEABLE_KINDS.includes(kind);
    this.frameOptions = kind === "headless" ? { recipient: "headless" } : {};
    this.sessions = new Map();
    // ask ID -> root session whose waiting tool call will claim the reply (t18897)
    this.awaitingReplies = new Map();
    this.waitPollMs = 1000;
    this.tree = new SessionTree({ client, onRootInfo: (info) => this.updateRootInfo(info) });
    this.toasts = new ArrivalToasts(client);
    const gitInfo = new GitInfoCache({ now, git, onChange: (changed) => this.republish(changed) });
    // t18895: one notice per peer and shared key (issue, PR, branch, worktree).
    this.overlap = new OverlapNotifier({ root, client, now, env, fromFor: (sessionID) => this.fromFor(sessionID) });
    this.presence = new PresencePublisher({
      root, kind, messageable: this.messageable, directory, now, timers, gitInfo,
      remote: this.remote && { interface: this.remote.interface, agent: this.remote.agent },
      worker: kind === "headless" ? workerContext(env, now()) : null,
      onWrite: (record) => this.overlap.observe(record),
    });
    this.timer = null;
    this.shellTimer = null;
    this.started = false;
    this.ticking = false;
    this._exitHandler = null;
  }

  start() {
    this.started = true;
    const sweep = this.timers.setTimeout(() => this.sweep(), SWEEP_DELAY_MS);
    sweep?.unref?.();
    if (this.wakeable) {
      this.timer = this.timers.setInterval(() => this.tick(), POLL_MS);
      this.timer?.unref?.();
    } else {
      this.syncShellTimer();
    }
    return this;
  }

  sweep() {
    try {
      store.readPresence(this.root, { sweep: true });
      store.pruneBus(this.root, this.now());
    } catch (error) {
      warn("sweep", error);
    }
  }

  get disposed() {
    return this.presence.disposed;
  }

  dispose(options) {
    disposeSessionBus(this, sendIdleNotices, warn, options);
  }

  // -------------------------------------------------------------------------
  // Session identity and state
  // -------------------------------------------------------------------------

  updateRootInfo(info) {
    const state = this.state(info.id);
    if (typeof info.title === "string") state.title = info.title;
    if (info.directory) state.directory = info.directory;
  }

  isRoot(sessionID, info = null) {
    return this.tree.isRoot(sessionID, info);
  }

  state(sessionID) {
    let state = this.sessions.get(sessionID);
    if (!state) {
      state = newSessionState(sessionID, this.directory, this.now());
      this.sessions.set(sessionID, state);
      // Only inactive owners are evictable. Allow temporary overflow when
      // every older root owns shells; the incoming event may start one too.
      for (const [id, candidate] of this.sessions) {
        if (this.sessions.size <= MAX_TRACKED || id === sessionID) break;
        if (!candidate.backgroundShells.size) this.forget(id);
      }
    }
    return state;
  }

  forget(sessionID) {
    const state = this.sessions.get(sessionID);
    if (state) this.presence.clearTimer(state);
    this.sessions.delete(sessionID);
    this.presence.remove(sessionID);
    this.syncShellTimer();
  }

  // -------------------------------------------------------------------------
  // Presence
  // -------------------------------------------------------------------------

  record(state) {
    return this.presence.record(state);
  }

  writePresence(state) {
    this.syncShellTimer();
    return this.presence.write(state);
  }

  schedulePresence(state, urgent) {
    return this.presence.schedule(state, urgent);
  }

  /** Git facts for a directory changed: rewrite every record that uses it. */
  republish(directory) {
    for (const state of this.sessions.values()) {
      if ((state.directory || this.directory) === directory) this.writePresence(state);
    }
  }

  // -------------------------------------------------------------------------
  // Hooks
  // -------------------------------------------------------------------------

  async handleEvent(input) {
    const type = input?.event?.type;
    if (!type) return;
    const sessionID = sessionIDFrom(input.event);
    if (!store.isSafeId(sessionID)) return;
    if (type === "session.deleted") this.onDeleted(sessionID);
    else if (isTrackedEvent(type)) await this.onTrackedEvent(sessionID, type, input.event.properties || {});
  }

  onDeleted(sessionID) {
    this.tree.markDeleted(sessionID);
    this.forget(sessionID);
  }

  async onTrackedEvent(sessionID, type, props) {
    const info = isSessionInfoEvent(type) && props.info?.id === sessionID ? props.info : null;
    if (!(await this.isRoot(sessionID, info))) return;
    const state = this.state(sessionID);
    this.schedulePresence(state, applyEvent(state, type, props, this.now()));
    this.syncShellTimer();
    if (state.status === "idle" && isStatusEvent(type)) await this.onIdle(sessionID);
  }

  async chatMessage(input, output) {
    const sessionID = input?.sessionID;
    if (!(await this.isRoot(sessionID))) return;
    const state = this.state(sessionID);
    rememberTurn(state, input, this.now());
    this.schedulePresence(state, setStatus(state, "busy"));
    if (this.messageable && Array.isArray(output?.parts)) {
      appendTurnMessages(output, this.claimPending(sessionID), sessionID, this.frameOptions);
    }
  }

  /**
   * A turn began without chat.message: an OpenCode 2 wake inserts a synthetic
   * message, which never passes the prompt hook. Carry the wake's hop count
   * into that turn, as chatMessage does for a V1 promptAsync wake (t18888).
   */
  turnStarted(sessionID) {
    const state = this.sessions.get(sessionID);
    if (state?.wakePending) rememberTurn(state, {}, this.now());
  }

  /** t18905: publish the root's running tool, so readers can tell a long tool from a stall. */
  toolBefore(input) {
    if (!this.tree.isKnownRoot(input?.sessionID)) return;
    const state = this.state(input.sessionID);
    state.tool = { name: String(input.tool || "tool").slice(0, 80), sinceMs: this.now() };
    // t19047: keepalive progress counts work, never the bus tool (a bare reply is not progress).
    if (input.tool !== BUS_TOOL) state.toolCalls = (state.toolCalls || 0) + 1;
    this.schedulePresence(state, false);
  }

  /** Busy delivery for root sessions; returns the number of messages appended. */
  toolAfter(input, output) {
    if (!this.tree.isKnownRoot(input?.sessionID)) return 0;
    const state = this.sessions.get(input.sessionID);
    if (state?.tool) {
      state.tool = null;
      this.schedulePresence(state, false);
    }
    if (!this.messageable || input.tool === BUS_TOOL || typeof output?.output !== "string") return 0;
    return appendToolMessages(output, this.claimPending(input.sessionID), this.frameOptions);
  }

  // -------------------------------------------------------------------------
  // Delivery
  // -------------------------------------------------------------------------

  claimPending(sessionID, limit = store.LIMITS.deliverPerBatch, entries = null) {
    const candidates = this.unreserved(entries || store.pendingMessages(this.root, sessionID)).slice(0, entries ? undefined : limit);
    return candidates.filter((entry) => store.claimMessage(this.root, sessionID, entry));
  }

  // t18897 reply reservations for `ask` with `wait_seconds`: session-bus-replies.mjs.
  unreserved(entries) {
    return withoutReserved(this.awaitingReplies, entries);
  }

  assertWaitSlot(sessionID) {
    assertReplySlot(this.awaitingReplies, sessionID);
  }

  reserveReply(sessionID, askID) {
    return reserveReplySlot(this.awaitingReplies, sessionID, askID);
  }

  async onIdle(sessionID) {
    const state = this.state(sessionID);
    if (state.tool) {
      // An aborted tool never reaches toolAfter; an idle session runs nothing.
      state.tool = null;
      this.writePresence(state);
    }
    sendIdleNotices(this, sessionID, state);
    settleKeepaliveTurn(this, sessionID, state);
    if (this.wakeable) await this.deliverToIdle(sessionID, state);
  }

  deliverToIdle(sessionID, state, pending) {
    return deliverToIdle(this, sessionID, state, pending);
  }

  hasBackgroundShells() {
    for (const state of this.sessions.values()) {
      if (state.backgroundShells?.size) return true;
    }
    return false;
  }

  // Non-wakeable workers run no inbox poll timer (t18905); only arm a
  // lightweight shell-PID reconciliation interval while shells are tracked.
  syncShellTimer() {
    if (this.wakeable || this.disposed || !this.started) return;
    const needed = this.hasBackgroundShells();
    if (needed && !this.shellTimer) {
      this.shellTimer = this.timers.setInterval(() => this.reconcileShells(), POLL_MS);
      this.shellTimer?.unref?.();
    } else if (!needed && this.shellTimer) {
      this.timers.clearInterval(this.shellTimer);
      this.shellTimer = null;
    }
  }

  reconcileShells() {
    if (this.disposed) return;
    for (const state of this.sessions.values()) {
      if (reconcileBackgroundShells(state)) this.writePresence(state);
    }
    this.syncShellTimer();
  }

  async tick() {
    if (this.ticking || this.disposed) return;
    this.ticking = true;
    try {
      this.reconcileShells();
      if (!this.wakeable) return;
      await pollInboxes(this);
      this.overlap.recheck(this);
    } catch (error) {
      warn("poll", error);
    } finally {
      this.ticking = false;
    }
  }

  // -------------------------------------------------------------------------
  // Tool support
  // -------------------------------------------------------------------------

  // Sender identity (session-bus-sender.mjs), never from model-supplied arguments.
  fromFor(sessionID, via = null) {
    return senderIdentity(this, sessionID, via);
  }

  sender(context) {
    return resolveSender(this, context);
  }
}

export function createSessionBus(options = {}) {
  const bus = new SessionBus(options);
  if (options.start !== false) {
    bus.start();
    bus._exitHandler = () => bus.dispose();
    process.once("exit", bus._exitHandler);
  }
  return bus;
}
