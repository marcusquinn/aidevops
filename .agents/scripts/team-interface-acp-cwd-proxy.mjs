#!/usr/bin/env node
// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

import {spawn} from "node:child_process";
import {once} from "node:events";
import {createInterface} from "node:readline";

import {detectRestartReason, formatRestartError, parseArguments} from "./_team_interface_acp_health.mjs";
import {childEnvironment, publishReply} from "./_team_interface_acp_publish.mjs";
import {TurnState} from "./_team_interface_acp_reply.mjs";
import {createRouteGuard, relayChildMessage} from "./_team_interface_acp_route.mjs";

const CONFIG_EXIT = 78;
const SESSION_CWD_METHODS = new Set(["session/new", "session/load", "session/resume"]);
const OPTIONAL_CWD_METHODS = new Set(["session/list"]);
const RESTART_CHECK_METHODS = new Set([
  "session/new",
  "session/load",
  "session/resume",
  "session/prompt",
]);

function bindSessionCwd(line, cwd) {
  let message;
  try {
    message = JSON.parse(line);
  } catch {
    throw new Error("ACP proxy received malformed NDJSON");
  }
  if (OPTIONAL_CWD_METHODS.has(message?.method)) {
    if (message.params && typeof message.params === "object" && !Array.isArray(message.params)) {
      message.params = {...message.params, cwd};
      return {line: JSON.stringify(message), message};
    }
    return {line, message};
  }
  if (!SESSION_CWD_METHODS.has(message?.method)) {
    return {line, message};
  }
  if (!message.params || typeof message.params !== "object" || Array.isArray(message.params)) {
    throw new Error(`ACP ${message.method} request has invalid params`);
  }
  message.params = {...message.params, cwd};
  return {line: JSON.stringify(message), message};
}

async function writeLine(stream, line) {
  if (!stream.write(`${line}\n`, "utf8")) {
    await once(stream, "drain");
  }
}

async function maybeTriggerRestart(message, output, childInput, runtime, child) {
  if (!RESTART_CHECK_METHODS.has(message?.method)) {
    return false;
  }
  const stale = detectRestartReason(runtime);
  if (!stale) {
    return false;
  }
  runtime.restartTriggered = true;
  if (message.id !== undefined && message.id !== null) {
    await writeLine(output, formatRestartError(message, stale));
  }
  childInput.end();
  child.kill("SIGTERM");
  return true;
}

async function forwardRequests(input, childInput, output, runtime, child) {
  for await (const line of input) {
    if (line.length === 0) continue;
    const {line: rebound, message} = bindSessionCwd(line, runtime.cwd);
    if (await maybeTriggerRestart(message, output, childInput, runtime, child)) {
      return;
    }
    runtime.guard?.request(message);
    if (runtime.turns && message?.method === "session/prompt") {
      const directReply = runtime.turns.begin(message);
      if (directReply) {
        await publishReply(runtime.buzzCli, directReply);
        await writeLine(output, JSON.stringify({
          id: message.id,
          jsonrpc: message.jsonrpc || "2.0",
          result: {stopReason: "end_turn"},
        }));
        continue;
      }
    }
    await writeLine(childInput, rebound);
  }
  childInput.end();
}

async function forwardResponses(childOutput, output, runtime, childInput) {
  const responses = createInterface({input: childOutput, crlfDelay: Infinity});
  for await (const line of responses) {
    if (line.length === 0) continue;
    let message;
    try {
      message = JSON.parse(line);
    } catch {
      throw new Error("ACP child emitted malformed NDJSON");
    }
    // GH#42798: the guard may hold a session-open response while this proxy
    // applies the configured model, then release it with verified options.
    const forwarded = await relayChildMessage(runtime.guard, message, line, childInput, writeLine);
    if (forwarded === null) continue;
    await recordTurn(runtime, message);
    await writeLine(output, forwarded);
  }
}

async function recordTurn(runtime, message) {
  if (!runtime.turns) return;
  if (message?.method === "session/update") runtime.turns.append(message);
  const turn = runtime.turns.finish(message);
  if (turn) await publishReply(runtime.buzzCli, turn);
}

async function main() {
  const {
    agentsLink,
    buzzCli,
    command,
    commandArguments,
    cwd,
    initialAgentsRealpath,
  } = parseArguments(process.argv.slice(2));
  const env = childEnvironment();
  const guard = createRouteGuard(env);
  const child = spawn(command, commandArguments, {
    cwd,
    env,
    shell: false,
    stdio: ["pipe", "pipe", "inherit"],
  });
  const exited = once(child, "exit");
  const input = createInterface({input: process.stdin, crlfDelay: Infinity});
  const runtime = {
    guard,
    agentsLink,
    buzzCli,
    cwd,
    initialAgentsRealpath,
    restartTriggered: false,
    turns: buzzCli ? new TurnState() : null,
  };

  for (const signal of ["SIGINT", "SIGTERM"]) {
    process.on(signal, () => {
      child.kill(signal);
    });
  }

  try {
    const monitorExit = (async () => {
      const result = await exited;
      input.close();
      return result;
    })();
    const [exitResult] = await Promise.all([
      monitorExit,
      forwardRequests(input, child.stdin, process.stdout, runtime, child),
      forwardResponses(child.stdout, process.stdout, runtime, child.stdin),
    ]);
    const [code, signal] = exitResult;
    if (signal && !runtime.restartTriggered) {
      throw new Error(`ACP child exited from signal ${signal}`);
    }
    process.exitCode = runtime.restartTriggered ? 0 : (code ?? 1);
  } catch (error) {
    input.close();
    process.stdin.pause();
    child.stdin.destroy();
    child.kill("SIGTERM");
    await exited;
    throw error;
  } finally {
    guard?.dispose();
  }
}

main().catch((error) => {
  process.stderr.write(`team-interface-acp-cwd-proxy: ${error.message}\n`);
  process.exitCode = CONFIG_EXIT;
});
