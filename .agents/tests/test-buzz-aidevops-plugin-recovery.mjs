// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

import assert from "node:assert/strict";
import test from "node:test";
import { apply } from "../plugins/buzz-aidevops/plugin.js";

function createRecoveryHost(behavior, stats) {
  return {
    serveMcp: async () => ({
      url: "http://127.0.0.1:1/mcp",
      headers: {},
      closed: new Promise(() => {}),
    }),
    async spawn(_id, { onStdout }) {
      stats.spawnCount += 1;
      const generation = stats.spawnCount;
      let resolveExit;
      const exited = new Promise((resolve) => {
        resolveExit = resolve;
      });
      const emit = (msg) => onStdout(`${JSON.stringify(msg)}\n`);
      return {
        exited,
        kill: async () => {
          stats.killCount += 1;
          resolveExit(0);
        },
        async write(line) {
          const msg = JSON.parse(line);
          if (msg.method === "initialize") {
            emit({
              jsonrpc: "2.0",
              id: msg.id,
              result: {
                agentCapabilities: {
                  mcpCapabilities: { http: true },
                  sessionCapabilities: { systemPrompt: {} },
                },
              },
            });
          } else {
            await behavior({ generation, msg, emit });
          }
        },
      };
    },
  };
}

function createRecoveryKit(replies, stats) {
  return {
    conversation: async () => ({ key: "conv:1" }),
    systemPrompt: async () => "system",
    turnPrompt: async () => ({
      text: "hello",
      cursor: "c1",
      restore() {
        stats.restoreCount += 1;
      },
    }),
    tools: () => async (message) => ({ jsonrpc: "2.0", id: message.id, result: {} }),
    reply: async (_agent, _conversation, text, options) => {
      replies.push({ text, options });
    },
  };
}

function createRecoveryHarness(behavior) {
  let registered = null;
  const stats = { spawnCount: 0, killCount: 0, restoreCount: 0 };
  const replies = [];
  apply({
    react: { createElement: () => null },
    settingsCards: { register() {} },
    host: createRecoveryHost(behavior, stats),
    agents: {
      harness: createRecoveryKit(replies, stats),
      register(def) {
        registered = def;
      },
    },
  });

  async function runTurn() {
    let donePromise;
    await registered.run({
      agent: { key: "agent:1", name: "aidevops-test" },
      config: { member: "aidevops-test", project: "", scope: "thread" },
      workingUntil(promise) {
        donePromise = promise;
      },
    });
    return donePromise;
  }

  return {
    get stats() {
      return { ...stats };
    },
    replies,
    runTurn,
  };
}

test("transparently restarts ACP and retries once on -32001 restartRequired during session/prompt (GH#42087)", async () => {
  const h = createRecoveryHarness(({ generation, msg, emit }) => {
    if (msg.method === "session/new") {
      emit({ jsonrpc: "2.0", id: msg.id, result: { sessionId: `ses_${generation}` } });
      return;
    }
    if (msg.method === "session/prompt") {
      if (generation === 1) {
        emit({
          jsonrpc: "2.0",
          id: msg.id,
          error: {
            code: -32001,
            message: "ACP worktree directory disappeared; restart required",
            data: { restartRequired: true, reason: "cwd_missing" },
          },
        });
        return;
      }
      emit({
        jsonrpc: "2.0",
        method: "session/update",
        params: {
          sessionId: msg.params.sessionId,
          update: { sessionUpdate: "agent_message_chunk", content: { text: "Recovered cleanly." } },
        },
      });
      emit({ jsonrpc: "2.0", id: msg.id, result: { stopReason: "end_turn" } });
    }
  });

  const result = await h.runTurn();
  assert.deepEqual(result, { ok: true });
  assert.equal(h.stats.spawnCount, 2);
  assert.equal(h.stats.killCount, 1);
  assert.equal(h.stats.restoreCount, 1);
  assert.equal(h.replies.length, 1);
  assert.equal(h.replies[0].text, "Recovered cleanly.");
});

test("transparently restarts ACP on -32001 restartRequired during session/new and bounds retries to 1", async () => {
  const h = createRecoveryHarness(({ generation, msg, emit }) => {
    if (msg.method === "session/new") {
      if (generation === 1) {
        emit({
          jsonrpc: "2.0",
          id: msg.id,
          error: {
            code: -32001,
            message: "aidevops runtime bundle updated; restart required",
            data: { restartRequired: true, reason: "runtime_updated" },
          },
        });
        return;
      }
      emit({ jsonrpc: "2.0", id: msg.id, result: { sessionId: `ses_${generation}` } });
      return;
    }
    if (msg.method === "session/prompt") {
      emit({
        jsonrpc: "2.0",
        method: "session/update",
        params: {
          sessionId: msg.params.sessionId,
          update: { sessionUpdate: "agent_message_chunk", content: { text: "Rolled over." } },
        },
      });
      emit({ jsonrpc: "2.0", id: msg.id, result: { stopReason: "end_turn" } });
    }
  });

  assert.deepEqual(await h.runTurn(), { ok: true });
  assert.equal(h.stats.spawnCount, 2);
  assert.equal(h.replies[0].text, "Rolled over.");

  // Persistent restartRequired must fail after one retry rather than loop forever.
  const failing = createRecoveryHarness(({ msg, emit }) => {
    if (msg.method === "session/new") {
      emit({
        jsonrpc: "2.0",
        id: msg.id,
        error: {
          code: -32001,
          message: "still broken",
          data: { restartRequired: true, reason: "cwd_missing" },
        },
      });
    }
  });
  const outcome = await failing.runTurn();
  assert.equal(outcome.ok, false);
  assert.equal(failing.stats.spawnCount, 2);
  assert.match(failing.replies[0].text, /still broken/);
});
