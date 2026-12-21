// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn
// Record positive V2 exit intent, never a renderer teardown, SIGHUP or lost tab.
import { existsSync, lstatSync, readFileSync, realpathSync, unlinkSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";

const validID = /^ses_[A-Za-z0-9_-]{1,120}$/;

function enabled(dir) {
  const flag = join(dir, "enabled");
  if (!existsSync(flag) || realpathSync(dir) !== dir) return false;
  const info = lstatSync(dir);
  return info.uid === process.getuid() && !(info.mode & 0o077) &&
    lstatSync(flag).isFile() && readFileSync(flag, "utf8") === "enabled\n";
}

function recordExit(api, dir) {
  const route = api.ui.router.current();
  if (route?.type !== "session" || !validID.test(route.sessionID)) return;
  const data = api.data.session;
  const id = data.root(route.sessionID);
  // Exiting a subagent view is not evidence the parent conversation is done.
  if (id !== route.sessionID || data.status(id) !== "idle") return;
  const updated = data.get(id)?.time?.updated;
  if (!Number.isSafeInteger(updated) || !enabled(dir)) return;
  const receipt = { at: Date.now(), updated, pid: process.pid };
  writeFileSync(join(dir, `${id}.close`), JSON.stringify(receipt), { mode: 0o600, flag: "wx" });
}

export function setupTabbyArchive(api, env) {
  const root = join(homedir(), ".aidevops/runtimes/opencode-v2");
  const dir = join(root, "archive-sync");
  if (env.XDG_DATA_HOME !== join(root, "data") || env.OPENCODE_SERVER_URL || !api.keymap?.layer) return;
  if (!enabled(dir)) return;
  // Same command ID, no extra key binding. A synchronous false delegates to
  // the original command (including its configured shortcuts and slash aliases).
  api.keymap.layer(() => ({
    priority: 10,
    commands: [{
      id: "app.exit",
      bind: false,
      run() {
        try {
          recordExit(api, dir);
        } catch {
          // Archive metadata must never prevent exit.
        }
        return false;
      },
    }],
  }));
  return (id) => {
    if (!validID.test(id) || !enabled(dir)) return;
    const receipt = join(dir, `${id}.close`);
    if (existsSync(receipt)) unlinkSync(receipt);
  };
}
