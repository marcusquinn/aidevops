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

function createDeclineHarness(reposJson, turnBehavior, project = "/srv/git/aidevops") {
  let registered = null;
  const replies = [];
  const permissionResponses = [];
  let sessionCounter = 0;
  apply({
    react: { createElement: () => null },
    settingsCards: { register() {} },
    host: {
      async readFile(path) {
        if (path.endsWith("repos.json")) return JSON.stringify(reposJson);
        throw new Error("ENOENT");
      },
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
            } else if (msg.id != null && msg.result?.outcome) {
              permissionResponses.push(msg.result);
            }
          },
        };
      },
    },
    agents: {
      harness: createMockHarness(replies),
      register(def) {
        registered = def;
      },
    },
  });

  async function runTurn(conversationKey = "conv:decline") {
    let donePromise;
    await registered.run({
      agent: { key: "agent:1", name: "aidevops-test" },
      config: { member: "aidevops-test", project, scope: "thread" },
      conversationKey,
      workingUntil(promise) {
        donePromise = promise;
      },
    });
    return donePromise;
  }

  return { replies, permissionResponses, runTurn };
}

test("declinedText suggests repo:<slug> for routable repos, enable hint for non-routable repos, and keeps existing text for unregistered paths (GH#42237)", async () => {
  const reposJson = {
    initialized_repos: [
      { path: "/srv/git/aidevops", slug: "org/aidevops", role: "maintainer", buzz_cross_repo: true },
      { path: "/srv/git/repo-b", slug: "org/repo-b", role: "maintainer", buzz_cross_repo: true },
      { path: "/srv/git/monorepo", slug: "org/monorepo", role: "maintainer", buzz_cross_repo: true },
      { path: "/srv/git/monorepo/sub", slug: "org/sub", role: "maintainer", buzz_cross_repo: true },
      { path: "/srv/git/readonly-maint", slug: "org/readonly-maint", role: "maintainer" },
      { path: "/srv/git/readonly-contrib", slug: "org/readonly-contrib", role: "contributor" },
    ],
  };

  let scenario = "routable";
  const { replies, permissionResponses, runTurn } = createDeclineHarness(
    reposJson,
    async ({ sessionId, emit }) => {
      if (scenario === "routable") {
        emit({
          jsonrpc: "2.0",
          id: 101,
          method: "session/request_permission",
          params: {
            sessionId,
            toolCall: {
              toolCallId: "t-routable",
              title: "rg templates/page.about.json",
              locations: [{ path: "/srv/git/repo-b/templates/page.about.json" }],
            },
            options: [{ kind: "reject_once", optionId: "deny-routable" }],
          },
        });
      } else if (scenario === "non-routable") {
        emit({
          jsonrpc: "2.0",
          id: 102,
          method: "session/request_permission",
          params: {
            sessionId,
            toolCall: {
              toolCallId: "t-maint",
              title: "edit file",
              locations: [{ path: "/srv/git/readonly-maint/index.js" }],
            },
            options: [{ kind: "reject_once", optionId: "deny-maint" }],
          },
        });
        emit({
          jsonrpc: "2.0",
          id: 103,
          method: "session/request_permission",
          params: {
            sessionId,
            toolCall: {
              toolCallId: "t-contrib",
              title: "edit file",
              rawInput: { workdir: "/srv/git/readonly-contrib" },
            },
            options: [{ kind: "reject_once", optionId: "deny-contrib" }],
          },
        });
      } else if (scenario === "outside-and-boundary") {
        emit({
          jsonrpc: "2.0",
          id: 104,
          method: "session/request_permission",
          params: {
            sessionId,
            toolCall: {
              toolCallId: "t-outside",
              title: "edit file",
              locations: [
                { path: "/srv/git/repo-b-extra/file.js" },
                { path: "/etc/hosts" },
                { path: "/srv/git/aidevops/README.md" },
              ],
            },
            options: [{ kind: "reject_once", optionId: "deny-outside" }],
          },
        });
      } else if (scenario === "longest-prefix-and-completed") {
        emit({
          jsonrpc: "2.0",
          id: 105,
          method: "session/request_permission",
          params: {
            sessionId,
            toolCall: {
              toolCallId: "t-sub",
              title: "rg sub",
              locations: [{ path: "/srv/git/monorepo/sub/pkg.json" }],
            },
            options: [{ kind: "reject_once", optionId: "deny-sub" }],
          },
        });
        emit({
          jsonrpc: "2.0",
          id: 106,
          method: "session/request_permission",
          params: {
            sessionId,
            toolCall: {
              toolCallId: "t-allowed-later",
              title: "read repo-b",
              locations: [{ path: "/srv/git/repo-b/README.md" }],
            },
            options: [{ kind: "reject_once", optionId: "deny-allowed" }],
          },
        });
        emit({
          jsonrpc: "2.0",
          method: "session/update",
          params: {
            sessionId,
            update: { sessionUpdate: "tool_call_update", toolCallId: "t-allowed-later", status: "completed" },
          },
        });
      }
      emit({
        jsonrpc: "2.0",
        method: "session/update",
        params: {
          sessionId,
          update: { sessionUpdate: "agent_message_chunk", content: { text: "<buzz-reply></buzz-reply>" } },
        },
      });
    },
  );

  // 1. Routable registered repo suggests repo:<slug>.
  await runTurn("conv:routable");
  assert.equal(replies.length, 1);
  assert.match(replies[0].text, /I was blocked from:/);
  assert.match(replies[0].text, /That path is in `org\/repo-b`\. Resend your message with `repo:org\/repo-b`/);

  // 2. Non-routable registered repos reuse formatCrossRepoRefusal (including workdir fallback).
  scenario = "non-routable";
  await runTurn("conv:non-routable");
  assert.equal(replies.length, 2);
  assert.match(
    replies[1].text,
    /`org\/readonly-maint` is read-only for cross-repo Buzz sessions.*aidevops repos buzz-cross-repo org\/readonly-maint on.*default on/,
  );
  assert.match(
    replies[1].text,
    /`org\/readonly-contrib` is read-only for cross-repo Buzz sessions.*aidevops repos buzz-cross-repo org\/readonly-contrib on/,
  );

  // 3. Paths outside registered repos, sibling prefix /repo-b-extra, and active project keep baseline text only.
  scenario = "outside-and-boundary";
  await runTurn("conv:outside");
  assert.equal(replies.length, 3);
  assert.match(replies[2].text, /I was blocked from:/);
  assert.doesNotMatch(replies[2].text, /Resend your message with `repo:/);
  assert.doesNotMatch(replies[2].text, /is read-only for cross-repo Buzz sessions/);

  // 4. Longest-prefix match selects nested org/sub, and completed tool call clears its declined hint.
  scenario = "longest-prefix-and-completed";
  await runTurn("conv:nested");
  assert.equal(replies.length, 4);
  assert.match(replies[3].text, /`repo:org\/sub`/);
  assert.doesNotMatch(replies[3].text, /`repo:org\/monorepo`/);
  assert.doesNotMatch(replies[3].text, /`repo:org\/repo-b`/);

  // Existing decline behaviour stays unchanged (no approval, wait past grace to confirm reject_once).
  await new Promise((resolve) => setTimeout(resolve, 1_100));
  assert.ok(permissionResponses.length >= 4);
  for (const res of permissionResponses) {
    assert.equal(res.outcome.outcome, "selected");
    assert.match(res.outcome.optionId, /^deny-/);
  }
});

function createBareNameRoutingHarness(reposJson, defaultProject = "/srv/git/portfolio") {
  let registered = null;
  const replies = [];
  const prompts = [];
  const spawns = [];
  apply({
    react: { createElement: () => null },
    settingsCards: { register() {} },
    host: {
      async readFile(path) {
        if (path.endsWith("repos.json")) return JSON.stringify(reposJson);
        throw new Error("ENOENT");
      },
      serveMcp: async () => ({
        url: "http://127.0.0.1:1/mcp",
        headers: {},
        closed: new Promise(() => {}),
      }),
      async spawn(_id, { args, onStdout }) {
        const projectIndex = args.indexOf("--project");
        const project = projectIndex >= 0 ? args[projectIndex + 1] : "";
        spawns.push(project);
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
              emit({ jsonrpc: "2.0", id: msg.id, result: { sessionId: `ses_${project}` } });
            } else if (msg.method === "session/prompt") {
              prompts.push({ project, text: msg.params.prompt[0].text });
              emit({
                jsonrpc: "2.0",
                method: "session/update",
                params: {
                  sessionId: msg.params.sessionId,
                  update: {
                    sessionUpdate: "agent_message_chunk",
                    content: { text: `Handled in ${project}` },
                  },
                },
              });
              emit({ jsonrpc: "2.0", id: msg.id, result: { stopReason: "end_turn" } });
            }
          },
        };
      },
    },
    agents: {
      harness: {
        conversation: async (delivery) => ({
          key: delivery.conversationKey || "conv:bare",
          channel: delivery.channel || "",
        }),
        systemPrompt: async () => "system",
        turnPrompt: async (delivery) => ({
          text: delivery.event?.content || "run",
          cursor: "c1",
          restore() {},
        }),
        tools: () => async (message) => ({ jsonrpc: "2.0", id: message.id, result: {} }),
        reply: async (_agent, _conversation, text, options) => {
          replies.push({ text, options });
        },
      },
      register(def) {
        registered = def;
      },
    },
  });

  async function send({ text = "", channel = "", triggerType = "mention", conversationKey = "conv:bare" } = {}) {
    let donePromise;
    await registered.run({
      agent: { key: "agent:bare", name: "build-plus-test" },
      config: { member: "build-plus-test", project: defaultProject, scope: "thread" },
      event: { content: text },
      channel,
      conversationKey,
      trigger: triggerType ? { type: triggerType } : undefined,
      workingUntil(promise) {
        donePromise = promise;
      },
    });
    return donePromise;
  }

  return { replies, prompts, spawns, send };
}

test("bare-name cross-repo routing handles unambiguous names, precedence, ambiguity, boundaries, exclusions, and per-turn context (GH#42242)", async () => {
  const h = createBareNameRoutingHarness({
    initialized_repos: [
      { path: "/srv/git/portfolio", slug: "org/portfolio", buzz_cross_repo: true },
      { path: "/srv/git/shop-theme", slug: "org/shop-theme", buzz_cross_repo: true },
      { path: "/srv/git/shop", slug: "org/shop", buzz_cross_repo: true, buzz_channels: ["ch-shop"] },
      { path: "/srv/git/example.us", slug: "org/example.us", buzz_cross_repo: true },
      { path: "/srv/git/opted-out", slug: "org/opted-out", buzz_cross_repo: true, buzz_name_routing: false },
      { path: "/srv/git/readonly-repo", slug: "org/readonly-repo" },
    ],
  });

  // 1. Unambiguous bare name routes to shop-theme and injects per-turn repo context (including follow-up turn).
  await h.send({ text: "update the about page in shop-theme." });
  assert.equal(h.prompts.at(-1).project, "/srv/git/shop-theme");
  assert.match(h.prompts.at(-1).text, /Routed to repository `org\/shop-theme` by name/);
  await h.send({ text: "also tweak footer in shop-theme" });
  assert.equal(h.prompts.at(-1).project, "/srv/git/shop-theme");
  assert.match(h.prompts.at(-1).text, /Routed to repository `org\/shop-theme` by name/);

  // 2. Explicit repo:<x> and channel mappings take precedence over bare names.
  await h.send({ text: "repo:org/shop inspect shop-theme links" });
  assert.equal(h.prompts.at(-1).project, "/srv/git/shop");
  assert.doesNotMatch(h.prompts.at(-1).text, /Routed to repository .* by name/);
  await h.send({ text: "compare with shop-theme", channel: "ch-shop" });
  assert.equal(h.prompts.at(-1).project, "/srv/git/shop");

  // 3. Two routable repos in one message return ambiguity reply without guessing or running a turn.
  const promptCountBeforeAmbig = h.prompts.length;
  await h.send({ text: "sync colors between shop-theme and shop" });
  assert.equal(h.prompts.length, promptCountBeforeAmbig);
  assert.match(h.replies.at(-1).text, /multiple cross-repo repositories/i);
  assert.match(h.replies.at(-1).text, /org\/shop-theme/);
  assert.match(h.replies.at(-1).text, /org\/shop/);

  // 4. Whole-token boundaries: shop-theme does not trigger shop; URLs, emails, and code spans do not route.
  await h.send({ text: "check https://example.com/shop-theme and dev@shop-theme.io and `shop-theme` and ```\nshop-theme\n```" });
  assert.equal(h.prompts.at(-1).project, "/srv/git/portfolio");

  // 5. Dotted bare names (example.us) and buzz_name_routing: false stay in default project.
  await h.send({ text: "run SEO audit for example.us" });
  assert.equal(h.prompts.at(-1).project, "/srv/git/portfolio");
  await h.send({ text: "check status of opted-out" });
  assert.equal(h.prompts.at(-1).project, "/srv/git/portfolio");

  // 6. Repos without buzz_cross_repo never route by bare name.
  await h.send({ text: "inspect readonly-repo" });
  assert.equal(h.prompts.at(-1).project, "/srv/git/portfolio");

  // 7. Naming no registered repo, naming only the default project, or background trigger stays in default.
  await h.send({ text: "summarize quarterly metrics" });
  assert.equal(h.prompts.at(-1).project, "/srv/git/portfolio");
  await h.send({ text: "update README in portfolio" });
  assert.equal(h.prompts.at(-1).project, "/srv/git/portfolio");
  await h.send({ text: "check shop-theme status", triggerType: "attention" });
  assert.equal(h.prompts.at(-1).project, "/srv/git/portfolio");
});
