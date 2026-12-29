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
// Modules (chat-agent-*): context (config, state, clients), inbox (mentions) + access (groups)
// + commands (!status etc.), turns + prompt (turn lifecycle, delivery), watchdog + server
// (stalls, server supervision), rooms (managed rooms), talk / push / opencode (adapters),
// text (pure helpers), broker (optional per-turn capability service: audience-scoped files and
// review-held issue filing for the sandboxed sessions).
//
// Usage: node chat-agent-bridge.mjs --config <profile.json>
// Secrets arrive via environment variables named in the config (never in the config file).
// Run through chat-agent-helper.sh; see services/communications/chat-agent.md.

import { readFileSync, writeFileSync, appendFileSync } from "node:fs";
import { join } from "node:path";
import { createContext, MINUTE, sleep } from "./chat-agent-context.mjs";
import { Inbox } from "./chat-agent-inbox.mjs";
import { Turns } from "./chat-agent-turns.mjs";
import { Watchdog } from "./chat-agent-watchdog.mjs";
import { channelCommands } from "./chat-agent-commands.mjs";
import { RoomReconciler, runProvisioner } from "./chat-agent-rooms.mjs";
import { PushListener } from "./chat-agent-push.mjs";
import { startBroker } from "./chat-agent-broker.mjs";
import { monitorProfile } from "./chat-agent-monitor.mjs";

const i = process.argv.indexOf("--config");
const configPath = i > 0 ? process.argv[i + 1] : "";
if (!configPath) {
  console.error("usage: chat-agent-bridge.mjs --config <profile.json>");
  process.exit(2);
}
// The post helper can regenerate runtime.json while the daemon is running.
const startupConfig = JSON.parse(readFileSync(configPath, "utf8"));
const ctx = createContext(configPath);
const { cfg, log } = ctx;
const turns = new Turns(ctx);
const inbox = new Inbox(ctx, turns, channelCommands(ctx));
const watchdog = new Watchdog(ctx, turns);
const reconciler = new RoomReconciler(ctx);
let reconciling = false;
let paused = false;
const poll = () => !paused && inbox.poll();

async function reconcile() {
  if (paused || !cfg.reconcile?.command || reconciling) return;
  reconciling = true;
  try {
    const plan = await runProvisioner(cfg.reconcile);
    const changes = await reconciler.apply(plan);
    ctx.save();
    log(`reconcile done: ${(plan.rooms || []).length} managed rooms, ${changes} changes`);
  } catch (err) {
    log(`reconcile failed: ${err.message}`);
  } finally {
    reconciling = false;
  }
}

async function waitForServer() {
  for (let n = 0; n < 60 && !(await ctx.oc.healthy()); n++) {
    if (n === 0) log("waiting for opencode server");
    await sleep(5000);
    ctx.reconnect();
  }
}

function startPush() {
  let debounce = null;
  return new PushListener({
    client: ctx.nc,
    password: ctx.pushPassword(),
    log,
    onEvent: (type) => {
      if (type !== "notify_notification" && type !== "notify_activity") return;
      clearTimeout(debounce);
      debounce = setTimeout(poll, 1500);
    },
  });
}

function startTimers(push) {
  setInterval(() => {
    const every = (push.connected ? cfg.pollSeconds : cfg.pollSecondsNoPush) * 1000;
    if (inbox.sinceLastPoll() >= every) poll();
  }, 5000);
  setInterval(() => !paused && watchdog.tick(), cfg.watchdogSeconds * 1000);
  if (cfg.reconcile?.command) setInterval(reconcile, (cfg.reconcile.intervalMinutes || 10) * MINUTE);
  const heartbeat = join(ctx.stateDir, "heartbeat");
  setInterval(() => writeFileSync(heartbeat, String(Date.now())), 30000);
  writeFileSync(heartbeat, String(Date.now()));
}

function startMaintenance(push) {
  const index = process.argv.indexOf("--managed-profile");
  if (index < 0 || process.platform !== "darwin") return;
  try {
    monitorProfile(ctx, process.argv[index + 1], startupConfig, {
      ready: () => !inbox.polling && !watchdog.running && !reconciling && !turns.submitting.size,
      pause: (value) => { paused = value; },
      exit: () => {
        push.stop();
        ctx.saveNow();
        process.exit(0); // launchd KeepAlive re-enters the stable helper
      },
    });
  } catch {
    log("runtime monitor unavailable; no automatic restarts");
  }
}

async function main() {
  log(`starting as @${ctx.uid} → ${cfg.opencode.url} (model ${cfg.opencode.model || "default"}, agent ${ctx.agent || "default"})`);
  await waitForServer();
  await startBroker(ctx); // before any turn: turn prompts carry its capability
  const push = startPush();
  await push.start();
  await reconcile();
  await inbox.poll();
  startTimers(push);
  startMaintenance(push);
  process.on("SIGUSR1", () => {
    log("SIGUSR1: reconcile + poll");
    reconcile().then(poll);
  });
  for (const sig of ["SIGTERM", "SIGINT"]) {
    process.on(sig, () => {
      log(`${sig}: saving state and exiting`);
      push.stop();
      ctx.saveNow();
      process.exit(0);
    });
  }
}

process.on("unhandledRejection", (err) => log(`unhandled: ${err?.message || err}`));
main().catch((err) => {
  log(`fatal: ${err.message}`);
  try { appendFileSync(join(ctx.stateDir, "fatal.log"), `${new Date().toISOString()} ${err.stack}\n`); } catch { /* best effort */ }
  process.exit(1);
});
