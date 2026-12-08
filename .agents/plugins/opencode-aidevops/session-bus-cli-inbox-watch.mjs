// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

// t19635: `aidevops sessions watch-inbox` — reactive background-task wake helper
// for interactive Antigravity CLI (`agy`) and App sessions. Blocks until a
// wake-eligible message lands in inbox/<session_id>/ and exits 0 without
// claiming it so Antigravity's native background-task wakeup triggers
// PreInvocation delivery.

import { rmSync } from "node:fs";
import { join } from "node:path";

import * as store from "./session-bus-store.mjs";
import { chatWakeEnabled } from "./session-bus-chat-trust.mjs";
import { isWakeEligible } from "./session-bus-delivery.mjs";
import { envSessionID } from "./session-bus-cli-input.mjs";
import { print } from "./session-bus-cli-commands.mjs";

const POLL_MS = 1000;
const HEARTBEAT_REFRESH_MS = 15_000;
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

function watcherHeartbeatFile(root, sessionID) {
  return join(store.relaysDir(root), `watcher-${sessionID}.json`);
}

function writeWatcherHeartbeat(root, sessionID, token) {
  store.writeJsonAtomic(watcherHeartbeatFile(root, sessionID), {
    v: store.BUS_VERSION,
    relay: "watch-inbox",
    session_id: sessionID,
    pid: process.pid,
    start_token: token,
    updated_epoch: Math.floor(Date.now() / 1000),
  });
}

function removeWatcherHeartbeat(root, sessionID) {
  try {
    rmSync(watcherHeartbeatFile(root, sessionID), { force: true });
  } catch {
    // Already removed by a signal handler or concurrent cleanup.
  }
}

function eligiblePending(root, sessionID) {
  const chatWake = chatWakeEnabled(root, sessionID);
  return store.pendingMessages(root, sessionID)
    .map((entry) => entry.message)
    .filter((message) => isWakeEligible(message, chatWake));
}

function formatArrival(messages) {
  const lines = messages.map((msg) =>
    `${msg.type} ${msg.id} from ${msg.from?.handle || "?"}: ${store.messagePreview(msg, 120)}`);
  return `Session-bus wake: ${messages.length} pending message(s):\n${lines.join("\n")}`;
}

export async function watchInboxCommand({ root, options, out, env }) {
  const sessionID = options.positional[1] || envSessionID(env);
  if (!store.isSafeId(sessionID)) {
    throw new Error("watch-inbox needs a session ID (or run inside an Antigravity or OpenCode session)");
  }
  const timeoutSec = Number(options.timeout || 0);
  const pollMs = options.pollMs || POLL_MS;
  const deadline = timeoutSec > 0 ? Date.now() + timeoutSec * 1000 : Number.POSITIVE_INFINITY;
  const token = store.startToken(process.pid);
  let stopped = false;
  const onStop = () => { stopped = true; };
  process.once("SIGTERM", onStop);
  process.once("SIGINT", onStop);

  let lastHeartbeat = 0;
  try {
    while (!stopped) {
      const now = Date.now();
      if (now - lastHeartbeat >= HEARTBEAT_REFRESH_MS) {
        writeWatcherHeartbeat(root, sessionID, token);
        lastHeartbeat = now;
      }
      const waiting = eligiblePending(root, sessionID);
      if (waiting.length > 0) {
        print(out, options.json ? waiting : formatArrival(waiting), options.json);
        return 0;
      }
      if (now >= deadline) {
        print(out, options.json ? [] : `No wake-eligible messages within ${timeoutSec}s.`, options.json);
        return 2;
      }
      await sleep(Math.min(pollMs, Math.max(1, deadline - now)));
    }
    return 0;
  } finally {
    process.removeListener("SIGTERM", onStop);
    process.removeListener("SIGINT", onStop);
    removeWatcherHeartbeat(root, sessionID);
  }
}
