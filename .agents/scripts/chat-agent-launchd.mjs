// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn
// Only the installed bridge can request replacement of its own sibling.
import { execFileSync } from "node:child_process";
import { join } from "node:path";
import { homedir } from "node:os";
import { setTimeout as delay } from "node:timers/promises";
import { readReceipt } from "./chat-agent-generation.mjs";

function launchctl(...args) {
  return execFileSync("/bin/launchctl", args, { encoding: "utf8", timeout: 5000, stdio: ["ignore", "pipe", "pipe"] });
}

function job(label, profile, role) {
  const info = launchctl("print", label);
  const match = /^\s*pid = (\d+)\s*$/m.exec(info);
  const args = /arguments = \{([^}]+)\}/.exec(info)?.[1].trim().split(/\n\s*/);
  const expected = ["/bin/bash", join(homedir(), ".aidevops/agents/scripts/chat-agent-helper.sh"), `run-${role}`, profile];
  if (!match || !/^\s*properties = .*\bkeepalive\b/m.test(info) ||
      JSON.stringify(args) !== JSON.stringify(expected)) throw new Error("unmanaged job");
  const pins = [...info.matchAll(/^\s*AIDEVOPS_OPENCODE_PROFILE => (v[12])\s*$/gm)];
  if (pins.length !== 1) throw new Error("unknown launch runtime");
  return { pid: Number(match[1]), runtime: pins[0][1] };
}

function listening(owner, port) {
  const output = execFileSync("/usr/sbin/lsof", ["-nP", "-a", "-p", String(owner), `-iTCP:${port}`, "-sTCP:LISTEN", "-t"],
    { encoding: "utf8", timeout: 5000, stdio: ["ignore", "pipe", "pipe"] });
  return output.trim() === String(owner);
}

async function waitForReplacement(client, previous, target, { receipt, serverPid, port }) {
  const deadline = Date.now() + 60000;
  while (Date.now() < deadline) {
    await delay(1000);
    const next = receipt();
    if (!next || next.pid === previous || next.server !== target.server) continue;
    if (next.identity !== target.identity) return false;
    if (await client.healthy() && serverPid() === next.pid && listening(next.pid, port)) return true;
  }
  return false;
}

export function profileJobs(profile, stateDir) {
  if (!/^[a-z0-9][a-z0-9-]{0,40}$/.test(profile)) throw new Error("invalid profile");
  const label = `gui/${process.getuid()}/sh.aidevops.chat-agent-${profile}`;
  const server = `${label}-server`;
  const receipt = () => readReceipt(join(stateDir, "server-generation.json"));
  const bridgeJob = () => job(`${label}-bridge`, profile, "bridge");
  const serverJob = () => job(server, profile, "server");
  const owned = () => bridgeJob().pid === process.pid;
  const serverPid = () => serverJob().pid;
  function pinnedRuntime() {
    const pin = bridgeJob().runtime;
    if (pin !== serverJob().runtime) throw new Error("inconsistent launch runtimes");
    return pin;
  }

  async function replace(client, previous, target) {
    const port = new URL(client.url).port;
    if (!owned() || !listening(previous, port) || serverPid() !== previous) return false;
    // KeepAlive relaunches the named job. Never signal a bare PID, use -k,
    // operate on the shared desktop service or infer success from a sleep.
    launchctl("kill", "SIGTERM", server);
    return waitForReplacement(client, previous, target, { receipt, serverPid, port });
  }

  return { owned, receipt, replace, serverPid, pinnedRuntime };
}
