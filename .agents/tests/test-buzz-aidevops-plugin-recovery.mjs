// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

import assert from "node:assert/strict";
import test from "node:test";
import { apply, inject } from "../plugins/buzz-aidevops/plugin.js";

function createStrictInjectCtx(raw) {
  const allowed = new Set([...inject, "effect"]);
  return new Proxy(raw, {
    get(target, prop, receiver) {
      if (typeof prop === "string" && !allowed.has(prop)) {
        throw new Error(`cannot get property "${prop}" without inject`);
      }
      return Reflect.get(target, prop, receiver);
    },
  });
}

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
          stats.onKill?.();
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

function createRecoveryHarness(behavior, { onKill } = {}) {
  let registered = null;
  const stats = { spawnCount: 0, killCount: 0, restoreCount: 0, onKill };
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

  async function runTurn(overrides = {}) {
    let donePromise;
    await registered.run({
      agent: { key: "agent:1", name: "aidevops-test" },
      config: { member: "aidevops-test", project: "", scope: "thread" },
      workingUntil(promise) {
        donePromise = promise;
      },
      ...overrides,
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

test("acknowledges before a cold start, gives the first session/new the start bound, and restarts once on timeout (GH#43458)", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const flush = async () => {
    for (let i = 0; i < 20; i += 1) await new Promise((resolve) => setImmediate(resolve));
  };
  const events = [];
  const h = createRecoveryHarness(({ generation, msg, emit }) => {
    if (msg.method === "session/new") {
      events.push(`new:${generation}`);
      // The first process hangs while booting, as a slow OpenCode V2 cold start can.
      if (generation === 1) return;
      emit({ jsonrpc: "2.0", id: msg.id, result: { sessionId: `ses_${generation}` } });
      return;
    }
    if (msg.method === "session/prompt") {
      emit({
        jsonrpc: "2.0",
        method: "session/update",
        params: {
          sessionId: msg.params.sessionId,
          update: { sessionUpdate: "agent_message_chunk", content: { text: "Warmed up." } },
        },
      });
      emit({ jsonrpc: "2.0", id: msg.id, result: { stopReason: "end_turn" } });
    }
  });

  // runTurn resolves with the turn's result, so start it without awaiting.
  const done = h.runTurn({
    acknowledged: () => events.push("ack"),
    step: (title) => events.push(`step:${title}`),
  });
  await flush();
  assert.deepEqual(events, ["ack", "step:Starting aidevops", "new:1"]);

  // The 60 s request bound no longer applies to a new process's first session.
  t.mock.timers.tick(61_000);
  await flush();
  assert.equal(h.stats.killCount, 0);

  t.mock.timers.tick(120_000);
  await flush();
  assert.deepEqual(await done, { ok: true });
  assert.equal(h.stats.spawnCount, 2);
  assert.deepEqual(events, [
    "ack",
    "step:Starting aidevops",
    "new:1",
    "step:Starting aidevops",
    "new:2",
    "step:Writing reply",
  ]);
  assert.equal(h.replies.length, 1);
  assert.equal(h.replies[0].text, "Warmed up.");
});

test("Stop during the ACP restart skips the second session attempt (GH#43458)", async () => {
  let stop;
  const steps = [];
  const h = createRecoveryHarness(
    ({ msg, emit }) => {
      if (msg.method !== "session/new") return;
      emit({
        jsonrpc: "2.0",
        id: msg.id,
        error: { code: -32001, message: "restart required", data: { restartRequired: true } },
      });
    },
    // Only restartAcp() kills here, so Stop lands after the retry was chosen.
    { onKill: () => void stop() },
  );
  const result = await h.runTurn({
    interruptible: (fn) => {
      stop = fn;
    },
    step: (title) => steps.push(title),
  });
  assert.deepEqual(result, { ok: true, stopped: true });
  assert.equal(h.stats.spawnCount, 1);
  assert.deepEqual(steps, ["Starting aidevops"]);
  assert.equal(h.replies.length, 0);
});

async function handleResumePrompt(msg, emit, mcpHandler) {
  if (msg.params.prompt[0].text.includes("cancel-after-send")) {
    await mcpHandler({
      jsonrpc: "2.0",
      id: 99,
      method: "tools/call",
      params: { name: "send", arguments: { text: "sent" } },
    });
    emit({ jsonrpc: "2.0", id: msg.id, result: { stopReason: "cancelled" } });
  } else {
    emit({
      jsonrpc: "2.0",
      method: "session/update",
      params: {
        sessionId: msg.params.sessionId,
        update: { sessionUpdate: "agent_message_chunk", content: { text: "ok" } },
      },
    });
    emit({ jsonrpc: "2.0", id: msg.id, result: { stopReason: "end_turn" } });
  }
}

async function handleResumeMessage(msg, generation, emit, mcpHandler) {
  if (msg.method === "initialize") {
    emit({
      jsonrpc: "2.0",
      id: msg.id,
      result: {
        agentCapabilities: {
          loadSession: true,
          mcpCapabilities: { http: true },
          sessionCapabilities: { resume: {} },
        },
      },
    });
  } else if (msg.method === "session/new") {
    emit({ jsonrpc: "2.0", id: msg.id, result: { sessionId: `ses_new_${generation}` } });
  } else if (msg.method === "session/resume") {
    const response =
      msg.params.sessionId === "ses_broken"
        ? { error: { code: -32000, message: "not found" } }
        : { result: { sessionId: msg.params.sessionId } };
    emit({ jsonrpc: "2.0", id: msg.id, ...response });
  } else if (msg.method === "session/load") {
    emit({ jsonrpc: "2.0", id: msg.id, error: { code: -32000, message: "not found" } });
  } else if (msg.method === "session/prompt") {
    await handleResumePrompt(msg, emit, mcpHandler);
  }
}

function createResumeHost(requests, procs) {
  let mcpCount = 0;
  let mcpHandler = null;
  return {
    serveMcp: async (handler) => {
      mcpCount += 1;
      mcpHandler = handler;
      return {
        url: `http://127.0.0.1:${1000 + mcpCount}/mcp`,
        headers: { "x-mcp-gen": String(mcpCount) },
        closed: new Promise(() => {}),
      };
    },
    async spawn(_id, { onStdout }) {
      const generation = procs.length + 1;
      let resolveExit;
      const exited = new Promise((resolve) => {
        resolveExit = resolve;
      });
      const emit = (msg) => onStdout(`${JSON.stringify(msg)}\n`);
      const proc = {
        exited,
        crash: () => resolveExit(1),
        kill: async () => resolveExit(0),
        async write(line) {
          const msg = JSON.parse(line);
          requests.push({ generation, method: msg.method, params: msg.params });
          await handleResumeMessage(msg, generation, emit, mcpHandler);
        },
      };
      procs.push(proc);
      return proc;
    },
  };
}

test("resumes saved OpenCode session across ACP restarts with fresh MCP server and no system-prompt replay (GH#42181)", async () => {
  const requests = [];
  const cursorsSeen = [];
  const procs = [];
  let registered = null;
  let turnIdx = 0;
  const replies = [];
  apply(
    createStrictInjectCtx({
      react: { createElement: () => null },
      settingsCards: { register() {} },
      host: createResumeHost(requests, procs),
      agents: {
        harness: {
          conversation: async (delivery) => ({ key: delivery.convKey || "conv:1" }),
          systemPrompt: async () => "SYSTEM_LEAD",
          turnPrompt: async (delivery, _conv, opts) => {
            turnIdx += 1;
            cursorsSeen.push(opts?.cursor);
            return { text: delivery.promptText || `msg-${turnIdx}`, cursor: `c${turnIdx}`, restore() {} };
          },
          tools: () => async (message) => ({ jsonrpc: "2.0", id: message.id, result: { ok: true } }),
          reply: async (_agent, _conv, text) => replies.push(text),
        },
        register(def) {
          registered = def;
        },
      },
    }),
  );

  const run = async (overrides = {}) => {
    let done;
    await registered.run({
      agent: { key: "agent:1", name: "aidevops-test" },
      config: { member: "aidevops-test", project: "", scope: "thread" },
      workingUntil(p) {
        done = p;
      },
      ...overrides,
    });
    return done;
  };

  // Turn 1 opens fresh session with SYSTEM_LEAD prepended.
  assert.deepEqual(await run(), { ok: true });
  const prompt1 = requests.find((r) => r.generation === 1 && r.method === "session/prompt");
  assert.equal(prompt1.params.sessionId, "ses_new_1");
  assert.match(prompt1.params.prompt[0].text, /SYSTEM_LEAD/);

  // Force ACP process exit between turns.
  procs[0].crash();
  await procs[0].exited;

  // Turn 2 resumes ses_new_1 via session/resume, preserves cursor c1, and skips SYSTEM_LEAD replay.
  assert.deepEqual(await run(), { ok: true });
  const resumeReq = requests.find((r) => r.generation === 2 && r.method === "session/resume");
  assert.ok(resumeReq, "expected session/resume after ACP restart");
  assert.equal(resumeReq.params.sessionId, "ses_new_1");
  assert.equal(resumeReq.params.mcpServers[0].url, "http://127.0.0.1:1001/mcp");
  const prompt2 = requests.find((r) => r.generation === 2 && r.method === "session/prompt");
  assert.equal(prompt2.params.sessionId, "ses_new_1");
  assert.doesNotMatch(prompt2.params.prompt[0].text, /SYSTEM_LEAD/);
  assert.equal(cursorsSeen[1], "c1");

  // Turn 3 in a new conversation cancels after a final Buzz send -> resume point is still saved.
  assert.deepEqual(await run({ convKey: "conv:2", promptText: "cancel-after-send" }), {
    ok: true,
    stopped: true,
  });
  procs[1].crash();
  await procs[1].exited;
  assert.deepEqual(await run({ convKey: "conv:2" }), { ok: true });
  const resumeConv2 = requests.find((r) => r.generation === 3 && r.method === "session/resume");
  assert.ok(resumeConv2, "expected cancelled-after-send turn to persist resume point");
  assert.equal(resumeConv2.params.sessionId, "ses_new_2");

  // Changing member never resumes prior member's session.
  assert.deepEqual(
    await run({
      convKey: "conv:1",
      config: { member: "other-member", project: "", scope: "thread" },
    }),
    { ok: true },
  );
  const newForOtherMember = requests.find((r) => r.generation === 4 && r.method === "session/new");
  assert.ok(newForOtherMember, "member change must open a fresh session/new");
});

test("apply(ctx) loads against an inject-enforcing context without reading undeclared ctx.storage (GH#42320)", () => {
  const cards = [];
  let registered = null;
  let cleanup = null;
  const strictCtx = createStrictInjectCtx({
    react: { createElement: () => null },
    settingsCards: {
      register(card) {
        cards.push(card);
      },
    },
    host: {
      readFile: async () => "",
    },
    agents: {
      harness: {},
      register(def) {
        registered = def;
      },
    },
    effect(fn) {
      cleanup = fn();
    },
  });

  assert.throws(() => strictCtx.storage, /cannot get property "storage" without inject/);
  apply(strictCtx);
  cleanup?.();

  assert.equal(cards.length, 1);
  assert.equal(cards[0].id, "status");
  assert.equal(registered?.id, "aidevops");
});
