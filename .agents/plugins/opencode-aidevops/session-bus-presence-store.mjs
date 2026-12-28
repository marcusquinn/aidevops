// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

// t18886/GH#37149: session-bus presence records and process liveness. One
// record per root session, written only by the process that owns it.

import { rmSync, statSync } from "node:fs";
import { basename, join } from "node:path";
import { spawnSync } from "node:child_process";

import {
  BUS_VERSION,
  LIMITS,
  MESSAGEABLE_KINDS,
  isSafeId,
  listDir,
  presenceDir,
  readJson,
  recentDir,
  relaysDir,
  writeJsonAtomic,
} from "./session-bus-files.mjs";

// ---------------------------------------------------------------------------
// Liveness. One `ps` call for every live PID, run under the same locale and
// time zone in every process, so the plugin (writer) and CLI (reader) produce
// identical tokens for the same process generation.
// ---------------------------------------------------------------------------

function pidExists(pid) {
  try {
    process.kill(pid, 0);
    return true;
  } catch (error) {
    return error?.code === "EPERM";
  }
}

let psPresent;
function existsPs() {
  if (psPresent === undefined) {
    try {
      psPresent = statSync("/bin/ps").isFile();
    } catch {
      psPresent = false;
    }
  }
  return psPresent;
}

const isLivePid = (pid) => Number.isSafeInteger(pid) && pid > 0 && pidExists(pid);

export function startTokens(pids, { spawn = spawnSync } = {}) {
  const tokens = new Map();
  const alive = [...new Set(pids)].filter(isLivePid);
  if (alive.length === 0) return tokens;
  const result = spawn(existsPs() ? "/bin/ps" : "ps", ["-o", "pid=,lstart=", "-p", alive.join(",")], {
    encoding: "utf8",
    env: { ...process.env, LC_ALL: "C", TZ: "UTC" },
    timeout: 3000,
  });
  for (const line of String(result?.stdout || "").split("\n")) {
    const match = /^\s*(\d+)\s+(\S.*)$/.exec(line);
    if (match) tokens.set(Number(match[1]), `ps:${match[2].trim().replace(/\s+/g, " ")}`);
  }
  return tokens;
}

export function startToken(pid, options) {
  return startTokens([pid], options).get(pid) || "";
}

// ---------------------------------------------------------------------------
// Presence
// ---------------------------------------------------------------------------

export function parseTitleRefs(title) {
  const text = String(title || "");
  const issue = /\b(?:Issue|GH)\s*#(\d{1,7})\b/i.exec(text);
  const pr = /\bPR\s*#(\d{1,7})\b/i.exec(text);
  return { issue: issue ? Number(issue[1]) : null, pr: pr ? Number(pr[1]) : null };
}

function handleBase(repo, worktree) {
  const name = repo ? repo.split("/").pop() : basename(String(worktree || ""));
  return String(name || "session")
    .toLowerCase()
    .replace(/[^a-z0-9._-]+/g, "-")
    .replace(/^-+|-+$/g, "")
    .slice(0, 40) || "session";
}

export function deriveHandle({ repo, worktree, issue, pr, session_id: sessionID, kind }) {
  const base = handleBase(repo, worktree);
  // t18905/t19630/t19636: workers and Antigravity/agy-serve sessions keep distinct issue/PR handles from OpenCode interactive sessions.
  const role = kind === "headless" ? "-worker" : (kind === "antigravity" || kind === "agy-serve") ? "-agy" : "";
  if (issue) return `${base}-${issue}${role}`;
  if (pr) return `${base}-pr${pr}${role}`;
  return `${base}-${String(sessionID || "").slice(-6).toLowerCase()}`;
}

export function writePresence(root, record) {
  if (!isSafeId(record?.session_id)) return false;
  writeJsonAtomic(join(presenceDir(root), `${record.session_id}.json`), record);
  return true;
}

export function removePresence(root, sessionID) {
  if (!isSafeId(sessionID)) return;
  rmSync(join(presenceDir(root), `${sessionID}.json`), { force: true });
}

const ADDRESSABLE_ID = /^(?:ses_|agy_)/;

/**
 * GH#43797: record a recently seen messageable session so `@xxxxxx` addresses
 * resolve offline when a project unloads or a process exits.
 */
export function writeRecentSession(root, record) {
  const sessionID = record?.session_id;
  if (!root || !isSafeId(sessionID) || !ADDRESSABLE_ID.test(sessionID)) return false;
  if (!isMessageable(record)) return false;
  const epoch = Number.isFinite(record.updated_epoch) ? record.updated_epoch : Math.floor(Date.now() / 1000);
  writeJsonAtomic(join(recentDir(root), `${sessionID}.json`), {
    v: BUS_VERSION,
    session_id: sessionID,
    handle: String(record.handle || ""),
    title: String(record.title || "").slice(0, 200),
    repo: String(record.repo || ""),
    branch: String(record.branch || ""),
    worktree: String(record.worktree || ""),
    directory: String(record.directory || ""),
    kind: String(record.kind || ""),
    messageable: true,
    pid: Number.isSafeInteger(record.pid) ? record.pid : 0,
    start_token: String(record.start_token || ""),
    unloaded: Boolean(record.unloaded),
    last_activity_epoch: Number.isFinite(record.last_activity_epoch) ? record.last_activity_epoch : epoch,
    updated_epoch: epoch,
  });
  return true;
}

export function removeRecentSession(root, sessionID) {
  if (!root || !isSafeId(sessionID)) return;
  rmSync(join(recentDir(root), `${sessionID}.json`), { force: true });
}

export function readRecentSessions(root, { now = Date.now(), maxAgeMs = LIMITS.retentionMs } = {}) {
  if (!root) return [];
  const dir = recentDir(root);
  const cutoffSec = Math.floor((now - maxAgeMs) / 1000);
  const records = [];
  for (const name of listDir(dir).filter((file) => file.endsWith(".json"))) {
    const record = readJson(join(dir, name));
    if (record?.v !== BUS_VERSION || !isSafeId(record.session_id) || !ADDRESSABLE_ID.test(record.session_id)) continue;
    if (Number.isFinite(record.updated_epoch) && record.updated_epoch < cutoffSec) continue;
    records.push(record);
  }
  return records.sort((left, right) => Number(right.updated_epoch || 0) - Number(left.updated_epoch || 0));
}

function presenceRecords(root, sweep) {
  const dir = presenceDir(root);
  const records = [];
  for (const name of listDir(dir).filter((file) => file.endsWith(".json"))) {
    const record = readJson(join(dir, name));
    if (record?.v === BUS_VERSION && isSafeId(record.session_id)) records.push(record);
    else if (sweep) rmSync(join(dir, name), { force: true });
  }
  return records;
}

// Dead means the PID is gone, or `ps` reports a different start token (the
// PID was reused). A live PID with no token (`ps` failed, timed out or lacks
// `lstart`) proves nothing, so it falls back to PID liveness and is kept.
function isLiveRecord(record, tokens) {
  if (!isLivePid(record.pid)) return false;
  const token = tokens.get(record.pid);
  return !token || token === record.start_token;
}

/**
 * Live presence records. A recycled PID never revives a dead session while
 * `ps` can read start times. `sweep` deletes dead records; only the plugin
 * startup and the CLI use it.
 */
export function readPresence(root, { sweep = false, tokens: tokenFn = startTokens } = {}) {
  const records = presenceRecords(root, sweep);
  const tokens = tokenFn(records.map((record) => record.pid));
  const live = [];
  for (const record of records) {
    if (isLiveRecord(record, tokens)) live.push(record);
    else if (sweep) removePresence(root, record.session_id);
  }
  return live;
}

export function isMessageable(record) {
  return Boolean(record) && record.messageable === true && MESSAGEABLE_KINDS.includes(record.kind);
}

/** t18905: a messageable pulse worker; it reads messages at tool results but is never woken. */
export function isWorker(record) {
  return isMessageable(record) && record.kind === "headless";
}

/** t19630: an Antigravity session bridged via lifecycle hooks. */
export function isAntigravity(record) {
  return isMessageable(record) && record.kind === "antigravity";
}

/** t19636: a warm `aidevops agy-serve` CLI session wakeable directly over loopback HTTP and the session bus. */
export function isAgyServe(record) {
  return isMessageable(record) && record.kind === "agy-serve";
}

const RELAY_HEARTBEAT_TTL_SECONDS = 90;

function isRelayHeartbeatLive(record, { now = Date.now(), tokens: tokenFn = startTokens } = {}) {
  if (record?.v !== BUS_VERSION || !Number.isFinite(record.updated_epoch)) return false;
  if (Math.floor(now / 1000) - record.updated_epoch > RELAY_HEARTBEAT_TTL_SECONDS) return false;
  return isLiveRecord(record, tokenFn([record.pid]));
}

/** t19635: true when the Antigravity App sidecar wake relay has a fresh, live heartbeat. */
export function isAntigravityRelayLive(root, options = {}) {
  if (!root) return false;
  return isRelayHeartbeatLive(readJson(join(relaysDir(root), "antigravity-app.json")), options);
}

/** t19635: true when a session has an active `watch-inbox` background watcher. */
export function isInboxWatcherLive(root, sessionID, options = {}) {
  if (!root || !isSafeId(sessionID)) return false;
  return isRelayHeartbeatLive(readJson(join(relaysDir(root), `watcher-${sessionID}.json`)), options);
}

/** t19635: true when an idle Antigravity session can be woken by App sidecar or active watch-inbox. */
export function canWakeAntigravity(root, record, options = {}) {
  if (!isAntigravity(record) || !root) return false;
  if (isInboxWatcherLive(root, record.session_id, options)) return true;
  return record.runtime !== "antigravity-cli" && isAntigravityRelayLive(root, options);
}
