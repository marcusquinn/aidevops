// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2026 Marcus Quinn

import assert from "node:assert/strict";
import test from "node:test";
import { apply } from "../plugins/buzz-aidevops/plugin.js";

function createHarness(turnBehavior) {
  let registered = null;
  const replies = [];
  let sessionCounter = 0;

  const host = {
    async serveMcp(handler) {
      return {
        url: "http://127.0.0.1:1/mcp",
        headers: {},
        closed: new Promise(() => {}),
        handler,
      };
    },
    async spawn(_id, { onStdout }) {
      let resolveExit;
      const exited = new Promise((resolve) => {
        resolveExit = resolve;
      });
      const emit = (msg) => onStdout(`${JSON.stringify(msg)}\n`);
      return {
        exited,
        async kill() {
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
            return;
          }
          if (msg.method === "session/new") {
            sessionCounter += 1;
            emit({
              jsonrpc: "2.0",
              id: msg.id,
              result: { sessionId: `ses_${sessionCounter}` },
            });
            return;
          }
          if (msg.method === "session/prompt") {
            const sessionId = msg.params.sessionId;
            await turnBehavior({ sessionId, emit, msg });
            emit({
              jsonrpc: "2.0",
              id: msg.id,
              result: { stopReason: "end_turn" },
            });
          }
        },
      };
    },
  };

  const harness = {
    async conversation(delivery) {
      return { key: delivery.conversationKey || "conv:1" };
    },
    async systemPrompt() {
      return "system";
    },
    async turnPrompt() {
      return { text: "run check", cursor: "c1", restore() {} };
    },
    tools() {
      return async (message) => ({ jsonrpc: "2.0", id: message.id, result: {} });
    },
    async reply(agent, conversation, text, options) {
      replies.push({ agent, conversation, text, options });
    },
  };

  apply({
    react: { createElement: () => null },
    settingsCards: { register() {} },
    host,
    agents: {
      harness,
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
