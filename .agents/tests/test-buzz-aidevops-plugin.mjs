// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

import assert from "node:assert/strict";
import test from "node:test";
import { apply } from "../plugins/buzz-aidevops/plugin.js";

function createMockHost(turnBehavior) {
  let sessionCounter = 0;
  return {
    serveMcp: async (handler) => ({
      url: "http://127.0.0.1:1/mcp",
      headers: {},
      closed: new Promise(() => {}),
      handler,
    }),
    async spawn(_id, { onStdout }) {
      let resolveExit;
      const exited = new Promise((resolve) => {
        resolveExit = resolve;
      });
      const emit = (msg) => onStdout(`${JSON.stringify(msg)}\n`);
      return {
        exited,
        kill: async () => {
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
          } else if (msg.method === "session/new") {
            sessionCounter += 1;
            emit({ jsonrpc: "2.0", id: msg.id, result: { sessionId: `ses_${sessionCounter}` } });
          } else if (msg.method === "session/prompt") {
            await turnBehavior({ sessionId: msg.params.sessionId, emit, msg });
            emit({ jsonrpc: "2.0", id: msg.id, result: { stopReason: "end_turn" } });
          }
        },
      };
    },
  };
}

function createMockHarness(replies) {
  return {
    conversation: async (delivery) => ({ key: delivery.conversationKey || "conv:1" }),
    systemPrompt: async () => "system",
    turnPrompt: async () => ({ text: "run check", cursor: "c1", restore() {} }),
    tools: () => async (message) => ({ jsonrpc: "2.0", id: message.id, result: {} }),
    reply: async (agent, conversation, text, options) => {
      replies.push({ agent, conversation, text, options });
    },
  };
}

function createHarness(turnBehavior) {
  let registered = null;
  const replies = [];
  apply({
    react: { createElement: () => null },
    settingsCards: { register() {} },
    host: createMockHost(turnBehavior),
    agents: {
      harness: createMockHarness(replies),
      register(def) {
        registered = def;
      },
    },
  });

  async function runTurn(conversationKey = "conv:1") {
    let donePromise;
    await registered.run({
      agent: { key: "agent:1", name: "aidevops-test" },
      config: { member: "aidevops-test", project: "", scope: "thread" },
      conversationKey,
      workingUntil(promise) {
        donePromise = promise;
      },
    });
    return donePromise;
  }

  return { replies, runTurn };
}

test("clean silent <buzz-reply></buzz-reply> turns stay silent", async () => {
  let step = 0;
  const { replies, runTurn } = createHarness(({ sessionId, emit }) => {
    step += 1;
    if (step === 2) {
      emit({
        jsonrpc: "2.0",
        method: "session/update",
        params: { sessionId, update: { sessionUpdate: "tool_call", toolCallId: "t1", title: "git status" } },
      });
      emit({
        jsonrpc: "2.0",
        method: "session/update",
        params: { sessionId, update: { sessionUpdate: "tool_call_update", toolCallId: "t1", status: "completed" } },
      });
    }
    emit({
      jsonrpc: "2.0",
      method: "session/update",
      params: { sessionId, update: { sessionUpdate: "agent_message_chunk", content: { text: "<buzz-reply></buzz-reply>" } } },
    });
  });

  assert.deepEqual(await runTurn(), { ok: true });
  assert.deepEqual(await runTurn(), { ok: true });
  assert.equal(replies.length, 0);
});

test("policy-blocked silent turns alert once, deduplicate repeats, and reset after a clean turn (GH#42088)", async () => {
  let mode = "blocked";
  const { replies, runTurn } = createHarness(({ sessionId, emit }) => {
    if (mode === "blocked") {
      emit({
        jsonrpc: "2.0",
        method: "session/update",
        params: { sessionId, update: { sessionUpdate: "tool_call", toolCallId: "t1", title: "bash" } },
      });
      emit({
        jsonrpc: "2.0",
        method: "session/update",
        params: {
          sessionId,
          update: {
            sessionUpdate: "tool_call_update",
            toolCallId: "t1",
            status: "failed",
            content: [
              {
                content: {
                  type: "text",
                  text: "BLOCKED by shared command policy (forbid, command.parse-error): dynamic shell expansion is unsupported\nRewrite: use literal values",
                },
              },
            ],
          },
        },
      });
    } else if (mode === "clean") {
      emit({
        jsonrpc: "2.0",
        method: "session/update",
        params: { sessionId, update: { sessionUpdate: "tool_call", toolCallId: "t2", title: "bash" } },
      });
      emit({
        jsonrpc: "2.0",
        method: "session/update",
        params: { sessionId, update: { sessionUpdate: "tool_call_update", toolCallId: "t2", status: "completed" } },
      });
    }
    emit({
      jsonrpc: "2.0",
      method: "session/update",
      params: { sessionId, update: { sessionUpdate: "agent_message_chunk", content: { text: "<buzz-reply></buzz-reply>" } } },
    });
  });

  await runTurn("conv:sched");
  assert.equal(replies.length, 1);
  assert.equal(replies[0].options?.notifyOwner, true);
  assert.match(replies[0].text, /blocked by policy/i);
  assert.match(replies[0].text, /BLOCKED by shared command policy/);
  assert.doesNotMatch(replies[0].text, /Nobody can approve these from Buzz/);

  // Identical repeat is suppressed.
  await runTurn("conv:sched");
  assert.equal(replies.length, 1);

  // Clean turn resets dedup state.
  mode = "clean";
  await runTurn("conv:sched");
  assert.equal(replies.length, 1);

  // Next policy block alerts again.
  mode = "blocked";
  await runTurn("conv:sched");
  assert.equal(replies.length, 2);
});

test("silent turn where every tool call failed reports once via rawOutput, while answered turns do not double-post", async () => {
  let replyWritten = false;
  const { replies, runTurn } = createHarness(({ sessionId, emit }) => {
    emit({
      jsonrpc: "2.0",
      method: "session/update",
      params: { sessionId, update: { sessionUpdate: "tool_call", toolCallId: "t1", title: "gh pr list" } },
    });
    emit({
      jsonrpc: "2.0",
      method: "session/update",
      params: {
        sessionId,
        update: {
          sessionUpdate: "tool_call_update",
          toolCallId: "t1",
          status: "failed",
          rawOutput: { error: "HTTP 403 rate limit exceeded" },
        },
      },
    });
    emit({
      jsonrpc: "2.0",
      method: "session/update",
      params: {
        sessionId,
        update: {
          sessionUpdate: "agent_message_chunk",
          content: { text: replyWritten ? "Hit GitHub rate limit." : "<buzz-reply></buzz-reply>" },
        },
      },
    });
  });

  await runTurn("conv:fail");
  assert.equal(replies.length, 1);
  assert.equal(replies[0].options?.notifyOwner, true);
  assert.match(replies[0].text, /every tool call failed/);
  assert.match(replies[0].text, /gh pr list: HTTP 403 rate limit exceeded/);

  // Answered turn posts only the agent's reply, not an extra silent-failure notice.
  replyWritten = true;
  await runTurn("conv:fail");
  assert.equal(replies.length, 2);
  assert.equal(replies[1].text, "Hit GitHub rate limit.");
  assert.equal(replies[1].options, undefined);
});

test("permission-declined silent turn posts only declinedText without double-posting", async () => {
  const { replies, runTurn } = createHarness(({ sessionId, emit }) => {
    emit({
      jsonrpc: "2.0",
      id: 99,
      method: "session/request_permission",
      params: {
        sessionId,
        toolCall: { toolCallId: "t1", title: "edit /etc/hosts" },
        options: [{ kind: "reject_once", optionId: "deny-1" }],
      },
    });
    emit({
      jsonrpc: "2.0",
      method: "session/update",
      params: {
        sessionId,
        update: {
          sessionUpdate: "tool_call_update",
          toolCallId: "t1",
          status: "failed",
          rawOutput: { error: "BLOCKED: permission denied" },
        },
      },
    });
    emit({
      jsonrpc: "2.0",
      method: "session/update",
      params: {
        sessionId,
        update: { sessionUpdate: "agent_message_chunk", content: { text: "<buzz-reply></buzz-reply>" } },
      },
    });
  });

  await runTurn("conv:perm");
  assert.equal(replies.length, 1);
  assert.equal(replies[0].options?.notifyOwner, true);
  assert.match(replies[0].text, /I was blocked from:/);
  assert.match(replies[0].text, /edit \/etc\/hosts/);
});

function createQueueHarness(onPrompt) {
  let registered = null;
  const replies = [];
  const started = [];
  apply({
    react: { createElement: () => null },
    settingsCards: { register() {} },
    host: createMockHost(async ({ sessionId, emit, msg }) => {
      const label = msg.params.prompt[0].text;
      started.push(label);
      await onPrompt(label, sessionId, emit);
    }),
    agents: {
      harness: {
        conversation: async (delivery) => ({ key: delivery.conversationKey }),
        systemPrompt: async () => "system",
        turnPrompt: async (delivery) => ({ text: delivery.label, cursor: delivery.label, restore() {} }),
        tools: () => async (message) => ({ jsonrpc: "2.0", id: message.id, result: {} }),
        reply: async (_agent, conversation, text, options) => {
          replies.push({ conv: conversation.key, text, options });
        },
      },
      register(def) {
        registered = def;
      },
    },
  });

  function dispatch(label, conversationKey, triggerType) {
    let donePromise;
    let cancelFn;
    const ready = registered.run({
      agent: { key: "agent:1", name: "aidevops-test" },
      config: { member: "aidevops-test", project: "", scope: "thread" },
      conversationKey,
      label,
      trigger: triggerType ? { type: triggerType } : undefined,
      workingUntil(promise) {
        donePromise = promise;
      },
      interruptible(fn) {
        cancelFn = fn;
      },
    });
    return {
      ready,
      done: () => ready.then(() => donePromise),
      cancel: () => ready.then(() => cancelFn?.()),
    };
  }

  return { replies, started, dispatch };
}

test("owner messages jump ahead of queued timers, keep owner FIFO, report queue position once, coalesce duplicate timers, and never starve timers (GH#42185)", async () => {
  let releaseFirst;
  const firstTurnGate = new Promise((resolve) => {
    releaseFirst = resolve;
  });
  let firstStartedResolve;
  const firstStarted = new Promise((resolve) => {
    firstStartedResolve = resolve;
  });

  const { replies, started, dispatch } = createQueueHarness(async (label, sessionId, emit) => {
    if (label === "running-timer") {
      firstStartedResolve();
      await firstTurnGate;
    }
    emit({
      jsonrpc: "2.0",
      method: "session/update",
      params: { sessionId, update: { sessionUpdate: "agent_message_chunk", content: { text: `done:${label}` } } },
    });
  });

  const running = dispatch("running-timer", "conv:t0", "attention");
  await firstStarted;

  // Queue two distinct timer turns plus a duplicate for conv:t1 (coalesced).
  const timer1a = dispatch("timer-1", "conv:t1", "attention");
  await timer1a.ready;
  const timer1b = dispatch("timer-1-dup", "conv:t1", "attention");
  await timer1b.ready;
  const timer2 = dispatch("timer-2", "conv:t2", "plugin");
  await timer2.ready;

  // Timer deliveries must not trigger queue-position notices.
  assert.equal(replies.length, 0);

  // Queue two owner mentions while timers are waiting.
  const owner1 = dispatch("owner-1", "conv:o1", "mention");
  await owner1.ready;
  const owner2 = dispatch("owner-2", "conv:o2", "mention");
  await owner2.ready;

  // Each waiting owner gets exactly one queue-position reply.
  assert.equal(replies.length, 2);
  assert.equal(replies[0].conv, "conv:o1");
  assert.match(replies[0].text, /Queued behind the current turn.*you are next\./);
  assert.equal(replies[1].conv, "conv:o2");
  assert.match(replies[1].text, /Queued behind the current turn.*1 owner message ahead of you\./);

  // Release the running timer turn and verify execution order + coalescing + no starvation.
  releaseFirst();
  const outcomes = await Promise.all([
    running.done(),
    timer1a.done(),
    timer1b.done(),
    timer2.done(),
    owner1.done(),
    owner2.done(),
  ]);
  for (const outcome of outcomes) assert.deepEqual(outcome, { ok: true });
  assert.deepEqual(started, ["running-timer", "owner-1", "owner-2", "timer-1", "timer-2"]);
});

test("cancelling a queued turn removes it cleanly without running it (GH#42185)", async () => {
  let releaseFirst;
  const firstTurnGate = new Promise((resolve) => {
    releaseFirst = resolve;
  });
  let firstStartedResolve;
  const firstStarted = new Promise((resolve) => {
    firstStartedResolve = resolve;
  });
  const { started, dispatch } = createQueueHarness(async (label, sessionId, emit) => {
    if (label === "active") {
      firstStartedResolve();
      await firstTurnGate;
    }
    emit({
      jsonrpc: "2.0",
      method: "session/update",
      params: { sessionId, update: { sessionUpdate: "agent_message_chunk", content: { text: `done:${label}` } } },
    });
  });

  const active = dispatch("active", "conv:a", "attention");
  await firstStarted;
  const cancelled = dispatch("cancelled-owner", "conv:c", "mention");
  await cancelled.ready;
  await cancelled.cancel();
  assert.deepEqual(await cancelled.done(), { ok: true, stopped: true });

  releaseFirst();
  assert.deepEqual(await active.done(), { ok: true });
  assert.deepEqual(started, ["active"]);
});
