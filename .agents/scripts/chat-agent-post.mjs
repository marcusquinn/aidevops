#!/usr/bin/env node
// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
//
// Post a message to a chat channel as the chat agent's account, for example a handoff
// summary from a local session. Unlike the bridge's own replies, these posts are delivered
// to the channel's session as context on its next turn, and they never trigger a turn.
//
// Usage (via chat-agent-helper.sh post <profile> <channel> <file|->):
//   node chat-agent-post.mjs --config runtime.json --room <token|managed key|name> (--file F | --text T)
// <name> matches a channel name exactly (case-insensitive), else a unique substring.

import { readFileSync } from "node:fs";
import { join } from "node:path";
import { NextcloudClient } from "./chat-agent-talk.mjs";

function arg(name) {
  const i = process.argv.indexOf(`--${name}`);
  return i > 0 ? process.argv[i + 1] : undefined;
}

function die(msg) {
  console.error(`chat-agent-post: ${msg}`);
  process.exit(1);
}

const cfg = JSON.parse(readFileSync(arg("config") || die("--config required"), "utf8"));
const want = arg("room") || die("--room required");
const file = arg("file");
const text = (file ? readFileSync(file === "-" ? 0 : file, "utf8") : arg("text") || "").trim();
if (!text) die("empty message (--file or --text)");

const env = (name) => process.env[name] || die(`secret ${name} not in environment`);
const nc = new NextcloudClient({
  baseUrl: cfg.nextcloud.url,
  user: env(cfg.nextcloud.userEnv),
  password: env(cfg.nextcloud.passwordEnv),
});

async function resolve() {
  try {
    const index = JSON.parse(readFileSync(join(cfg.stateDir, "rooms-index.json"), "utf8"));
    const hit = index.find((r) => r.key === want);
    if (hit) return { token: hit.token, name: hit.name };
  } catch {
    // no index: provisioned channels are optional
  }
  const rooms = (await nc.rooms()).filter((r) => r.type !== 4 && r.type !== 6);
  const lc = want.toLowerCase();
  const label = (r) => r.displayName || r.name || "";
  let found = rooms.filter((r) => r.token === want || label(r).toLowerCase() === lc);
  if (!found.length) found = rooms.filter((r) => label(r).toLowerCase().includes(lc));
  if (found.length !== 1) {
    die(`"${want}" matches ${found.length} channels${found.length ? `: ${found.map(label).join(", ")}` : ""}`);
  }
  return { token: found[0].token, name: label(found[0]) };
}

const room = await resolve();
const TALK_MAX = 30000;
if (text.length > TALK_MAX) die(`message is ${text.length} chars; Talk allows ${TALK_MAX}`);
const ref = "chat-agent-post-" + Date.now().toString(36) + Math.random().toString(36).slice(2, 8);
const msg = await nc.send(room.token, text, { referenceId: ref });
console.log(`posted #${msg.id} to "${room.name}" (${cfg.nextcloud.url}/call/${room.token})`);
