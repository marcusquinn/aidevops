#!/usr/bin/env node
// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
//
// chat-agent-bridge.mjs — @mention-driven OpenCode sessions per chat channel.
//
// One profile = one chat account (e.g. Nextcloud user "Team AI") + one OpenCode server.
// Every channel the account belongs to maps to one long-running OpenCode session. When the
// account is @mentioned (or messaged directly), the bridge delivers every channel message
// since the session's previous turn — each message exactly once — then posts the session's
// final answer back to the channel. A watchdog resumes stalled or failed turns so every
// request ends with an answer or a failure notice. Managed rooms (e.g. one per project) are
// created/renamed/archived from a provisioner command's JSON.
//
// Usage: node chat-agent-bridge.mjs --config <profile.json>
// Secrets arrive via environment variables named in the config (never in the config file).
// Run through chat-agent-helper.sh; see services/communications/chat-agent.md.

import { readFileSync, writeFileSync, renameSync, mkdirSync, existsSync, appendFileSync } from "node:fs";
import { execFile } from "node:child_process";
import { dirname, join } from "node:path";
import { NextcloudClient, PushListener, renderMessage, mentionsUser } from "./chat-agent-talk.mjs";
import { OpenCodeClient, parseModel, messageText, progressFingerprint, toolRunning } from "./chat-agent-opencode.mjs";

const TALK_MAX = 30000;
const EYES = "👀";
const DONE = "✅";
const FAIL = "❌";

// ---------------------------------------------------------------- config + state
function arg(name) {
  const i = process.argv.indexOf(name);
  return i > 0 ? process.argv[i + 1] : undefined;
}

const configPath = arg("--config");
if (!configPath) {
  console.error("usage: chat-agent-bridge.mjs --config <profile.json>");
  process.exit(2);
}
const cfg = JSON.parse(readFileSync(configPath, "utf8"));
const defaults = {
  pollSeconds: 60, pollSecondsNoPush: 20, watchdogSeconds: 15, maxConcurrent: 6,
  stallMinutes: 12, toolStallMinutes: 60, retryStallMinutes: 45, maxResumes: 3,
  progressNoticeMinutes: 20, bootstrapMaxChars: 120000, chunkMaxChars: 200000,
  serverDownRestartSeconds: 120, sessionTitlePrefix: "Talk: ", directMessages: true,
};
for (const [k, v] of Object.entries(defaults)) if (cfg[k] === undefined) cfg[k] = v;

const stateDir = cfg.stateDir;
if (!stateDir) throw new Error("config.stateDir is required");
mkdirSync(join(stateDir, "transcripts"), { recursive: true });
const statePath = join(stateDir, "state.json");

function log(msg) {
  console.log(`${new Date().toISOString()} [${cfg.profile}] ${msg}`);
}

function loadState() {
  try {
    return JSON.parse(readFileSync(statePath, "utf8"));
  } catch {
    return {};
  }
}
const state = Object.assign({ rooms: {}, managed: {}, turns: {}, queue: {}, roles: {}, turnSeq: 0 }, loadState());

let saveTimer = null;
function save() {
  if (saveTimer) return;
  saveTimer = setTimeout(() => {
    saveTimer = null;
    saveNow();
  }, 200);
}
function saveNow() {
  const tmp = statePath + ".tmp";
  writeFileSync(tmp, JSON.stringify(state, null, 1), { mode: 0o600 });
  renameSync(tmp, statePath);
}

function env(name) {
  const v = name ? process.env[name] : "";
  if (!v) throw new Error(`environment variable ${name} is not set (inject with aidevops secret)`);
  return v;
}

const nc = new NextcloudClient({
  baseUrl: cfg.nextcloud.url,
  user: env(cfg.nextcloud.userEnv),
  password: env(cfg.nextcloud.passwordEnv),
});
const uid = nc.user;

function readServerPassword() {
  const f = cfg.opencode.passwordFile;
  return f && existsSync(f) ? readFileSync(f, "utf8").trim() : "";
}
let oc = new OpenCodeClient({ url: cfg.opencode.url, password: readServerPassword(), directory: cfg.opencode.workdir || "" });
const model = parseModel(cfg.opencode.model);
const agent = cfg.opencode.agent || undefined;
const basePrompt = cfg.systemPromptFile && existsSync(cfg.systemPromptFile) ? readFileSync(cfg.systemPromptFile, "utf8") : "";
const permissionRuleset = cfg.opencode.permission || [
  { permission: "*", pattern: "*", action: "allow" },
  { permission: "question", pattern: "*", action: "deny" },
];

// ---------------------------------------------------------------- helpers
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const short = (token) => String(token).slice(0, 6);
const roomState = (token) => (state.rooms[token] ||= { seenId: 0, deliveredId: 0, sessionId: null, name: "" });

function fmtTime(ts) {
  return new Date(ts * 1000).toISOString().replace("T", " ").slice(0, 16);
}

function localPathFor(ncPath) {
  // ncPath is relative to the bot user's files root, e.g. "Client Projects/2. Open/X/a.pdf"
  const p = String(ncPath || "").replace(/^\/+/, "");
  for (const m of cfg.pathMap || []) {
    const remote = m.remote.replace(/^\/+|\/+$/g, "");
    if (p === remote || p.startsWith(remote + "/")) return m.local + p.slice(remote.length);
  }
  return "";
}

function fileLabel(p) {
  const local = localPathFor(p.path);
  const parts = [`📎 ${p.name}`];
  if (local) parts.push(`local: ${local}`);
  if (p.link) parts.push(p.link);
  return parts.length > 1 ? `${parts[0]} (${parts.slice(1).join("; ")})` : parts[0];
}

function isOwn(msg) {
  return msg.actorType === "users" && msg.actorId === uid;
}

// Replies and notices the bridge posts carry this referenceId prefix: the session already
// has them. Other posts made as the agent account (handoffs via `chat-agent-helper.sh post`)
// are channel context and are delivered like anyone else's messages.
const BRIDGE_REF = "chat-agent-bridge-";

function isBridgePost(msg) {
  return isOwn(msg) && String(msg.referenceId || "").startsWith(BRIDGE_REF);
}

function bridgeRef() {
  return BRIDGE_REF + Date.now().toString(36) + Math.random().toString(36).slice(2, 10);
}

function isContent(msg) {
  if (msg.systemMessage) return false;
  if (msg.messageType && !["comment", "voice-message", "record-audio", "record-video"].includes(msg.messageType)) return false;
  return true;
}

function transcriptLine(msg) {
  const who = msg.actorType === "users" ? `${msg.actorDisplayName || msg.actorId} (@${msg.actorId})`
    : msg.actorType === "bots" ? `${msg.actorDisplayName || "bot"} [bot]`
      : `${msg.actorDisplayName || msg.actorId} [${msg.actorType}]`;
  const reply = msg.parent?.id ? ` ↩#${msg.parent.id}` : "";
  return `[#${msg.id} ${fmtTime(msg.timestamp)}${reply}] ${who}: ${renderMessage(msg, { fileLabel })}`;
}

function stripLeadingMention(text) {
  return text.replace(/^\s*(@\S+\s*)+/, "").trim();
}

function splitForTalk(text) {
  if (text.length <= TALK_MAX) return [text];
  const out = [];
  let rest = text;
  while (rest.length > TALK_MAX) {
    let cut = rest.lastIndexOf("\n\n", TALK_MAX);
    if (cut < TALK_MAX / 2) cut = rest.lastIndexOf("\n", TALK_MAX);
    if (cut < TALK_MAX / 2) cut = TALK_MAX;
    out.push(rest.slice(0, cut));
    rest = rest.slice(cut).trimStart();
  }
  if (rest) out.push(rest);
  return out;
}

async function post(token, text, opts) {
  let first = null;
  for (const part of splitForTalk(text)) {
    const r = await nc.send(token, part, { ...opts, referenceId: bridgeRef() });
    first ||= r;
    opts = { ...opts, replyTo: undefined };
  }
  return first;
}

// ---------------------------------------------------------------- roles
const groupCache = new Map(); // group -> {at, members:Set|null}

async function userGroups(user) {
  const groups = new Set(state.roles?.[user] || []);
  for (const [u, gs] of Object.entries(cfg.users || {})) if (u === user) gs.forEach((g) => groups.add(g));
  for (const g of cfg.allowGroups || []) {
    let entry = groupCache.get(g);
    if (!entry || Date.now() - entry.at > 10 * 60000) {
      let members = null;
      try {
        members = new Set(await nc.groupMembers(g));
      } catch {
        members = null; // not permitted for non-admin accounts: rely on provisioner roles
      }
      entry = { at: Date.now(), members };
      groupCache.set(g, entry);
    }
    if (entry.members?.has(user)) groups.add(g);
  }
  return [...groups];
}

async function authorised(msg) {
  if (msg.actorType !== "users") return { ok: false, groups: [] };
  const groups = await userGroups(msg.actorId);
  if (!cfg.allowGroups?.length) return { ok: true, groups };
  return { ok: groups.some((g) => cfg.allowGroups.includes(g)), groups };
}

// ---------------------------------------------------------------- polling
let polling = false;
let pollAgain = false;
let lastPoll = 0;

async function poll() {
  if (polling) {
    pollAgain = true;
    return;
  }
  polling = true;
  try {
    do {
      pollAgain = false;
      lastPoll = Date.now();
      const rooms = await nc.rooms();
      for (const room of rooms) await scanRoom(room).catch((e) => log(`scan ${short(room.token)} failed: ${e.message}`));
      await nc.deleteAllNotifications();
      save();
      schedule();
    } while (pollAgain);
  } catch (err) {
    log(`poll failed: ${err.message}`);
  } finally {
    polling = false;
  }
}

async function scanRoom(room) {
  const rs = roomState(room.token);
  if (rs.name !== room.displayName) {
    if (rs.name && rs.sessionId) oc.renameSession(rs.sessionId, cfg.sessionTitlePrefix + room.displayName);
    rs.name = room.displayName;
  }
  rs.type = room.type;
  rs.readOnly = room.readOnly;
  const lastId = room.lastMessage?.id || 0;
  if (!rs.seenId) {
    // First sight: only mentions that are still unread count; never replay old history as requests.
    rs.seenId = room.unreadMention && room.lastReadMessage ? room.lastReadMessage : lastId;
    if (rs.seenId === lastId) return;
  }
  if (lastId <= rs.seenId) return;
  const direct = room.type === 1 && cfg.directMessages;
  let after = rs.seenId;
  for (let page = 0; page < 20; page++) {
    const msgs = await nc.messagesAfter(room.token, after);
    if (!msgs.length) break;
    for (const msg of msgs) {
      after = Math.max(after, msg.id);
      if (isOwn(msg) || !isContent(msg)) continue;
      if (direct || mentionsUser(msg, uid)) await onMention(room, msg);
    }
    if (msgs.length < 200) break;
  }
  rs.seenId = after;
  nc.setReadMarker(room.token, after);
}

async function onMention(room, msg) {
  const auth = await authorised(msg);
  const token = room.token;
  if (!auth.ok) {
    log(`mention ${short(token)}#${msg.id} from unauthorised actor ignored`);
    await post(token, `Sorry @${msg.actorId}, I can only take requests from: ${(cfg.allowGroups || []).join(", ")}.`, { replyTo: msg.id });
    return;
  }
  const text = stripLeadingMention(renderMessage(msg));
  const cmd = text.match(/^!(\w+)/)?.[1]?.toLowerCase();
  if (cmd && (await command(room, msg, cmd))) return;
  nc.react(token, msg.id, EYES);
  const q = (state.queue[token] ||= []);
  if (!q.some((m) => m.id === msg.id)) q.push({ id: msg.id, actorId: msg.actorId, name: msg.actorDisplayName, groups: auth.groups, at: Date.now() });
  log(`mention queued ${short(token)}#${msg.id}`);
}

async function command(room, msg, cmd) {
  const token = room.token;
  const rs = roomState(token);
  const turn = state.turns[token];
  if (cmd === "status") {
    const lines = [
      `Session: ${rs.sessionId || "none yet"}; delivered through #${rs.deliveredId || 0}.`,
      turn ? `Working on #${turn.mentions.map((m) => m.id).join(", #")} for ${Math.round((Date.now() - turn.startedAt) / 60000)} min (resumes: ${turn.resumes}).` : "Idle.",
      `Queued here: ${(state.queue[token] || []).length}. Active channels: ${Object.keys(state.turns).length}/${cfg.maxConcurrent}.`,
    ];
    await post(token, lines.join("\n"), { replyTo: msg.id });
    return true;
  }
  if (cmd === "stop") {
    if (turn) {
      await oc.abort(turn.sessionId);
      for (const m of turn.mentions) nc.unreact(token, m.id, EYES);
      delete state.turns[token];
    }
    state.queue[token] = [];
    await post(token, turn ? "Stopped." : "Nothing running.", { replyTo: msg.id });
    save();
    return true;
  }
  if (cmd === "reset") {
    if (turn) {
      await post(token, "A request is still running; use !stop first.", { replyTo: msg.id });
      return true;
    }
    rs.sessionId = null;
    rs.deliveredId = 0;
    await post(token, "Session reset: my next turn starts a new session with the full channel history.", { replyTo: msg.id });
    save();
    return true;
  }
  if (cmd === "help") {
    await post(token, "Mention me with a request. Commands: !status, !stop (abort the current request), !reset (start a fresh session), !help.", { replyTo: msg.id });
    return true;
  }
  return false;
}

// ---------------------------------------------------------------- turns
function schedule() {
  const active = Object.keys(state.turns).length;
  let free = cfg.maxConcurrent - active;
  if (free <= 0) return;
  const retry = (state.retry ||= {});
  const now = Date.now();
  const ready = Object.entries(state.queue)
    .filter(([token, q]) => q.length && !state.turns[token] && !(retry[token]?.at > now))
    .sort((a, b) => a[1][0].at - b[1][0].at);
  for (const [token] of ready) {
    if (free-- <= 0) break;
    startTurn(token).then(() => {
      if (retry[token]) {
        delete retry[token];
        save();
      }
    }).catch((err) => startFailed(token, err));
  }
}

// A turn that failed before its prompt was accepted (e.g. the OpenCode server was
// restarting) must not lose its mentions: put them back and retry with backoff.
function startFailed(token, err) {
  const turn = state.turns[token];
  delete state.turns[token];
  const r = (state.retry[token] ||= { n: 0, at: 0 });
  r.n++;
  r.at = Date.now() + Math.min(30_000 * 2 ** (r.n - 1), 600_000);
  log(`turn start ${short(token)} failed (attempt ${r.n}): ${err.message}`);
  if (turn && !turn.promptedAt) {
    state.queue[token] = [...turn.mentions, ...(state.queue[token] || [])];
    if (r.n === 3) {
      const last = turn.mentions[turn.mentions.length - 1];
      post(token, "I can't reach my AI session right now; I'll keep retrying and answer as soon as it's back.", { replyTo: last?.id })
        .catch((e) => log(`notice post failed: ${e.message}`));
    }
  }
  save();
}

async function ensureSession(token) {
  const rs = roomState(token);
  if (rs.sessionId) {
    const s = await oc.getSession(rs.sessionId);
    if (s) return rs.sessionId;
    log(`session for ${short(token)} vanished; bootstrapping a new one`);
    rs.deliveredId = 0;
  }
  const s = await oc.createSession({ title: cfg.sessionTitlePrefix + (rs.name || token), permission: permissionRuleset, agent, model });
  rs.sessionId = s.id;
  rs.deliveredId = 0;
  save();
  return s.id;
}

async function collect(token, afterId, uptoId) {
  const out = [];
  let after = afterId;
  for (let page = 0; page < 100; page++) {
    const msgs = await nc.messagesAfter(token, after);
    if (!msgs.length) break;
    for (const m of msgs) {
      after = Math.max(after, m.id);
      if (m.id > uptoId) continue;
      out.push(m);
    }
    if (msgs.length < 200 || after >= uptoId) break;
  }
  return out;
}

async function roomContext(token) {
  const rs = roomState(token);
  const lines = [];
  try {
    const room = await nc.room(token);
    if (room?.description) lines.push(`Channel description: ${room.description}`);
    const all = await nc.participants(token);
    const people = all
      .filter((p) => p.actorType === "users" && p.actorId !== uid)
      .map((p) => `@${p.actorId} (${p.displayName})`);
    const groups = all.filter((p) => p.actorType === "groups").map((p) => `@"group/${p.actorId}"`);
    if (people.length) lines.push(`Participants: ${people.join(", ")}`);
    if (groups.length) lines.push(`Groups: ${groups.join(", ")}`);
  } catch (err) {
    log(`room context ${short(token)} unavailable: ${err.message}`);
  }
  const meta = rs.managedKey ? state.managedMeta?.[rs.managedKey] : null;
  if (meta?.context) lines.push(meta.context);
  return lines.join("\n");
}

function buildSystem(token, ctx) {
  const rs = roomState(token);
  return [
    basePrompt.trim(),
    "## Chat channel",
    `You are ${cfg.displayName || uid} (Nextcloud user @${uid}), an AI team member answering in the Nextcloud Talk channel "${rs.name}" (${cfg.nextcloud.url}/call/${token}).`,
    ctx,
    "Each turn delivers, once, every channel message since your previous turn, then names the mention(s) to answer.",
    "Your final message text is posted to the channel verbatim (Markdown renders). Keep it concise and actionable.",
    "Mention people with @userid and groups with @\"group/Name\" only when they need to act.",
    "Do not ask interactive questions (the question tool is disabled): state what you need from whom in your reply.",
  ].filter(Boolean).join("\n\n");
}

async function startTurn(token) {
  const mentions = state.queue[token] || [];
  if (!mentions.length) return;
  const rs = roomState(token);
  const turnId = `${Date.now().toString(36)}${(++state.turnSeq).toString(36)}`;
  const turn = state.turns[token] = {
    id: turnId, token, mentions: mentions.slice(), sessionId: null, startedAt: Date.now(),
    promptedAt: 0, resumes: 0, fp: "", progressAt: Date.now(), noticed: false,
  };
  state.queue[token] = [];
  save();

  const sessionId = await ensureSession(token);
  turn.sessionId = sessionId;
  const uptoId = Math.max(rs.seenId, ...turn.mentions.map((m) => m.id));
  const bootstrap = !rs.deliveredId;
  const msgs = (await collect(token, rs.deliveredId || 0, uptoId)).filter((m) => isContent(m) && !isBridgePost(m));
  let lines = msgs.map(transcriptLine);
  let preface = bootstrap
    ? "This is your first turn in this channel. Full channel history so far (oldest first):"
    : "New channel messages since your previous turn (oldest first):";
  const budget = bootstrap ? cfg.bootstrapMaxChars : cfg.chunkMaxChars;
  let total = lines.reduce((n, l) => n + l.length + 1, 0);
  if (total > budget) {
    const file = join(stateDir, "transcripts", `${token}-${turnId}.md`);
    writeFileSync(file, lines.join("\n") + "\n", { mode: 0o600 });
    const kept = [];
    let size = 0;
    for (let i = lines.length - 1; i >= 0 && size + lines[i].length < budget; i--) {
      kept.unshift(lines[i]);
      size += lines[i].length + 1;
    }
    preface += `\n(${lines.length - kept.length} earlier messages omitted here; full transcript of this chunk: ${file})`;
    lines = kept;
    total = size;
  }
  const asks = turn.mentions.map((m) => `#${m.id} from @${m.actorId} (${m.name}; groups: ${(m.groups || []).join(", ") || "none"})`).join("\n");
  const text = [
    `[chat-agent turn:${turnId}]`,
    preface,
    lines.join("\n") || "(no new messages)",
    "",
    `Answer the mention(s):\n${asks}`,
  ].join("\n");
  const ctx = await roomContext(token);
  await oc.promptAsync(sessionId, { text, system: buildSystem(token, ctx), agent, model });
  turn.promptedAt = Date.now();
  turn.progressAt = Date.now();
  rs.deliveredId = uptoId;
  save();
  log(`turn ${turnId} started ${short(token)} (${msgs.length} msgs${bootstrap ? ", bootstrap" : ""})`);
}

async function resumeTurn(turn, reason) {
  turn.resumes += 1;
  if (turn.resumes > cfg.maxResumes) {
    await finishTurn(turn, null, `I couldn't finish this request (${reason}; tried ${cfg.maxResumes} restarts). Mention me again to retry, or use !reset.`);
    return;
  }
  log(`turn ${turn.id} resume ${turn.resumes}: ${reason}`);
  await oc.abort(turn.sessionId);
  await sleep(1500);
  const text = `[chat-agent turn:${turn.id} resume:${turn.resumes}] Your previous run on this request stopped before finishing (${reason}). Continue from where you left off, then give your final reply for the channel.`;
  await oc.promptAsync(turn.sessionId, { text, agent, model });
  turn.promptedAt = Date.now();
  turn.progressAt = Date.now();
  save();
}

async function finishTurn(turn, answer, failure) {
  const token = turn.token;
  const replyTo = turn.mentions[turn.mentions.length - 1]?.id;
  try {
    await post(token, answer || failure, { replyTo });
  } catch (err) {
    log(`turn ${turn.id} post failed: ${err.message}`);
    if (answer) {
      // Keep the turn so the next watchdog tick retries the post.
      turn.pendingAnswer = answer;
      save();
      return;
    }
  }
  for (const m of turn.mentions) {
    nc.unreact(token, m.id, EYES);
    nc.react(token, m.id, answer ? DONE : FAIL);
  }
  delete state.turns[token];
  save();
  log(`turn ${turn.id} ${answer ? "answered" : "failed"} after ${Math.round((Date.now() - turn.startedAt) / 1000)}s`);
  schedule();
}

function turnUserIndex(messages, turnId) {
  for (let i = messages.length - 1; i >= 0; i--) {
    const m = messages[i];
    if (m.info?.role === "user" && messageText(m).includes(`[chat-agent turn:${turnId}`)) return i;
  }
  return -1;
}

async function watchTurn(turn, statuses) {
  if (turn.pendingAnswer) {
    const answer = turn.pendingAnswer;
    delete turn.pendingAnswer;
    await finishTurn(turn, answer);
    return;
  }
  if (!turn.sessionId || !turn.promptedAt) {
    if (Date.now() - turn.startedAt > 5 * 60000) await resumeOrRestart(turn, "turn never started");
    return;
  }
  const status = statuses[turn.sessionId]?.type || "idle";
  const msgs = await oc.messages(turn.sessionId, 40);
  const idx = turnUserIndex(msgs, turn.id);
  const now = Date.now();

  if (status === "idle") {
    if (idx < 0) {
      if (now - turn.promptedAt > 60000) await resumeOrRestart(turn, "prompt was not received");
      return;
    }
    const after = msgs.slice(idx + 1).filter((m) => m.info?.role === "assistant");
    const last = after[after.length - 1];
    if (!last) {
      if (now - turn.promptedAt > 60000) await resumeTurn(turn, "no response was produced");
      return;
    }
    if (last.info?.error) {
      const name = last.info.error.name || "error";
      if (name === "MessageAbortedError" && !turn.resumes && now - turn.promptedAt < 30000) return;
      await resumeTurn(turn, `the model returned ${name}`);
      return;
    }
    let answer = "";
    for (let i = after.length - 1; i >= 0 && !answer; i--) answer = messageText(after[i]);
    if (!answer) {
      await resumeTurn(turn, "the run ended without a reply");
      return;
    }
    await finishTurn(turn, answer);
    return;
  }

  // busy / retry: stall detection
  const fp = progressFingerprint(msgs);
  if (fp !== turn.fp) {
    turn.fp = fp;
    turn.progressAt = now;
    save();
  }
  const limitMin = status === "retry" ? cfg.retryStallMinutes : toolRunning(msgs) ? cfg.toolStallMinutes : cfg.stallMinutes;
  if (now - turn.progressAt > limitMin * 60000) {
    await resumeTurn(turn, `no progress for ${limitMin} minutes`);
    return;
  }
  if (!turn.noticed && now - turn.startedAt > cfg.progressNoticeMinutes * 60000) {
    turn.noticed = true;
    save();
    await post(turn.token, "Still working on this — I'll post the result here when done.", { replyTo: turn.mentions[0]?.id, silent: true }).catch(() => {});
  }
}

async function resumeOrRestart(turn, reason) {
  if (!turn.sessionId || !turn.promptedAt) {
    // Re-queue the mentions and start over.
    state.queue[turn.token] = [...turn.mentions, ...(state.queue[turn.token] || [])];
    delete state.turns[turn.token];
    save();
    log(`turn ${turn.id} restarted: ${reason}`);
    schedule();
    return;
  }
  await resumeTurn(turn, reason);
}

async function handlePending() {
  const sessions = new Set(Object.values(state.turns).map((t) => t.sessionId));
  for (const p of await oc.pendingPermissions()) {
    if (!sessions.has(p.sessionID)) continue;
    // Headless: there is nobody to click "allow". The ruleset already allows everything the
    // sandbox permits, so anything still asking is answered once and logged.
    log(`auto-approving permission ${p.permission || p.type || "?"} for ${p.sessionID}`);
    await oc.replyPermission(p.id, "once").catch((e) => log(`permission reply failed: ${e.message}`));
  }
  for (const q of await oc.pendingQuestions()) {
    if (sessions.has(q.sessionID)) await oc.rejectQuestion(q.id);
  }
}

// ---------------------------------------------------------------- server supervision
let serverDownSince = 0;

async function watchdog() {
  try {
    if (!(await oc.healthy())) {
      serverDownSince ||= Date.now();
      oc = new OpenCodeClient({ url: cfg.opencode.url, password: readServerPassword(), directory: cfg.opencode.workdir || "" });
      if (Date.now() - serverDownSince > cfg.serverDownRestartSeconds * 1000 && cfg.opencode.restartCommand) {
        log("opencode server unhealthy; requesting restart");
        execFile(cfg.opencode.restartCommand[0], cfg.opencode.restartCommand.slice(1), () => {});
        serverDownSince = Date.now();
      }
      return;
    }
    if (serverDownSince) log("opencode server healthy again");
    serverDownSince = 0;
    const turns = Object.values(state.turns);
    if (!turns.length) return;
    const statuses = await oc.statuses();
    await handlePending();
    for (const turn of turns) await watchTurn(turn, statuses).catch((e) => log(`watch ${turn.id} failed: ${e.message}`));
  } catch (err) {
    log(`watchdog error: ${err.message}`);
  }
}

// ---------------------------------------------------------------- managed rooms
let reconciling = false;

function runProvisioner() {
  const command = cfg.reconcile?.command;
  return new Promise((resolve, reject) => {
    execFile(command[0], command.slice(1), { maxBuffer: 16 * 1024 * 1024, timeout: 10 * 60000, cwd: cfg.reconcile.cwd || undefined }, (err, stdout, stderr) => {
      if (err) return reject(new Error(`${err.message} ${String(stderr).slice(0, 300)}`));
      try {
        resolve(JSON.parse(stdout));
      } catch (e) {
        reject(new Error(`provisioner output is not JSON: ${e.message}`));
      }
    });
  });
}

async function reconcile() {
  if (!cfg.reconcile?.command || reconciling) return;
  reconciling = true;
  try {
    const plan = await runProvisioner();
    if (plan.roles && typeof plan.roles === "object") state.roles = plan.roles;
    state.managedMeta ||= {};
    const mine = new Map((await nc.rooms()).map((r) => [r.token, r]));
    let changes = 0;
    for (const want of plan.rooms || []) {
      try {
        changes += await reconcileRoom(want, mine);
      } catch (err) {
        log(`reconcile ${want.key} failed: ${err.message}`);
      }
    }
    save();
    writeRoomsIndex(plan.rooms || []);
    log(`reconcile done: ${(plan.rooms || []).length} managed rooms, ${changes} changes`);
  } catch (err) {
    log(`reconcile failed: ${err.message}`);
  } finally {
    reconciling = false;
  }
}

/** rooms-index.json: managed key -> room token, for other tools (e.g. per-room digests). */
function writeRoomsIndex(rooms) {
  const index = rooms
    .filter((r) => state.managed[r.key])
    .map((r) => ({ key: r.key, token: state.managed[r.key], name: r.name, state: r.state }));
  const file = join(stateDir, "rooms-index.json");
  writeFileSync(file + ".tmp", JSON.stringify(index, null, 1), { mode: 0o600 });
  renameSync(file + ".tmp", file);
}

async function reconcileRoom(want, mine) {
  let changes = 0;
  let token = state.managed[want.key];
  let room = token ? mine.get(token) : null;
  if (token && !room) {
    room = await nc.room(token).catch(() => null);
    if (!room) {
      log(`managed room for ${want.key} is gone; recreating`);
      token = null;
    }
  }
  if (!token) {
    if (want.state === "archived" && !want.createArchived) return 0;
    room = await nc.createGroupRoom(want.name);
    token = room.token;
    state.managed[want.key] = token;
    saveNow(); // never risk a duplicate room after a crash
    changes++;
    log(`created room ${short(token)} for ${want.key}`);
  }
  const rs = roomState(token);
  rs.managedKey = want.key;
  state.managedMeta[want.key] = { context: want.context || "", name: want.name };
  if (room.displayName !== want.name && room.name !== want.name) {
    await nc.renameRoom(token, want.name);
    changes++;
  }
  if (want.description !== undefined && (room.description || "") !== want.description) {
    await nc.setDescription(token, want.description);
    changes++;
  }
  if (want.participants?.length) {
    const have = new Set((await nc.participants(token)).map((p) => `${p.actorType}:${p.actorId}`));
    for (const p of want.participants) {
      const source = p.type === "group" ? "groups" : "users";
      if (!have.has(`${source}:${p.id}`)) {
        await nc.addParticipant(token, p.id, source).catch((e) => log(`add ${source}:${p.id} to ${short(token)} failed: ${e.message}`));
        changes++;
      }
    }
  }
  if (want.bots?.length) {
    const bots = await nc.roomBots(token).catch(() => []);
    for (const name of want.bots) {
      const bot = bots.find((b) => b.name === name);
      if (bot && bot.state !== 1) {
        await nc.enableBot(token, bot.id).catch((e) => log(`enable bot on ${short(token)} failed: ${e.message}`));
        changes++;
      }
    }
  }
  const archived = want.state === "archived";
  if (Boolean(room.readOnly) !== archived) {
    await nc.setReadOnly(token, archived);
    changes++;
  }
  if (Boolean(room.isArchived) !== archived) {
    await nc.setArchived(token, archived).catch((e) => log(`archive ${short(token)} failed: ${e.message}`));
    changes++;
  }
  return changes;
}

// ---------------------------------------------------------------- main
async function main() {
  log(`starting as @${uid} → ${cfg.opencode.url} (model ${cfg.opencode.model || "default"}, agent ${agent || "default"})`);
  for (let i = 0; i < 60 && !(await oc.healthy()); i++) {
    if (i === 0) log("waiting for opencode server");
    await sleep(5000);
    oc = new OpenCodeClient({ url: cfg.opencode.url, password: readServerPassword(), directory: cfg.opencode.workdir || "" });
  }
  let debounce = null;
  const push = new PushListener({
    client: nc,
    password: env(cfg.nextcloud.passwordEnv),
    log,
    onEvent: (type) => {
      if (type !== "notify_notification" && type !== "notify_activity") return;
      clearTimeout(debounce);
      debounce = setTimeout(poll, 1500);
    },
  });
  await push.start();
  await reconcile();
  await poll();
  setInterval(() => {
    const every = (push.connected ? cfg.pollSeconds : cfg.pollSecondsNoPush) * 1000;
    if (Date.now() - lastPoll >= every) poll();
  }, 5000);
  setInterval(watchdog, cfg.watchdogSeconds * 1000);
  if (cfg.reconcile?.command) setInterval(reconcile, (cfg.reconcile.intervalMinutes || 10) * 60000);
  const heartbeat = join(stateDir, "heartbeat");
  setInterval(() => writeFileSync(heartbeat, String(Date.now())), 30000);
  writeFileSync(heartbeat, String(Date.now()));
  process.on("SIGUSR1", () => {
    log("SIGUSR1: reconcile + poll");
    reconcile().then(poll);
  });
  for (const sig of ["SIGTERM", "SIGINT"]) {
    process.on(sig, () => {
      log(`${sig}: saving state and exiting`);
      push.stop();
      saveNow();
      process.exit(0);
    });
  }
}

process.on("unhandledRejection", (err) => log(`unhandled: ${err?.message || err}`));
main().catch((err) => {
  log(`fatal: ${err.message}`);
  try { appendFileSync(join(dirname(statePath), "fatal.log"), `${new Date().toISOString()} ${err.stack}\n`); } catch { /* best effort */ }
  process.exit(1);
});
