// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
//
// chat-agent-context.mjs — shared runtime context for chat-agent-bridge.mjs: profile config
// with defaults, persisted state, the Nextcloud and OpenCode clients, and posting helpers.
// The other modules receive this object and always use ctx.oc (it is replaced on reconnect).

import { readFileSync, writeFileSync, renameSync, mkdirSync, existsSync } from "node:fs";
import { join } from "node:path";
import { NextcloudClient } from "./chat-agent-talk.mjs";
import { OpenCodeClient, parseModel } from "./chat-agent-opencode.mjs";
import { fileLabeller, splitForTalk } from "./chat-agent-text.mjs";

const DEFAULTS = {
  pollSeconds: 60, pollSecondsNoPush: 20, watchdogSeconds: 15, maxConcurrent: 6,
  stallMinutes: 12, toolStallMinutes: 60, retryStallMinutes: 45, maxResumes: 3,
  progressNoticeMinutes: 20, bootstrapMaxChars: 120000, chunkMaxChars: 200000,
  serverDownRestartSeconds: 120, sessionTitlePrefix: "Talk: ", directMessages: true,
};
const DEFAULT_PERMISSIONS = [
  { permission: "*", pattern: "*", action: "allow" },
  { permission: "question", pattern: "*", action: "deny" },
];

// Replies and notices the bridge posts carry this referenceId prefix: the session already
// has them. Other posts made as the agent account (handoffs via `chat-agent-helper.sh post`)
// are channel context and are delivered like anyone else's messages.
const BRIDGE_REF = "chat-agent-bridge-";

export const MINUTE = 60000;
export const short = (token) => String(token).slice(0, 6);
export const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

export async function ensureSession(ctx, token) {
  const rs = ctx.roomState(token);
  if (rs.sessionId && (await ctx.oc.getSession(rs.sessionId))) return rs.sessionId;
  if (rs.sessionId) ctx.log(`session for ${short(token)} vanished; bootstrapping a new one`);
  const s = await ctx.oc.createSession({ title: ctx.cfg.sessionTitlePrefix + (rs.name || token), permission: ctx.permissionRuleset, agent: ctx.agent, model: ctx.model });
  Object.assign(rs, { sessionId: s.id, deliveredId: 0 });
  ctx.save();
  return s.id;
}

function env(name) {
  const v = name ? process.env[name] : "";
  if (!v) throw new Error(`environment variable ${name} is not set (inject with aidevops secret)`);
  return v;
}

function readJson(file, fallback) {
  try {
    return JSON.parse(readFileSync(file, "utf8"));
  } catch {
    return fallback;
  }
}

function readText(file) {
  return file && existsSync(file) ? readFileSync(file, "utf8") : "";
}

function bridgeRef() {
  return BRIDGE_REF + Date.now().toString(36) + Math.random().toString(36).slice(2, 10);
}

export function createContext(configPath) {
  const cfg = { ...DEFAULTS, ...JSON.parse(readFileSync(configPath, "utf8")) };
  if (!cfg.stateDir) throw new Error("config.stateDir is required");
  mkdirSync(join(cfg.stateDir, "transcripts"), { recursive: true });
  const statePath = join(cfg.stateDir, "state.json");
  const state = { rooms: {}, managed: {}, turns: {}, queue: {}, roles: {}, retry: {}, turnSeq: 0, ...readJson(statePath, {}) };
  const nc = new NextcloudClient({ baseUrl: cfg.nextcloud.url, user: env(cfg.nextcloud.userEnv), password: env(cfg.nextcloud.passwordEnv) });
  const ctx = {
    cfg, state, statePath, nc, uid: nc.user,
    stateDir: cfg.stateDir,
    model: parseModel(cfg.opencode.model),
    agent: cfg.opencode.agent || undefined,
    variant: cfg.opencode.variant || undefined,
    basePrompt: readText(cfg.systemPromptFile),
    permissionRuleset: cfg.opencode.permission || DEFAULT_PERMISSIONS,
    fileLabel: fileLabeller(cfg.pathMap),
    pushPassword: () => env(cfg.nextcloud.passwordEnv),
    log: (msg) => console.log(`${new Date().toISOString()} [${cfg.profile}] ${msg}`),
  };
  let saveTimer = null;
  ctx.saveNow = () => {
    writeFileSync(statePath + ".tmp", JSON.stringify(state, null, 1), { mode: 0o600 });
    renameSync(statePath + ".tmp", statePath);
  };
  ctx.save = () => {
    saveTimer ||= setTimeout(() => {
      saveTimer = null;
      ctx.saveNow();
    }, 200);
  };
  /** Fresh OpenCode client: the server may have restarted with a new password. */
  ctx.reconnect = () => {
    ctx.oc = new OpenCodeClient({
      url: cfg.opencode.url, runtime: cfg.opencode.runtime,
      password: readText(cfg.opencode.passwordFile).trim(), directory: cfg.opencode.workdir || "",
    });
  };
  ctx.reconnect();
  if (ctx.oc.v2 && ctx.variant && !ctx.model?.modelID) {
    throw new Error("OpenCode V2 requires opencode.model (provider/model) when opencode.variant is set");
  }
  ctx.roomState = (token) => (state.rooms[token] ||= { seenId: 0, deliveredId: 0, sessionId: null, name: "" });
  ctx.isOwn = (msg) => msg.actorType === "users" && msg.actorId === ctx.uid;
  ctx.isBridgePost = (msg) => ctx.isOwn(msg) && String(msg.referenceId || "").startsWith(BRIDGE_REF);
  ctx.post = async (token, text, opts) => {
    let first = null;
    for (const part of splitForTalk(text)) {
      const sent = await nc.send(token, part, { ...opts, referenceId: bridgeRef() });
      first ||= sent;
      opts = { ...opts, replyTo: undefined };
    }
    return first;
  };
  return ctx;
}
