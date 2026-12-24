// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

// GH#35517: per-process OpenCode activity heartbeat for the DB archive idle
// gate. `lsof` proves only that a process holds opencode.db open; this file
// proves whether that process has a busy session and when it last did work.
// opencode-db-archive.sh archives a held DB only when every holder's heartbeat
// reports zero busy sessions for a quiet period, and never archives sessions
// listed here. Metadata only: session IDs, counts and timestamps.

import { mkdirSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { readFile, readdir, unlink } from "node:fs/promises";
import { homedir } from "node:os";
import { join } from "node:path";
import { randomUUID } from "node:crypto";

import { ACTIVE_SESSION_STATES, sessionIDFrom, shellIDFrom } from "./session-turn-state.mjs";
import { processStartToken } from "./process-liveness.mjs";

const MAX_TRACKED_SESSIONS = 64;
const MAX_TRACKED_SHELLS_PER_SESSION = 32;
const DEFAULT_THROTTLE_MS = 30_000;
const DEFAULT_REFRESH_MS = 300_000;
const SAFE_SESSION_ID = /^[A-Za-z0-9_-]{1,128}$/;

// Events that represent model, tool or user work rather than metadata.
const ACTIVITY_EVENTS = new Set([
  "message.updated",
  "message.part.updated",
  "message.part.delta",
  "permission.asked",
  "permission.updated",
  "permission.replied",
  "session.error",
]);

// GH#35898: OpenCode 2.x work events (verified against @opencode/schema 2.2.0).
const V2_ACTIVITY_PREFIXES = [
  "session.step.",
  "session.tool.",
  "session.text.",
  "session.reasoning.",
  "session.shell.",
  "session.compaction.",
  "session.retry.",
];

// GH#35898: V1 events carry `properties`; OpenCode 2.x events carry `data`.
function eventPayload(event) {
  return event.properties || event.data || {};
}

function eventSessionID(event) {
  return sessionIDFrom(event) || String(event.data?.sessionID || "");
}

function isActivityEvent(type) {
  return ACTIVITY_EVENTS.has(type) || V2_ACTIVITY_PREFIXES.some((prefix) => type.startsWith(prefix));
}

const markIdle = (hb, sessionID) => hb.markIdle(sessionID);
const endShell = (hb, sessionID, event) => hb.endShell(sessionID, event);

// Session lifecycle events: handler returns true when busy state changed,
// which forces an immediate (unthrottled) write. The V2 execution events back
// up `session.status`, which OpenCode 2.x publishes as an ephemeral event.
const LIFECYCLE_HANDLERS = {
  "session.status": (hb, sessionID, event) => hb.updateStatus(sessionID, eventPayload(event).status?.type),
  "session.idle": markIdle,
  "session.deleted": (hb, sessionID) => hb.forget(sessionID),
  "session.execution.started": (hb, sessionID) => hb.updateStatus(sessionID, "busy"),
  "session.execution.succeeded": markIdle,
  "session.execution.failed": markIdle,
  "session.execution.interrupted": markIdle,
  "session.shell.started": (hb, sessionID, event) => hb.startShell(sessionID, event),
  "session.shell.ended": endShell,
  "session.shell.failed": endShell,
  "session.shell.cancelled": endShell,
  "session.shell.exited": endShell,
};

function positivePid(value) {
  const num = Number(value);
  return Number.isSafeInteger(num) && num > 1 ? num : 0;
}

export function defaultActivityDir(env = process.env, home = homedir()) {
  return env.OPENCODE_DB_ACTIVITY_DIR
    || join(home, ".aidevops", ".agent-workspace", "state", "opencode-activity");
}

/**
 * Heartbeat writer for one plugin instance. Several plugin instances may share
 * a PID, so each writes `<pid>-<instance>.json`; the archive gate requires
 * every file for a holder PID to report idle.
 */
class DbActivityHeartbeat {
  constructor(options = {}) {
    this.dir = options.dir || defaultActivityDir(options.env);
    this.pid = options.pid ?? process.pid;
    this.startTokenFn = options.startTokenFn || processStartToken;
    this.isProcessGoneFn = options.isProcessGoneFn || isProcessGone;
    this.startToken = this.startTokenFn(this.pid);
    this.instance = options.instance || randomUUID().slice(0, 8);
    this.now = options.now || (() => Date.now());
    this.throttleMs = options.throttleMs ?? DEFAULT_THROTTLE_MS;
    this.refreshMs = options.refreshMs ?? 0;
    this.file = join(this.dir, `${this.pid}-${this.instance}.json`);
    this.busy = new Set();
    this.shells = new Map();
    this.shellSeq = 0;
    this.sessions = new Set();
    this.lastActivityAt = this.now();
    this.lastWriteAt = 0;
    this.timer = null;
    this.refreshTimer = null;
    this.disabled = false;
  }

  rememberSession(sessionID) {
    if (!SAFE_SESSION_ID.test(sessionID)) return;
    this.sessions.delete(sessionID);
    this.sessions.add(sessionID);
    while (this.sessions.size > MAX_TRACKED_SESSIONS) {
      // Evict the oldest idle session first so busy and background-job IDs stay listed.
      const victim =
        [...this.sessions].find((id) => !this.busy.has(id) && !this.shells.has(id)) ??
        this.sessions.values().next().value;
      this.sessions.delete(victim);
    }
  }

  reconcileShells() {
    let changed = false;
    for (const [sessionID, entries] of this.shells.entries()) {
      for (const [shellKey, meta] of entries.entries()) {
        if (!meta.pid) continue;
        const gone = this.isProcessGoneFn(meta.pid);
        const currentToken = !gone && meta.startToken ? this.startTokenFn(meta.pid) : null;
        const reused = Boolean(meta.startToken && currentToken && currentToken !== meta.startToken);
        if (gone || reused) {
          entries.delete(shellKey);
          changed = true;
        }
      }
      if (entries.size === 0) this.shells.delete(sessionID);
    }
    return changed;
  }

  backgroundJobCount() {
    let total = 0;
    for (const entries of this.shells.values()) total += entries.size;
    return total;
  }

  snapshot() {
    this.reconcileShells();
    const backgroundJobs = this.backgroundJobCount();
    const backgroundJobSessions = [...this.shells.keys()].filter((id) => SAFE_SESSION_ID.test(id));
    const activeSessionIDs = [...new Set([...this.busy, ...this.shells.keys()])];
    return {
      pid: this.pid,
      process_start_token: this.startToken,
      instance: this.instance,
      busy_sessions: this.busy.size,
      background_jobs: backgroundJobs,
      background_job_sessions: backgroundJobSessions,
      last_activity_epoch: Math.floor(this.lastActivityAt / 1000),
      updated_epoch: Math.floor(this.now() / 1000),
      sessions: [...this.sessions],
      // False when a busy or background-job session is missing from `sessions` (cap eviction).
      sessions_complete: activeSessionIDs.every((id) => this.sessions.has(id)),
    };
  }

  clearTimer() {
    if (this.timer) clearTimeout(this.timer);
    this.timer = null;
  }

  startRefresh() {
    if (this.refreshTimer || !Number.isFinite(this.refreshMs) || this.refreshMs <= 0) return;
    this.refreshTimer = setInterval(() => {
      if (!this.disabled) this.write();
    }, this.refreshMs);
    this.refreshTimer.unref?.();
  }

  clearRefresh() {
    if (this.refreshTimer) clearInterval(this.refreshTimer);
    this.refreshTimer = null;
  }

  write() {
    if (this.disabled) return false;
    this.clearTimer();
    try {
      mkdirSync(this.dir, { recursive: true, mode: 0o700 });
      const temporary = `${this.file}.${process.pid}.tmp`;
      writeFileSync(temporary, `${JSON.stringify(this.snapshot())}\n`, { mode: 0o600 });
      renameSync(temporary, this.file);
      this.lastWriteAt = this.now();
      return true;
    } catch {
      // Unwritable state means no heartbeat; the archive gate then defers.
      this.disabled = true;
      return false;
    }
  }

  writeThrottled() {
    const wait = this.throttleMs - (this.now() - this.lastWriteAt);
    if (wait <= 0) return this.write();
    if (!this.timer) {
      this.timer = setTimeout(() => this.write(), wait);
      this.timer.unref?.();
    }
    return false;
  }

  updateStatus(sessionID, rawStatus) {
    const status = String(rawStatus || "").toLowerCase();
    const wasBusy = this.busy.has(sessionID);
    if (ACTIVE_SESSION_STATES.has(status)) this.busy.add(sessionID);
    else if (status === "idle") this.busy.delete(sessionID);
    this.lastActivityAt = this.now();
    return wasBusy !== this.busy.has(sessionID);
  }

  markIdle(sessionID) {
    this.lastActivityAt = this.now();
    return this.busy.delete(sessionID);
  }

  startShell(sessionID, event) {
    const owner = sessionID || "__anonymous__";
    const payload = eventPayload(event);
    const pid = positivePid(payload.pid);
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
    this.lastActivityAt = this.now();
    return !hadKey;
  }

  endShell(sessionID, event) {
    const owner = sessionID || "__anonymous__";
    const entries = this.shells.get(owner);
    this.lastActivityAt = this.now();
    if (!entries || entries.size === 0) return false;
    const key = shellIDFrom(event);
    let removed = false;
    if (key && entries.has(key)) {
      removed = entries.delete(key);
    } else if (entries.size > 0) {
      removed = entries.delete(entries.keys().next().value);
    }
    if (entries.size === 0) this.shells.delete(owner);
    return removed;
  }

  forget(sessionID) {
    this.busy.delete(sessionID);
    this.shells.delete(sessionID);
    this.sessions.delete(sessionID);
    return true;
  }

  handleEvent(input) {
    const event = input?.event;
    if (!event?.type) return;
    // Any session this process has seen (even via metadata) stays protected.
    const sessionID = eventSessionID(event);
    if (sessionID) this.rememberSession(sessionID);
    const lifecycle = LIFECYCLE_HANDLERS[event.type];
    if (!lifecycle && !isActivityEvent(event.type)) return;
    if (!lifecycle) {
      this.lastActivityAt = this.now();
      this.writeThrottled();
      return;
    }
    if (lifecycle(this, sessionID, event)) this.write();
    else this.writeThrottled();
  }

  remove() {
    this.clearTimer();
    this.clearRefresh();
    this.disabled = true;
    try {
      rmSync(this.file, { force: true });
    } catch {
      // Best effort: a stale file for a dead PID is ignored by the gate.
    }
  }
}

export function createDbActivityHeartbeat(options = {}) {
  return new DbActivityHeartbeat(options);
}

// Unknown liveness or identity is not proof of staleness. Legacy files for a
// live PID are retained because they have no identity to compare.
function isProcessGone(pid) {
  try {
    process.kill(pid, 0);
    return false;
  } catch (error) {
    return error.code === "ESRCH";
  }
}

async function hasReusedPid(file, pid) {
  const data = JSON.parse(await readFile(file, "utf8"));
  const recorded = data.process_start_token;
  if (!recorded || typeof recorded !== "string") return false;
  const current = processStartToken(pid);
  return Boolean(current) && current !== recorded;
}

function heartbeatPid(entry) {
  const match = /^(\d+)-[A-Za-z0-9_-]+\.json$/.exec(entry.name);
  if (!entry.isFile() || !match) return 0;
  const pid = Number(match[1]);
  return Number.isSafeInteger(pid) && pid > 0 ? pid : 0;
}

async function pruneStaleHeartbeat(file, pid) {
  try {
    if (isProcessGone(pid) || (await hasReusedPid(file, pid))) await unlink(file);
  } catch {
    // Files may disappear, be unreadable, or contain incomplete legacy data.
  }
}

async function pruneStaleHeartbeats(dir, ownFile) {
  let entries;
  try {
    entries = await readdir(dir, { withFileTypes: true });
  } catch {
    return;
  }
  for (const entry of entries) {
    const pid = heartbeatPid(entry);
    const file = join(dir, entry.name);
    if (pid && file !== ownFile) await pruneStaleHeartbeat(file, pid);
  }
}

/** Install the process-wide heartbeat once and remove it on normal exit. */
export function installDbActivityHeartbeat(options = {}) {
  const heartbeat = createDbActivityHeartbeat({
    refreshMs: DEFAULT_REFRESH_MS,
    ...options,
  });
  heartbeat.write();
  heartbeat.startRefresh();
  void pruneStaleHeartbeats(heartbeat.dir, heartbeat.file);
  process.once("exit", () => heartbeat.remove());
  return heartbeat;
}
