// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

// GH#43279: `aidevops sessions read <msg-id>` — read-only full-message view for
// one session's inbox, delivered/ or sent/ history.

import * as store from "./session-bus-store.mjs";
import { isWorkerContext } from "./process-start-identity.mjs";
import { envSessionID } from "./session-bus-cli-input.mjs";
import { print } from "./session-bus-cli-commands.mjs";

function cliFrameOptions(root, sessionID, env) {
  if (sessionID.startsWith("agy_")) return { recipient: "antigravity" };
  if (isWorkerContext(env)) return { recipient: "headless" };
  const record = store.readPresence(root).find((item) => item.session_id === sessionID);
  if (record?.kind === "antigravity") return { recipient: "antigravity" };
  if (record?.kind === "headless") return { recipient: "headless" };
  return {};
}

export function readCommand({ root, options, out, env }) {
  const messageID = String(options.positional[1] || "").trim();
  if (!store.isSafeId(messageID)) throw new Error("read needs a message ID (e.g. aidevops sessions read msg_...)");
  const sessionID = options.positional[2] || envSessionID(env);
  if (!store.isSafeId(sessionID)) throw new Error("read needs a session ID (or run it inside an OpenCode or Antigravity session)");
  const entry = store.findMessage(root, sessionID, messageID);
  if (!entry) throw new Error(`no message "${messageID}" found for session ${sessionID} (messages expire after 7 days)`);
  if (options.json) return print(out, entry, true);
  return print(out, store.formatReadMessage(entry, cliFrameOptions(root, sessionID, env)), false);
}
