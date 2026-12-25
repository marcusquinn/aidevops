// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

// Background shell tracker for DbActivityHeartbeat (GH#43690). Tracks active
// shell IDs per session and reconciles dead or reused PIDs without holding
// commands or stdout.

import { shellIDFrom } from "./session-turn-state.mjs";

const MAX_TRACKED_SHELLS_PER_SESSION = 32;

function positivePid(value) {
  const num = Number(value);
  return Number.isSafeInteger(num) && num > 1 ? num : 0;
}

function eventPayload(event) {
  return event.properties || event.data || {};
}

export class HeartbeatShellTracker {
  constructor({ now, startTokenFn, isProcessGoneFn }) {
    this.now = now;
    this.startTokenFn = startTokenFn;
    this.isProcessGoneFn = isProcessGoneFn;
    this.shells = new Map();
    this.shellSeq = 0;
  }

  has(sessionID) {
    return this.shells.has(sessionID);
  }

  sessionKeys() {
    return [...this.shells.keys()];
  }

  deleteSession(sessionID) {
    return this.shells.delete(sessionID);
  }

  count() {
    let total = 0;
    for (const entries of this.shells.values()) total += entries.size;
    return total;
  }

  start(sessionID, event) {
    const owner = sessionID || "__anonymous__";
    const pid = positivePid(eventPayload(event).pid);
    const key = shellIDFrom(event) || `shell:${++this.shellSeq}`;
    let entries = this.shells.get(owner);
    if (!entries) {
      entries = new Map();
      this.shells.set(owner, entries);
    }
    const hadKey = entries.has(key);
    entries.set(key, {
      pid,
      startToken: pid ? this.startTokenFn(pid) : null,
      startedAt: this.now(),
    });
    while (entries.size > MAX_TRACKED_SHELLS_PER_SESSION) {
      entries.delete(entries.keys().next().value);
    }
    return !hadKey;
  }

  end(sessionID, event) {
    const owner = sessionID || "__anonymous__";
    const entries = this.shells.get(owner);
    if (!entries || entries.size === 0) return false;
    const key = shellIDFrom(event);
    const target = key && entries.has(key) ? key : entries.keys().next().value;
    const removed = entries.delete(target);
    if (entries.size === 0) this.shells.delete(owner);
    return removed;
  }

  reconcile() {
    let changed = false;
    for (const [sessionID, entries] of this.shells.entries()) {
      for (const [shellKey, meta] of entries.entries()) {
        if (!this.isEntryAlive(meta)) {
          entries.delete(shellKey);
          changed = true;
        }
      }
      if (entries.size === 0) this.shells.delete(sessionID);
    }
    return changed;
  }

  isEntryAlive(meta) {
    if (!meta.pid) return true;
    if (this.isProcessGoneFn(meta.pid)) return false;
    if (!meta.startToken) return true;
    const currentToken = this.startTokenFn(meta.pid);
    return !currentToken || currentToken === meta.startToken;
  }
}
